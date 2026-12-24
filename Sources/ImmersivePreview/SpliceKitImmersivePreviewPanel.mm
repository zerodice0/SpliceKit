//
//  SpliceKitImmersivePreviewPanel.mm
//  Owns the preview window and controls, opens clips, and follows the timeline playhead or native viewer.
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

- (void)setupPanelIfNeeded {
    if (self.panel) return;

    NSRect screenFrame = NSScreen.mainScreen.visibleFrame;
    NSRect frame = NSMakeRect(NSMidX(screenFrame) - 520.0, NSMidY(screenFrame) - 380.0, 1040.0, 760.0);
    self.panel = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:(NSWindowStyleMaskTitled |
                                                       NSWindowStyleMaskClosable |
                                                       NSWindowStyleMaskResizable |
                                                       NSWindowStyleMaskUtilityWindow)
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"Immersive Preview";
    self.panel.floatingPanel = YES;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.hidesOnDeactivate = NO;
    self.panel.releasedWhenClosed = NO;
    self.panel.minSize = NSMakeSize(900.0, 680.0);
    self.panel.delegate = self;
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorCanJoinAllSpaces;

    NSView *content = self.panel.contentView;
    CGFloat p = 12.0;

    self.statusLabel = [NSTextField labelWithString:@"No immersive BRAW loaded"];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [NSFont boldSystemFontOfSize:13];
    [content addSubview:self.statusLabel];

    self.pathField = [NSTextField textFieldWithString:@""];
    self.pathField.translatesAutoresizingMaskIntoConstraints = NO;
    self.pathField.placeholderString = @"Paste a .braw path or use Load Selected";
    self.pathField.delegate = self;
    [content addSubview:self.pathField];

    NSButton *loadSelectedButton = [NSButton buttonWithTitle:@"Load Selected"
                                                      target:self
                                                      action:@selector(loadSelectedClicked:)];
    loadSelectedButton.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:loadSelectedButton];

    NSButton *loadPathButton = [NSButton buttonWithTitle:@"Load Path"
                                                  target:self
                                                  action:@selector(loadPathClicked:)];
    loadPathButton.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:loadPathButton];

    self.infoLabel = [NSTextField labelWithString:@""];
    self.infoLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.infoLabel.textColor = NSColor.secondaryLabelColor;
    [content addSubview:self.infoLabel];

    NSTextField *eyeLabel = [NSTextField labelWithString:@"Eye"];
    eyeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:eyeLabel];

    self.eyePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.eyePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.eyePopup addItemWithTitle:@"Hero"];
    self.eyePopup.lastItem.representedObject = @"hero";
    [self.eyePopup addItemWithTitle:@"Left"];
    self.eyePopup.lastItem.representedObject = @"left";
    [self.eyePopup addItemWithTitle:@"Right"];
    self.eyePopup.lastItem.representedObject = @"right";
    [self.eyePopup addItemWithTitle:@"Stereo Split"];
    self.eyePopup.lastItem.representedObject = @"stereo";
    self.eyePopup.target = self;
    self.eyePopup.action = @selector(optionChanged:);
    [content addSubview:self.eyePopup];

    NSTextField *viewLabel = [NSTextField labelWithString:@"View"];
    viewLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:viewLabel];

    self.viewPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.viewPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.viewPopup addItemWithTitle:@"Lens"];
    self.viewPopup.lastItem.representedObject = @"lens";
    [self.viewPopup addItemWithTitle:@"Viewport 180"];
    self.viewPopup.lastItem.representedObject = @"viewport";
    [self.viewPopup addItemWithTitle:@"LatLong 180"];
    self.viewPopup.lastItem.representedObject = @"latlong";
    self.viewPopup.target = self;
    self.viewPopup.action = @selector(optionChanged:);
    [content addSubview:self.viewPopup];

    NSTextField *scaleLabel = [NSTextField labelWithString:@"Decode"];
    scaleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:scaleLabel];

    self.scalePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.scalePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scalePopup addItemWithTitle:@"Half"];
    self.scalePopup.lastItem.representedObject = @1;
    [self.scalePopup addItemWithTitle:@"Quarter"];
    self.scalePopup.lastItem.representedObject = @2;
    [self.scalePopup addItemWithTitle:@"Eighth"];
    self.scalePopup.lastItem.representedObject = @3;
    [self.scalePopup selectItemAtIndex:2];
    self.scalePopup.target = self;
    self.scalePopup.action = @selector(scaleChanged:);
    [content addSubview:self.scalePopup];

    NSTextField *frameLabel = [NSTextField labelWithString:@"Frame"];
    frameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:frameLabel];

    self.frameSlider = [NSSlider sliderWithValue:0 minValue:0 maxValue:0 target:self action:@selector(frameSliderChanged:)];
    self.frameSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.frameSlider];

    self.frameField = [NSTextField textFieldWithString:@"0"];
    self.frameField.translatesAutoresizingMaskIntoConstraints = NO;
    self.frameField.target = self;
    self.frameField.action = @selector(frameFieldCommitted:);
    [content addSubview:self.frameField];

    self.imageView = [[SKIPInteractiveImageView alloc] initWithFrame:NSZeroRect];
    self.imageView.translatesAutoresizingMaskIntoConstraints = NO;
    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
    self.imageView.dragHandler = ^(NSPoint delta, BOOL ended) {
        [weakSelf previewDraggedByDelta:delta ended:ended];
    };
    self.imageView.scrollHandler = ^(CGFloat deltaY) {
        [weakSelf previewScrolledByDeltaY:deltaY];
    };
    self.imageView.toolTip = @"Drag to look around in Viewport 180. Scroll to change field of view.";
    [content addSubview:self.imageView];

    NSTextField *yawLabel = [NSTextField labelWithString:@"Yaw"];
    yawLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:yawLabel];
    self.yawSlider = [NSSlider sliderWithValue:0 minValue:-180 maxValue:180 target:self action:@selector(viewportChanged:)];
    self.yawSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.yawSlider];
    self.yawValueLabel = [NSTextField labelWithString:@"0°"];
    self.yawValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.yawValueLabel];

    NSTextField *pitchLabel = [NSTextField labelWithString:@"Pitch"];
    pitchLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:pitchLabel];
    self.pitchSlider = [NSSlider sliderWithValue:0 minValue:-90 maxValue:90 target:self action:@selector(viewportChanged:)];
    self.pitchSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.pitchSlider];
    self.pitchValueLabel = [NSTextField labelWithString:@"0°"];
    self.pitchValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.pitchValueLabel];

    NSTextField *fovLabel = [NSTextField labelWithString:@"FOV"];
    fovLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:fovLabel];
    self.fovSlider = [NSSlider sliderWithValue:110 minValue:60 maxValue:150 target:self action:@selector(viewportChanged:)];
    self.fovSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.fovSlider];
    self.fovValueLabel = [NSTextField labelWithString:@"110°"];
    self.fovValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.fovValueLabel];

    NSButton *refreshButton = [NSButton buttonWithTitle:@"Refresh Preview"
                                                 target:self
                                                 action:@selector(refreshClicked:)];
    refreshButton.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:refreshButton];

    NSButton *sendButton = [NSButton buttonWithTitle:@"Send Frame to Vision Pro"
                                              target:self
                                              action:@selector(sendToVisionProClicked:)];
    sendButton.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:sendButton];

    self.messageLabel = [NSTextField labelWithString:@""];
    self.messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.messageLabel.textColor = NSColor.secondaryLabelColor;
    [content addSubview:self.messageLabel];

    [NSLayoutConstraint activateConstraints:@[
        [self.statusLabel.topAnchor constraintEqualToAnchor:content.topAnchor constant:p],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-p],

        [self.pathField.topAnchor constraintEqualToAnchor:self.statusLabel.bottomAnchor constant:8],
        [self.pathField.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [loadSelectedButton.leadingAnchor constraintEqualToAnchor:self.pathField.trailingAnchor constant:8],
        [loadSelectedButton.centerYAnchor constraintEqualToAnchor:self.pathField.centerYAnchor],
        [loadPathButton.leadingAnchor constraintEqualToAnchor:loadSelectedButton.trailingAnchor constant:8],
        [loadPathButton.centerYAnchor constraintEqualToAnchor:self.pathField.centerYAnchor],
        [loadPathButton.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-p],
        [self.pathField.widthAnchor constraintGreaterThanOrEqualToConstant:320],

        [self.infoLabel.topAnchor constraintEqualToAnchor:self.pathField.bottomAnchor constant:8],
        [self.infoLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.infoLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-p],

        [eyeLabel.topAnchor constraintEqualToAnchor:self.infoLabel.bottomAnchor constant:10],
        [eyeLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.eyePopup.centerYAnchor constraintEqualToAnchor:eyeLabel.centerYAnchor],
        [self.eyePopup.leadingAnchor constraintEqualToAnchor:eyeLabel.trailingAnchor constant:6],

        [viewLabel.centerYAnchor constraintEqualToAnchor:eyeLabel.centerYAnchor],
        [viewLabel.leadingAnchor constraintEqualToAnchor:self.eyePopup.trailingAnchor constant:18],
        [self.viewPopup.centerYAnchor constraintEqualToAnchor:viewLabel.centerYAnchor],
        [self.viewPopup.leadingAnchor constraintEqualToAnchor:viewLabel.trailingAnchor constant:6],

        [scaleLabel.centerYAnchor constraintEqualToAnchor:eyeLabel.centerYAnchor],
        [scaleLabel.leadingAnchor constraintEqualToAnchor:self.viewPopup.trailingAnchor constant:18],
        [self.scalePopup.centerYAnchor constraintEqualToAnchor:scaleLabel.centerYAnchor],
        [self.scalePopup.leadingAnchor constraintEqualToAnchor:scaleLabel.trailingAnchor constant:6],

        [frameLabel.topAnchor constraintEqualToAnchor:eyeLabel.bottomAnchor constant:10],
        [frameLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.frameSlider.centerYAnchor constraintEqualToAnchor:frameLabel.centerYAnchor],
        [self.frameSlider.leadingAnchor constraintEqualToAnchor:frameLabel.trailingAnchor constant:6],
        [self.frameField.centerYAnchor constraintEqualToAnchor:frameLabel.centerYAnchor],
        [self.frameField.leadingAnchor constraintEqualToAnchor:self.frameSlider.trailingAnchor constant:8],
        [self.frameField.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-p],
        [self.frameField.widthAnchor constraintEqualToConstant:90],

        [self.imageView.topAnchor constraintEqualToAnchor:self.frameSlider.bottomAnchor constant:12],
        [self.imageView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.imageView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-p],
        [self.imageView.heightAnchor constraintEqualToConstant:470],

        [yawLabel.topAnchor constraintEqualToAnchor:self.imageView.bottomAnchor constant:12],
        [yawLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.yawSlider.centerYAnchor constraintEqualToAnchor:yawLabel.centerYAnchor],
        [self.yawSlider.leadingAnchor constraintEqualToAnchor:yawLabel.trailingAnchor constant:6],
        [self.yawValueLabel.centerYAnchor constraintEqualToAnchor:yawLabel.centerYAnchor],
        [self.yawValueLabel.leadingAnchor constraintEqualToAnchor:self.yawSlider.trailingAnchor constant:8],
        [self.yawValueLabel.widthAnchor constraintEqualToConstant:48],

        [pitchLabel.topAnchor constraintEqualToAnchor:yawLabel.bottomAnchor constant:8],
        [pitchLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.pitchSlider.centerYAnchor constraintEqualToAnchor:pitchLabel.centerYAnchor],
        [self.pitchSlider.leadingAnchor constraintEqualToAnchor:pitchLabel.trailingAnchor constant:6],
        [self.pitchValueLabel.centerYAnchor constraintEqualToAnchor:pitchLabel.centerYAnchor],
        [self.pitchValueLabel.leadingAnchor constraintEqualToAnchor:self.pitchSlider.trailingAnchor constant:8],
        [self.pitchValueLabel.widthAnchor constraintEqualToConstant:48],

        [fovLabel.topAnchor constraintEqualToAnchor:pitchLabel.bottomAnchor constant:8],
        [fovLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.fovSlider.centerYAnchor constraintEqualToAnchor:fovLabel.centerYAnchor],
        [self.fovSlider.leadingAnchor constraintEqualToAnchor:fovLabel.trailingAnchor constant:6],
        [self.fovValueLabel.centerYAnchor constraintEqualToAnchor:fovLabel.centerYAnchor],
        [self.fovValueLabel.leadingAnchor constraintEqualToAnchor:self.fovSlider.trailingAnchor constant:8],
        [self.fovValueLabel.widthAnchor constraintEqualToConstant:52],

        [refreshButton.centerYAnchor constraintEqualToAnchor:fovLabel.centerYAnchor],
        [refreshButton.leadingAnchor constraintEqualToAnchor:self.fovValueLabel.trailingAnchor constant:16],
        [sendButton.centerYAnchor constraintEqualToAnchor:fovLabel.centerYAnchor],
        [sendButton.leadingAnchor constraintEqualToAnchor:refreshButton.trailingAnchor constant:8],

        [self.messageLabel.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-p],
        [self.messageLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:p],
        [self.messageLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-p],
    ]];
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

- (NSDictionary *)timelineSyncSnapshot {
    NSMutableDictionary *snapshot = [@{
        @"available": @NO,
        @"active": @NO,
        @"matchesLoadedClip": @NO,
        @"timelinePath": @"",
        @"playheadSeconds": @0.0,
        @"clipStartSeconds": @0.0,
        @"clipEndSeconds": @0.0,
        @"sourceSeconds": @0.0,
        @"frameIndex": @([self currentFrameIndex]),
    } mutableCopy];

    if (self.selectedPath.length == 0) {
        return [snapshot copy];
    }

    SKIP_CMTime playhead = {0};
    id context = nil;
    if (!SKIPCurrentTimelineTimeAndContext(&playhead, &context, NULL)) {
        return [snapshot copy];
    }

    snapshot[@"available"] = @YES;
    snapshot[@"playheadSeconds"] = @(SKIPSecondsFromCMTime(playhead));

    id item = SKIPTimelineClipNearPlayhead();
    if (!item) {
        return [snapshot copy];
    }

    NSURL *mediaURL = SKIPDirectMediaURLForClipObject(item);
    NSString *timelinePath = mediaURL.path.stringByStandardizingPath ?: @"";
    NSString *resolvedTimelinePath = timelinePath.length > 0
        ? (SpliceKitBRAWResolveOriginalPathForPublic(timelinePath) ?: timelinePath)
        : @"";
    resolvedTimelinePath = resolvedTimelinePath.length > 0
        ? [[NSURL fileURLWithPath:resolvedTimelinePath] URLByResolvingSymlinksInPath].path.stringByStandardizingPath
        : @"";
    snapshot[@"timelinePath"] = resolvedTimelinePath.length > 0 ? resolvedTimelinePath : timelinePath;

    BOOL matchesLoadedClip = (resolvedTimelinePath.length > 0 && [resolvedTimelinePath isEqualToString:self.selectedPath]);
    snapshot[@"matchesLoadedClip"] = @(matchesLoadedClip);

    double playheadSeconds = 0.0;
    double clipStartSeconds = 0.0;
    double clipEndSeconds = 0.0;
    double sourceSeconds = 0.0;
    double frameRate = [self.clipSummary[@"frameRate"] respondsToSelector:@selector(doubleValue)]
        ? [self.clipSummary[@"frameRate"] doubleValue]
        : 0.0;
    NSInteger frameCount = [self.clipSummary[@"frameCount"] respondsToSelector:@selector(integerValue)]
        ? [self.clipSummary[@"frameCount"] integerValue]
        : (NSInteger)MAX(0.0, self.frameSlider.maxValue + 1.0);
    double maxSourceSeconds = (frameRate > 0.0 && frameCount > 0)
        ? ((double)frameCount / frameRate)
        : 0.0;
    if (!SKIPClipSourceSecondsAtPlayhead(item,
                                         context,
                                         playhead,
                                         maxSourceSeconds,
                                         &playheadSeconds,
                                         &clipStartSeconds,
                                         &clipEndSeconds,
                                         &sourceSeconds)) {
        return [snapshot copy];
    }

    snapshot[@"playheadSeconds"] = @(playheadSeconds);
    snapshot[@"clipStartSeconds"] = @(clipStartSeconds);
    snapshot[@"clipEndSeconds"] = @(clipEndSeconds);
    snapshot[@"sourceSeconds"] = @(sourceSeconds);

    if (frameRate <= 0.0 || frameCount <= 0) {
        return [snapshot copy];
    }

    NSInteger frameIndex = (NSInteger)llround(MAX(0.0, sourceSeconds) * frameRate);
    frameIndex = MIN(MAX(frameIndex, 0), frameCount - 1);
    snapshot[@"frameIndex"] = @(frameIndex);
    snapshot[@"active"] = @(matchesLoadedClip);
    return [snapshot copy];
}

- (BOOL)syncFrameIndexToTimelinePlayheadAndReturnChange:(BOOL *)outChanged error:(NSError **)error {
    if (outChanged) *outChanged = NO;
    self.lastTimelineSyncSnapshot = [self timelineSyncSnapshot];

    BOOL active = [self.lastTimelineSyncSnapshot[@"active"] boolValue];
    if (!active) return NO;

    NSInteger syncedFrameIndex = [self.lastTimelineSyncSnapshot[@"frameIndex"] integerValue];
    NSInteger currentFrameIndex = [self currentFrameIndex];
    if (syncedFrameIndex == currentFrameIndex) return YES;

    [self setFrameIndexValue:syncedFrameIndex];
    if (outChanged) *outChanged = YES;
    if (error) *error = nil;
    return YES;
}

- (void)timelineSyncTimerFired:(NSTimer *)timer {
    (void)timer;
    if (self.selectedPath.length == 0) return;

    BOOL changed = NO;
    [self syncFrameIndexToTimelinePlayheadAndReturnChange:&changed error:nil];
    if (!changed) return;

    NSError *error = nil;
    BOOL ok = [self requestPreviewRenderInteractive:NO error:&error];
    [self setMessage:ok ? @"" : error.localizedDescription];
}

- (void)updateTimelineSyncTimer {
    BOOL shouldRun = self.selectedPath.length > 0 && (self.isVisible || self.isViewerVisible);
    if (shouldRun) {
        if (!self.timelineSyncTimer) {
            self.timelineSyncTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 15.0)
                                                                     target:self
                                                                   selector:@selector(timelineSyncTimerFired:)
                                                                   userInfo:nil
                                                                    repeats:YES];
            self.timelineSyncTimer.tolerance = 0.02;
        }
    } else if (self.timelineSyncTimer) {
        [self.timelineSyncTimer invalidate];
        self.timelineSyncTimer = nil;
    }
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

- (void)refreshUIState {
    NSDictionary *immersive = [self.clipSummary[@"immersive"] isKindOfClass:[NSDictionary class]] ? self.clipSummary[@"immersive"] : nil;
    NSString *projection = SKIPStringOrEmpty(immersive[@"opticalProjectionKind"]);
    NSString *cameraType = SKIPStringOrEmpty(self.clipSummary[@"cameraType"]);
    if (self.selectedPath.length > 0) {
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%@  %@x%@  %@ fps",
                                        self.selectedPath.lastPathComponent,
                                        self.clipSummary[@"width"] ?: @"?",
                                        self.clipSummary[@"height"] ?: @"?",
                                        self.clipSummary[@"frameRate"] ?: @"?"];
    } else {
        self.statusLabel.stringValue = @"No immersive BRAW loaded";
    }
    self.infoLabel.stringValue = self.selectedPath.length > 0
        ? [NSString stringWithFormat:@"%@  projection=%@  hero=%@",
           cameraType.length > 0 ? cameraType : @"BRAW",
           projection.length > 0 ? projection : @"unknown",
           SKIPStringOrEmpty(immersive[@"heroEye"]).length > 0 ? immersive[@"heroEye"] : @"right"]
        : @"Load a selected immersive BRAW clip or paste a clip path.";
    self.yawValueLabel.stringValue = [NSString stringWithFormat:@"%.0f°", self.yawSlider.doubleValue];
    self.pitchValueLabel.stringValue = [NSString stringWithFormat:@"%.0f°", self.pitchSlider.doubleValue];
    self.fovValueLabel.stringValue = [NSString stringWithFormat:@"%.0f°", self.fovSlider.doubleValue];
}

- (void)setMessage:(NSString *)message {
    self.messageLabel.stringValue = message ?: @"";
}

- (void)loadSelectedClicked:(id)sender {
    NSString *path = SKIPResolveFirstPathFromSelection();
    if (path.length == 0) {
        [self setMessage:@"No immersive BRAW clip is currently selected"];
        return;
    }
    [self setMessage:@"Loading selected immersive BRAW clip..."];
    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
    [self loadClipAtPathAsync:path completion:^(BOOL ok, NSError *error) {
        SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf setMessage:ok ? @"Loaded selected immersive BRAW clip. Click Refresh Preview to decode a frame."
                                 : (error.localizedDescription ?: @"Failed to load immersive BRAW clip.")];
    }];
}

- (void)loadPathClicked:(id)sender {
    NSString *path = self.pathField.stringValue ?: @"";
    if (path.length == 0) {
        [self setMessage:@"Paste a .braw path first."];
        return;
    }
    [self setMessage:@"Loading immersive BRAW path..."];
    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
    [self loadClipAtPathAsync:path completion:^(BOOL ok, NSError *error) {
        SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf setMessage:ok ? @"Loaded immersive BRAW path. Click Refresh Preview to decode a frame."
                                 : (error.localizedDescription ?: @"Failed to load immersive BRAW path.")];
    }];
}

- (void)optionChanged:(id)sender {
    NSError *error = nil;
    BOOL ok = [self requestPreviewRenderInteractive:NO error:&error];
    [self setMessage:ok ? @"" : error.localizedDescription];
}

- (void)scaleChanged:(id)sender {
    [self invalidateDecodeCache];
    [self optionChanged:sender];
}

- (void)frameSliderChanged:(id)sender {
    self.frameField.integerValue = (NSInteger)llround(self.frameSlider.doubleValue);
    [self invalidateDecodeCache];
    [self optionChanged:sender];
}

- (void)frameFieldCommitted:(id)sender {
    [self setFrameIndexValue:self.frameField.integerValue];
    [self invalidateDecodeCache];
    [self optionChanged:sender];
}

- (void)viewportChanged:(id)sender {
    if (self.suppressViewportRefresh) return;
    NSError *error = nil;
    BOOL ok = [self requestPreviewRenderInteractive:YES error:&error];
    [self setMessage:ok ? @"" : error.localizedDescription];
}

- (void)refreshClicked:(id)sender {
    [self invalidateDecodeCache];
    NSError *error = nil;
    BOOL ok = [self refreshPreviewWithError:&error];
    [self setMessage:ok ? @"Refreshing preview..." : error.localizedDescription];
}

- (void)sendToVisionProClicked:(id)sender {
    NSError *error = nil;
    BOOL ok = [self sendCurrentFrameToVisionPro:&error];
    [self setMessage:ok ? @"Current frame pushed to Vision Pro runtime." : error.localizedDescription];
}

@end
