//
//  SpliceKitLiveCamPanelUI.m
//  Builds the LiveCam window, preview, transport, and panel layout.
//

#import "SpliceKitLiveCamInternal.h"

typedef struct {
    NSView *background;
    NSImageView *titleIconView;
    NSStackView *titleCluster;
    NSView *header;
    NSView *previewContainer;
    NSStackView *transportCluster;
    NSView *transportRow;
    SpliceKitLiveCamPanelCards cards;
} SpliceKitLiveCamPanelLayout;

@implementation SpliceKitLiveCamPanel (PanelUI)

- (void)setupPanelIfNeeded {
    if (self.panel) return;

    SpliceKitLiveCamPanelLayout layout = {0};
    layout.background = [self buildPanelWindow];
    [self buildPanelHeader:&layout];
    layout.previewContainer = [self buildPanelPreview];
    [self configurePanelLookControls];
    [self configurePanelBackgroundControls];
    [self configurePanelCaptureControls];
    [self configurePanelAdvancedOptionsControls];
    [self configurePanelAudioMeterControls];
    [self configurePanelDestinationControls];
    [self configurePanelMetadataControls];
    [self configurePanelImageAdjustmentsControls];
    [self buildPanelTransport:&layout];
    [self buildPanelCards:&layout.cards];
    [self installPanelLayout:&layout];

    [self buildPresetButtons];
    [self restoreSavedControlSelections];
    [self refreshDestinationUI];
    [self refreshBackgroundUI];
    [self refreshAdvancedUI];
    [self refreshNameHint];
    [self updateControlsForState];
}

- (NSView *)buildPanelWindow {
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
    return background;
}

- (void)buildPanelHeader:(SpliceKitLiveCamPanelLayout *)layout {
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
    layout->titleIconView = titleIconView;
    layout->titleCluster = titleCluster;
    layout->header = header;
}

- (NSView *)buildPanelPreview {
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
    return previewContainer;
}

- (void)buildPanelTransport:(SpliceKitLiveCamPanelLayout *)layout {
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
    layout->transportCluster = transportCluster;
    layout->transportRow = transportRow;
}

- (void)installPanelLayout:(const SpliceKitLiveCamPanelLayout *)layout {
    NSView *background = layout->background;
    NSImageView *titleIconView = layout->titleIconView;
    NSStackView *titleCluster = layout->titleCluster;
    NSView *header = layout->header;
    NSView *previewContainer = layout->previewContainer;
    NSStackView *transportCluster = layout->transportCluster;
    NSView *transportRow = layout->transportRow;
    NSView *videoSection = layout->cards.videoSection;
    NSView *audioSection = layout->cards.audioSection;
    NSView *lookSection = layout->cards.lookSection;
    NSView *extrasSection = layout->cards.extrasSection;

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
}

@end
