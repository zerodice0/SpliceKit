//
//  SpliceKitImmersivePreviewPanelNativeViewerRestore.mm
//  Captures and restores Final Cut Pro state around native immersive preview.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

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
