//
//  SpliceKitImmersivePreviewPanelControls.mm
//  Builds the immersive preview window, updates its controls, and handles user input.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

@implementation SpliceKitImmersivePreviewPanel (ImmersivePreviewControls)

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
    NSString *path = SpliceKit_copyTimelineClipPathNearPlayhead();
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
