//
//  SpliceKitImmersivePreviewPanelNativeViewerRestore.mm
//  Captures and restores Final Cut Pro state around native immersive preview.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"
#import "SpliceKitTimelineEdit.h"

id SKIPObjectIfSupported(id target, NSString *selectorName) {
    if (!target || selectorName.length == 0) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(target, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

NSNumber *SKIPIntegerIfSupported(id target, NSString *selectorName) {
    if (!target || selectorName.length == 0) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return nil;
    @try {
        return @(((NSInteger (*)(id, SEL))objc_msgSend)(target, selector));
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

BOOL SKIPSetIntegerIfSupported(id target, NSString *selectorName, NSInteger value) {
    if (!target || selectorName.length == 0) return NO;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return NO;
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(target, selector, value);
    return YES;
}

static BOOL SKIPSetObjectIfSupported(id target, NSString *selectorName, id value) {
    if (!target || selectorName.length == 0) return NO;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(target, selector, value);
    return YES;
}

static void SKIPCaptureIntegerState(NSMutableDictionary *state,
                                    id target,
                                    NSString *valueKey,
                                    NSString *getterName) {
    if (!target) return;
    NSNumber *value = SKIPIntegerIfSupported(target, getterName);
    if (value) {
        state[valueKey] = value;
    }
}

NSDictionary *SKIPCaptureNativeFCP360RestoreState(id sequence, id timelineItem) {
    id sequenceVideoProps = SKIPObjectIfSupported(sequence, @"videoProps");
    if (!sequenceVideoProps) return nil;

    NSMapTable *objects = [NSMapTable strongToWeakObjectsMapTable];
    [objects setObject:sequence forKey:@"sequence"];
    NSMutableDictionary *state = [@{
        @"objects": objects,
        @"sequenceVideoProps": sequenceVideoProps,
    } mutableCopy];

    id primaryObject = SKIPObjectIfSupported(sequence, @"primaryObject");
    if (primaryObject) {
        [objects setObject:primaryObject forKey:@"primaryObject"];
        id primaryVideoProps = SKIPObjectIfSupported(primaryObject, @"videoProps");
        if (primaryVideoProps) state[@"primaryVideoProps"] = primaryVideoProps;
        SKIPCaptureIntegerState(state, primaryObject, @"primarySphericalProjectionMode", @"sphericalProjectionMode");
        SKIPCaptureIntegerState(state, primaryObject, @"primaryStereoscopicMode", @"stereoscopicMode");
        SKIPCaptureIntegerState(state, primaryObject, @"primaryHeroEye", @"heroEye");
    }

    if (timelineItem) {
        [objects setObject:timelineItem forKey:@"timelineItem"];
        state[@"clipEffects"] = SKIPNativeFCP360EffectSnapshot(timelineItem, YES);
        SKIPCaptureIntegerState(state, timelineItem, @"clipSphericalProjectionMode", @"sphericalProjectionMode");
        SKIPCaptureIntegerState(state, timelineItem, @"clipStereoscopicMode", @"stereoscopicMode");
        SKIPCaptureIntegerState(state, timelineItem, @"clipHeroEye", @"heroEye");
    }

    return [state copy];
}

static NSDictionary *SKIPApplyNativeFCP360RestoreState(id sequence, NSDictionary *state, NSString *reason) {
    NSMutableDictionary *result = [@{
        @"status": @"ok",
        @"reason": reason ?: @"",
    } mutableCopy];

    NSMapTable *objects = state[@"objects"];
    id timelineItem = [objects objectForKey:@"timelineItem"];
    if (timelineItem && SKIPObjectIfSupported(timelineItem, @"sequence") == sequence) {
        NSNumber *spherical = state[@"clipSphericalProjectionMode"];
        NSNumber *stereo = state[@"clipStereoscopicMode"];
        NSNumber *heroEye = state[@"clipHeroEye"];
        if (spherical) SKIPSetIntegerIfSupported(timelineItem, @"setSphericalProjectionMode:", spherical.integerValue);
        if (stereo) SKIPSetIntegerIfSupported(timelineItem, @"setStereoscopicMode:", stereo.integerValue);
        if (heroEye) SKIPSetIntegerIfSupported(timelineItem, @"setHeroEye:", heroEye.integerValue);
        SKIPRestoreNativeFCP360Effects(timelineItem, state[@"clipEffects"]);
        result[@"clipRestored"] = @YES;
    }

    id primaryObject = [objects objectForKey:@"primaryObject"];
    if (primaryObject && primaryObject == SKIPObjectIfSupported(sequence, @"primaryObject")) {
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

    id sequenceVideoProps = state[@"sequenceVideoProps"];
    if (SKIPSetObjectIfSupported(sequence, @"setVideoProps:", sequenceVideoProps)) {
        result[@"sequenceRestored"] = @YES;
        result[@"sequenceCameraMode"] = @(SKIPCameraModeForVideoProps(sequenceVideoProps));
    }

    return [result copy];
}

NSDictionary *SKIPRestoreNativeFCP360State(NSDictionary *state, NSString *reason) {
    id expectedSequence = [state[@"objects"] objectForKey:@"sequence"];
    reason = reason ?: @"";
    if (!expectedSequence || !SKIPObjectIfSupported(expectedSequence, @"library")) {
        return @{@"status": @"skipped", @"reason": reason};
    }

    __block NSDictionary *result = nil;
    NSString *failure = SpliceKit_performLibraryEdit(expectedSequence, @"Close Immersive Preview", ^NSString *{
        result = SKIPApplyNativeFCP360RestoreState(expectedSequence, state, reason);
        return [result[@"sequenceRestored"] boolValue] ? nil : @"Could not restore the project projection";
    });
    if (failure) return @{@"status": @"error", @"reason": reason, @"error": failure};
    if (SKIPObjectIfSupported(SKIPActiveTimelineModuleForPreview(), @"sequence") == expectedSequence) {
        SKIPForceSequenceFormatRefresh(expectedSequence);
    }
    return result;
}
