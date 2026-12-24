//
//  SpliceKitImmersivePreviewPanelNativeViewerProjection.mm
//  Installs the native viewer’s projection hooks and selects the projection for immersive BRAW.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"
#import "SpliceKitTimelineEdit.h"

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

BOOL SKIPBoolFromSelector(id target, SEL selector, BOOL fallback) {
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

static NSDictionary *SKIPApplyNativeFCP360Projection(id sequence,
                                                    id timelineItem,
                                                    NSString *timelinePath,
                                                    NSString *resolvedPath,
                                                    NSDictionary *clipSummary,
                                                    NSError **error) {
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

    NSDictionary *forcedConformStatus = nil;
    if (timelineItem) {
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
    if (finalCameraMode != targetCameraMode) {
        if (error) *error = SKIPImmersivePreviewError(-37, @"FCP did not apply the requested 360 projection");
        return nil;
    }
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

NSDictionary *SKIPPrepareNativeFCP360ForImmersiveBRAW(id expectedSequence, id expectedItem,
                                                    NSString *timelinePath, NSString *resolvedPath,
                                                    NSDictionary *clipSummary,
                                                    NSDictionary **outRestoreState, NSError **error) {
    NSDictionary *immersive = [clipSummary[@"immersive"] isKindOfClass:[NSDictionary class]]
        ? clipSummary[@"immersive"] : nil;
    if (![immersive[@"available"] boolValue]) {
        if (error) *error = SKIPImmersivePreviewError(-33, @"Selected BRAW is not immersive");
        return nil;
    }

    __block NSDictionary *restoreState = nil;
    __block NSDictionary *status = nil;
    NSString *failure = SpliceKit_performTimelineEdit(@"Open Immersive Preview", ^NSString *(id timeline, id sequence, id root) {
        if (sequence != expectedSequence || SKIPTimelineClipNearPlayhead() != expectedItem ||
            ![SKIPDirectMediaURLForClipObject(expectedItem).path isEqualToString:timelinePath]) {
            return @"The active project or BRAW clip changed while its metadata was loading";
        }
        restoreState = SKIPCaptureNativeFCP360RestoreState(sequence, expectedItem);
        if (!restoreState) return @"Could not capture the active project's projection settings";

        NSError *applyError = nil;
        status = SKIPApplyNativeFCP360Projection(sequence, expectedItem, timelinePath, resolvedPath, clipSummary, &applyError);
        return status ? nil : (applyError.localizedDescription ?: @"Could not prepare the FCP 360 viewer");
    });
    if (failure) {
        if (error) *error = SKIPImmersivePreviewError(-34, failure);
        return nil;
    }

    sSKIPNativeFCP360CameraModeOverrideValue.store(1, std::memory_order_release);
    if ([status[@"sequenceChanged"] boolValue]) SKIPForceSequenceFormatRefresh(expectedSequence);
    if (outRestoreState) *outRestoreState = restoreState;
    return status;
}
