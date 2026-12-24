#import "SpliceKitImmersivePreviewPanel.h"
#import "SpliceKitBRAWExports.h"
#import "SpliceKitVisionPro.h"
#import "SpliceKit.h"

static NSDictionary *SKIPError(NSString *message) {
    return @{@"error": message ?: @"unknown error"};
}

static NSDictionary *SKIPCustomRendererDisabled(void) {
    return SKIPError(@"The custom immersive renderer is disabled; use FCP's native 360 viewer");
}

static NSString *SKIPValidatedBRAWPath(id value, NSString **errorMessage) {
    NSString *path = [value isKindOfClass:[NSString class]] ? value : @"";
    path = path.stringByStandardizingPath ?: @"";
    if (path.length == 0) {
        if (errorMessage) *errorMessage = @"immersivePreview.loadPath requires {path}";
        return nil;
    }
    if (!path.isAbsolutePath) {
        if (errorMessage) *errorMessage = @"BRAW path must be absolute";
        return nil;
    }
    if (![[path.pathExtension lowercaseString] isEqualToString:@"braw"]) {
        if (errorMessage) *errorMessage = @"Immersive preview only supports .braw files";
        return nil;
    }
    BOOL isDirectory = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDirectory] || isDirectory) {
        if (errorMessage) *errorMessage = @"BRAW file does not exist";
        return nil;
    }
    return path;
}

NSDictionary *SpliceKit_handleImmersivePreviewShow(NSDictionary *params) {
    NSString *surface = SpliceKit_jsonString(params[@"surface"]).lowercaseString;
    if (surface.length == 0) surface = SpliceKit_jsonString(params[@"mode"]).lowercaseString;
    if ([surface isEqualToString:@"panel"] || [surface isEqualToString:@"window"]) {
        return SKIPError(@"The custom immersive popup viewer is disabled; use FCP's native 360 viewer");
    }
    if ([SpliceKit_jsonNumber(params[@"useLoaded"]) boolValue]) {
        return SKIPError(@"FCP's native 360 viewer requires a selected timeline/browser clip; loadPath is decode diagnostics only");
    }
    if ([NSThread isMainThread]) return SKIPError(@"immersivePreview.show must run on an RPC worker");

    SpliceKitImmersivePreviewPanel *panel = [SpliceKitImmersivePreviewPanel sharedPanel];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSDictionary *status = nil;
    [panel showInViewerForCurrentSelectionWithCompletion:^(BOOL ok, NSError *error) {
        @try {
            if (!ok) {
                status = SKIPError(error.localizedDescription ?: @"show viewer failed");
                return;
            }
            NSMutableDictionary *snapshot = [[panel statusSnapshot] mutableCopy];
            snapshot[@"status"] = @"ok";
            snapshot[@"surface"] = @"fcp_native_360";
            snapshot[@"customRendererActive"] = @NO;
            snapshot[@"timelinePath"] = snapshot[@"nativeViewer"][@"timelinePath"] ?: @"";
            snapshot[@"resolvedPath"] = snapshot[@"nativeViewer"][@"path"] ?: @"";
            status = [snapshot copy];
        } @catch (NSException *exception) {
            status = SKIPError(exception.reason ?: exception.name);
        } @finally {
            dispatch_semaphore_signal(done);
        }
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 13LL * NSEC_PER_SEC)) != 0) {
        return SKIPError(@"show viewer timed out");
    }
    return status;
}

NSDictionary *SpliceKit_handleImmersivePreviewHide(NSDictionary *params) {
    __block NSDictionary *status = nil;
    SpliceKit_executeOnMainThread(^{
        NSString *surface = [params[@"surface"] isKindOfClass:[NSString class]] ? [params[@"surface"] lowercaseString] : @"";
        SpliceKitImmersivePreviewPanel *panel = [SpliceKitImmersivePreviewPanel sharedPanel];
        if (surface.length == 0 || [surface isEqualToString:@"viewer"]) {
            [panel hideInViewer];
        }
        if (surface.length == 0 || [surface isEqualToString:@"panel"] || [surface isEqualToString:@"window"]) {
            [panel hidePanel];
        }
        status = [panel statusSnapshot];
    });
    return status ?: @{@"visible": @NO};
}

NSDictionary *SpliceKit_handleImmersivePreviewStatus(NSDictionary *params) {
    (void)params;
    __block NSDictionary *status = nil;
    SpliceKit_executeOnMainThread(^{
        status = [[SpliceKitImmersivePreviewPanel sharedPanel] statusSnapshot];
    });
    return status ?: @{@"visible": @NO};
}

NSDictionary *SpliceKit_handleImmersivePreviewResolveSelectedPath(NSDictionary *params) {
    (void)params;
    NSString *timelinePath = SpliceKit_copyTimelineClipPathNearPlayhead() ?: @"";
    NSString *resolvedPath = timelinePath.length > 0 ? (SpliceKitBRAWResolveOriginalPathForPublic(timelinePath) ?: @"") : @"";
    return @{
        @"timelinePath": timelinePath,
        @"resolvedPath": resolvedPath,
        @"isBRAW": @([[resolvedPath.pathExtension lowercaseString] isEqualToString:@"braw"]),
    };
}

NSDictionary *SpliceKit_handleImmersivePreviewLoadSelected(NSDictionary *params) {
    (void)params;
    NSString *path = SpliceKit_copyTimelineClipPathNearPlayhead();
    if (path.length > 0) path = SpliceKitBRAWResolveOriginalPathForPublic(path);
    NSString *pathError = nil;
    path = SKIPValidatedBRAWPath(path, &pathError);
    if (path.length == 0) {
        return SKIPError(pathError ?: @"No immersive BRAW clip is currently selected");
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSDictionary *status = nil;
    [[SpliceKitImmersivePreviewPanel sharedPanel] loadClipAtPathAsync:path completion:^(BOOL ok, NSError *error) {
        status = ok
            ? [[SpliceKitImmersivePreviewPanel sharedPanel] statusSnapshot]
            : SKIPError(error.localizedDescription ?: @"loadSelected failed");
        dispatch_semaphore_signal(sem);
    }];
    long waitResult = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 12LL * NSEC_PER_SEC));
    if (waitResult != 0) {
        return SKIPError(@"loadSelected timed out");
    }
    return status ?: SKIPError(@"loadSelected failed");
}

NSDictionary *SpliceKit_handleImmersivePreviewLoadPath(NSDictionary *params) {
    NSString *pathError = nil;
    NSString *path = SKIPValidatedBRAWPath(params[@"path"], &pathError);
    if (path.length == 0) return SKIPError(pathError);

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSDictionary *status = nil;
    [[SpliceKitImmersivePreviewPanel sharedPanel] loadClipAtPathAsync:path completion:^(BOOL ok, NSError *error) {
        status = ok
            ? [[SpliceKitImmersivePreviewPanel sharedPanel] statusSnapshot]
            : SKIPError(error.localizedDescription ?: @"loadPath failed");
        dispatch_semaphore_signal(sem);
    }];
    long waitResult = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 12LL * NSEC_PER_SEC));
    if (waitResult != 0) {
        return SKIPError(@"loadPath timed out");
    }
    return status ?: SKIPError(@"loadPath failed");
}

NSDictionary *SpliceKit_handleImmersivePreviewSetFrame(NSDictionary *params) {
    (void)params;
    return SKIPCustomRendererDisabled();
}

NSDictionary *SpliceKit_handleImmersivePreviewSetEyeMode(NSDictionary *params) {
    (void)params;
    return SKIPCustomRendererDisabled();
}

NSDictionary *SpliceKit_handleImmersivePreviewSetViewMode(NSDictionary *params) {
    (void)params;
    return SKIPCustomRendererDisabled();
}

NSDictionary *SpliceKit_handleImmersivePreviewSetViewport(NSDictionary *params) {
    (void)params;
    return SKIPCustomRendererDisabled();
}

NSDictionary *SpliceKit_handleImmersivePreviewRefresh(NSDictionary *params) {
    (void)params;
    return SKIPCustomRendererDisabled();
}

NSDictionary *SpliceKit_handleImmersivePreviewResetPerf(NSDictionary *params) {
    (void)params;
    __block NSDictionary *status = nil;
    SpliceKit_executeOnMainThread(^{
        SpliceKitImmersivePreviewPanel *panel = [SpliceKitImmersivePreviewPanel sharedPanel];
        [panel resetPerformanceCounters];
        status = [panel statusSnapshot];
    });
    return status ?: SKIPError(@"resetPerf failed");
}

NSDictionary *SpliceKit_handleImmersivePreviewSendCurrentFrame(NSDictionary *params) {
    (void)params;
    __block NSDictionary *status = nil;
    SpliceKit_executeOnMainThread(^{
        NSError *error = nil;
        BOOL ok = [[SpliceKitImmersivePreviewPanel sharedPanel] sendCurrentFrameToVisionPro:&error];
        if (!ok) {
            status = SKIPError(error.localizedDescription ?: @"sendCurrentFrame failed");
            return;
        }
        NSMutableDictionary *snapshot = [[[SpliceKitImmersivePreviewPanel sharedPanel] statusSnapshot] mutableCopy];
        snapshot[@"visionPro"] = [[SpliceKitVisionPro shared] stateSnapshot];
        status = [snapshot copy];
    });
    return status ?: SKIPError(@"sendCurrentFrame failed");
}
