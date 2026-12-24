//
//  SpliceKitLiveCamPanelUI.m
//  Builds the LiveCam window, preview, transport, and control groups.
//

#import "SpliceKitLiveCamInternal.h"

@implementation SpliceKitLiveCamPanel (PanelUI)

- (NSTextField *)sectionTitleWithText:(NSString *)text {
    NSTextField *label = [NSTextField labelWithString:text ?: @""];
    label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    label.textColor = [NSColor secondaryLabelColor];
    return label;
}

- (NSView *)labeledRowWithLabel:(NSString *)label control:(NSView *)control {
    NSTextField *title = [NSTextField labelWithString:label ?: @""];
    title.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    title.textColor = [NSColor colorWithWhite:0.88 alpha:0.95];
    title.alignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;

    control.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *row = [NSStackView stackViewWithViews:@[title, control]];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.orientation = NSUserInterfaceLayoutOrientationVertical;
    row.spacing = 4.0;
    row.alignment = NSLayoutAttributeCenterX;
    row.distribution = NSStackViewDistributionGravityAreas;
    row.detachesHiddenViews = YES;
    return row;
}

- (NSView *)sliderRowWithLabel:(NSString *)label slider:(NSSlider *)slider {
    slider.translatesAutoresizingMaskIntoConstraints = NO;
    [slider.heightAnchor constraintEqualToConstant:20.0].active = YES;
    return [self labeledRowWithLabel:label control:slider];
}

- (NSView *)centeredViewRow:(NSView *)view {
    NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.centerXAnchor constraintEqualToAnchor:row.centerXAnchor],
        [view.topAnchor constraintEqualToAnchor:row.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
        [view.leadingAnchor constraintGreaterThanOrEqualToAnchor:row.leadingAnchor],
        [view.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
    ]];
    return row;
}

- (NSView *)pairedCenteredRowsWithFirstLabel:(NSString *)firstLabel
                                     firstControl:(NSView *)firstControl
                                        secondLabel:(NSString *)secondLabel
                                      secondControl:(NSView *)secondControl {
    NSView *firstRow = [self labeledRowWithLabel:firstLabel control:firstControl];
    NSView *secondRow = [self labeledRowWithLabel:secondLabel control:secondControl];
    NSStackView *row = [NSStackView stackViewWithViews:@[firstRow, secondRow]];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 12.0;
    row.distribution = NSStackViewDistributionFillEqually;
    row.alignment = NSLayoutAttributeCenterY;
    row.detachesHiddenViews = YES;
    return row;
}

- (NSSlider *)configuredSliderWithValue:(double)value
                               minValue:(double)minValue
                               maxValue:(double)maxValue {
    NSSlider *slider = [[NSSlider alloc] initWithFrame:NSZeroRect];
    slider.minValue = minValue;
    slider.maxValue = maxValue;
    slider.doubleValue = value;
    slider.target = self;
    slider.action = @selector(adjustmentSliderChanged:);
    return slider;
}

- (NSView *)sectionCardWithTitle:(NSString *)title
                            rows:(NSArray<NSView *> *)rows
                       titleColor:(NSColor *)titleColor {
    NSView *card = [[NSView alloc] initWithFrame:NSZeroRect];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.wantsLayer = YES;
    card.layer.cornerRadius = 10.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.08] CGColor];
    card.layer.backgroundColor = [[NSColor colorWithCalibratedWhite:0.15 alpha:0.97] CGColor];

    // Uppercase small-caps title, kerned, muted color. Matches the FCP
    // Inspector / modern Apple pro-app style and drops the colored tints
    // the old design used for each section.
    NSTextField *titleLabel = [NSTextField labelWithString:@""];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.alignment = NSTextAlignmentCenter;
    NSString *upper = [(title ?: @"") uppercaseString];
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.alignment = NSTextAlignmentCenter;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:upper];
    [attr addAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
        NSKernAttributeName: @(1.2),
        NSParagraphStyleAttributeName: paragraph,
    } range:NSMakeRange(0, attr.length)];
    titleLabel.attributedStringValue = attr;
    (void)titleColor; // intentionally ignored — consistent uppercase label color

    NSStackView *stack = [NSStackView stackViewWithViews:rows ?: @[]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.spacing = 5.0;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.detachesHiddenViews = YES;

    [card addSubview:titleLabel];
    [card addSubview:stack];

    // Stack's bottom uses `lessThanOrEqual` so when the card is forced to a
    // height larger than its natural content (e.g. the parent NSStackView
    // equalizes all 4 cards to the tallest one), the inner content stays
    // packed at the top and the extra space sits at the bottom of the card.
    // Without this, NSStackView's default gravity distribution spreads the
    // rows apart to fill the card, which is what made Camera sit at the
    // top and Resolution/Frame Rate/Quality drift to the bottom.
    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:8.0],
        [titleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8.0],
        [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:8.0],

        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:8.0],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8.0],
        [stack.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:8.0],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:card.bottomAnchor constant:-8.0],
    ]];

    return card;
}

- (NSTextField *)wrappingInfoLabelWithText:(NSString *)text {
    NSTextField *label = [NSTextField wrappingLabelWithString:text ?: @""];
    label.font = [NSFont systemFontOfSize:12];
    label.textColor = [NSColor colorWithWhite:0.77 alpha:0.95];
    label.maximumNumberOfLines = 3;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (void)setupPanelIfNeeded {
    if (self.panel) return;

    NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
    NSRect frame = NSMakeRect(NSMidX(screenFrame) - 390.0,
                              NSMidY(screenFrame) - 410.0,
                              780.0,
                              820.0);
    self.panel = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:(NSWindowStyleMaskTitled |
                                                       NSWindowStyleMaskClosable |
                                                       NSWindowStyleMaskUtilityWindow)
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"LiveCam";
    self.panel.floatingPanel = YES;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.hidesOnDeactivate = NO;
    self.panel.releasedWhenClosed = NO;
    self.panel.minSize = NSMakeSize(760.0, 560.0);
    self.panel.contentMinSize = NSMakeSize(760.0, 560.0);
    // Cap the max height at what fits on this display rather than a fixed
    // 940pt — on a MacBook's visible area the old cap would run the panel
    // off-screen the moment Advanced Controls were opened.
    CGFloat maxPanelHeight = MAX(640.0, screenFrame.size.height - 40.0);
    self.panel.maxSize = NSMakeSize(920.0, maxPanelHeight);
    self.panel.contentMaxSize = NSMakeSize(920.0, maxPanelHeight);
    self.panel.styleMask |= NSWindowStyleMaskResizable;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorCanJoinAllSpaces;
    self.panel.delegate = self;

    NSView *background = [[NSView alloc] initWithFrame:self.panel.contentView.bounds];
    background.translatesAutoresizingMaskIntoConstraints = NO;
    background.wantsLayer = YES;
    background.layer.backgroundColor = [[NSColor colorWithCalibratedWhite:0.11 alpha:0.985] CGColor];
    [self.panel.contentView addSubview:background];

    NSImageView *titleIconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    titleIconView.translatesAutoresizingMaskIntoConstraints = NO;
    titleIconView.imageScaling = NSImageScaleProportionallyDown;
    titleIconView.image = [NSImage imageWithSystemSymbolName:@"camera.fill"
                                    accessibilityDescription:@"LiveCam"];
    if (titleIconView.image) {
        titleIconView.contentTintColor = [NSColor colorWithWhite:0.92 alpha:0.96];
    }

    NSTextField *titleLabel = [NSTextField labelWithString:@"LiveCam"];
    titleLabel.font = [NSFont systemFontOfSize:24 weight:NSFontWeightBold];
    titleLabel.textColor = [NSColor labelColor];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    self.presetLabel = [NSTextField labelWithString:@""];
    self.presetLabel.hidden = YES;

    self.sessionLabel = [NSTextField labelWithString:@"Ready"];
    self.sessionLabel.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
    self.sessionLabel.textColor = [NSColor colorWithWhite:0.84 alpha:0.88];
    self.sessionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.sessionLabel.alignment = NSTextAlignmentRight;
    self.sessionLabel.maximumNumberOfLines = 1;

    self.permissionButton = [NSButton buttonWithTitle:@"Allow Camera…"
                                               target:self
                                               action:@selector(permissionButtonClicked:)];
    self.permissionButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.permissionButton.bezelStyle = NSBezelStyleRounded;
    self.permissionButton.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    self.permissionButton.hidden = YES;

    NSStackView *titleCluster = [NSStackView stackViewWithViews:@[titleIconView, titleLabel]];
    titleCluster.translatesAutoresizingMaskIntoConstraints = NO;
    titleCluster.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    titleCluster.spacing = 8.0;
    titleCluster.alignment = NSLayoutAttributeCenterY;
    titleCluster.detachesHiddenViews = YES;

    NSView *header = [[NSView alloc] initWithFrame:NSZeroRect];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:titleCluster];
    [header addSubview:self.permissionButton];
    [header addSubview:self.sessionLabel];

    NSView *previewContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    previewContainer.translatesAutoresizingMaskIntoConstraints = NO;
    previewContainer.wantsLayer = YES;
    previewContainer.layer.backgroundColor = [[NSColor blackColor] CGColor];
    previewContainer.layer.cornerRadius = 16.0;
    previewContainer.layer.borderWidth = 1.0;
    previewContainer.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.08] CGColor];
    previewContainer.layer.masksToBounds = YES;

    self.previewView = [[MTKView alloc] initWithFrame:NSZeroRect device:self.renderer.metalDevice];
    self.previewView.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewView.enableSetNeedsDisplay = YES;
    self.previewView.paused = YES;
    self.previewView.delegate = self;
    self.previewView.clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    self.previewView.framebufferOnly = NO;
    self.previewView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    [previewContainer addSubview:self.previewView];

    self.statusLabel = [self wrappingInfoLabelWithText:@"Preview will start after camera permission is granted."];
    self.statusLabel.font = [NSFont systemFontOfSize:12];
    self.statusLabel.textColor = [NSColor colorWithWhite:0.76 alpha:0.96];
    self.statusLabel.maximumNumberOfLines = 1;
    self.statusLabel.alignment = NSTextAlignmentCenter;

    // contentHost was the old wrapper view; the scroll view now owns layout.
    // Declaration kept out of the tree below.

    self.lookCategoryPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.lookCategoryPopup.target = self;
    self.lookCategoryPopup.action = @selector(lookCategoryChanged:);

    self.lookPresetPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.lookPresetPopup.target = self;
    self.lookPresetPopup.action = @selector(lookPresetChanged:);

    self.lookDescriptionLabel = [self wrappingInfoLabelWithText:@"Natural camera image with no stylized treatment."];
    self.lookDescriptionLabel.textColor = [NSColor secondaryLabelColor];
    self.lookDescriptionLabel.alignment = NSTextAlignmentCenter;

    self.timestampOverlayCheckbox = [NSButton checkboxWithTitle:@"Date/Time Stamp"
                                                           target:self
                                                           action:@selector(timestampOverlayChanged:)];
    self.timestampOverlayCheckbox.controlSize = NSControlSizeSmall;

    self.backgroundModePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.backgroundModePopup addItemWithTitle:@"None"];
    self.backgroundModePopup.lastItem.representedObject = @"none";
    [self.backgroundModePopup addItemWithTitle:@"Blur"];
    self.backgroundModePopup.lastItem.representedObject = @"blur";
    [self.backgroundModePopup addItemWithTitle:@"Green Screen"];
    self.backgroundModePopup.lastItem.representedObject = @"greenScreen";
    self.backgroundModePopup.target = self;
    self.backgroundModePopup.action = @selector(backgroundModeChanged:);

    self.backgroundColorPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.backgroundColorPopup addItemWithTitle:@"Green"];
    self.backgroundColorPopup.lastItem.representedObject = @"green";
    [self.backgroundColorPopup addItemWithTitle:@"Blue"];
    self.backgroundColorPopup.lastItem.representedObject = @"blue";
    [self.backgroundColorPopup addItemWithTitle:@"Transparent"];
    self.backgroundColorPopup.lastItem.representedObject = @"transparent";
    self.backgroundColorPopup.target = self;
    self.backgroundColorPopup.action = @selector(configurationChanged:);

    self.backgroundEdgeSlider = [self configuredSliderWithValue:0.25 minValue:0.0 maxValue:1.0];
    // Defaults are tuned to clean up the typical Vision overcut without manual tweaking.
    self.backgroundRefinementSlider = [self configuredSliderWithValue:0.0 minValue:-1.0 maxValue:1.0];
    self.backgroundChokeSlider = [self configuredSliderWithValue:0.20 minValue:-1.0 maxValue:1.0];
    self.backgroundSpillSlider = [self configuredSliderWithValue:0.55 minValue:0.0 maxValue:1.0];
    self.backgroundWrapSlider = [self configuredSliderWithValue:0.0 minValue:0.0 maxValue:1.0];

    self.backgroundQualityPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.backgroundQualityPopup addItemWithTitle:@"Fast"];
    self.backgroundQualityPopup.lastItem.representedObject = @"fast";
    [self.backgroundQualityPopup addItemWithTitle:@"Balanced"];
    self.backgroundQualityPopup.lastItem.representedObject = @"balanced";
    [self.backgroundQualityPopup addItemWithTitle:@"Accurate"];
    self.backgroundQualityPopup.lastItem.representedObject = @"accurate";
    self.backgroundQualityPopup.target = self;
    self.backgroundQualityPopup.action = @selector(backgroundQualityChanged:);
    self.backgroundInfoLabel = [self wrappingInfoLabelWithText:@"Choose a background treatment for the live camera feed."];
    self.backgroundStatusLabel = [self wrappingInfoLabelWithText:@""];
    self.backgroundStatusLabel.textColor = [NSColor tertiaryLabelColor];
    self.backgroundStatusLabel.maximumNumberOfLines = 2;
    self.backgroundStatusLabel.alignment = NSTextAlignmentCenter;
    self.openVideoEffectsButton = [NSButton buttonWithTitle:@"Open Video Effects"
                                                     target:self
                                                     action:@selector(openVideoEffects:)];
    self.openVideoEffectsButton.bezelStyle = NSBezelStyleRounded;
    self.openVideoEffectsButton.toolTip = @"Opens the macOS Video Effects menu for Portrait blur, Center Stage, and Studio Light.";

    self.cameraPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.cameraPopup.target = self;
    self.cameraPopup.action = @selector(deviceSelectionChanged:);

    self.microphonePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.microphonePopup.target = self;
    self.microphonePopup.action = @selector(deviceSelectionChanged:);

    self.resolutionPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.resolutionPopup addItemWithTitle:@"1280x720"];
    self.resolutionPopup.lastItem.representedObject = @"1280x720";
    [self.resolutionPopup addItemWithTitle:@"1920x1080"];
    self.resolutionPopup.lastItem.representedObject = @"1920x1080";
    [self.resolutionPopup addItemWithTitle:@"640x480"];
    self.resolutionPopup.lastItem.representedObject = @"640x480";
    self.resolutionPopup.target = self;
    self.resolutionPopup.action = @selector(configurationChanged:);

    self.frameRatePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    for (NSNumber *fps in @[@24, @30, @60]) {
        [self.frameRatePopup addItemWithTitle:[NSString stringWithFormat:@"%@ fps", fps]];
        self.frameRatePopup.lastItem.representedObject = fps;
    }
    self.frameRatePopup.target = self;
    self.frameRatePopup.action = @selector(configurationChanged:);

    self.qualityPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.qualityPopup addItemWithTitle:@"Fast H.264"];
    self.qualityPopup.lastItem.representedObject = @"fast";
    [self.qualityPopup addItemWithTitle:@"Balanced H.264"];
    self.qualityPopup.lastItem.representedObject = @"balanced";
    [self.qualityPopup addItemWithTitle:@"High H.264"];
    self.qualityPopup.lastItem.representedObject = @"high";
    self.qualityPopup.target = self;
    self.qualityPopup.action = @selector(configurationChanged:);

    self.mirrorCheckbox = [NSButton checkboxWithTitle:@"Mirror preview"
                                               target:self
                                               action:@selector(configurationChanged:)];
    self.muteCheckbox = [NSButton checkboxWithTitle:@"Mute audio"
                                             target:self
                                             action:@selector(configurationChanged:)];

    self.audioMeter = [[SpliceKitLiveCamAudioMeterView alloc] initWithFrame:NSZeroRect];
    [self.audioMeter.heightAnchor constraintEqualToConstant:46.0].active = YES;

    self.destinationControl = [[NSSegmentedControl alloc] initWithFrame:NSZeroRect];
    self.destinationControl.segmentCount = 2;
    [self.destinationControl setLabel:@"Library" forSegment:0];
    [self.destinationControl setLabel:@"Timeline" forSegment:1];
    self.destinationControl.trackingMode = NSSegmentSwitchTrackingSelectOne;
    self.destinationControl.target = self;
    self.destinationControl.action = @selector(destinationChanged:);
    self.destinationControl.selectedSegment = 0;

    self.timelinePlacementPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.timelinePlacementPopup addItemWithTitle:@"Append"];
    [self.timelinePlacementPopup addItemWithTitle:@"At Playhead"];
    [self.timelinePlacementPopup addItemWithTitle:@"Connected Above"];
    self.timelinePlacementPopup.target = self;
    self.timelinePlacementPopup.action = @selector(configurationChanged:);
    self.destinationHintLabel = [self wrappingInfoLabelWithText:@"Fallback: Library if placement fails."];
    self.destinationHintLabel.textColor = [NSColor tertiaryLabelColor];
    self.destinationHintLabel.alignment = NSTextAlignmentCenter;

    self.clipNameField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.clipNameField.placeholderString = @"Optional clip name";
    self.clipNameField.delegate = self;

    self.eventNameField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.eventNameField.placeholderString = @"Current Event";
    self.eventNameField.delegate = self;
    self.nameHintLabel = [self wrappingInfoLabelWithText:@"Auto name: LiveCam_YYYYMMDD_HHMMSS"];
    self.nameHintLabel.textColor = [NSColor tertiaryLabelColor];

    self.intensitySlider = [self configuredSliderWithValue:self.adjustments.intensity minValue:0.0 maxValue:1.5];
    self.exposureSlider = [self configuredSliderWithValue:self.adjustments.exposure minValue:-1.0 maxValue:1.0];
    self.contrastSlider = [self configuredSliderWithValue:self.adjustments.contrast minValue:0.5 maxValue:1.8];
    self.saturationSlider = [self configuredSliderWithValue:self.adjustments.saturation minValue:0.0 maxValue:2.0];
    self.temperatureSlider = [self configuredSliderWithValue:self.adjustments.temperature minValue:-1.0 maxValue:1.0];
    self.sharpnessSlider = [self configuredSliderWithValue:self.adjustments.sharpness minValue:0.0 maxValue:1.5];
    self.glowSlider = [self configuredSliderWithValue:self.adjustments.glow minValue:0.0 maxValue:1.5];

    self.recordButton = [NSButton buttonWithTitle:@"Record"
                                           target:self
                                           action:@selector(recordClicked:)];
    self.recordButton.bezelStyle = NSBezelStyleRounded;
    self.recordButton.bezelColor = [NSColor systemRedColor];
    self.recordButton.contentTintColor = [NSColor whiteColor];
    self.recordButton.font = [NSFont systemFontOfSize:13 weight:NSFontWeightBold];

    self.stopButton = [NSButton buttonWithTitle:@"Stop"
                                         target:self
                                         action:@selector(stopClicked:)];
    self.stopButton.bezelStyle = NSBezelStyleRounded;
    self.stopButton.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    self.stopButton.enabled = NO;

    self.elapsedLabel = [NSTextField labelWithString:@"00:00:00"];
    self.elapsedLabel.font = [NSFont monospacedDigitSystemFontOfSize:16 weight:NSFontWeightSemibold];
    self.elapsedLabel.textColor = [NSColor labelColor];

    NSStackView *recordButtons = [NSStackView stackViewWithViews:@[self.recordButton, self.stopButton]];
    recordButtons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    recordButtons.spacing = 10.0;
    recordButtons.alignment = NSLayoutAttributeCenterY;

    NSStackView *transportCluster = [NSStackView stackViewWithViews:@[
        self.elapsedLabel,
        recordButtons,
    ]];
    transportCluster.translatesAutoresizingMaskIntoConstraints = NO;
    transportCluster.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    transportCluster.alignment = NSLayoutAttributeCenterY;
    transportCluster.spacing = 14.0;
    transportCluster.detachesHiddenViews = YES;

    NSView *transportRow = [[NSView alloc] initWithFrame:NSZeroRect];
    transportRow.translatesAutoresizingMaskIntoConstraints = NO;
    [transportRow addSubview:transportCluster];

    // Four-card layout matching the reference design:
    //   Video | Audio | Look | Extras
    // Each card sizes to its own content height (no more equal-height
    // constraint), so sparse cards don't inherit the Extras card's green-
    // screen slider stack.

    NSArray<NSView *> *videoRows = @[
        [self labeledRowWithLabel:@"Camera" control:self.cameraPopup],
        [self labeledRowWithLabel:@"Resolution" control:self.resolutionPopup],
        [self labeledRowWithLabel:@"Frame Rate" control:self.frameRatePopup],
        [self labeledRowWithLabel:@"Quality" control:self.qualityPopup],
    ];

    NSArray<NSView *> *audioRows = @[
        [self labeledRowWithLabel:@"Microphone" control:self.microphonePopup],
        [self centeredViewRow:self.audioMeter],
    ];

    NSArray<NSView *> *lookRows = @[
        [self labeledRowWithLabel:@"Category" control:self.lookCategoryPopup],
        [self labeledRowWithLabel:@"Preset" control:self.lookPresetPopup],
        [self centeredViewRow:self.lookDescriptionLabel],
        [self centeredViewRow:self.timestampOverlayCheckbox],
    ];

    // Green-screen-specific keying rows. These used to live inside the Extras
    // card, but that made Extras balloon to ~15 rows in green-screen mode
    // while Video/Audio/Look had 2–4 rows each, breaking the 4-card row's
    // uniform-grid look. Now they live at the bottom of the Advanced section
    // and their visibility is toggled by refreshBackgroundUI.
    self.backgroundColorRow = [self labeledRowWithLabel:@"Color" control:self.backgroundColorPopup];
    self.backgroundEdgeRow = [self sliderRowWithLabel:@"Edge Softness" slider:self.backgroundEdgeSlider];
    NSView *backgroundRefinementRow = [self sliderRowWithLabel:@"Refinement" slider:self.backgroundRefinementSlider];
    NSView *backgroundChokeRow = [self sliderRowWithLabel:@"Choke" slider:self.backgroundChokeSlider];
    NSView *backgroundSpillRow = [self sliderRowWithLabel:@"Spill" slider:self.backgroundSpillSlider];
    NSView *backgroundWrapRow = [self sliderRowWithLabel:@"Light Wrap" slider:self.backgroundWrapSlider];
    NSView *backgroundQualityRow = [self labeledRowWithLabel:@"Quality" control:self.backgroundQualityPopup];

    self.timelinePlacementRow = [self labeledRowWithLabel:@"Placement" control:self.timelinePlacementPopup];

    // Thin divider separating Background-group controls from Destination-
    // group controls inside the Extras card.
    NSBox *extrasDivider = [[NSBox alloc] initWithFrame:NSZeroRect];
    extrasDivider.boxType = NSBoxCustom;
    extrasDivider.borderWidth = 0;
    extrasDivider.fillColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.08];
    extrasDivider.translatesAutoresizingMaskIntoConstraints = NO;
    [extrasDivider.heightAnchor constraintEqualToConstant:1.0].active = YES;

    NSArray<NSView *> *extrasRows = @[
        [self labeledRowWithLabel:@"Background" control:self.backgroundModePopup],
        [self centeredViewRow:self.backgroundStatusLabel],
        [self centeredViewRow:self.openVideoEffectsButton],
        extrasDivider,
        [self labeledRowWithLabel:@"Record To" control:self.destinationControl],
        self.timelinePlacementRow,
        [self centeredViewRow:self.destinationHintLabel],
    ];

    // --- Advanced section: sub-sections with uniform-width horizontal grids
    //
    // Instead of one tall vertical stack, Advanced is broken into logical
    // sub-sections (Metadata, Options, Image Adjustments, Keying), and the
    // sliders inside each sub-section are laid out in a 3-column horizontal
    // row where every column gets the same width via distribution=FillEqually.
    // That gives every slider the same on-screen width regardless of which
    // row it lives in.

    NSView *(^blankCell)(void) = ^NSView * {
        NSView *v = [[NSView alloc] initWithFrame:NSZeroRect];
        v.translatesAutoresizingMaskIntoConstraints = NO;
        return v;
    };

    NSStackView *(^rowOf)(NSArray<NSView *> *) = ^NSStackView *(NSArray<NSView *> *views) {
        NSStackView *row = [NSStackView stackViewWithViews:views];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.alignment = NSLayoutAttributeTop;
        row.spacing = 14.0;
        row.distribution = NSStackViewDistributionFillEqually;
        row.detachesHiddenViews = YES;
        return row;
    };

    NSTextField *(^subsectionHeader)(NSString *) = ^NSTextField *(NSString *text) {
        NSTextField *label = [NSTextField labelWithString:@""];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        NSString *upper = [(text ?: @"") uppercaseString];
        NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:upper];
        [attr addAttributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
            NSKernAttributeName: @(1.2),
        } range:NSMakeRange(0, attr.length)];
        label.attributedStringValue = attr;
        return label;
    };

    // Metadata: Clip Name | Event
    NSStackView *metadataRow = rowOf(@[
        [self labeledRowWithLabel:@"Clip Name" control:self.clipNameField],
        [self labeledRowWithLabel:@"Event" control:self.eventNameField],
    ]);

    // Options: Mirror preview | Mute audio
    NSStackView *optionsRow = rowOf(@[self.mirrorCheckbox, self.muteCheckbox]);

    // Image Adjustments — 3 columns × 3 rows (7 sliders + 2 blank cells).
    NSStackView *adjustRow1 = rowOf(@[
        [self sliderRowWithLabel:@"Intensity" slider:self.intensitySlider],
        [self sliderRowWithLabel:@"Exposure" slider:self.exposureSlider],
        [self sliderRowWithLabel:@"Contrast" slider:self.contrastSlider],
    ]);
    NSStackView *adjustRow2 = rowOf(@[
        [self sliderRowWithLabel:@"Saturation" slider:self.saturationSlider],
        [self sliderRowWithLabel:@"Warmth" slider:self.temperatureSlider],
        [self sliderRowWithLabel:@"Sharpness" slider:self.sharpnessSlider],
    ]);
    NSStackView *adjustRow3 = rowOf(@[
        [self sliderRowWithLabel:@"Glow" slider:self.glowSlider],
        blankCell(),
        blankCell(),
    ]);

    // Green Screen Keying sub-section. Whole group toggled by refreshBackgroundUI
    // via the enclosing NSStackView's hidden state.
    NSStackView *keyingRow1 = rowOf(@[
        self.backgroundColorRow,
        backgroundQualityRow,
        blankCell(),
    ]);
    NSStackView *keyingRow2 = rowOf(@[
        self.backgroundEdgeRow,
        backgroundRefinementRow,
        backgroundChokeRow,
    ]);
    NSStackView *keyingRow3 = rowOf(@[
        backgroundSpillRow,
        backgroundWrapRow,
        blankCell(),
    ]);

    NSStackView *keyingGroup = [NSStackView stackViewWithViews:@[
        subsectionHeader(@"Green Screen Keying"),
        keyingRow1, keyingRow2, keyingRow3,
    ]];
    keyingGroup.translatesAutoresizingMaskIntoConstraints = NO;
    keyingGroup.orientation = NSUserInterfaceLayoutOrientationVertical;
    keyingGroup.alignment = NSLayoutAttributeLeading;
    keyingGroup.spacing = 8.0;
    keyingGroup.detachesHiddenViews = YES;
    self.advancedKeyingGroup = keyingGroup;

    NSStackView *advancedLeftColumn = [NSStackView stackViewWithViews:@[
        subsectionHeader(@"Clip"),
        metadataRow,
        optionsRow,
        subsectionHeader(@"Image Adjustments"),
        adjustRow1,
        adjustRow2,
        adjustRow3,
    ]];
    advancedLeftColumn.translatesAutoresizingMaskIntoConstraints = NO;
    advancedLeftColumn.orientation = NSUserInterfaceLayoutOrientationVertical;
    advancedLeftColumn.spacing = 8.0;
    advancedLeftColumn.alignment = NSLayoutAttributeLeading;
    advancedLeftColumn.detachesHiddenViews = YES;

    NSStackView *advancedColumns = [NSStackView stackViewWithViews:@[
        advancedLeftColumn,
        keyingGroup,
    ]];
    advancedColumns.translatesAutoresizingMaskIntoConstraints = NO;
    advancedColumns.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    advancedColumns.spacing = 20.0;
    advancedColumns.alignment = NSLayoutAttributeTop;
    advancedColumns.distribution = NSStackViewDistributionFillEqually;
    advancedColumns.detachesHiddenViews = YES;
    self.advancedContainer = advancedColumns;

    self.advancedToggleButton = [NSButton buttonWithTitle:@"Show Advanced Controls"
                                                   target:self
                                                   action:@selector(toggleAdvancedControls:)];
    self.advancedToggleButton.bezelStyle = NSBezelStyleRounded;
    self.advancedToggleButton.controlSize = NSControlSizeSmall;

    NSView *videoSection = [self sectionCardWithTitle:@"Video"
                                                 rows:videoRows
                                           titleColor:nil];
    NSView *audioSection = [self sectionCardWithTitle:@"Audio"
                                                 rows:audioRows
                                           titleColor:nil];
    NSView *lookSection = [self sectionCardWithTitle:@"Look"
                                                rows:lookRows
                                          titleColor:nil];
    NSView *extrasSection = [self sectionCardWithTitle:@"Extras"
                                                  rows:extrasRows
                                            titleColor:nil];
    self.advancedSectionCard = [self sectionCardWithTitle:@"Advanced"
                                                     rows:@[self.advancedContainer]
                                                titleColor:[NSColor secondaryLabelColor]];
    self.advancedSectionCard.hidden = !self.advancedVisible;
    [self.advancedContainer.widthAnchor constraintEqualToAnchor:self.advancedSectionCard.widthAnchor constant:-32.0].active = YES;

    NSView *advancedToggleRow = [[NSView alloc] initWithFrame:NSZeroRect];
    advancedToggleRow.translatesAutoresizingMaskIntoConstraints = NO;
    [advancedToggleRow addSubview:self.advancedToggleButton];

    // Drop the "Previewing with…" status line out of the layout — it reads
    // as noise. Keep the label alive (other code paths call updateStatus:
    // on it) but hide it and leave it out of the view hierarchy.
    self.statusLabel.hidden = YES;

    NSStackView *previewStack = [NSStackView stackViewWithViews:@[
        previewContainer,
        transportRow,
    ]];
    previewStack.translatesAutoresizingMaskIntoConstraints = NO;
    previewStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    previewStack.spacing = 10.0;
    previewStack.alignment = NSLayoutAttributeWidth;
    previewStack.detachesHiddenViews = YES;

    // Four settings cards in a single row, all equal width and equal height
    // (matching the tallest card). Inner content is packed at the top of
    // each card so shorter cards show a clean empty space at the bottom,
    // like the reference mock. This is what gives the grid its cohesive
    // "Apple pro-app" look.
    NSStackView *controlsGrid = [NSStackView stackViewWithViews:@[
        videoSection, audioSection, lookSection, extrasSection,
    ]];
    controlsGrid.translatesAutoresizingMaskIntoConstraints = NO;
    controlsGrid.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    controlsGrid.spacing = 12.0;
    controlsGrid.alignment = NSLayoutAttributeHeight;
    controlsGrid.distribution = NSStackViewDistributionFillEqually;
    controlsGrid.detachesHiddenViews = YES;

    // The whole content below the header lives inside an NSScrollView so
    // the preview + settings + Advanced controls scroll together when they
    // don't fit on-screen. User can open Advanced and just keep scrolling.
    NSStackView *contentStack = [NSStackView stackViewWithViews:@[
        previewStack,
        controlsGrid,
        self.advancedSectionCard,
        advancedToggleRow,
    ]];
    contentStack.translatesAutoresizingMaskIntoConstraints = NO;
    contentStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    contentStack.spacing = 12.0;
    contentStack.alignment = NSLayoutAttributeWidth;
    contentStack.detachesHiddenViews = YES;
    contentStack.edgeInsets = NSEdgeInsetsMake(0, 18, 16, 18);

    // Flipped wrapper so scrolling starts from the top of the content.
    SpliceKitLiveCamFlippedView *scrollDocView = [[SpliceKitLiveCamFlippedView alloc] initWithFrame:NSZeroRect];
    scrollDocView.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollDocView addSubview:contentStack];

    NSScrollView *scrollView = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.hasVerticalScroller = YES;
    scrollView.autohidesScrollers = YES;
    scrollView.drawsBackground = NO;
    scrollView.borderType = NSNoBorder;
    scrollView.documentView = scrollDocView;

    // Legacy ivar — some debug paths and refreshAdvancedUI still reference
    // it; point it at the doc view so the pointer stays valid.
    self.mainColumn = scrollDocView;

    [background addSubview:header];
    [background addSubview:scrollView];

    [NSLayoutConstraint activateConstraints:@[
        [background.leadingAnchor constraintEqualToAnchor:self.panel.contentView.leadingAnchor],
        [background.trailingAnchor constraintEqualToAnchor:self.panel.contentView.trailingAnchor],
        [background.topAnchor constraintEqualToAnchor:self.panel.contentView.topAnchor],
        [background.bottomAnchor constraintEqualToAnchor:self.panel.contentView.bottomAnchor],

        [header.leadingAnchor constraintEqualToAnchor:background.leadingAnchor constant:18.0],
        [header.trailingAnchor constraintEqualToAnchor:background.trailingAnchor constant:-18.0],
        [header.topAnchor constraintEqualToAnchor:background.topAnchor constant:16.0],
        [header.heightAnchor constraintEqualToConstant:48.0],

        [titleCluster.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [titleCluster.topAnchor constraintEqualToAnchor:header.topAnchor],
        [titleIconView.widthAnchor constraintEqualToConstant:16.0],
        [titleIconView.heightAnchor constraintEqualToConstant:16.0],
        [self.sessionLabel.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [self.sessionLabel.centerYAnchor constraintEqualToAnchor:titleCluster.centerYAnchor],
        [self.sessionLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleCluster.trailingAnchor constant:24.0],

        [self.permissionButton.centerYAnchor constraintEqualToAnchor:self.sessionLabel.centerYAnchor],
        [self.permissionButton.trailingAnchor constraintEqualToAnchor:self.sessionLabel.leadingAnchor constant:-8.0],
        [self.permissionButton.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleCluster.trailingAnchor constant:16.0],

        // Scroll view fills the rest of the panel.
        [scrollView.leadingAnchor constraintEqualToAnchor:background.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:background.trailingAnchor],
        [scrollView.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:6.0],
        [scrollView.bottomAnchor constraintEqualToAnchor:background.bottomAnchor],

        // Document view matches the scroll view width so content never
        // scrolls horizontally — only vertically as needed.
        [scrollDocView.leadingAnchor constraintEqualToAnchor:scrollView.contentView.leadingAnchor],
        [scrollDocView.trailingAnchor constraintEqualToAnchor:scrollView.contentView.trailingAnchor],
        [scrollDocView.topAnchor constraintEqualToAnchor:scrollView.contentView.topAnchor],
        [scrollDocView.widthAnchor constraintEqualToAnchor:scrollView.contentView.widthAnchor],

        [contentStack.leadingAnchor constraintEqualToAnchor:scrollDocView.leadingAnchor],
        [contentStack.trailingAnchor constraintEqualToAnchor:scrollDocView.trailingAnchor],
        [contentStack.topAnchor constraintEqualToAnchor:scrollDocView.topAnchor],
        [contentStack.bottomAnchor constraintEqualToAnchor:scrollDocView.bottomAnchor],

        [previewContainer.heightAnchor constraintEqualToAnchor:previewContainer.widthAnchor multiplier:(9.0 / 16.0)],

        [self.previewView.leadingAnchor constraintEqualToAnchor:previewContainer.leadingAnchor],
        [self.previewView.trailingAnchor constraintEqualToAnchor:previewContainer.trailingAnchor],
        [self.previewView.topAnchor constraintEqualToAnchor:previewContainer.topAnchor],
        [self.previewView.bottomAnchor constraintEqualToAnchor:previewContainer.bottomAnchor],

        [transportCluster.centerXAnchor constraintEqualToAnchor:transportRow.centerXAnchor],
        [transportCluster.topAnchor constraintEqualToAnchor:transportRow.topAnchor],
        [transportCluster.bottomAnchor constraintEqualToAnchor:transportRow.bottomAnchor],

        [self.advancedToggleButton.trailingAnchor constraintEqualToAnchor:advancedToggleRow.trailingAnchor],
        [self.advancedToggleButton.topAnchor constraintEqualToAnchor:advancedToggleRow.topAnchor],
        [self.advancedToggleButton.bottomAnchor constraintEqualToAnchor:advancedToggleRow.bottomAnchor],

        // Preview, status line, and transport row each fill the content
        // width — without these they'd hug their intrinsic sizes and
        // collapse into a small cluster at the top-left of the scroll view.
        [previewContainer.widthAnchor constraintEqualToAnchor:self.mainColumn.widthAnchor constant:-36.0],
        [transportRow.widthAnchor constraintEqualToAnchor:self.mainColumn.widthAnchor constant:-36.0],

        // Four-card row and the Advanced section also fill the content width.
        [controlsGrid.widthAnchor constraintEqualToAnchor:self.mainColumn.widthAnchor constant:-36.0],
        [self.advancedSectionCard.widthAnchor constraintEqualToAnchor:self.mainColumn.widthAnchor constant:-36.0],

        // Each of the four settings cards has a small minimum so they
        // don't squash into unreadable slivers on narrow panels.
        [videoSection.widthAnchor constraintGreaterThanOrEqualToConstant:150.0],
        [audioSection.widthAnchor constraintGreaterThanOrEqualToConstant:150.0],
        [lookSection.widthAnchor constraintGreaterThanOrEqualToConstant:150.0],
        [extrasSection.widthAnchor constraintGreaterThanOrEqualToConstant:150.0],
    ]];

    [self buildPresetButtons];
    [self restoreSavedControlSelections];
    [self refreshDestinationUI];
    [self refreshBackgroundUI];
    [self refreshAdvancedUI];
    [self refreshNameHint];
    [self updateControlsForState];
}

@end
