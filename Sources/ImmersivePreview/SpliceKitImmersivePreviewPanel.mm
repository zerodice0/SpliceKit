//
//  SpliceKitImmersivePreviewPanel.mm
//  Manages the immersive preview panel and native viewer, and loads clips for preview.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"
#import "SpliceKitTimelineEdit.h"

static char kSKIPNativeViewerModeContext;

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
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(projectDidUnload:) name:@"FFTimelineEditorDidUnloadSequenceNotification" object:nil];
    [center addObserver:self selector:@selector(projectDidUnload:) name:@"FFLibraryDocumentWillCloseNotification" object:nil];
    [center addObserver:self selector:@selector(viewerWindowDidUpdate:) name:NSWindowDidUpdateNotification object:nil];
    [self resetPerformanceCounters];
    return self;
}

- (void)dealloc {
    SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
    [self.timelineSyncTimer invalidate];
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

- (BOOL)openNativeViewerForSequence:(id)sequence item:(id)item
                       timelinePath:(NSString *)timelinePath resolvedPath:(NSString *)resolvedPath
                               clip:(NSDictionary *)clip error:(NSError **)error {
    if (SKIPObjectIfSupported(SKIPActiveTimelineModuleForPreview(), @"sequence") != sequence ||
        SKIPTimelineClipNearPlayhead() != item ||
        ![SKIPDirectMediaURLForClipObject(item).path isEqualToString:timelinePath]) {
        if (error) *error = SKIPImmersivePreviewError(-35, @"The active project or BRAW clip changed while its metadata was loading");
        return NO;
    }
    if (self.nativeViewerRestoreState) {
        NSDictionary *restored = [self restoreNativeViewerWithReason:@"replace"];
        if (self.nativeViewerRestoreState) {
            if (error) *error = SKIPImmersivePreviewError(-38, restored[@"error"] ?: @"Could not restore the previous project's projection");
            return NO;
        }
    }

    SKIPInstallNativeFCP360ProjectionPatch();
    BOOL frameProjectionPatchInstalled = SKIPNativeFCP360ProjectionPatchIsInstalled();
    NSDictionary *restoreState = nil;
    NSDictionary *nativeStatus = SKIPPrepareNativeFCP360ForImmersiveBRAW(
        sequence, item, timelinePath, resolvedPath, clip, &restoreState, error);
    if (!nativeStatus) return NO;

    SKIPSetNativeFCP360ProjectionPatchEnabled(frameProjectionPatchInstalled);
    self.nativeViewerSequence = sequence;
    self.nativeViewerLibrary = SKIPObjectIfSupported(sequence, @"library");
    self.nativeViewerRestoreState = restoreState;
    if (!SKIPOpenNativeFCP360Viewer(YES, error)) {
        [self restoreNativeViewerWithReason:@"openFailed"];
        return NO;
    }
    if (!self.nativeViewerRestoreState) {
        if (error) *error = SKIPImmersivePreviewError(-35, @"The project closed while opening the immersive viewer");
        return NO;
    }

    self.selectedPath = resolvedPath;
    self.clipSummary = clip;
    [self observeNativeViewer:SKIPActivePlayerContainerModuleForPreview()];

    NSMutableDictionary *updatedStatus = [nativeStatus mutableCopy];
    updatedStatus[@"playerOverrides"] = SKIPNormalizeNativeFCP360PlayerModules(clip);
    updatedStatus[@"restoreStateCaptured"] = @YES;
    updatedStatus[@"frameProjectionPatchActive"] = @(frameProjectionPatchInstalled);
    updatedStatus[@"visible"] = @(SKIPNativeFCP360ViewerIsVisible());
    self.lastNativeViewerStatus = [updatedStatus copy];
    return YES;
}

- (void)showInViewerForCurrentSelectionWithCompletion:(void (^)(BOOL ok, NSError *error))completion {
    CFTimeInterval deadline = SKIPNow() + 12.0;
    dispatch_block_t begin = ^{
        id sequence = SKIPObjectIfSupported(SKIPActiveTimelineModuleForPreview(), @"sequence");
        id item = nil;
        NSString *timelinePath = nil;
        @try {
            item = SKIPTimelineClipNearPlayhead();
            timelinePath = SKIPDirectMediaURLForClipObject(item).path;
        } @catch (NSException *exception) {
            completion(NO, SKIPImmersivePreviewError(-31, exception.reason ?: exception.name));
            return;
        }
        if (!sequence || !item || !timelinePath.length) {
            completion(NO, SKIPImmersivePreviewError(-31, @"No BRAW clip is selected near the playhead"));
            return;
        }
        CFTimeInterval remaining = deadline - SKIPNow();
        if (remaining <= 0) {
            completion(NO, SKIPImmersivePreviewError(-32, @"Immersive preview timed out"));
            return;
        }

        NSUInteger generation = ++self.nativeViewerGeneration;
        __weak id expectedSequence = sequence;
        __weak id expectedItem = item;
        __block void (^finish)(BOOL, NSError *) = completion;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!finish) return;
            void (^callback)(BOOL, NSError *) = finish;
            finish = nil;
            callback(NO, SKIPImmersivePreviewError(-32, @"Immersive preview timed out"));
        });

        [self describeClipAtPath:timelinePath completion:^(NSString *path, NSDictionary *clip, NSError *error) {
            if (!finish) return;
            void (^callback)(BOOL, NSError *) = finish;
            finish = nil;
            id sequence = expectedSequence;
            id item = expectedItem;
            BOOL ok = NO;
            NSError *openError = error;
            if (SKIPNow() >= deadline) {
                openError = SKIPImmersivePreviewError(-32, @"Immersive preview timed out");
            } else if (generation != self.nativeViewerGeneration || !sequence || !item) {
                openError = SKIPImmersivePreviewError(-35, @"The immersive preview request is no longer current");
            } else if (clip) {
                @try {
                    ok = [self openNativeViewerForSequence:sequence item:item timelinePath:timelinePath
                                             resolvedPath:path clip:clip error:&openError];
                } @catch (NSException *exception) {
                    openError = SKIPImmersivePreviewError(-34, exception.reason ?: exception.name);
                }
            }
            callback(ok, openError);
        }];
    };
    SpliceKit_executeOnMainThread(begin);
}

- (NSDictionary *)restoreNativeViewerWithReason:(NSString *)reason {
    SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
    NSDictionary *state = self.nativeViewerRestoreState;
    if (!state) return @{};
    self.nativeViewerRestoreState = nil;
    NSDictionary *result = SKIPRestoreNativeFCP360State(state, reason);
    if (![result[@"status"] isEqual:@"ok"] && self.nativeViewerSequence && self.nativeViewerLibrary) {
        self.nativeViewerRestoreState = state;
    } else {
        self.nativeViewerSequence = nil;
        self.nativeViewerLibrary = nil;
        [self observeNativeViewer:nil];
    }
    NSMutableDictionary *status = [self.lastNativeViewerStatus mutableCopy] ?: [NSMutableDictionary dictionary];
    status[@"restore"] = result;
    status[@"visible"] = @(SKIPNativeFCP360ViewerIsVisible());
    self.lastNativeViewerStatus = [status copy];
    return result;
}

- (void)projectDidUnload:(NSNotification *)notification {
    dispatch_block_t clear = ^{
        BOOL libraryClosing = [notification.name isEqualToString:@"FFLibraryDocumentWillCloseNotification"];
        id closingLibrary = libraryClosing ? (SKIPObjectIfSupported(notification.object, @"library") ?: notification.object) : nil;
        id owner = self.nativeViewerLibrary;
        if (closingLibrary && owner && closingLibrary != owner) return;

        self.nativeViewerGeneration++;
        // Switching roots unloads the timeline editor without closing its library.
        if (!self.nativeViewerSequence || !owner || (libraryClosing && closingLibrary == owner)) {
            self.nativeViewerRestoreState = nil;
            self.nativeViewerSequence = nil;
            self.nativeViewerLibrary = nil;
            [self observeNativeViewer:nil];
        }
        self.timelinePathItem = nil;
        self.timelinePathSource = nil;
        self.resolvedTimelinePath = nil;
        self.lastTimelineSyncSnapshot = nil;
        SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
    };
    if ([NSThread isMainThread]) clear();
    else SpliceKit_executeOnMainThreadAsync(clear);
}

- (void)observeNativeViewer:(id)viewer {
    id previous = self.observedNativeViewer;
    if (previous == viewer) return;
    if (previous) [previous removeObserver:self forKeyPath:@"mode" context:&kSKIPNativeViewerModeContext];
    self.observedNativeViewer = nil;
    if (!viewer) return;
    @try {
        [viewer addObserver:self forKeyPath:@"mode" options:0 context:&kSKIPNativeViewerModeContext];
        self.observedNativeViewer = viewer;
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] Native viewer mode observation failed: %@", exception.reason ?: exception.name);
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (context == &kSKIPNativeViewerModeContext) {
        SpliceKit_executeOnMainThreadAsync(^{ [self restoreIfNativeViewerClosed]; });
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)viewerWindowDidUpdate:(NSNotification *)notification {
    if (!self.nativeViewerRestoreState || self.nativeViewerCloseQueued || SKIPNativeFCP360ViewerIsVisible()) return;
    // Mode notifications may be absent on older builds, or when FCP unloads a viewer.
    self.nativeViewerCloseQueued = YES;
    SpliceKit_executeOnMainThreadAsync(^{
        self.nativeViewerCloseQueued = NO;
        [self restoreIfNativeViewerClosed];
    });
}

- (void)restoreIfNativeViewerClosed {
    if (!self.nativeViewerRestoreState || SKIPNativeFCP360ViewerIsVisible()) return;
    if ([self.lastNativeViewerStatus[@"restore"][@"status"] isEqual:@"error"] ||
        SpliceKit_openEditError(self.nativeViewerSequence)) return;
    [self restoreNativeViewerWithReason:@"nativeViewerClosed"];
}

- (void)hideInViewer {
    self.nativeViewerGeneration++;
    [[SKIPImmersiveViewerOverlayHost sharedHost] hide];
    SKIPCloseNativeFCP360Viewer();
    [self restoreNativeViewerWithReason:@"hide"];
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

- (void)describeClipAtPath:(NSString *)path
               completion:(void (^)(NSString *resolved, NSDictionary *clip, NSError *error))completion {
    NSString *pathCopy = [path copy];
    dispatch_async(self.metadataQueue, ^{
        @autoreleasepool {
            NSError *describeError = nil;
            NSDictionary *clip = nil;
            NSString *resolvedPath = nil;
            @try {
                resolvedPath = SKIPNormalizeImmersiveMediaPath(pathCopy);
                clip = SKIPDescribeImmersiveClipAtPath(resolvedPath, &describeError);
            } @catch (NSException *exception) {
                describeError = SKIPImmersivePreviewError(-28,
                                                          [NSString stringWithFormat:@"Immersive describe failed: %@",
                                                           exception.reason ?: exception.name]);
            }
            SpliceKit_executeOnMainThreadAsync(^{ completion(resolvedPath, clip, describeError); });
        }
    });
}

- (void)loadClipAtPathAsync:(NSString *)path completion:(void (^)(BOOL ok, NSError *error))completion {
    [self describeClipAtPath:path completion:^(NSString *resolved, NSDictionary *clip, NSError *error) {
        NSError *applyError = error;
        BOOL ok = NO;
        if (clip) {
            @try {
                ok = [self applyLoadedClipSummary:clip forPath:resolved error:&applyError];
            } @catch (NSException *exception) {
                applyError = SKIPImmersivePreviewError(-27, exception.reason ?: exception.name);
            }
        }
        if (completion) completion(ok, applyError);
    }];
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
