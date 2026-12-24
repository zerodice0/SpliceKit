//
//  SpliceKitLogPanel.m
//  Hosts the floating in-app log viewer with source and filter controls and interaction tracing.
//

#import "SpliceKitLogPanelInternal.h"

static NSString * const kSKLogPanelIncludeSpliceKitKey = @"SpliceKitLogPanelIncludeSpliceKit";
static NSString * const kSKLogPanelIncludeUnifiedKey = @"SpliceKitLogPanelIncludeUnified";
static NSString * const kSKLogPanelIncludeInteractionKey = @"SpliceKitLogPanelIncludeInteraction";
static NSString * const kSKLogPanelUnifiedModeKey = @"SpliceKitLogPanelUnifiedMode";
static NSString * const kSKLogPanelFilterTextKey = @"SpliceKitLogPanelFilterText";
static NSString * const kSKLogPanelFilterScopeKey = @"SpliceKitLogPanelFilterScope";
static NSString * const kSKLogPanelRepeatLimitKey = @"SpliceKitLogPanelRepeatLimit";

static NSButton *SpliceKitLogPanel_makeCheckbox(NSString *title, id target, SEL action) {
    NSButton *button = [NSButton buttonWithTitle:title target:target action:action];
    button.buttonType = NSButtonTypeSwitch;
    button.bezelStyle = NSBezelStyleRegularSquare;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

@implementation SpliceKitLogPanel

+ (instancetype)sharedPanel {
    static SpliceKitLogPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;

    self.unifiedLines = [NSMutableArray array];
    self.interactionLines = [NSMutableArray array];
    [self installActionTracingIfNeeded];

    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationWillTerminateNotification
        object:nil
        queue:nil
        usingBlock:^(__unused NSNotification *note) {
            [self.pollTimer invalidate];
            self.pollTimer = nil;
            [self stopUnifiedLogStream];
            [self stopInteractionTrace];
            [self.panel orderOut:nil];
        }];
    return self;
}

- (BOOL)isVisible {
    return self.panel && self.panel.isVisible;
}

- (void)togglePanel {
    if (self.isVisible) [self hidePanel];
    else [self showPanel];
}

- (void)showPanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self showPanel]; });
        return;
    }

    [self setupPanelIfNeeded];
    [self loadControlStateFromDefaults];
    [self startPolling];
    [self rebuildDisplayedContent];
    [self startUnifiedLogStream];
    [self startInteractionTrace];
    [self.panel makeKeyAndOrderFront:nil];
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self hidePanel]; });
        return;
    }

    [self stopPolling];
    [self stopUnifiedLogStream];
    [self stopInteractionTrace];
    [self.panel orderOut:nil];
}

- (BOOL)includeSpliceKitLogs {
    id raw = [[NSUserDefaults standardUserDefaults] objectForKey:kSKLogPanelIncludeSpliceKitKey];
    return raw == nil ? YES : [raw boolValue];
}

- (BOOL)includeUnifiedLogs {
    id raw = [[NSUserDefaults standardUserDefaults] objectForKey:kSKLogPanelIncludeUnifiedKey];
    return raw == nil ? YES : [raw boolValue];
}

- (BOOL)includeInteractionLogs {
    id raw = [[NSUserDefaults standardUserDefaults] objectForKey:kSKLogPanelIncludeInteractionKey];
    return raw == nil ? YES : [raw boolValue];
}

- (SKLogPanelUnifiedMode)unifiedMode {
    id rawValue = [[NSUserDefaults standardUserDefaults] objectForKey:kSKLogPanelUnifiedModeKey];
    if (!rawValue) return SKLogPanelUnifiedModeBalanced;
    NSInteger raw = [rawValue integerValue];
    if (raw < SKLogPanelUnifiedModeImportant || raw > SKLogPanelUnifiedModeErrors) {
        return SKLogPanelUnifiedModeBalanced;
    }
    return (SKLogPanelUnifiedMode)raw;
}

- (SKLogPanelFilterScope)filterScope {
    id rawValue = [[NSUserDefaults standardUserDefaults] objectForKey:kSKLogPanelFilterScopeKey];
    if (!rawValue) return SKLogPanelFilterScopeAll;
    NSInteger raw = [rawValue integerValue];
    if (raw < SKLogPanelFilterScopeAll || raw > SKLogPanelFilterScopeInteractions) {
        return SKLogPanelFilterScopeAll;
    }
    return (SKLogPanelFilterScope)raw;
}

- (NSString *)filterText {
    NSString *raw = [[NSUserDefaults standardUserDefaults] stringForKey:kSKLogPanelFilterTextKey] ?: @"";
    return [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

- (BOOL)repeatLimitEnabled {
    id raw = [[NSUserDefaults standardUserDefaults] objectForKey:kSKLogPanelRepeatLimitKey];
    return raw == nil ? YES : [raw boolValue];
}

- (NSString *)filterScopeTitle {
    switch (self.filterScope) {
        case SKLogPanelFilterScopeAll: return @"All";
        case SKLogPanelFilterScopeProblems: return @"Problems";
        case SKLogPanelFilterScopeSpliceKit: return @"SpliceKit";
        case SKLogPanelFilterScopeUnified: return @"Unified";
        case SKLogPanelFilterScopeInteractions: return @"Interactions";
    }
}

- (NSString *)unifiedModeTitle {
    switch (self.unifiedMode) {
        case SKLogPanelUnifiedModeImportant: return @"Important";
        case SKLogPanelUnifiedModeBalanced: return @"Balanced";
        case SKLogPanelUnifiedModeVerbose: return @"Verbose";
        case SKLogPanelUnifiedModeErrors: return @"Errors";
    }
}

- (void)loadControlStateFromDefaults {
    self.spliceKitCheckbox.state = self.includeSpliceKitLogs ? NSControlStateValueOn : NSControlStateValueOff;
    self.unifiedCheckbox.state = self.includeUnifiedLogs ? NSControlStateValueOn : NSControlStateValueOff;
    self.interactionCheckbox.state = self.includeInteractionLogs ? NSControlStateValueOn : NSControlStateValueOff;
    self.repeatLimitCheckbox.state = self.repeatLimitEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    [self.unifiedModePopup selectItemAtIndex:self.unifiedMode];
    self.filterField.stringValue = self.filterText ?: @"";
    [self.filterScopePopup selectItemAtIndex:self.filterScope];
    [self updateStatusLabel];
}

- (void)persistControlState {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:(self.spliceKitCheckbox.state == NSControlStateValueOn)
               forKey:kSKLogPanelIncludeSpliceKitKey];
    [defaults setBool:(self.unifiedCheckbox.state == NSControlStateValueOn)
               forKey:kSKLogPanelIncludeUnifiedKey];
    [defaults setBool:(self.interactionCheckbox.state == NSControlStateValueOn)
               forKey:kSKLogPanelIncludeInteractionKey];
    [defaults setBool:(self.repeatLimitCheckbox.state == NSControlStateValueOn)
               forKey:kSKLogPanelRepeatLimitKey];
    [defaults setInteger:self.unifiedModePopup.indexOfSelectedItem
                  forKey:kSKLogPanelUnifiedModeKey];
    [defaults setObject:self.filterField.stringValue ?: @"" forKey:kSKLogPanelFilterTextKey];
    [defaults setInteger:self.filterScopePopup.indexOfSelectedItem
                  forKey:kSKLogPanelFilterScopeKey];
    [defaults synchronize];
}

- (void)logOptionsChanged:(__unused id)sender {
    [self persistControlState];
    [self stopUnifiedLogStream];
    [self stopInteractionTrace];
    [self rebuildDisplayedContent];
    [self startUnifiedLogStream];
    [self startInteractionTrace];
}

- (void)filterControlsChanged:(__unused id)sender {
    [self persistControlState];
    [self rebuildDisplayedContent];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object != self.filterField) return;
    [self filterControlsChanged:self.filterField];
}

- (void)setupPanelIfNeeded {
    if (self.panel) return;

    NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
    CGFloat width = 920.0;
    CGFloat height = 520.0;
    CGFloat x = NSMaxX(screenFrame) - width - 40.0;
    CGFloat y = NSMidY(screenFrame) - height / 2.0;
    NSRect frame = NSMakeRect(MAX(x, 60.0), MAX(y, 80.0), width, height);

    self.panel = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:(NSWindowStyleMaskTitled |
                                                       NSWindowStyleMaskClosable |
                                                       NSWindowStyleMaskResizable |
                                                       NSWindowStyleMaskUtilityWindow)
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"SpliceKit Log";
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = NO;
    self.panel.hidesOnDeactivate = NO;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.minSize = NSMakeSize(640.0, 320.0);
    self.panel.releasedWhenClosed = NO;
    self.panel.delegate = self;
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorCanJoinAllSpaces;

    NSView *content = self.panel.contentView;

    NSView *header = [[NSView alloc] initWithFrame:NSZeroRect];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:header];

    NSView *statusRow = [[NSView alloc] initWithFrame:NSZeroRect];
    statusRow.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:statusRow];

    NSView *controlRow = [[NSView alloc] initWithFrame:NSZeroRect];
    controlRow.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:controlRow];

    NSView *filterRow = [[NSView alloc] initWithFrame:NSZeroRect];
    filterRow.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:filterRow];

    self.statusLabel = [NSTextField labelWithString:@"Waiting for log output..."];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [NSFont systemFontOfSize:11];
    self.statusLabel.textColor = [NSColor secondaryLabelColor];
    if ([self.statusLabel.cell isKindOfClass:[NSTextFieldCell class]]) {
        ((NSTextFieldCell *)self.statusLabel.cell).lineBreakMode = NSLineBreakByTruncatingMiddle;
    }
    [statusRow addSubview:self.statusLabel];

    NSButton *clearButton = [NSButton buttonWithTitle:@"Clear"
                                               target:self
                                               action:@selector(clearClicked:)];
    clearButton.translatesAutoresizingMaskIntoConstraints = NO;
    clearButton.bezelStyle = NSBezelStyleRounded;
    [statusRow addSubview:clearButton];

    NSButton *revealButton = [NSButton buttonWithTitle:@"Reveal Log"
                                                target:self
                                                action:@selector(revealClicked:)];
    revealButton.translatesAutoresizingMaskIntoConstraints = NO;
    revealButton.bezelStyle = NSBezelStyleRounded;
    [statusRow addSubview:revealButton];

    NSTextField *sourcesLabel = [NSTextField labelWithString:@"Sources:"];
    sourcesLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [controlRow addSubview:sourcesLabel];

    self.spliceKitCheckbox = SpliceKitLogPanel_makeCheckbox(@"SpliceKit", self, @selector(logOptionsChanged:));
    [controlRow addSubview:self.spliceKitCheckbox];

    self.unifiedCheckbox = SpliceKitLogPanel_makeCheckbox(@"FCP Unified", self, @selector(logOptionsChanged:));
    [controlRow addSubview:self.unifiedCheckbox];

    self.interactionCheckbox = SpliceKitLogPanel_makeCheckbox(@"Interactions", self, @selector(logOptionsChanged:));
    [controlRow addSubview:self.interactionCheckbox];

    self.repeatLimitCheckbox = SpliceKitLogPanel_makeCheckbox(@"Repeat cap", self, @selector(logOptionsChanged:));
    [controlRow addSubview:self.repeatLimitCheckbox];

    NSTextField *verbosityLabel = [NSTextField labelWithString:@"Verbosity:"];
    verbosityLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [controlRow addSubview:verbosityLabel];

    self.unifiedModePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.unifiedModePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.unifiedModePopup addItemsWithTitles:@[@"Important", @"Balanced", @"Verbose", @"Errors"]];
    self.unifiedModePopup.target = self;
    self.unifiedModePopup.action = @selector(logOptionsChanged:);
    [controlRow addSubview:self.unifiedModePopup];

    NSTextField *filterLabel = [NSTextField labelWithString:@"Filter:"];
    filterLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [filterRow addSubview:filterLabel];

    self.filterField = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    self.filterField.translatesAutoresizingMaskIntoConstraints = NO;
    self.filterField.placeholderString = @"Search log text";
    self.filterField.delegate = self;
    self.filterField.target = self;
    self.filterField.action = @selector(filterControlsChanged:);
    [filterRow addSubview:self.filterField];

    NSTextField *scopeLabel = [NSTextField labelWithString:@"Scope:"];
    scopeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [filterRow addSubview:scopeLabel];

    self.filterScopePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.filterScopePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.filterScopePopup addItemsWithTitles:@[@"All", @"Problems", @"SpliceKit", @"Unified", @"Interactions"]];
    self.filterScopePopup.target = self;
    self.filterScopePopup.action = @selector(filterControlsChanged:);
    [filterRow addSubview:self.filterScopePopup];

    NSScrollView *scrollView = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.hasVerticalScroller = YES;
    scrollView.hasHorizontalScroller = NO;
    scrollView.borderType = NSNoBorder;
    scrollView.drawsBackground = YES;
    scrollView.backgroundColor = [NSColor textBackgroundColor];
    [content addSubview:scrollView];

    NSTextView *textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
    textView.editable = NO;
    textView.richText = NO;
    textView.selectable = YES;
    textView.automaticQuoteSubstitutionEnabled = NO;
    textView.automaticDashSubstitutionEnabled = NO;
    textView.automaticTextReplacementEnabled = NO;
    textView.allowsUndo = NO;
    textView.importsGraphics = NO;
    textView.drawsBackground = YES;
    textView.backgroundColor = [NSColor textBackgroundColor];
    textView.textColor = [NSColor textColor];
    textView.insertionPointColor = [NSColor textColor];
    textView.font = SpliceKitLogPanel_textAttributes()[NSFontAttributeName];
    textView.textContainerInset = NSMakeSize(10.0, 10.0);
    textView.typingAttributes = SpliceKitLogPanel_textAttributes();
    [textView.textStorage setAttributedString:[[NSAttributedString alloc]
        initWithString:@"Waiting for log output...\n"
            attributes:SpliceKitLogPanel_textAttributes()]];
    scrollView.documentView = textView;
    self.textView = textView;

    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:content.topAnchor constant:10.0],
        [header.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12.0],
        [header.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12.0],
        [header.heightAnchor constraintEqualToConstant:88.0],

        [statusRow.topAnchor constraintEqualToAnchor:header.topAnchor],
        [statusRow.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [statusRow.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [statusRow.heightAnchor constraintEqualToConstant:28.0],

        [self.statusLabel.leadingAnchor constraintEqualToAnchor:statusRow.leadingAnchor],
        [self.statusLabel.centerYAnchor constraintEqualToAnchor:statusRow.centerYAnchor],
        [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:revealButton.leadingAnchor constant:-12.0],

        [clearButton.trailingAnchor constraintEqualToAnchor:statusRow.trailingAnchor],
        [clearButton.centerYAnchor constraintEqualToAnchor:statusRow.centerYAnchor],

        [revealButton.trailingAnchor constraintEqualToAnchor:clearButton.leadingAnchor constant:-8.0],
        [revealButton.centerYAnchor constraintEqualToAnchor:statusRow.centerYAnchor],

        [controlRow.topAnchor constraintEqualToAnchor:statusRow.bottomAnchor constant:4.0],
        [controlRow.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [controlRow.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [controlRow.heightAnchor constraintEqualToConstant:22.0],

        [sourcesLabel.leadingAnchor constraintEqualToAnchor:controlRow.leadingAnchor],
        [sourcesLabel.centerYAnchor constraintEqualToAnchor:controlRow.centerYAnchor],

        [self.spliceKitCheckbox.leadingAnchor constraintEqualToAnchor:sourcesLabel.trailingAnchor constant:8.0],
        [self.spliceKitCheckbox.centerYAnchor constraintEqualToAnchor:controlRow.centerYAnchor],

        [self.unifiedCheckbox.leadingAnchor constraintEqualToAnchor:self.spliceKitCheckbox.trailingAnchor constant:10.0],
        [self.unifiedCheckbox.centerYAnchor constraintEqualToAnchor:controlRow.centerYAnchor],

        [self.interactionCheckbox.leadingAnchor constraintEqualToAnchor:self.unifiedCheckbox.trailingAnchor constant:10.0],
        [self.interactionCheckbox.centerYAnchor constraintEqualToAnchor:controlRow.centerYAnchor],

        [self.repeatLimitCheckbox.leadingAnchor constraintEqualToAnchor:self.interactionCheckbox.trailingAnchor constant:10.0],
        [self.repeatLimitCheckbox.centerYAnchor constraintEqualToAnchor:controlRow.centerYAnchor],

        [verbosityLabel.leadingAnchor constraintEqualToAnchor:self.repeatLimitCheckbox.trailingAnchor constant:18.0],
        [verbosityLabel.centerYAnchor constraintEqualToAnchor:controlRow.centerYAnchor],

        [self.unifiedModePopup.leadingAnchor constraintEqualToAnchor:verbosityLabel.trailingAnchor constant:8.0],
        [self.unifiedModePopup.centerYAnchor constraintEqualToAnchor:controlRow.centerYAnchor],

        [filterRow.topAnchor constraintEqualToAnchor:controlRow.bottomAnchor constant:4.0],
        [filterRow.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [filterRow.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [filterRow.bottomAnchor constraintEqualToAnchor:header.bottomAnchor],
        [filterRow.heightAnchor constraintEqualToConstant:24.0],

        [filterLabel.leadingAnchor constraintEqualToAnchor:filterRow.leadingAnchor],
        [filterLabel.centerYAnchor constraintEqualToAnchor:filterRow.centerYAnchor],

        [self.filterField.leadingAnchor constraintEqualToAnchor:filterLabel.trailingAnchor constant:8.0],
        [self.filterField.centerYAnchor constraintEqualToAnchor:filterRow.centerYAnchor],
        [self.filterField.widthAnchor constraintGreaterThanOrEqualToConstant:240.0],

        [scopeLabel.leadingAnchor constraintEqualToAnchor:self.filterField.trailingAnchor constant:12.0],
        [scopeLabel.centerYAnchor constraintEqualToAnchor:filterRow.centerYAnchor],

        [self.filterScopePopup.leadingAnchor constraintEqualToAnchor:scopeLabel.trailingAnchor constant:8.0],
        [self.filterScopePopup.centerYAnchor constraintEqualToAnchor:filterRow.centerYAnchor],
        [self.filterScopePopup.trailingAnchor constraintLessThanOrEqualToAnchor:filterRow.trailingAnchor],

        [scrollView.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:8.0],
        [scrollView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
    ]];

    [self loadControlStateFromDefaults];
}

- (void)clearClicked:(__unused id)sender {
    NSString *path = SpliceKitLogPanel_logPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [[NSData data] writeToFile:path atomically:YES];
    self.readOffset = 0;
    [self.unifiedLines removeAllObjects];
    [self.interactionLines removeAllObjects];
    [self clearPendingDisplayedText];
    [self rebuildDisplayedContent];
}

- (void)revealClicked:(__unused id)sender {
    NSString *path = SpliceKitLogPanel_logPath();
    NSURL *url = [NSURL fileURLWithPath:path];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        [[NSFileManager defaultManager] createFileAtPath:path contents:[NSData data] attributes:nil];
    }
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
}

- (void)windowWillClose:(__unused NSNotification *)notification {
    [self clearPendingDisplayedText];
    [self stopPolling];
    [self stopUnifiedLogStream];
    [self stopInteractionTrace];
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"LogUI"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

@end
