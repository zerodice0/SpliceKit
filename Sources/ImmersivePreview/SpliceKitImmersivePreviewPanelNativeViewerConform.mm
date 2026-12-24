//
//  SpliceKitImmersivePreviewPanelNativeViewerConform.mm
//  Configures fisheye conform and the camera projection on Final Cut Pro clips and sequences.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

NSInteger SKIPCameraModeForVideoProps(id videoProps) {
    if (!videoProps || ![videoProps respondsToSelector:@selector(cameraMode)]) return 0;
    @try {
        return ((NSInteger (*)(id, SEL))objc_msgSend)(videoProps, @selector(cameraMode));
    } @catch (__unused NSException *exception) {
        return 0;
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

NSDictionary *SKIPForceNativeFCP360FisheyeConformEffect(id target, NSInteger sphericalMode) {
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

NSInteger SKIPNativeFCP360SphericalModeForImmersiveBRAW(NSDictionary *clipSummary) {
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

NSInteger SKIPNativeFCP360HeroEyeForImmersiveBRAW(NSDictionary *clipSummary) {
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

void SKIPForceSequenceFormatRefresh(id sequence) {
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

BOOL SKIPApplySequenceCameraProjectionMode(id sequence,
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
