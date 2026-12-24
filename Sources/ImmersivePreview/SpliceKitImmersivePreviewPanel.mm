//
//  SpliceKitImmersivePreviewPanel.mm
//  Manages the immersive preview panel and native viewer, and loads clips for preview.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

@implementation SpliceKitImmersivePreviewPanel

+ (instancetype)sharedPanel {
    static SpliceKitImmersivePreviewPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _selectedPath = @"";
    _cachedPath = @"";
    _renderQueue = dispatch_queue_create("com.splicekit.immersivepreview.render", DISPATCH_QUEUE_SERIAL);
    _metadataQueue = dispatch_queue_create("com.splicekit.immersivepreview.metadata", DISPATCH_QUEUE_SERIAL);
    [self resetPerformanceCounters];
    return self;
}

- (void)dealloc {
    SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
    [self.timelineSyncTimer invalidate];
    NSDictionary *restoreState = self.nativeViewerRestoreState;
    if (restoreState) {
        SKIPRestoreNativeFCP360State(restoreState, @"dealloc");
    }
}

- (BOOL)isVisible {
    return self.panel && self.panel.isVisible;
}

- (void)showPanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self showPanel]; });
        return;
    }
    [self setupPanelIfNeeded];
    [self refreshUIState];
    [self.panel makeKeyAndOrderFront:nil];
    [self updateTimelineSyncTimer];
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self hidePanel]; });
        return;
    }
    [self.timelineSyncTimer invalidate];
    self.timelineSyncTimer = nil;
    if (!self.isViewerVisible) {
        [self invalidateDecodeCache];
        [self.imageView clearRenderer];
    }
    [self.panel orderOut:nil];
    [self updateTimelineSyncTimer];
}

- (void)togglePanel {
    if (self.isVisible) [self hidePanel];
    else [self showPanel];
}

- (BOOL)showInViewerForCurrentSelection:(NSError **)error {
    if (![NSThread isMainThread]) {
        __block BOOL ok = NO;
        __block NSError *mainError = nil;
        SpliceKit_executeOnMainThread(^{
            ok = [self showInViewerForCurrentSelection:&mainError];
        });
        if (!ok && error) *error = mainError;
        return ok;
    }

    __block NSString *selectedPath = nil;
    selectedPath = SKIPResolveFirstPathFromSelection();

    NSString *resolvedPath = selectedPath.length > 0
        ? (SpliceKitBRAWResolveOriginalPathForPublic(selectedPath) ?: selectedPath)
        : @"";
    if (![[resolvedPath.pathExtension lowercaseString] isEqualToString:@"braw"]) {
        if (error) {
            *error = SKIPImmersivePreviewError(-31, @"No BRAW clip is selected near the playhead for FCP's native 360 viewer");
        }
        return NO;
    }

    NSError *describeError = nil;
    NSDictionary *clip = SKIPDescribeImmersiveClipAtPath(resolvedPath, &describeError);
    if (!clip) {
        if (error) *error = describeError ?: SKIPImmersivePreviewError(-32, @"Unable to describe the selected BRAW clip");
        return NO;
    }

    if (self.nativeViewerRestoreState) {
        SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
        NSDictionary *restoreStatus = SKIPRestoreNativeFCP360State(self.nativeViewerRestoreState, @"replace");
        NSMutableDictionary *priorStatus = [self.lastNativeViewerStatus mutableCopy] ?: [NSMutableDictionary dictionary];
        priorStatus[@"restore"] = restoreStatus ?: @{};
        self.lastNativeViewerStatus = [priorStatus copy];
        self.nativeViewerRestoreState = nil;
    }

    NSError *captureError = nil;
    NSDictionary *restoreState = SKIPCaptureNativeFCP360RestoreState(resolvedPath, &captureError);
    if (!restoreState) {
        if (error) *error = captureError ?: SKIPImmersivePreviewError(-38, @"Unable to capture FCP's current viewer projection state");
        return NO;
    }

    SKIPInstallNativeFCP360ProjectionPatch();
    BOOL frameProjectionPatchInstalled = SKIPNativeFCP360ProjectionPatchIsInstalled();
    SKIPSetNativeFCP360ProjectionPatchEnabled(frameProjectionPatchInstalled);

    NSError *prepareError = nil;
    NSDictionary *nativeStatus = SKIPPrepareNativeFCP360ForImmersiveBRAW(resolvedPath, clip, &prepareError);
    if (!nativeStatus) {
        SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
        SKIPRestoreNativeFCP360State(restoreState, @"prepareFailed");
        if (error) *error = prepareError ?: SKIPImmersivePreviewError(-34, @"Unable to prepare FCP's native 360 viewer for the selected BRAW clip");
        return NO;
    }

    self.selectedPath = resolvedPath;
    self.clipSummary = clip;
    self.nativeViewerRestoreState = restoreState;
    self.lastNativeViewerStatus = nativeStatus;

    BOOL opened = SKIPOpenNativeFCP360Viewer(YES, error);
    if (!opened) {
        SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
        SKIPRestoreNativeFCP360State(restoreState, @"openFailed");
        self.nativeViewerRestoreState = nil;
        return NO;
    }

    NSMutableDictionary *updatedStatus = [nativeStatus mutableCopy];
    updatedStatus[@"playerOverrides"] = SKIPNormalizeNativeFCP360PlayerModules(clip);
    updatedStatus[@"restoreStateCaptured"] = @YES;
    updatedStatus[@"frameProjectionPatchActive"] = @(frameProjectionPatchInstalled);
    updatedStatus[@"visible"] = @(SKIPNativeFCP360ViewerIsVisible());
    self.lastNativeViewerStatus = [updatedStatus copy];
    return YES;
}

- (BOOL)showLoadedInViewer:(NSError **)error {
    if (error) {
        *error = SKIPImmersivePreviewError(-41, @"FCP's native 360 viewer requires a selected timeline/browser clip; loadPath is decode diagnostics only");
    }
    return NO;
}

- (void)hideInViewer {
    [[SKIPImmersiveViewerOverlayHost sharedHost] hide];
    SKIPCloseNativeFCP360Viewer();
    SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
    NSDictionary *restoreState = self.nativeViewerRestoreState;
    if (restoreState) {
        NSDictionary *restoreStatus = SKIPRestoreNativeFCP360State(restoreState, @"hide");
        NSMutableDictionary *updatedStatus = [self.lastNativeViewerStatus mutableCopy] ?: [NSMutableDictionary dictionary];
        updatedStatus[@"restore"] = restoreStatus ?: @{};
        updatedStatus[@"visible"] = @(SKIPNativeFCP360ViewerIsVisible());
        self.lastNativeViewerStatus = [updatedStatus copy];
        self.nativeViewerRestoreState = nil;
    }
    if (!self.isVisible) {
        [self invalidateDecodeCache];
    }
}

- (BOOL)isViewerVisible {
    if (![NSThread isMainThread]) {
        __block BOOL visible = NO;
        SpliceKit_executeOnMainThread(^{
            visible = [self isViewerVisible];
        });
        return visible;
    }
    return [SKIPImmersiveViewerOverlayHost sharedHost].isVisible || SKIPNativeFCP360ViewerIsVisible();
}

- (void)windowWillClose:(NSNotification *)notification {
    [self hidePanel];
}

- (uint32_t)currentScaleHint {
    id value = self.scalePopup.selectedItem.representedObject;
    return [value respondsToSelector:@selector(unsignedIntValue)] ? [value unsignedIntValue] : 3;
}

- (NSString *)currentEyeMode {
    NSString *value = SKIPStringOrEmpty(self.eyePopup.selectedItem.representedObject);
    return value.length > 0 ? value : @"hero";
}

- (NSString *)currentViewMode {
    NSString *value = SKIPStringOrEmpty(self.viewPopup.selectedItem.representedObject);
    return value.length > 0 ? value : @"viewport";
}

- (NSInteger)currentHeroEyeIndex {
    NSDictionary *immersive = [self.clipSummary[@"immersive"] isKindOfClass:[NSDictionary class]] ? self.clipSummary[@"immersive"] : nil;
    NSString *heroEye = [immersive[@"heroEye"] isKindOfClass:[NSString class]] ? [immersive[@"heroEye"] lowercaseString] : @"right";
    return [heroEye isEqualToString:@"left"] ? 0 : 1;
}

- (uint32_t)currentFrameIndex {
    NSInteger value = self.frameField.integerValue;
    NSInteger maxFrame = (NSInteger)MAX(0, self.frameSlider.maxValue);
    return (uint32_t)MIN(MAX(value, 0), maxFrame);
}

- (BOOL)loadSelectedClipWithError:(NSError **)error {
    SpliceKit_log(@"[ImmersivePreview] loadSelectedClipWithError enter");
    NSString *path = SKIPResolveFirstPathFromSelection();
    if (path.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitImmersivePreview" code:-20
                                     userInfo:@{NSLocalizedDescriptionKey: @"No immersive BRAW clip is currently selected"}];
        }
        return NO;
    }
    return [self loadClipAtPath:path error:error];
}

- (BOOL)loadClipAtPath:(NSString *)path error:(NSError **)error {
    NSString *standardizedPath = path.stringByStandardizingPath ?: @"";
    SpliceKit_log(@"[ImmersivePreview] loadClipAtPath path=%@", standardizedPath ?: @"");
    NSError *describeError = nil;
    NSDictionary *clip = SKIPDescribeImmersiveClipAtPath(standardizedPath, &describeError);
    if (!clip) {
        SpliceKit_log(@"[ImmersivePreview] loadClipAtPath describe failed error=%@", describeError.localizedDescription ?: @"<none>");
        if (error) *error = describeError;
        return NO;
    }

    if ([NSThread isMainThread]) {
        return [self applyLoadedClipSummary:clip forPath:standardizedPath error:error];
    }

    __block BOOL ok = NO;
    __block NSError *applyError = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        ok = [self applyLoadedClipSummary:clip forPath:standardizedPath error:&applyError];
    });
    if (!ok && error) *error = applyError;
    return ok;
}

- (void)loadClipAtPathAsync:(NSString *)path
                 completion:(void (^)(BOOL ok, NSError *error))completion {
    NSString *pathCopy = [path.stringByStandardizingPath copy] ?: @"";
    dispatch_queue_t queue = self.metadataQueue ?: dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
    dispatch_async(queue, ^{
        @autoreleasepool {
            NSError *describeError = nil;
            NSDictionary *clip = nil;
            @try {
                clip = SKIPDescribeImmersiveClipAtPath(pathCopy, &describeError);
            } @catch (NSException *exception) {
                describeError = SKIPImmersivePreviewError(-28,
                                                          [NSString stringWithFormat:@"Immersive describe failed: %@",
                                                           exception.reason ?: exception.name]);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
                if (!strongSelf) {
                    if (completion) completion(NO, SKIPImmersivePreviewError(-26, @"Immersive preview panel was released before load completed"));
                    return;
                }
                NSError *applyError = describeError;
                BOOL ok = NO;
                if (clip) {
                    @try {
                        ok = [strongSelf applyLoadedClipSummary:clip forPath:pathCopy error:&applyError];
                    } @catch (NSException *exception) {
                        applyError = SKIPImmersivePreviewError(-27,
                                                               [NSString stringWithFormat:@"Immersive load failed: %@",
                                                                exception.reason ?: exception.name]);
                    }
                }
                if (completion) completion(ok, applyError);
            });
        }
    });
}

- (BOOL)applyLoadedClipSummary:(NSDictionary *)clipSummary
                       forPath:(NSString *)path
                         error:(NSError **)error {
    if (!clipSummary || path.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitImmersivePreview"
                                         code:-23
                                     userInfo:@{NSLocalizedDescriptionKey: @"Missing immersive clip summary"}];
        }
        return NO;
    }

    self.selectedPath = path ?: @"";
    self.clipSummary = clipSummary;
    self.pathField.stringValue = self.selectedPath ?: @"";
    self.frameSlider.maxValue = MAX(0, [clipSummary[@"frameCount"] doubleValue] - 1.0);
    self.frameSlider.doubleValue = 0.0;
    self.frameField.stringValue = @"0";
    self.lastTimelineSyncSnapshot = nil;
    [self syncFrameIndexToTimelinePlayheadAndReturnChange:NULL error:nil];
    [self invalidateDecodeCache];
    [self.imageView clearRenderer];
    [self resetPerformanceCounters];
    [self refreshUIState];
    [self updateTimelineSyncTimer];
    return YES;
}

- (void)setFrameIndexValue:(NSInteger)frameIndex {
    NSInteger clamped = MIN(MAX(frameIndex, 0), (NSInteger)self.frameSlider.maxValue);
    self.frameSlider.doubleValue = clamped;
    self.frameField.integerValue = clamped;
}

- (void)setEyeModeIdentifier:(NSString *)identifier {
    for (NSMenuItem *item in self.eyePopup.itemArray) {
        if ([item.representedObject isEqual:identifier]) {
            [self.eyePopup selectItem:item];
            break;
        }
    }
}

- (void)setViewModeIdentifier:(NSString *)identifier {
    for (NSMenuItem *item in self.viewPopup.itemArray) {
        if ([item.representedObject isEqual:identifier]) {
            [self.viewPopup selectItem:item];
            break;
        }
    }
}

- (void)setViewportYaw:(double)yaw pitch:(double)pitch fov:(double)fov {
    self.yawSlider.doubleValue = SKIPClamp(yaw, self.yawSlider.minValue, self.yawSlider.maxValue);
    self.pitchSlider.doubleValue = SKIPClamp(pitch, self.pitchSlider.minValue, self.pitchSlider.maxValue);
    self.fovSlider.doubleValue = SKIPClamp(fov, self.fovSlider.minValue, self.fovSlider.maxValue);
}

@end
