//
//  SpliceKitCommandPalettePanel.m
//  Builds the floating panel and updates its search chrome, status, and engine selector.
//

#import "SpliceKitCommandPaletteInternal.h"

static NSView *FCPCreateGlassContainerView(NSRect frame, NSVisualEffectMaterial fallbackMaterial, CGFloat cornerRadius) {
    Class glassClass = NSClassFromString(@"NSGlassContainerView");
    NSView *view = nil;
    if (glassClass && [glassClass isSubclassOfClass:[NSView class]]) {
        view = [[glassClass alloc] initWithFrame:frame];
    } else {
        NSVisualEffectView *effectView = [[NSVisualEffectView alloc] initWithFrame:frame];
        effectView.material = fallbackMaterial;
        effectView.state = NSVisualEffectStateActive;
        effectView.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        view = effectView;
    }

    view.wantsLayer = YES;
    view.layer.cornerRadius = cornerRadius;
    view.layer.masksToBounds = YES;

    SEL cornerRadiusSelector = NSSelectorFromString(@"_setMaterialCornerRadius:");
    if ([view respondsToSelector:cornerRadiusSelector]) {
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(view, cornerRadiusSelector, cornerRadius);
    }

    return view;
}

@implementation SpliceKitCommandPalette (Panel)

#pragma mark - Panel UI
//
// Builds the floating panel lazily on first show. The panel uses a
// vibrancy background (NSVisualEffectMaterialMenu) to match macOS system
// panels, with a rounded-corner mask for that modern look.
//
- (void)buildPanelIfNeeded {
    if (self.panel) return;

    CGFloat width = 820;
    CGFloat height = 430;
    NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
    CGFloat x = NSMidX(screenFrame) - width / 2;
    CGFloat y = NSMidY(screenFrame) + 36;
    NSRect frame = NSMakeRect(x, y, width, height);

    SpliceKitCommandPalettePanel *panel = [[SpliceKitCommandPalettePanel alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskFullSizeContentView)
        backing:NSBackingStoreBuffered defer:NO];
    panel.title = @"SpliceKit Command Palette";
    panel.opaque = NO;
    panel.movableByWindowBackground = YES;
    panel.level = NSFloatingWindowLevel;
    panel.floatingPanel = YES;
    panel.becomesKeyOnlyIfNeeded = NO;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    panel.hasShadow = YES;
    panel.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace |
                               NSWindowCollectionBehaviorTransient |
                               NSWindowCollectionBehaviorFullScreenAuxiliary;
    panel.delegate = self;
    panel.minSize = NSMakeSize(720, 360);
    panel.maxSize = NSMakeSize(920, 720);
    panel.backgroundColor = [NSColor clearColor];
    panel.animationBehavior = NSWindowAnimationBehaviorUtilityWindow;
    panel.contentView.wantsLayer = YES;
    panel.contentView.layer.backgroundColor = NSColor.clearColor.CGColor;

    NSView *bg = FCPCreateGlassContainerView(panel.contentView.bounds, NSVisualEffectMaterialHUDWindow, 30.0);
    bg.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    bg.layer.borderWidth = 1.0;
    bg.layer.borderColor = FCPPaletteColor(1.0, 1.0, 1.0, 0.10).CGColor;
    bg.layer.backgroundColor = FCPPaletteColor(0.02, 0.03, 0.06, 0.075).CGColor;
    bg.layer.shadowColor = NSColor.blackColor.CGColor;
    bg.layer.shadowOpacity = 0.14;
    bg.layer.shadowRadius = 24.0;
    bg.layer.shadowOffset = CGSizeMake(0.0, -6.0);
    [panel.contentView addSubview:bg];
    self.backgroundView = bg;

    CAGradientLayer *shellTint = [CAGradientLayer layer];
    shellTint.frame = bg.bounds;
    shellTint.colors = @[
        (__bridge id)FCPPaletteColor(0.20, 0.24, 0.40, 0.085).CGColor,
        (__bridge id)FCPPaletteColor(0.10, 0.12, 0.20, 0.048).CGColor,
        (__bridge id)FCPPaletteColor(0.05, 0.06, 0.10, 0.024).CGColor
    ];
    shellTint.startPoint = CGPointMake(0.0, 1.0);
    shellTint.endPoint = CGPointMake(1.0, 0.0);
    shellTint.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [bg.layer addSublayer:shellTint];
    self.shellTintLayer = shellTint;

    NSView *searchChrome = FCPCreateGlassContainerView(NSZeroRect, NSVisualEffectMaterialMenu, 24.0);
    searchChrome.layer.borderWidth = 1.0;
    searchChrome.layer.borderColor = FCPPaletteColor(1.0, 1.0, 1.0, 0.12).CGColor;
    searchChrome.layer.backgroundColor = FCPPaletteColor(0.10, 0.12, 0.22, 0.075).CGColor;
    searchChrome.layer.shadowColor = NSColor.blackColor.CGColor;
    searchChrome.layer.shadowOpacity = 0.08;
    searchChrome.layer.shadowRadius = 14.0;
    searchChrome.layer.shadowOffset = CGSizeMake(0.0, -8.0);
    searchChrome.translatesAutoresizingMaskIntoConstraints = NO;
    [bg addSubview:searchChrome];
    self.searchChromeView = searchChrome;

    CAGradientLayer *searchBody = [CAGradientLayer layer];
    searchBody.frame = CGRectMake(0.0, 0.0, width - 36.0, 58.0);
    searchBody.colors = @[
        (__bridge id)FCPPaletteColor(0.26, 0.31, 0.54, 0.10).CGColor,
        (__bridge id)FCPPaletteColor(0.15, 0.18, 0.31, 0.055).CGColor,
        (__bridge id)FCPPaletteColor(0.09, 0.11, 0.18, 0.028).CGColor
    ];
    searchBody.startPoint = CGPointMake(0.0, 1.0);
    searchBody.endPoint = CGPointMake(1.0, 0.0);
    searchBody.cornerRadius = 24.0;
    searchBody.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [searchChrome.layer insertSublayer:searchBody atIndex:0];
    self.searchBodyLayer = searchBody;

    CAGradientLayer *searchGloss = [CAGradientLayer layer];
    searchGloss.frame = CGRectMake(1.0, 1.0, width - 38.0, 24.0);
    searchGloss.colors = @[
        (__bridge id)FCPPaletteColor(1.0, 1.0, 1.0, 0.18).CGColor,
        (__bridge id)FCPPaletteColor(0.84, 0.90, 1.0, 0.06).CGColor,
        (__bridge id)FCPPaletteColor(1.0, 1.0, 1.0, 0.0).CGColor
    ];
    searchGloss.startPoint = CGPointMake(0.0, 1.0);
    searchGloss.endPoint = CGPointMake(1.0, 0.0);
    searchGloss.cornerRadius = 22.0;
    searchGloss.autoresizingMask = kCALayerWidthSizable;
    [searchChrome.layer addSublayer:searchGloss];
    self.searchGlossLayer = searchGloss;

    CABasicAnimation *glossDrift = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    glossDrift.fromValue = @(-18.0);
    glossDrift.toValue = @(28.0);
    glossDrift.duration = 5.8;
    glossDrift.autoreverses = YES;
    glossDrift.repeatCount = HUGE_VALF;
    glossDrift.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [searchGloss addAnimation:glossDrift forKey:@"glossDrift"];

    CAGradientLayer *searchEdge = [CAGradientLayer layer];
    searchEdge.frame = CGRectMake(0.0, 0.0, width - 36.0, 58.0);
    searchEdge.colors = @[
        (__bridge id)FCPPaletteColor(0.74, 0.82, 1.0, 0.12).CGColor,
        (__bridge id)FCPPaletteColor(1.0, 1.0, 1.0, 0.02).CGColor,
        (__bridge id)FCPPaletteColor(0.42, 0.52, 0.96, 0.06).CGColor
    ];
    searchEdge.startPoint = CGPointMake(0.0, 0.5);
    searchEdge.endPoint = CGPointMake(1.0, 0.5);
    searchEdge.cornerRadius = 24.0;
    searchEdge.borderWidth = 1.0;
    searchEdge.borderColor = FCPPaletteColor(1.0, 1.0, 1.0, 0.10).CGColor;
    searchEdge.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [searchChrome.layer addSublayer:searchEdge];
    self.searchEdgeLayer = searchEdge;

    SpliceKitSiriOrbView *orbView = [[SpliceKitSiriOrbView alloc] initWithFrame:NSZeroRect];
    orbView.translatesAutoresizingMaskIntoConstraints = NO;
    [searchChrome addSubview:orbView];
    self.orbView = orbView;

    SpliceKitCommandSearchField *searchField = [[SpliceKitCommandSearchField alloc] initWithFrame:NSZeroRect];
    searchField.placeholderAttributedString = [[NSAttributedString alloc] initWithString:@"Ask SpliceKit or type a command"
                                                                              attributes:@{
        NSForegroundColorAttributeName: FCPPaletteColor(0.92, 0.95, 1.0, 0.42),
        NSFontAttributeName: [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold]
    }];
    searchField.font = [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold];
    searchField.textColor = FCPPaletteColor(0.97, 0.98, 1.0, 0.95);
    searchField.bordered = NO;
    searchField.focusRingType = NSFocusRingTypeNone;
    searchField.drawsBackground = NO;
    searchField.translatesAutoresizingMaskIntoConstraints = NO;
    searchField.delegate = self;
    [searchChrome addSubview:searchField];
    self.searchField = searchField;

    NSButton *dictationButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"mic.fill"
                                                                          accessibilityDescription:@"Voice dictation"]
                                                   target:self
                                                   action:@selector(toggleDictation:)];
    dictationButton.bordered = NO;
    dictationButton.buttonType = NSButtonTypeMomentaryPushIn;
    dictationButton.translatesAutoresizingMaskIntoConstraints = NO;
    dictationButton.contentTintColor = FCPPaletteColor(0.96, 0.97, 1.0, 0.68);
    dictationButton.wantsLayer = YES;
    dictationButton.layer.cornerRadius = 18.0;
    dictationButton.layer.masksToBounds = YES;
    dictationButton.layer.backgroundColor = FCPPaletteColor(1.0, 1.0, 1.0, 0.03).CGColor;
    dictationButton.layer.borderWidth = 1.0;
    dictationButton.layer.borderColor = FCPPaletteColor(1.0, 1.0, 1.0, 0.12).CGColor;
    dictationButton.toolTip = @"Start Siri-style voice dictation";
    [searchChrome addSubview:dictationButton];
    self.dictationButton = dictationButton;

    NSView *heroStage = [[NSView alloc] initWithFrame:NSZeroRect];
    heroStage.translatesAutoresizingMaskIntoConstraints = NO;
    heroStage.wantsLayer = YES;
    heroStage.layer.backgroundColor = NSColor.clearColor.CGColor;
    [bg addSubview:heroStage];
    self.heroStageView = heroStage;
    NSLayoutConstraint *heroStageHeightConstraint = [heroStage.heightAnchor constraintEqualToConstant:60.0];
    self.heroStageHeightConstraint = heroStageHeightConstraint;

    NSStackView *suggestionStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    suggestionStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    suggestionStack.alignment = NSLayoutAttributeCenterY;
    suggestionStack.distribution = NSStackViewDistributionFillEqually;
    suggestionStack.spacing = 12.0;
    suggestionStack.translatesAutoresizingMaskIntoConstraints = NO;
    suggestionStack.hidden = YES;
    suggestionStack.alphaValue = 0.0;
    [heroStage addSubview:suggestionStack];
    self.heroSuggestionStackView = suggestionStack;

    SpliceKitLatencyPillView *latencyPill = [[SpliceKitLatencyPillView alloc] initWithFrame:NSZeroRect];
    latencyPill.hidden = YES;
    latencyPill.alphaValue = 0.0;
    [heroStage addSubview:latencyPill];
    self.heroLatencyPillView = latencyPill;

    SpliceKitResultPlatterView *resultPlatter = [[SpliceKitResultPlatterView alloc] initWithFrame:NSZeroRect];
    resultPlatter.hidden = YES;
    resultPlatter.alphaValue = 0.0;
    [heroStage addSubview:resultPlatter];
    self.heroResultPlatterView = resultPlatter;

    NSStackView *continuerStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    continuerStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    continuerStack.alignment = NSLayoutAttributeCenterY;
    continuerStack.distribution = NSStackViewDistributionFillEqually;
    continuerStack.spacing = 12.0;
    continuerStack.translatesAutoresizingMaskIntoConstraints = NO;
    continuerStack.hidden = YES;
    continuerStack.alphaValue = 0.0;
    [heroStage addSubview:continuerStack];
    self.heroContinuerStackView = continuerStack;

    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"main"];
    column.resizingMask = NSTableColumnAutoresizingMask;

    NSTableView *tableView = [[NSTableView alloc] initWithFrame:NSZeroRect];
    [tableView addTableColumn:column];
    tableView.headerView = nil;
    tableView.rowHeight = 62.0;
    tableView.intercellSpacing = NSMakeSize(0.0, 0.0);
    tableView.backgroundColor = [NSColor clearColor];
    tableView.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    tableView.allowsMultipleSelection = NO;
    tableView.allowsEmptySelection = NO;
    tableView.usesAlternatingRowBackgroundColors = NO;
    tableView.delegate = self;
    tableView.dataSource = self;
    tableView.doubleAction = @selector(executeSelectedCommand:);
    tableView.target = self;

    // Context menu for right-click favorites
    NSMenu *contextMenu = [[NSMenu alloc] initWithTitle:@""];
    contextMenu.delegate = self;
    tableView.menu = contextMenu;

    self.tableView = tableView;
    searchField.targetTableView = tableView;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.documentView = tableView;
    scroll.hasVerticalScroller = YES;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    scroll.drawsBackground = NO;
    scroll.wantsLayer = YES;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [bg addSubview:scroll];
    self.scrollView = scroll;

    NSTextField *statusLabel = [NSTextField labelWithString:@""];
    statusLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    statusLabel.textColor = FCPPaletteColor(0.88, 0.92, 0.99, 0.56);
    statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    statusLabel.alignment = NSTextAlignmentLeft;
    [bg addSubview:statusLabel];
    self.statusLabel = statusLabel;

    NSPopUpButton *aiPopup = [[NSPopUpButton alloc] init];
    aiPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [aiPopup addItemsWithTitles:@[@"Apple Intelligence", @"Gemma 4", @"Apple Intelligence+"]];
    aiPopup.target = self;
    aiPopup.action = @selector(aiEngineChanged:);
    aiPopup.font = [NSFont systemFontOfSize:10];
    aiPopup.controlSize = NSControlSizeMini;
    aiPopup.bordered = NO;
    [aiPopup setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [aiPopup selectItemAtIndex:(NSInteger)self.aiEngine];
    [bg addSubview:aiPopup];
    self.aiEnginePopup = aiPopup;

    [NSLayoutConstraint activateConstraints:@[
        [searchChrome.topAnchor constraintEqualToAnchor:bg.topAnchor constant:18.0],
        [searchChrome.leadingAnchor constraintEqualToAnchor:bg.leadingAnchor constant:18.0],
        [searchChrome.trailingAnchor constraintEqualToAnchor:bg.trailingAnchor constant:-18.0],
        [searchChrome.heightAnchor constraintEqualToConstant:58.0],

        [orbView.leadingAnchor constraintEqualToAnchor:searchChrome.leadingAnchor constant:14.0],
        [orbView.centerYAnchor constraintEqualToAnchor:searchChrome.centerYAnchor],
        [orbView.widthAnchor constraintEqualToConstant:28.0],
        [orbView.heightAnchor constraintEqualToConstant:28.0],

        [dictationButton.trailingAnchor constraintEqualToAnchor:searchChrome.trailingAnchor constant:-14.0],
        [dictationButton.centerYAnchor constraintEqualToAnchor:searchChrome.centerYAnchor],
        [dictationButton.widthAnchor constraintEqualToConstant:36.0],
        [dictationButton.heightAnchor constraintEqualToConstant:36.0],

        [searchField.leadingAnchor constraintEqualToAnchor:orbView.trailingAnchor constant:20.0],
        [searchField.trailingAnchor constraintEqualToAnchor:dictationButton.leadingAnchor constant:-12.0],
        [searchField.topAnchor constraintEqualToAnchor:searchChrome.topAnchor constant:12.0],
        [searchField.bottomAnchor constraintEqualToAnchor:searchChrome.bottomAnchor constant:-6.0],

        [heroStage.topAnchor constraintEqualToAnchor:searchChrome.bottomAnchor constant:8.0],
        [heroStage.leadingAnchor constraintEqualToAnchor:bg.leadingAnchor constant:18.0],
        [heroStage.trailingAnchor constraintEqualToAnchor:bg.trailingAnchor constant:-18.0],
        heroStageHeightConstraint,

        [suggestionStack.leadingAnchor constraintEqualToAnchor:heroStage.leadingAnchor],
        [suggestionStack.trailingAnchor constraintEqualToAnchor:heroStage.trailingAnchor],
        [suggestionStack.topAnchor constraintEqualToAnchor:heroStage.topAnchor constant:4.0],
        [suggestionStack.heightAnchor constraintEqualToConstant:52.0],

        [latencyPill.centerXAnchor constraintEqualToAnchor:heroStage.centerXAnchor],
        [latencyPill.centerYAnchor constraintEqualToAnchor:heroStage.centerYAnchor],
        [latencyPill.widthAnchor constraintLessThanOrEqualToConstant:360.0],
        [latencyPill.widthAnchor constraintGreaterThanOrEqualToConstant:180.0],
        [latencyPill.heightAnchor constraintEqualToConstant:44.0],

        [resultPlatter.leadingAnchor constraintEqualToAnchor:heroStage.leadingAnchor],
        [resultPlatter.trailingAnchor constraintEqualToAnchor:heroStage.trailingAnchor],
        [resultPlatter.topAnchor constraintEqualToAnchor:heroStage.topAnchor constant:2.0],
        [resultPlatter.heightAnchor constraintEqualToConstant:88.0],

        [continuerStack.leadingAnchor constraintEqualToAnchor:heroStage.leadingAnchor],
        [continuerStack.trailingAnchor constraintEqualToAnchor:heroStage.trailingAnchor],
        [continuerStack.topAnchor constraintEqualToAnchor:resultPlatter.bottomAnchor constant:10.0],
        [continuerStack.heightAnchor constraintEqualToConstant:44.0],

        [scroll.topAnchor constraintEqualToAnchor:heroStage.bottomAnchor constant:8.0],
        [scroll.leadingAnchor constraintEqualToAnchor:bg.leadingAnchor constant:6.0],
        [scroll.trailingAnchor constraintEqualToAnchor:bg.trailingAnchor constant:-6.0],
        [scroll.bottomAnchor constraintEqualToAnchor:statusLabel.topAnchor constant:-10.0],

        [statusLabel.leadingAnchor constraintEqualToAnchor:bg.leadingAnchor constant:22.0],
        [statusLabel.trailingAnchor constraintEqualToAnchor:aiPopup.leadingAnchor constant:-8.0],
        [statusLabel.bottomAnchor constraintEqualToAnchor:bg.bottomAnchor constant:-14.0],
        [statusLabel.heightAnchor constraintEqualToConstant:18.0],

        [aiPopup.trailingAnchor constraintEqualToAnchor:bg.trailingAnchor constant:-18.0],
        [aiPopup.centerYAnchor constraintEqualToAnchor:statusLabel.centerYAnchor],
    ]];

    self.panel = panel;
    [self updateStatusLabel];
    [self updatePaletteChromeAnimated:NO];
}

- (void)updateStatusLabel {
    NSUInteger count = self.filteredCommands.count;
    NSString *text = [NSString stringWithFormat:@"%lu command%@ ready  |  Return executes  |  Tab asks AI",
                      (unsigned long)count, count == 1 ? @"" : @"s"];
    if (self.dictationActive) {
        text = @"Listening... Speak naturally to search or ask SpliceKit.";
    } else if (self.aiLoading) {
        if ((self.aiEngine == SpliceKitAIEngineGemma4 || self.aiEngine == SpliceKitAIEngineAppleAgentic)
            && self.gemmaCurrentTask.length > 0) {
            text = self.gemmaCurrentTask;
        } else if (self.aiEngine == SpliceKitAIEngineGemma4) {
            text = @"Asking Gemma 4...";
        } else if (self.aiEngine == SpliceKitAIEngineAppleAgentic) {
            text = @"Asking Apple Intelligence+...";
        } else {
            text = @"Asking Apple Intelligence...";
        }
    } else if (self.aiError) {
        text = [NSString stringWithFormat:@"AI: %@", self.aiError];
    } else if (self.aiResults.count > 0) {
        // Check if this is a Gemma summary result
        if (self.aiResults.count == 1 && [self.aiResults[0][@"type"] isEqualToString:@"gemma_summary"]) {
            text = self.aiResults[0][@"summary"] ?: @"Done.";
        } else {
            text = [NSString stringWithFormat:@"AI suggested %lu action%@ | Return to execute",
                    (unsigned long)self.aiResults.count, self.aiResults.count == 1 ? @"" : @"s"];
        }
    } else if (self.searchField.stringValue.length == 0 && !self.inBrowseMode) {
        text = @"Return executes  |  Tab asks AI  |  Mic starts dictation";
    }
    self.statusLabel.stringValue = text;
    [self updatePaletteChromeAnimated:YES];
}

- (void)updatePaletteChromeAnimated:(BOOL)animated {
    if (!self.searchChromeView || !self.dictationButton) return;

    NSColor *border = self.dictationActive
        ? FCPPaletteColor(0.58, 0.80, 1.0, 0.34)
        : (self.aiLoading ? FCPPaletteColor(0.69, 0.73, 1.0, 0.24) : FCPPaletteColor(1.0, 1.0, 1.0, 0.18));
    NSColor *background = self.dictationActive
        ? FCPPaletteColor(0.20, 0.25, 0.40, 0.12)
        : FCPPaletteColor(0.10, 0.12, 0.22, 0.065);

    self.searchChromeView.layer.borderColor = border.CGColor;
    self.searchChromeView.layer.backgroundColor = background.CGColor;
    self.searchChromeView.layer.shadowOpacity = self.dictationActive ? 0.20 : (self.aiLoading ? 0.16 : 0.12);

    NSArray *bodyColors = self.dictationActive
        ? @[
            (__bridge id)FCPPaletteColor(0.28, 0.37, 0.62, 0.14).CGColor,
            (__bridge id)FCPPaletteColor(0.16, 0.22, 0.40, 0.075).CGColor,
            (__bridge id)FCPPaletteColor(0.10, 0.13, 0.24, 0.04).CGColor
        ]
        : (self.aiLoading
            ? @[
                (__bridge id)FCPPaletteColor(0.34, 0.34, 0.60, 0.12).CGColor,
                (__bridge id)FCPPaletteColor(0.18, 0.18, 0.34, 0.065).CGColor,
                (__bridge id)FCPPaletteColor(0.10, 0.10, 0.18, 0.032).CGColor
            ]
            : @[
                (__bridge id)FCPPaletteColor(0.26, 0.31, 0.54, 0.10).CGColor,
                (__bridge id)FCPPaletteColor(0.15, 0.18, 0.31, 0.055).CGColor,
                (__bridge id)FCPPaletteColor(0.09, 0.11, 0.18, 0.028).CGColor
            ]);
    self.searchBodyLayer.colors = bodyColors;
    self.searchEdgeLayer.borderColor = border.CGColor;
    self.searchGlossLayer.opacity = self.dictationActive ? 0.78 : (self.aiLoading ? 0.68 : 0.56);
    self.shellTintLayer.opacity = self.dictationActive ? 0.45 : 0.28;

    NSString *symbolName = self.dictationActive ? @"stop.fill" : @"mic.fill";
    self.dictationButton.image = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:@"Voice dictation"];
    self.dictationButton.contentTintColor = self.dictationActive
        ? FCPPaletteColor(0.96, 0.98, 1.0, 0.96)
        : FCPPaletteColor(0.96, 0.97, 1.0, 0.68);
    self.dictationButton.layer.backgroundColor = self.dictationActive
        ? FCPPaletteColor(0.42, 0.61, 0.98, 0.20).CGColor
        : FCPPaletteColor(1.0, 1.0, 1.0, 0.03).CGColor;
    self.dictationButton.layer.borderColor = self.dictationActive
        ? FCPPaletteColor(0.70, 0.84, 1.0, 0.30).CGColor
        : FCPPaletteColor(1.0, 1.0, 1.0, 0.12).CGColor;

    if (self.dictationActive && ![self.dictationButton.layer animationForKey:@"pulse"]) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        pulse.fromValue = @1.0;
        pulse.toValue = @1.08;
        pulse.autoreverses = YES;
        pulse.repeatCount = HUGE_VALF;
        pulse.duration = 0.85;
        pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.dictationButton.layer addAnimation:pulse forKey:@"pulse"];
    } else if (!self.dictationActive) {
        [self.dictationButton.layer removeAnimationForKey:@"pulse"];
    }
}

- (void)aiEngineChanged:(id)sender {
    NSInteger idx = self.aiEnginePopup.indexOfSelectedItem;
    self.aiEngine = (SpliceKitAIEngine)idx;
    [[NSUserDefaults standardUserDefaults] setInteger:self.aiEngine forKey:@"SpliceKitAIEngine"];
    [self updateStatusLabel];
}

@end
