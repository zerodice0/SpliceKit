//
//  SpliceKitImmersivePreviewPanelNativeViewer.mm
//  Configures Final Cut Pro's native 360 viewer for immersive BRAW and restores its prior projection state.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

#if defined(__x86_64__)
#define SKIP_STRET_MSG objc_msgSend_stret
#else
#define SKIP_STRET_MSG objc_msgSend
#endif

static id SKIPActivePlayerContainerModuleForPreview(void) {
    if (![NSThread isMainThread]) return nil;

    @try {
        id editorContainer = SKIPActiveEditorContainerForPreview();
        SEL targetModulesSel = NSSelectorFromString(@"targetModules");
        if (!editorContainer || ![editorContainer respondsToSelector:targetModulesSel]) {
            return nil;
        }

        id modules = ((id (*)(id, SEL))objc_msgSend)(editorContainer, targetModulesSel);
        if (![modules isKindOfClass:[NSArray class]]) return nil;

        for (id module in (NSArray *)modules) {
            NSString *className = NSStringFromClass([module class]);
            if ([className isEqualToString:@"PEPlayerContainerModule"]) {
                return module;
            }
            if ([module respondsToSelector:@selector(mode)] &&
                [module respondsToSelector:NSSelectorFromString(@"setMode:")] &&
                [module respondsToSelector:NSSelectorFromString(@"playerModules")]) {
                return module;
            }
        }
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] Player container lookup failed: %@",
                      exception.reason ?: exception.name);
    }

    return nil;
}

BOOL SKIPNativeFCP360ViewerIsVisible(void) {
    if (![NSThread isMainThread]) return NO;

    @try {
        id playerContainer = SKIPActivePlayerContainerModuleForPreview();
        if (!playerContainer || ![playerContainer respondsToSelector:@selector(mode)]) return NO;
        NSInteger mode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(mode));
        return mode == 8;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

typedef id (*SKIPNewProjectedImageForPlayerFrameIMP)(id, SEL, id);
typedef int (*SKIPFFPlayerFrameCameraModeIMP)(id, SEL);

static SKIPNewProjectedImageForPlayerFrameIMP sSKIPOriginalNewProjectedImageForPlayerFrame = NULL;
static SKIPFFPlayerFrameCameraModeIMP sSKIPOriginalFFPlayerFrameCameraMode = NULL;
static std::atomic<bool> sSKIPNativeFCP360ProjectionPatchEnabled(false);
static std::atomic<uint64_t> sSKIPNativeFCP360ProjectionPatchCalls(0);
static std::atomic<uint64_t> sSKIPNativeFCP360CameraModeOverrides(0);

// FFSphericalMode value FCP's 360 viewer should see for BRAW immersive frames.
// 3 = FFSphericalMode_DualFisheye (Apple Immersive / URSA Immersive default).
static std::atomic<int> sSKIPNativeFCP360CameraModeOverrideValue(3);
static thread_local const void *sSKIPNativeFCP360ProjectionOverrideFrame = NULL;

BOOL SKIPNativeFCP360ProjectionPatchIsInstalled(void) {
    return sSKIPOriginalNewProjectedImageForPlayerFrame != NULL &&
           sSKIPOriginalFFPlayerFrameCameraMode != NULL;
}

void SKIPSetNativeFCP360ProjectionPatchEnabled(BOOL enabled) {
    sSKIPNativeFCP360ProjectionPatchEnabled.store(enabled ? true : false, std::memory_order_release);
}

NSDictionary *SKIPNativeFCP360ProjectionPatchStats(void) {
    return @{
        @"installed": @(SKIPNativeFCP360ProjectionPatchIsInstalled()),
        @"enabled": @(sSKIPNativeFCP360ProjectionPatchEnabled.load(std::memory_order_acquire)),
        @"projectionCalls": @(sSKIPNativeFCP360ProjectionPatchCalls.load(std::memory_order_relaxed)),
        @"cameraModeOverrides": @(sSKIPNativeFCP360CameraModeOverrides.load(std::memory_order_relaxed)),
    };
}

static BOOL SKIPBoolFromSelector(id target, SEL selector, BOOL fallback) {
    if (!target || !selector || ![target respondsToSelector:selector]) return fallback;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(target, selector);
    } @catch (__unused NSException *exception) {
        return fallback;
    }
}

static int SKIPIntFromSelector(id target, SEL selector, int fallback) {
    if (!target || !selector || ![target respondsToSelector:selector]) return fallback;
    @try {
        return ((int (*)(id, SEL))objc_msgSend)(target, selector);
    } @catch (__unused NSException *exception) {
        return fallback;
    }
}

static int SKIPOriginalCameraModeForPlayerFrame(id playerFrame, int fallback) {
    if (!playerFrame) return fallback;
    SKIPFFPlayerFrameCameraModeIMP original = sSKIPOriginalFFPlayerFrameCameraMode;
    if (original) {
        @try {
            return original(playerFrame, NSSelectorFromString(@"cameraMode"));
        } @catch (__unused NSException *exception) {
            return fallback;
        }
    }
    return SKIPIntFromSelector(playerFrame, NSSelectorFromString(@"cameraMode"), fallback);
}

static int SKIPPatchedFFPlayerFrameCameraMode(id self, SEL _cmd) {
    if (sSKIPNativeFCP360ProjectionPatchEnabled.load(std::memory_order_acquire) &&
        sSKIPNativeFCP360ProjectionOverrideFrame != NULL &&
        sSKIPNativeFCP360ProjectionOverrideFrame == (__bridge const void *)self) {
        sSKIPNativeFCP360CameraModeOverrides.fetch_add(1, std::memory_order_relaxed);
        return sSKIPNativeFCP360CameraModeOverrideValue.load(std::memory_order_acquire);
    }

    SKIPFFPlayerFrameCameraModeIMP original = sSKIPOriginalFFPlayerFrameCameraMode;
    return original ? original(self, _cmd) : 0;
}

static CGRect SKIPViewportBoundsForNativeFCP360VideoModule(id videoModule) {
    CGRect bounds = CGRectZero;
    if (!videoModule) return bounds;

    SEL playerViewBoundsSel = NSSelectorFromString(@"playerViewBounds");
    if ([videoModule respondsToSelector:playerViewBoundsSel]) {
        @try {
            bounds = ((CGRect (*)(id, SEL))SKIP_STRET_MSG)(videoModule, playerViewBoundsSel);
        } @catch (__unused NSException *exception) {
            bounds = CGRectZero;
        }
    }

    if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) {
        SEL sequenceBoundsSel = NSSelectorFromString(@"sequenceBounds");
        if ([videoModule respondsToSelector:sequenceBoundsSel]) {
            @try {
                bounds = ((CGRect (*)(id, SEL))SKIP_STRET_MSG)(videoModule, sequenceBoundsSel);
            } @catch (__unused NSException *exception) {
                bounds = CGRectZero;
            }
        }
    }

    if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) {
        SEL playerViewSel = NSSelectorFromString(@"playerView");
        id playerView = [videoModule respondsToSelector:playerViewSel]
            ? ((id (*)(id, SEL))objc_msgSend)(videoModule, playerViewSel)
            : nil;
        if ([playerView isKindOfClass:[NSView class]]) {
            bounds = [(NSView *)playerView bounds];
        }
    }

    if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) {
        return CGRectZero;
    }
    return CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height);
}

static id SKIPCopyProjectedImageWithViewportBounds(id videoModule, id projectedImage) {
    if (!videoModule || !projectedImage) return projectedImage;
    if (!SKIPBoolFromSelector(videoModule, NSSelectorFromString(@"is360Viewer"), NO)) {
        return projectedImage;
    }

    CGRect viewportBounds = SKIPViewportBoundsForNativeFCP360VideoModule(videoModule);
    if (viewportBounds.size.width <= 1.0 || viewportBounds.size.height <= 1.0) {
        return projectedImage;
    }

    Class matrixClass = objc_getClass("PCMatrix44Double");
    SEL makeIdentitySel = NSSelectorFromString(@"makeIdentity");
    SEL updateSel = NSSelectorFromString(@"newFFImageWithUpdatedPT:psb:field:");
    SEL fieldSel = NSSelectorFromString(@"field");
    if (!matrixClass || ![projectedImage respondsToSelector:updateSel]) {
        return projectedImage;
    }

    id matrix = [[matrixClass alloc] init];
    if ([matrix respondsToSelector:makeIdentitySel]) {
        ((void (*)(id, SEL))objc_msgSend)(matrix, makeIdentitySel);
    }

    unsigned int field = 0;
    if ([projectedImage respondsToSelector:fieldSel]) {
        @try {
            field = ((unsigned int (*)(id, SEL))objc_msgSend)(projectedImage, fieldSel);
        } @catch (__unused NSException *exception) {
            field = 0;
        }
    }

    __unsafe_unretained id adjustedImage =
        ((id (*)(id, SEL, id, CGRect, unsigned int))objc_msgSend)(projectedImage,
                                                                  updateSel,
                                                                  matrix,
                                                                  viewportBounds,
                                                                  field);
    if (!adjustedImage) return projectedImage;

    CFRelease((__bridge CFTypeRef)projectedImage);
    return adjustedImage;
}

static id SKIPPatchedNewProjectedImageForPlayerFrame(id self, SEL _cmd, id playerFrame) {
    SKIPNewProjectedImageForPlayerFrameIMP original = sSKIPOriginalNewProjectedImageForPlayerFrame;
    if (!original) return nil;

    if (!sSKIPNativeFCP360ProjectionPatchEnabled.load(std::memory_order_acquire) ||
        !playerFrame ||
        !SKIPBoolFromSelector(self, NSSelectorFromString(@"is360Viewer"), NO)) {
        return original(self, _cmd, playerFrame);
    }

    BOOL shouldOverrideCameraMode = SKIPOriginalCameraModeForPlayerFrame(playerFrame, 0) == 0;
    const void *oldOverrideFrame = sSKIPNativeFCP360ProjectionOverrideFrame;
    if (shouldOverrideCameraMode) {
        sSKIPNativeFCP360ProjectionOverrideFrame = (__bridge const void *)playerFrame;
    }
    sSKIPNativeFCP360ProjectionPatchCalls.fetch_add(1, std::memory_order_relaxed);
    @try {
        return original(self, _cmd, playerFrame);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] Native 360 projection patch failed: %@",
                      exception.reason ?: exception.name);
        @throw;
    } @finally {
        sSKIPNativeFCP360ProjectionOverrideFrame = oldOverrideFrame;
    }
}

void SKIPInstallNativeFCP360ProjectionPatch(void) {
    if (SKIPNativeFCP360ProjectionPatchIsInstalled()) return;

    @synchronized ([NSApplication class]) {
        if (SKIPNativeFCP360ProjectionPatchIsInstalled()) return;

        Class videoModuleClass = objc_getClass("FFPlayerVideoModule");
        Class playerFrameClass = objc_getClass("FFPlayerFrame");
        SEL projectionSelector = NSSelectorFromString(@"newProjectedImageForPlayerFrame:");
        SEL cameraModeSelector = NSSelectorFromString(@"cameraMode");
        Method projectionMethod = videoModuleClass ? class_getInstanceMethod(videoModuleClass, projectionSelector) : NULL;
        Method cameraModeMethod = playerFrameClass ? class_getInstanceMethod(playerFrameClass, cameraModeSelector) : NULL;
        if (!projectionMethod || !cameraModeMethod) {
            return;
        }

        sSKIPOriginalFFPlayerFrameCameraMode =
            (SKIPFFPlayerFrameCameraModeIMP)method_setImplementation(
                cameraModeMethod,
                (IMP)SKIPPatchedFFPlayerFrameCameraMode);
        sSKIPOriginalNewProjectedImageForPlayerFrame =
            (SKIPNewProjectedImageForPlayerFrameIMP)method_setImplementation(
                projectionMethod,
                (IMP)SKIPPatchedNewProjectedImageForPlayerFrame);
    }
}

BOOL SKIPOpenNativeFCP360Viewer(BOOL forceRebuild, NSError **error) {
    __block BOOL ok = NO;
    __block NSString *failure = nil;
    void (^openBlock)(void) = ^{
        NSApplication *app = [NSApplication sharedApplication];
        SEL show360Sel = NSSelectorFromString(@"show360:");
        SEL setModeSel = NSSelectorFromString(@"setMode:");
        id playerContainer = SKIPActivePlayerContainerModuleForPreview();
        @try {
            if (playerContainer &&
                [playerContainer respondsToSelector:@selector(mode)] &&
                [playerContainer respondsToSelector:setModeSel]) {
                NSInteger currentMode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(mode));
                if (currentMode == 8 && forceRebuild) {
                    NSInteger fallbackMode = 0;
                    if ([playerContainer respondsToSelector:@selector(defaultMode)]) {
                        fallbackMode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(defaultMode));
                    }
                    if (fallbackMode == 8) fallbackMode = 0;
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(playerContainer, setModeSel, fallbackMode);
                    currentMode = fallbackMode;
                }
                if (currentMode != 8) {
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(playerContainer, setModeSel, 8);
                }
                ok = YES;
                return;
            }

            id delegate = app.delegate;
            if (delegate && [delegate respondsToSelector:show360Sel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(delegate, show360Sel, nil);
                ok = YES;
                return;
            }
            ok = [app sendAction:show360Sel to:nil from:nil];
            if (!ok) {
                failure = @"FCP's native 360 viewer action is not available in the current state";
            }
        } @catch (NSException *exception) {
            failure = exception.reason ?: @"FCP's native 360 viewer action threw an exception";
            ok = NO;
        }
    };

    if ([NSThread isMainThread]) {
        openBlock();
    } else {
        SpliceKit_executeOnMainThread(openBlock);
    }

    if (!ok && error) {
        *error = SKIPImmersivePreviewError(-40, failure ?: @"Unable to open FCP's native 360 viewer");
    }
    return ok;
}

void SKIPCloseNativeFCP360Viewer(void) {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ SKIPCloseNativeFCP360Viewer(); });
        return;
    }

    @try {
        id playerContainer = SKIPActivePlayerContainerModuleForPreview();
        SEL setModeSel = NSSelectorFromString(@"setMode:");
        if (!playerContainer ||
            ![playerContainer respondsToSelector:@selector(mode)] ||
            ![playerContainer respondsToSelector:setModeSel]) {
            return;
        }

        NSInteger currentMode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(mode));
        if (currentMode != 8) return;

        NSInteger fallbackMode = 0;
        if ([playerContainer respondsToSelector:@selector(defaultMode)]) {
            fallbackMode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(defaultMode));
        }
        if (fallbackMode == 8) fallbackMode = 0;
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(playerContainer, setModeSel, fallbackMode);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] Native 360 viewer close failed: %@",
                      exception.reason ?: exception.name);
    }
}

static NSInteger SKIPCameraModeForVideoProps(id videoProps) {
    if (!videoProps || ![videoProps respondsToSelector:@selector(cameraMode)]) return 0;
    @try {
        return ((NSInteger (*)(id, SEL))objc_msgSend)(videoProps, @selector(cameraMode));
    } @catch (__unused NSException *exception) {
        return 0;
    }
}

static id SKIPObjectIfSupported(id target, NSString *selectorName) {
    if (!target || selectorName.length == 0) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(target, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static NSNumber *SKIPIntegerIfSupported(id target, NSString *selectorName) {
    if (!target || selectorName.length == 0) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return nil;
    @try {
        return @(((NSInteger (*)(id, SEL))objc_msgSend)(target, selector));
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL SKIPSetIntegerIfSupported(id target, NSString *selectorName, NSInteger value) {
    if (!target || selectorName.length == 0) return NO;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return NO;
    @try {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(target, selector, value);
        return YES;
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] %@ failed on %@: %@",
                      selectorName,
                      NSStringFromClass([target class]),
                      exception.reason ?: exception.name);
        return NO;
    }
}

static BOOL SKIPSetObjectIfSupported(id target, NSString *selectorName, id value) {
    if (!target || selectorName.length == 0) return NO;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return NO;
    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(target, selector, value);
        return YES;
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] %@ failed on %@: %@",
                      selectorName,
                      NSStringFromClass([target class]),
                      exception.reason ?: exception.name);
        return NO;
    }
}

static id SKIPIntrinsicEffectIfSupported(id effectStack, NSString *effectID, BOOL createIfAbsent) {
    if (!effectStack || effectID.length == 0) return nil;
    SEL selector = NSSelectorFromString(@"intrinsicEffectWithID:createIfAbsent:");
    if (![effectStack respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL, id, BOOL))objc_msgSend)(effectStack, selector, effectID, createIfAbsent);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL SKIPShowAndEnable360EffectIfSupported(id target, NSString *effectID, BOOL show, BOOL enable) {
    if (!target || effectID.length == 0) return NO;
    SEL selector = NSSelectorFromString(@"showAndEnable360Effect:show:enable:");
    if (![target respondsToSelector:selector]) return NO;
    @try {
        ((void (*)(id, SEL, id, BOOL, BOOL))objc_msgSend)(target, selector, effectID, show, enable);
        return YES;
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] showAndEnable360Effect %@ failed on %@: %@",
                      effectID,
                      NSStringFromClass([target class]),
                      exception.reason ?: exception.name);
        return NO;
    }
}

static NSDictionary *SKIPNativeFCP360EffectSnapshot(id target) {
    id effectStack = SKIPObjectIfSupported(target, @"videoEffects");
    if (!effectStack) return @{};

    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    for (NSString *effectID in @[@"HE360Transform", @"HEOrientation", @"HEReorient", @"HES3DAdjust"]) {
        id effect = SKIPIntrinsicEffectIfSupported(effectStack, effectID, NO);
        if (!effect) {
            snapshot[effectID] = @{@"present": @NO};
            continue;
        }
        snapshot[effectID] = @{
            @"present": @YES,
            @"enabled": @(SKIPBoolFromSelector(effect, NSSelectorFromString(@"enabled"), NO)),
            @"class": NSStringFromClass([effect class]) ?: @"",
        };
    }
    return [snapshot copy];
}

static NSDictionary *SKIPForceNativeFCP360FisheyeConformEffect(id target, NSInteger sphericalMode) {
    if (!target) {
        return @{@"status": @"skipped"};
    }

    NSMutableDictionary *result = [@{
        @"status": @"ok",
        @"targetClass": NSStringFromClass([target class]) ?: @"",
        @"sphericalMode": @(sphericalMode),
    } mutableCopy];

    if (sphericalMode == 1) {
        result[@"hideHE360Transform"] = @(SKIPShowAndEnable360EffectIfSupported(target, @"HE360Transform", NO, NO));
        result[@"hideHEOrientation"] = @(SKIPShowAndEnable360EffectIfSupported(target, @"HEOrientation", NO, NO));
        result[@"hideHEReorient"] = @(SKIPShowAndEnable360EffectIfSupported(target, @"HEReorient", NO, NO));
        result[@"inputAlreadyEquirect"] = @YES;
        result[@"effects"] = SKIPNativeFCP360EffectSnapshot(target);
        return [result copy];
    }

    if (sphericalMode != 2 && sphericalMode != 3) {
        result[@"status"] = @"skipped";
        result[@"effects"] = SKIPNativeFCP360EffectSnapshot(target);
        return [result copy];
    }

    BOOL isGenerator = SKIPBoolFromSelector(target, NSSelectorFromString(@"isGenerator"), NO);
    result[@"showHE360Transform"] = @(SKIPShowAndEnable360EffectIfSupported(target, @"HE360Transform", YES, !isGenerator));
    result[@"hideHEOrientation"] = @(SKIPShowAndEnable360EffectIfSupported(target, @"HEOrientation", NO, NO));
    result[@"hideHEReorient"] = @(SKIPShowAndEnable360EffectIfSupported(target, @"HEReorient", NO, NO));

    id effectStack = SKIPObjectIfSupported(target, @"videoEffects");
    id transform = SKIPIntrinsicEffectIfSupported(effectStack, @"HE360Transform", YES);
    if (transform && [transform respondsToSelector:NSSelectorFromString(@"updateConvergenceAndInteraxial")]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(transform, NSSelectorFromString(@"updateConvergenceAndInteraxial"));
            result[@"updatedConvergenceAndInteraxial"] = @YES;
        } @catch (NSException *exception) {
            result[@"updatedConvergenceAndInteraxial"] = @NO;
            result[@"updateError"] = exception.reason ?: exception.name ?: @"unknown error";
        }
    }

    result[@"effects"] = SKIPNativeFCP360EffectSnapshot(target);
    return [result copy];
}

static NSInteger SKIPNativeFCP360SphericalModeForImmersiveBRAW(NSDictionary *clipSummary) {
    NSDictionary *immersive = [clipSummary[@"immersive"] isKindOfClass:[NSDictionary class]]
        ? clipSummary[@"immersive"]
        : nil;
    NSDictionary *attributes = [immersive[@"attributes"] isKindOfClass:[NSDictionary class]]
        ? immersive[@"attributes"]
        : nil;
    NSString *projection = SKIPStringOrEmpty(immersive[@"opticalProjectionKind"]).lowercaseString;
    if (projection.length == 0) {
        projection = SKIPStringOrEmpty(attributes[@"opticalProjectionKind"]).lowercaseString;
    }

    // The BRAW VT decoder hands FCP per-eye fisheye pixels unchanged. Tag the
    // frame with the matching FFSphericalMode so HE360Transform unwraps it
    // natively — no host-side remap required.
    if ([projection containsString:@"dual"]) return 3;       // FFSphericalMode_DualFisheye
    if ([projection containsString:@"equirect"]) return 1;   // FFSphericalMode_Equirectangular
    if ([projection containsString:@"cube"]) return 4;       // FFSphericalMode_CubeMap
    if ([projection containsString:@"fisheye"]) return 2;    // FFSphericalMode_Fisheye
    return 3;                                                // default: URSA Immersive / AIV dual-fisheye
}

static NSInteger SKIPNativeFCP360HeroEyeForImmersiveBRAW(NSDictionary *clipSummary) {
    NSDictionary *immersive = [clipSummary[@"immersive"] isKindOfClass:[NSDictionary class]]
        ? clipSummary[@"immersive"]
        : nil;
    NSString *heroEye = SKIPStringOrEmpty(immersive[@"heroEye"]).lowercaseString;
    if ([heroEye isEqualToString:@"left"]) return 1;   // FFHeroEye_Left
    if ([heroEye isEqualToString:@"right"]) return 2;  // FFHeroEye_Right

    NSNumber *heroEyeIndex = [immersive[@"heroEyeIndex"] respondsToSelector:@selector(integerValue)]
        ? immersive[@"heroEyeIndex"]
        : nil;
    if (heroEyeIndex) return heroEyeIndex.integerValue == 0 ? 1 : 2;
    return 0; // FFHeroEye_NoPreference
}

static void SKIPForceSequenceFormatRefresh(id sequence) {
    if (!sequence) return;
    SEL forceSel = NSSelectorFromString(@"forcePlayerContextChangeForSequence");
    if ([sequence respondsToSelector:forceSel]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(sequence, forceSel);
        } @catch (NSException *exception) {
            SpliceKit_log(@"[ImmersivePreview] forcePlayerContextChangeForSequence failed: %@",
                          exception.reason ?: exception.name);
        }
    }
}

static BOOL SKIPApplySequenceCameraProjectionMode(id sequence,
                                                  NSInteger targetCameraMode,
                                                  BOOL *outChanged,
                                                  NSError **error) {
    if (outChanged) *outChanged = NO;
    if (!sequence || ![sequence respondsToSelector:@selector(videoProps)]) {
        if (error) *error = SKIPImmersivePreviewError(-34, @"Could not find the active FCP project sequence");
        return NO;
    }

    id currentVideoProps = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(videoProps));
    NSInteger currentCameraMode = SKIPCameraModeForVideoProps(currentVideoProps);
    if (currentCameraMode == targetCameraMode) {
        return YES;
    }

    SEL copyProjectionSel = NSSelectorFromString(@"copyPropsWithCameraProjectionMode:adjustPaspForEquirect:");
    if (!currentVideoProps || ![currentVideoProps respondsToSelector:copyProjectionSel]) {
        if (error) *error = SKIPImmersivePreviewError(-36, @"FCP sequence video properties cannot be converted to a native 360 projection");
        return NO;
    }

    // adjustPaspForEquirect:YES produces a 2:1 production aperture that FCP's
    // 360 viewer needs to wrap content around a full sphere. Passing NO leaves
    // the aperture square and the viewer pans a flat panel instead of orbiting.
    CFTypeRef copiedVideoProps = ((CFTypeRef (*)(id, SEL, NSInteger, BOOL))objc_msgSend)(currentVideoProps,
                                                                                         copyProjectionSel,
                                                                                         targetCameraMode,
                                                                                         YES);
    id newVideoProps = (__bridge_transfer id)copiedVideoProps;
    if (!newVideoProps) {
        if (error) *error = SKIPImmersivePreviewError(-36, @"FCP failed to create native 360 sequence video properties");
        return NO;
    }

    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(sequence, NSSelectorFromString(@"setVideoProps:"), newVideoProps);
        SKIPForceSequenceFormatRefresh(sequence);
        if (outChanged) *outChanged = YES;
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            *error = SKIPImmersivePreviewError(-37,
                                               exception.reason ?: @"FCP rejected the native 360 sequence video properties");
        }
        return NO;
    }
}

static void SKIPCaptureIntegerState(NSMutableDictionary *state,
                                    id target,
                                    NSString *targetKey,
                                    NSString *valueKey,
                                    NSString *getterName) {
    if (!state || !target || targetKey.length == 0 || valueKey.length == 0) return;
    NSNumber *value = SKIPIntegerIfSupported(target, getterName);
    if (value) {
        state[targetKey] = target;
        state[valueKey] = value;
    }
}

NSDictionary *SKIPCaptureNativeFCP360RestoreState(NSString *resolvedPath, NSError **error) {
    if (![NSThread isMainThread]) {
        __block NSDictionary *result = nil;
        __block NSError *mainError = nil;
        SpliceKit_executeOnMainThread(^{
            result = SKIPCaptureNativeFCP360RestoreState(resolvedPath, &mainError);
        });
        if (!result && error) *error = mainError;
        return result;
    }

    id timeline = SKIPActiveTimelineModuleForPreview();
    id sequence = (timeline && [timeline respondsToSelector:@selector(sequence)])
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence))
        : nil;
    if (!sequence || ![sequence respondsToSelector:@selector(videoProps)]) {
        if (error) *error = SKIPImmersivePreviewError(-38, @"Could not capture the active FCP project projection state");
        return nil;
    }

    NSMutableDictionary *state = [@{
        @"path": resolvedPath ?: @"",
        @"sequence": sequence,
        @"sequenceVideoProps": ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(videoProps)) ?: [NSNull null],
    } mutableCopy];

    id sequenceVideoProps = state[@"sequenceVideoProps"];
    if (sequenceVideoProps && sequenceVideoProps != (id)[NSNull null]) {
        state[@"sequenceCameraMode"] = @(SKIPCameraModeForVideoProps(sequenceVideoProps));
    }

    id primaryObject = SKIPObjectIfSupported(sequence, @"primaryObject");
    if (primaryObject) {
        state[@"primaryObject"] = primaryObject;
        id primaryVideoProps = SKIPObjectIfSupported(primaryObject, @"videoProps");
        if (primaryVideoProps) state[@"primaryVideoProps"] = primaryVideoProps;
        SKIPCaptureIntegerState(state, primaryObject, @"primaryObject", @"primarySphericalProjectionMode", @"sphericalProjectionMode");
        SKIPCaptureIntegerState(state, primaryObject, @"primaryObject", @"primaryStereoscopicMode", @"stereoscopicMode");
        SKIPCaptureIntegerState(state, primaryObject, @"primaryObject", @"primaryHeroEye", @"heroEye");
    }

    id timelineItem = SKIPTimelineClipNearPlayhead();
    if (timelineItem) {
        NSURL *mediaURL = SKIPDirectMediaURLForClipObject(timelineItem);
        NSString *timelinePath = mediaURL.path.stringByStandardizingPath ?: @"";
        NSString *resolvedTimelinePath = timelinePath.length > 0
            ? (SpliceKitBRAWResolveOriginalPathForPublic(timelinePath) ?: timelinePath)
            : @"";
        resolvedTimelinePath = resolvedTimelinePath.length > 0
            ? [[NSURL fileURLWithPath:resolvedTimelinePath] URLByResolvingSymlinksInPath].path.stringByStandardizingPath
            : @"";
        if (resolvedPath.length > 0 &&
            resolvedTimelinePath.length > 0 &&
            ![resolvedTimelinePath isEqualToString:resolvedPath]) {
            if (error) *error = SKIPImmersivePreviewError(-39, @"The active timeline clip no longer matches the selected immersive BRAW file");
            return nil;
        }

        state[@"timelineItem"] = timelineItem;
        state[@"timelinePath"] = timelinePath ?: @"";
        SKIPCaptureIntegerState(state, timelineItem, @"timelineItem", @"clipSphericalProjectionMode", @"sphericalProjectionMode");
        SKIPCaptureIntegerState(state, timelineItem, @"timelineItem", @"clipStereoscopicMode", @"stereoscopicMode");
        SKIPCaptureIntegerState(state, timelineItem, @"timelineItem", @"clipHeroEye", @"heroEye");
    }

    return [state copy];
}

NSDictionary *SKIPRestoreNativeFCP360State(NSDictionary *state, NSString *reason) {
    if (state.count == 0) return @{};
    if (![NSThread isMainThread]) {
        __block NSDictionary *result = nil;
        SpliceKit_executeOnMainThread(^{
            result = SKIPRestoreNativeFCP360State(state, reason);
        });
        return result ?: @{};
    }

    NSMutableDictionary *result = [@{
        @"status": @"ok",
        @"reason": reason ?: @"",
    } mutableCopy];

    id timelineItem = state[@"timelineItem"];
    if (timelineItem && timelineItem != (id)[NSNull null]) {
        NSNumber *spherical = state[@"clipSphericalProjectionMode"];
        NSNumber *stereo = state[@"clipStereoscopicMode"];
        NSNumber *heroEye = state[@"clipHeroEye"];
        if (spherical) SKIPSetIntegerIfSupported(timelineItem, @"setSphericalProjectionMode:", spherical.integerValue);
        if (stereo) SKIPSetIntegerIfSupported(timelineItem, @"setStereoscopicMode:", stereo.integerValue);
        if (heroEye) SKIPSetIntegerIfSupported(timelineItem, @"setHeroEye:", heroEye.integerValue);
        result[@"clipRestored"] = @YES;
    }

    id primaryObject = state[@"primaryObject"];
    if (primaryObject && primaryObject != (id)[NSNull null]) {
        NSNumber *spherical = state[@"primarySphericalProjectionMode"];
        NSNumber *stereo = state[@"primaryStereoscopicMode"];
        NSNumber *heroEye = state[@"primaryHeroEye"];
        if (spherical) SKIPSetIntegerIfSupported(primaryObject, @"setSphericalProjectionMode:", spherical.integerValue);
        if (stereo) SKIPSetIntegerIfSupported(primaryObject, @"setStereoscopicMode:", stereo.integerValue);
        if (heroEye) SKIPSetIntegerIfSupported(primaryObject, @"setHeroEye:", heroEye.integerValue);

        id primaryVideoProps = state[@"primaryVideoProps"];
        if (primaryVideoProps && primaryVideoProps != (id)[NSNull null]) {
            SKIPSetObjectIfSupported(primaryObject, @"setVideoProps:", primaryVideoProps);
        }
        result[@"primaryRestored"] = @YES;
    }

    id sequence = state[@"sequence"];
    id sequenceVideoProps = state[@"sequenceVideoProps"];
    if (sequence && sequence != (id)[NSNull null] &&
        sequenceVideoProps && sequenceVideoProps != (id)[NSNull null]) {
        if (SKIPSetObjectIfSupported(sequence, @"setVideoProps:", sequenceVideoProps)) {
            result[@"sequenceRestored"] = @YES;
            result[@"sequenceCameraMode"] = @(SKIPCameraModeForVideoProps(sequenceVideoProps));
        }
        SKIPForceSequenceFormatRefresh(sequence);
    }

    return [result copy];
}

NSDictionary *SKIPNormalizeNativeFCP360PlayerModules(NSDictionary *clipSummary) {
    if (![NSThread isMainThread]) {
        __block NSDictionary *result = nil;
        SpliceKit_executeOnMainThread(^{
            result = SKIPNormalizeNativeFCP360PlayerModules(clipSummary);
        });
        return result ?: @{};
    }

    NSInteger width = [clipSummary[@"width"] respondsToSelector:@selector(integerValue)] ? [clipSummary[@"width"] integerValue] : 0;
    NSInteger height = [clipSummary[@"height"] respondsToSelector:@selector(integerValue)] ? [clipSummary[@"height"] integerValue] : 0;
    if (width <= 0 || height <= 0) return @{};

    id playerContainer = SKIPActivePlayerContainerModuleForPreview();
    SEL playerModulesSel = NSSelectorFromString(@"playerModules");
    if (!playerContainer || ![playerContainer respondsToSelector:playerModulesSel]) return @{};

    id playerModules = nil;
    @try {
        playerModules = ((id (*)(id, SEL))objc_msgSend)(playerContainer, playerModulesSel);
    } @catch (__unused NSException *exception) {
        return @{};
    }
    if (![playerModules isKindOfClass:[NSArray class]]) return @{};

    NSMutableArray *players = [NSMutableArray array];
    CGRect rectangularBounds = CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height);
    SEL videoModuleSel = NSSelectorFromString(@"videoModule");
    SEL is360ViewerSel = NSSelectorFromString(@"is360Viewer");
    SEL sequenceCameraModeSel = NSSelectorFromString(@"sequenceCameraMode");
    SEL setSequenceCameraModeSel = NSSelectorFromString(@"setSequenceCameraMode:");
    SEL setSequenceBoundsSel = NSSelectorFromString(@"setSequenceBounds:");
    SEL sequenceFormatChangedSel = NSSelectorFromString(@"_sequenceFormatChanged:");
    SEL playerViewBoundsSel = NSSelectorFromString(@"playerViewBounds");
    SEL playerViewSel = NSSelectorFromString(@"playerView");
    SEL performPlayerUpdateForOSCSel = NSSelectorFromString(@"performPlayerUpdateForOSC");

    for (id playerModule in (NSArray *)playerModules) {
        NSMutableDictionary *entry = [@{
            @"playerClass": NSStringFromClass([playerModule class]) ?: @"",
        } mutableCopy];

        @try {
            id videoModule = ([playerModule respondsToSelector:videoModuleSel])
                ? ((id (*)(id, SEL))objc_msgSend)(playerModule, videoModuleSel)
                : nil;
            if (!videoModule) {
                entry[@"status"] = @"noVideoModule";
                [players addObject:entry];
                continue;
            }

            BOOL is360Viewer = [videoModule respondsToSelector:is360ViewerSel]
                ? ((BOOL (*)(id, SEL))objc_msgSend)(videoModule, is360ViewerSel)
                : NO;
            entry[@"videoClass"] = NSStringFromClass([videoModule class]) ?: @"";
            entry[@"is360Viewer"] = @(is360Viewer);

            if ([videoModule respondsToSelector:setSequenceCameraModeSel]) {
                int cameraMode = is360Viewer ? 1 : 0;
                ((void (*)(id, SEL, int))objc_msgSend)(videoModule, setSequenceCameraModeSel, cameraMode);
                entry[@"targetCameraMode"] = @(cameraMode);
            }

            if ([videoModule respondsToSelector:setSequenceBoundsSel]) {
                CGRect targetBounds = rectangularBounds;
                if (is360Viewer) {
                    BOOL haveViewportBounds = NO;
                    if ([videoModule respondsToSelector:playerViewBoundsSel]) {
                        @try {
                            targetBounds = ((CGRect (*)(id, SEL))SKIP_STRET_MSG)(videoModule, playerViewBoundsSel);
                            haveViewportBounds = targetBounds.size.width > 1.0 && targetBounds.size.height > 1.0;
                        } @catch (__unused NSException *exception) {
                            haveViewportBounds = NO;
                        }
                    }
                    if (!haveViewportBounds) {
                        id playerView = ([videoModule respondsToSelector:playerViewSel])
                            ? ((id (*)(id, SEL))objc_msgSend)(videoModule, playerViewSel)
                            : nil;
                        if ([playerView isKindOfClass:[NSView class]]) {
                            targetBounds = [(NSView *)playerView bounds];
                            haveViewportBounds = targetBounds.size.width > 1.0 && targetBounds.size.height > 1.0;
                        }
                    }
                    if (!haveViewportBounds) {
                        targetBounds = CGRectMake(0.0, 0.0, 1920.0, 1080.0);
                    }
                }

                ((void (*)(id, SEL, CGRect))objc_msgSend)(videoModule, setSequenceBoundsSel, targetBounds);
                entry[@"targetSequenceBounds"] = @{
                    @"x": @(targetBounds.origin.x),
                    @"y": @(targetBounds.origin.y),
                    @"width": @(targetBounds.size.width),
                    @"height": @(targetBounds.size.height),
                };
            }

            if ([videoModule respondsToSelector:sequenceFormatChangedSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(videoModule, sequenceFormatChangedSel, nil);
            }
            if (is360Viewer && [videoModule respondsToSelector:performPlayerUpdateForOSCSel]) {
                ((void (*)(id, SEL))objc_msgSend)(videoModule, performPlayerUpdateForOSCSel);
            }

            if ([videoModule respondsToSelector:sequenceCameraModeSel]) {
                int finalCameraMode = ((int (*)(id, SEL))objc_msgSend)(videoModule, sequenceCameraModeSel);
                entry[@"sequenceCameraMode"] = @(finalCameraMode);
            }
            entry[@"status"] = @"ok";
        } @catch (NSException *exception) {
            entry[@"status"] = @"error";
            entry[@"error"] = exception.reason ?: exception.name ?: @"unknown error";
        }

        [players addObject:entry];
    }

    return @{
        @"status": @"ok",
        @"rectangularWidth": @(width),
        @"rectangularHeight": @(height),
        @"players": players,
    };
}

NSDictionary *SKIPPrepareNativeFCP360ForImmersiveBRAW(NSString *resolvedPath,
                                                            NSDictionary *clipSummary,
                                                            NSError **error) {
    if (![NSThread isMainThread]) {
        __block NSDictionary *result = nil;
        __block NSError *mainError = nil;
        SpliceKit_executeOnMainThread(^{
            result = SKIPPrepareNativeFCP360ForImmersiveBRAW(resolvedPath, clipSummary, &mainError);
        });
        if (!result && error) *error = mainError;
        return result;
    }

    NSDictionary *immersive = [clipSummary[@"immersive"] isKindOfClass:[NSDictionary class]]
        ? clipSummary[@"immersive"]
        : nil;
    BOOL immersiveAvailable = [immersive[@"available"] respondsToSelector:@selector(boolValue)]
        ? [immersive[@"available"] boolValue]
        : NO;
    if (!immersiveAvailable) {
        if (error) {
            *error = SKIPImmersivePreviewError(-33,
                                               @"Selected BRAW is not immersive; leaving normal BRAW viewer settings unchanged");
        }
        return nil;
    }

    id timeline = SKIPActiveTimelineModuleForPreview();
    id sequence = (timeline && [timeline respondsToSelector:@selector(sequence)])
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence))
        : nil;
    if (!sequence || ![sequence respondsToSelector:@selector(videoProps)]) {
        if (error) *error = SKIPImmersivePreviewError(-34, @"Could not find the active FCP project sequence");
        return nil;
    }

    id oldVideoProps = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(videoProps));
    NSInteger oldCameraMode = SKIPCameraModeForVideoProps(oldVideoProps);
    BOOL frameProjectionPatchInstalled = SKIPNativeFCP360ProjectionPatchIsInstalled();
    BOOL sequenceChanged = NO;
    BOOL changedThisStep = NO;
    NSError *projectionError = nil;
    NSInteger clipSphericalMode = SKIPNativeFCP360SphericalModeForImmersiveBRAW(clipSummary);
    NSInteger clipHeroEyeMode = SKIPNativeFCP360HeroEyeForImmersiveBRAW(clipSummary);
    // Sequence stays in equirect (the 360 viewer's output space); HE360Transform
    // bridges the clip's real projection (e.g. DualFisheye) into equirect so the
    // 360 viewer can project it. Setting the sequence itself to DualFisheye gets
    // silently rejected by FCP and leaves the 360 pipeline with nothing to render.
    NSInteger targetCameraMode = 1;
    sSKIPNativeFCP360CameraModeOverrideValue.store(1, std::memory_order_release);

    if (!SKIPApplySequenceCameraProjectionMode(sequence, targetCameraMode, &changedThisStep, &projectionError)) {
        if (error) *error = projectionError;
        return nil;
    }
    sequenceChanged = sequenceChanged || changedThisStep;

    id primaryObject = SKIPObjectIfSupported(sequence, @"primaryObject");
    if (primaryObject) {
        SKIPSetIntegerIfSupported(primaryObject, @"setSphericalProjectionMode:", clipSphericalMode);
        SKIPSetIntegerIfSupported(primaryObject, @"setStereoscopicMode:", 0);
        SKIPSetIntegerIfSupported(primaryObject, @"setHeroEye:", clipHeroEyeMode);
    }

    NSString *timelinePath = @"";
    id timelineItem = SKIPTimelineClipNearPlayhead();
    NSDictionary *forcedConformStatus = nil;
    if (timelineItem) {
        NSURL *mediaURL = SKIPDirectMediaURLForClipObject(timelineItem);
        timelinePath = mediaURL.path.stringByStandardizingPath ?: @"";
        NSString *resolvedTimelinePath = timelinePath.length > 0
            ? (SpliceKitBRAWResolveOriginalPathForPublic(timelinePath) ?: timelinePath)
            : @"";
        resolvedTimelinePath = resolvedTimelinePath.length > 0
            ? [[NSURL fileURLWithPath:resolvedTimelinePath] URLByResolvingSymlinksInPath].path.stringByStandardizingPath
            : @"";
        if (resolvedPath.length > 0 &&
            resolvedTimelinePath.length > 0 &&
            ![resolvedTimelinePath isEqualToString:resolvedPath]) {
            if (error) *error = SKIPImmersivePreviewError(-35, @"The active timeline clip no longer matches the selected immersive BRAW file");
            return nil;
        }

        SKIPSetIntegerIfSupported(timelineItem, @"setSphericalProjectionMode:", clipSphericalMode);
        SKIPSetIntegerIfSupported(timelineItem, @"setStereoscopicMode:", 0);
        SKIPSetIntegerIfSupported(timelineItem, @"setHeroEye:", clipHeroEyeMode);
        forcedConformStatus = SKIPForceNativeFCP360FisheyeConformEffect(timelineItem, clipSphericalMode);
    }

    NSString *sequenceDescription = @"";

    projectionError = nil;
    changedThisStep = NO;
    if (!SKIPApplySequenceCameraProjectionMode(sequence, targetCameraMode, &changedThisStep, &projectionError)) {
        if (error) *error = projectionError;
        return nil;
    }
    sequenceChanged = sequenceChanged || changedThisStep;

    id finalVideoProps = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(videoProps));
    NSInteger finalCameraMode = SKIPCameraModeForVideoProps(finalVideoProps);
    SEL propDescSel = NSSelectorFromString(@"_propertyDescription");
    if ([finalVideoProps respondsToSelector:propDescSel]) {
        id desc = ((id (*)(id, SEL))objc_msgSend)(finalVideoProps, propDescSel);
        if ([desc isKindOfClass:[NSString class]]) sequenceDescription = desc;
    }

    NSMutableDictionary *status = [@{
        @"status": @"ok",
        @"path": resolvedPath ?: @"",
        @"timelinePath": timelinePath ?: @"",
        @"immersiveAvailable": @YES,
        @"oldSequenceCameraMode": @(oldCameraMode),
        @"sequenceCameraMode": @(finalCameraMode),
        @"targetCameraMode": @(targetCameraMode),
        @"sequenceChanged": @(sequenceChanged),
        @"frameProjectionPatch": @(frameProjectionPatchInstalled),
        @"targetClipSphericalProjectionMode": @(clipSphericalMode),
        @"targetClipHeroEye": @(clipHeroEyeMode),
        @"forcedFisheyeConform": forcedConformStatus ?: @{},
        @"sequenceVideoProps": sequenceDescription ?: @"",
    } mutableCopy];

    if (primaryObject) {
        NSNumber *primarySpherical = SKIPIntegerIfSupported(primaryObject, @"sphericalProjectionMode");
        NSNumber *primaryStereo = SKIPIntegerIfSupported(primaryObject, @"stereoscopicMode");
        NSNumber *primaryHero = SKIPIntegerIfSupported(primaryObject, @"heroEye");
        if (primarySpherical) status[@"primarySphericalProjectionMode"] = primarySpherical;
        if (primaryStereo) status[@"primaryStereoscopicMode"] = primaryStereo;
        if (primaryHero) status[@"primaryHeroEye"] = primaryHero;
    }

    if (timelineItem) {
        SEL sphericalSel = NSSelectorFromString(@"sphericalProjectionMode");
        if ([timelineItem respondsToSelector:sphericalSel]) {
            NSInteger spherical = ((NSInteger (*)(id, SEL))objc_msgSend)(timelineItem, sphericalSel);
            status[@"clipSphericalProjectionMode"] = @(spherical);
        }
        SEL stereoSel = NSSelectorFromString(@"stereoscopicMode");
        if ([timelineItem respondsToSelector:stereoSel]) {
            NSInteger stereo = ((NSInteger (*)(id, SEL))objc_msgSend)(timelineItem, stereoSel);
            status[@"clipStereoscopicMode"] = @(stereo);
        }
        SEL heroEyeSel = NSSelectorFromString(@"heroEye");
        if ([timelineItem respondsToSelector:heroEyeSel]) {
            NSInteger heroEye = ((NSInteger (*)(id, SEL))objc_msgSend)(timelineItem, heroEyeSel);
            status[@"clipHeroEye"] = @(heroEye);
        }
    }

    return [status copy];
}
