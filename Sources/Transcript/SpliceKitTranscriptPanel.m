//
//  SpliceKitTranscriptPanel.m
//  Owns the floating panel for text-based timeline editing in Final Cut Pro.
//  Clicks seek, text selections delete matching video, and drags reorder clips.
//  Silence markers ([...]) can be removed in a batch. The panel offers Final Cut
//  Pro's native analyzer, Apple Speech, and FluidAudio's on-device Parakeet models.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel

#pragma mark - Singleton
+ (instancetype)sharedPanel {
    static SpliceKitTranscriptPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SpliceKitTranscriptPanel alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _status = SpliceKitTranscriptStatusIdle;
        _mutableWords = [NSMutableArray array];
        _mutableSilences = [NSMutableArray array];
        _pendingTranscriptions = [NSMutableArray array];
        _searchResultRanges = [NSMutableArray array];
        _currentSearchIndex = -1;
        _currentFilter = @"all";
        _silenceThreshold = 0.3; // 300ms default
        _frameRate = 24.0;
        _engine = SpliceKitTranscriptEngineParakeet; // Default to Parakeet (fastest, most accurate)
        _parakeetModelVersion = @"v3"; // v3 = multilingual, v2 = English-optimized
        _lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);

        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationWillTerminateNotification
            object:nil queue:nil usingBlock:^(NSNotification *note) {
                [self stopPlayheadTimer];
                [self.panel orderOut:nil];
            }];
    }
    return self;
}

#pragma mark - Panel UI Setup
- (void)setupPanelIfNeeded {
    if (self.panel) return;

    SpliceKit_log(@"[Transcript] Setting up panel UI");

    // Create floating panel — wider for segment layout
    NSRect frame = NSMakeRect(100, 150, 620, 700);
    NSUInteger styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                           NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;

    self.panel = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:styleMask
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"Transcript Editor";
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = NO;
    self.panel.hidesOnDeactivate = NO;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.minSize = NSMakeSize(420, 350);
    self.panel.delegate = self;
    self.panel.releasedWhenClosed = NO;

    // Dark appearance to match FCP
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    NSView *content = self.panel.contentView;
    content.wantsLayer = YES;

    // ──── Row 1: Search + Filter + Transcribe ────
    NSView *row1 = [[NSView alloc] init];
    row1.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:row1];

    // Search field
    self.searchField = [[NSSearchField alloc] init];
    self.searchField.translatesAutoresizingMaskIntoConstraints = NO;
    self.searchField.placeholderString = @"Search transcript...";
    self.searchField.delegate = self;
    self.searchField.sendsSearchStringImmediately = YES;
    self.searchField.sendsWholeSearchString = NO;
    [row1 addSubview:self.searchField];

    // Filter popup
    self.filterPopup = [[NSPopUpButton alloc] init];
    self.filterPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.filterPopup addItemsWithTitles:@[@"All", @"Pauses", @"Low Confidence"]];
    self.filterPopup.target = self;
    self.filterPopup.action = @selector(filterChanged:);
    [self.filterPopup setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.filterPopup];

    // Engine selector
    self.enginePopup = [[NSPopUpButton alloc] init];
    self.enginePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.enginePopup addItemsWithTitles:@[@"FCP Native", @"Apple Speech", @"Parakeet v3", @"Parakeet v2"]];
    self.enginePopup.target = self;
    self.enginePopup.action = @selector(engineChanged:);
    self.enginePopup.font = [NSFont systemFontOfSize:11];
    self.enginePopup.controlSize = NSControlSizeSmall;
    [self.enginePopup setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.enginePopup selectItemAtIndex:2]; // Default to Parakeet v3
    [row1 addSubview:self.enginePopup];

    // Speaker detection checkbox
    self.speakerDetectionCheckbox = [NSButton checkboxWithTitle:@"Speakers"
                                                        target:self
                                                        action:@selector(speakerDetectionToggled:)];
    self.speakerDetectionCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    self.speakerDetectionCheckbox.font = [NSFont systemFontOfSize:11];
    self.speakerDetectionCheckbox.controlSize = NSControlSizeSmall;
    [self.speakerDetectionCheckbox setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.speakerDetectionCheckbox];
    // Initial state: disabled when FCP Native is default engine
    [self updateSpeakerCheckboxState];

    // Transcribe button
    self.refreshButton = [NSButton buttonWithTitle:@"Transcribe"
                                            target:self
                                            action:@selector(refreshClicked:)];
    self.refreshButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.refreshButton.bezelStyle = NSBezelStyleRounded;
    [self.refreshButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.refreshButton];

    // ──── Row 2: Delete buttons + Status/Spinner + Result nav ────
    NSView *row2 = [[NSView alloc] init];
    row2.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:row2];

    // Delete results button
    self.deleteResultsButton = [NSButton buttonWithTitle:@"Delete"
                                                  target:self
                                                  action:@selector(deleteResultsClicked:)];
    self.deleteResultsButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.deleteResultsButton.bezelStyle = NSBezelStyleRounded;
    self.deleteResultsButton.image = [NSImage imageWithSystemSymbolName:@"trash" accessibilityDescription:@"Delete"];
    self.deleteResultsButton.imagePosition = NSImageLeading;
    self.deleteResultsButton.enabled = NO;
    [self.deleteResultsButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.deleteResultsButton];

    // Delete silences button
    self.deleteSilencesButton = [NSButton buttonWithTitle:@"Delete Silences"
                                                   target:self
                                                   action:@selector(deleteSilencesClicked:)];
    self.deleteSilencesButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.deleteSilencesButton.bezelStyle = NSBezelStyleRounded;
    self.deleteSilencesButton.enabled = NO;
    [self.deleteSilencesButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.deleteSilencesButton];

    // Status label + spinner
    self.statusLabel = [NSTextField labelWithString:@"Ready"];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [NSFont systemFontOfSize:11];
    self.statusLabel.textColor = [NSColor secondaryLabelColor];
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.statusLabel];

    self.spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.hidden = YES;
    [row2 addSubview:self.spinner];

    // Result count
    self.resultCountLabel = [NSTextField labelWithString:@""];
    self.resultCountLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.resultCountLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.resultCountLabel.textColor = [NSColor secondaryLabelColor];
    self.resultCountLabel.alignment = NSTextAlignmentRight;
    [self.resultCountLabel setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.resultCountLabel];

    // Prev/Next buttons
    self.prevResultButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"chevron.up" accessibilityDescription:@"Previous"]
                                               target:self
                                               action:@selector(prevResultClicked:)];
    self.prevResultButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.prevResultButton.bezelStyle = NSBezelStyleRounded;
    self.prevResultButton.bordered = NO;
    self.prevResultButton.enabled = NO;
    [row2 addSubview:self.prevResultButton];

    self.nextResultButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"chevron.down" accessibilityDescription:@"Next"]
                                               target:self
                                               action:@selector(nextResultClicked:)];
    self.nextResultButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.nextResultButton.bezelStyle = NSBezelStyleRounded;
    self.nextResultButton.bordered = NO;
    self.nextResultButton.enabled = NO;
    [row2 addSubview:self.nextResultButton];

    // ──── Progress bar (hidden by default, shown during transcription) ────
    self.progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progressBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressBar.style = NSProgressIndicatorStyleBar;
    self.progressBar.controlSize = NSControlSizeSmall;
    self.progressBar.indeterminate = NO;
    self.progressBar.minValue = 0;
    self.progressBar.maxValue = 1.0;
    self.progressBar.doubleValue = 0;
    self.progressBar.hidden = YES;
    [content addSubview:self.progressBar];

    // ──── Scroll view with text view ────
    // Create scroll view with a real initial frame so NSTextView can read contentSize.
    // Auto Layout will override the frame later, but the initial size lets the text view
    // configure its autoresizing geometry correctly.
    self.scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 600, 500)];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.hasHorizontalScroller = NO;
    self.scrollView.borderType = NSNoBorder;
    self.scrollView.drawsBackground = YES;
    self.scrollView.backgroundColor = [NSColor colorWithCalibratedWhite:0.15 alpha:1.0];
    [content addSubview:self.scrollView];

    // Text view — created using scrollView.contentSize so the initial frame matches
    // the clip view. lineFragmentPadding provides left/right text padding within the
    // text container; textContainerInset provides top/bottom only.
    NSSize cs = self.scrollView.contentSize;
    self.textView = [[SpliceKitTranscriptTextView alloc] initWithFrame:
        NSMakeRect(0, 0, cs.width, cs.height)];
    self.textView.transcriptPanel = self;
    self.textView.minSize = NSMakeSize(0, cs.height);
    self.textView.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    self.textView.verticallyResizable = YES;
    self.textView.horizontallyResizable = NO;
    self.textView.autoresizingMask = NSViewWidthSizable;
    self.textView.textContainer.containerSize = NSMakeSize(cs.width, FLT_MAX);
    self.textView.textContainer.widthTracksTextView = YES;
    self.textView.textContainer.lineFragmentPadding = 16;
    self.textView.font = [NSFont systemFontOfSize:15];
    self.textView.textColor = [NSColor labelColor];
    self.textView.backgroundColor = [NSColor colorWithCalibratedWhite:0.15 alpha:1.0];
    self.textView.insertionPointColor = [NSColor whiteColor];
    self.textView.editable = YES;
    self.textView.selectable = YES;
    self.textView.richText = YES;
    self.textView.allowsUndo = NO;
    self.textView.delegate = self;
    self.textView.textContainerInset = NSMakeSize(0, 12);
    self.scrollView.documentView = self.textView;

    [self.textView setupDragTypes];

    // Instructions text
    NSMutableAttributedString *instructions = [[NSMutableAttributedString alloc]
        initWithString:@"Transcript Editor\n\nClick \"Transcribe\" to transcribe audio from your timeline clips.\n\nOnce transcribed:\n  \u2022 Click a word to jump the playhead\n  \u2022 Select words and press Delete to remove those segments\n  \u2022 Drag words to reorder clips\n  \u2022 Use Search to find text or filter Pauses\n  \u2022 Click \"Delete Silences\" to batch-remove pauses\n\nSilences are shown as [\u22ef] markers between words."
        attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:14],
            NSForegroundColorAttributeName: [NSColor secondaryLabelColor]
        }];
    [self.textView.textStorage setAttributedString:instructions];

    // ──── Auto Layout ────

    // Row 1
    [NSLayoutConstraint activateConstraints:@[
        [row1.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [row1.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [row1.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [row1.heightAnchor constraintEqualToConstant:28],

        [self.searchField.leadingAnchor constraintEqualToAnchor:row1.leadingAnchor],
        [self.searchField.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.filterPopup.leadingAnchor constraintEqualToAnchor:self.searchField.trailingAnchor constant:8],
        [self.filterPopup.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],
        [self.filterPopup.widthAnchor constraintGreaterThanOrEqualToConstant:100],

        [self.enginePopup.leadingAnchor constraintEqualToAnchor:self.filterPopup.trailingAnchor constant:6],
        [self.enginePopup.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.speakerDetectionCheckbox.leadingAnchor constraintEqualToAnchor:self.enginePopup.trailingAnchor constant:6],
        [self.speakerDetectionCheckbox.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.refreshButton.leadingAnchor constraintEqualToAnchor:self.speakerDetectionCheckbox.trailingAnchor constant:6],
        [self.refreshButton.trailingAnchor constraintEqualToAnchor:row1.trailingAnchor],
        [self.refreshButton.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.searchField.trailingAnchor constraintEqualToAnchor:self.filterPopup.leadingAnchor constant:-8],
    ]];

    // Row 2
    [NSLayoutConstraint activateConstraints:@[
        [row2.topAnchor constraintEqualToAnchor:row1.bottomAnchor constant:6],
        [row2.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [row2.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [row2.heightAnchor constraintEqualToConstant:24],

        [self.deleteResultsButton.leadingAnchor constraintEqualToAnchor:row2.leadingAnchor],
        [self.deleteResultsButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.deleteSilencesButton.leadingAnchor constraintEqualToAnchor:self.deleteResultsButton.trailingAnchor constant:6],
        [self.deleteSilencesButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.deleteSilencesButton.trailingAnchor constant:8],
        [self.statusLabel.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.spinner.leadingAnchor constraintEqualToAnchor:self.statusLabel.trailingAnchor constant:4],
        [self.spinner.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.nextResultButton.trailingAnchor constraintEqualToAnchor:row2.trailingAnchor],
        [self.nextResultButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],
        [self.nextResultButton.widthAnchor constraintEqualToConstant:24],

        [self.prevResultButton.trailingAnchor constraintEqualToAnchor:self.nextResultButton.leadingAnchor constant:-2],
        [self.prevResultButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],
        [self.prevResultButton.widthAnchor constraintEqualToConstant:24],

        [self.resultCountLabel.trailingAnchor constraintEqualToAnchor:self.prevResultButton.leadingAnchor constant:-6],
        [self.resultCountLabel.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.resultCountLabel.leadingAnchor constant:-8],
    ]];

    // Progress bar (full width, thin, between toolbar and scroll view)
    [NSLayoutConstraint activateConstraints:@[
        [self.progressBar.topAnchor constraintEqualToAnchor:row2.bottomAnchor constant:6],
        [self.progressBar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [self.progressBar.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [self.progressBar.heightAnchor constraintEqualToConstant:4],
    ]];

    // Scroll view
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.progressBar.bottomAnchor constant:4],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
    ]];
}

#pragma mark - Panel Visibility
- (void)showPanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self showPanel];
        });
        return;
    }

    [self setupPanelIfNeeded];
    [self restorePersistedStateForCurrentSequenceIfNeeded];
    [self.panel makeKeyAndOrderFront:nil];
    if (self.status == SpliceKitTranscriptStatusReady && self.mutableWords.count > 0) {
        [self startPlayheadTimer];
    }
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self hidePanel];
        });
        return;
    }

    [self.panel orderOut:nil];
}

- (BOOL)isVisible {
    return self.panel.isVisible;
}

- (void)windowWillClose:(NSNotification *)notification {
    // Don't stop timer — user may reopen and expect sync
}

- (void)focusSearchField {
    [self.panel makeKeyAndOrderFront:nil];
    [self.searchField becomeFirstResponder];
}

#pragma mark - Search
- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.searchField) {
        self.currentSearchQuery = self.searchField.stringValue;
        // Reset filter to All when typing in search
        if (self.currentSearchQuery.length > 0 && ![self.currentFilter isEqualToString:@"all"]) {
            self.currentFilter = @"all";
            [self.filterPopup selectItemWithTitle:@"All"];
        }
        [self performSearchHighlighting];
    }
}

#pragma mark - State
// Thread-safe accessors and the getState method used by the MCP API to
// return the full transcript state (words, silences, timecodes, progress).
- (NSArray<SpliceKitTranscriptWord *> *)words {
    @synchronized (self.mutableWords) {
        return [self.mutableWords copy];
    }
}

- (NSArray<SpliceKitTranscriptSilence *> *)silences {
    return [self.mutableSilences copy];
}

#pragma mark - UI Helpers
- (void)updateStatusUI:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.stringValue = message;
    });
}

- (void)openSpeechRecognitionSettings {
    dispatch_async(dispatch_get_main_queue(), ^{
        // macOS 13+ uses the new System Settings URL scheme
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"];
        [[NSWorkspace sharedWorkspace] openURL:url];
    });
}

- (void)setErrorState:(NSString *)error {
    SpliceKit_log(@"[Transcript] Error: %@", error);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusError;
        self.errorMessage = error;
        [self updateStatusUI:[NSString stringWithFormat:@"Error: %@", error]];
        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        self.progressBar.hidden = YES;
        self.refreshButton.enabled = YES;
        self.deleteSilencesButton.enabled = NO;
    });
}

#pragma mark - NSTextView Delegate
// We block all direct text editing — the transcript is not a regular text document.
// Insertions are always rejected. Deletions are handled by keyDown: in the custom
// text view subclass, which calls handleDeleteKeyInTextView instead.
- (BOOL)textView:(NSTextView *)textView shouldChangeTextInRange:(NSRange)range
                                               replacementString:(NSString *)string {
    if (self.suppressTextViewCallbacks) return YES;
    if (string.length > 0) return NO;
    return NO; // Deletions handled by keyDown
}

@end
