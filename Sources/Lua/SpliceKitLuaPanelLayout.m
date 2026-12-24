//
//  SpliceKitLuaPanelLayout.m
//  Builds the Lua REPL window and lays out the console, input field, and buttons.
//

#import "SpliceKitLuaInternal.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@implementation SpliceKitLuaPanel (Layout)

// ============================================================================
#pragma mark - Panel Setup
// ============================================================================
- (void)setupPanelIfNeeded {
    if (self.panel) return;

    CGFloat width = 700.0, height = 480.0;
    NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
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
    self.panel.title = @"Lua REPL";
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = NO;
    self.panel.hidesOnDeactivate = NO;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.minSize = NSMakeSize(400.0, 250.0);
    self.panel.releasedWhenClosed = NO;
    self.panel.delegate = self;
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorCanJoinAllSpaces;

    NSView *content = self.panel.contentView;

    // --- Output area ---
    self.scrollView = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.hasHorizontalScroller = NO;
    self.scrollView.borderType = NSNoBorder;
    self.scrollView.drawsBackground = YES;
    self.scrollView.backgroundColor = [NSColor colorWithRed:0.10 green:0.10 blue:0.12 alpha:1.0];
    [content addSubview:self.scrollView];

    NSTextView *outputView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
    outputView.editable = NO;
    outputView.richText = YES;
    outputView.selectable = YES;
    outputView.automaticQuoteSubstitutionEnabled = NO;
    outputView.automaticDashSubstitutionEnabled = NO;
    outputView.automaticTextReplacementEnabled = NO;
    outputView.allowsUndo = NO;
    outputView.importsGraphics = NO;
    outputView.drawsBackground = YES;
    outputView.backgroundColor = [NSColor colorWithRed:0.10 green:0.10 blue:0.12 alpha:1.0];
    outputView.textColor = [NSColor whiteColor];
    outputView.font = SpliceKitLuaPanel_monoFont(12);
    outputView.textContainerInset = NSMakeSize(8.0, 8.0);
    self.scrollView.documentView = outputView;
    self.outputView = outputView;

    // --- Bottom bar (input + buttons) ---
    NSView *bottomBar = [[NSView alloc] initWithFrame:NSZeroRect];
    bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:bottomBar];

    // Prompt label
    NSTextField *prompt = [NSTextField labelWithString:@">"];
    prompt.translatesAutoresizingMaskIntoConstraints = NO;
    prompt.font = SpliceKitLuaPanel_monoFont(13);
    prompt.textColor = [NSColor colorWithRed:0.4 green:0.7 blue:1.0 alpha:1.0];
    [bottomBar addSubview:prompt];

    // Input field
    SpliceKitLuaInputField *inputField = [[SpliceKitLuaInputField alloc] initWithFrame:NSZeroRect];
    inputField.luaPanel = self;
    inputField.translatesAutoresizingMaskIntoConstraints = NO;
    inputField.font = SpliceKitLuaPanel_monoFont(12);
    inputField.textColor = [NSColor whiteColor];
    inputField.backgroundColor = [NSColor colorWithRed:0.15 green:0.15 blue:0.18 alpha:1.0];
    inputField.drawsBackground = YES;
    inputField.bordered = YES;
    inputField.bezeled = YES;
    inputField.bezelStyle = NSTextFieldRoundedBezel;
    inputField.focusRingType = NSFocusRingTypeNone;
    inputField.placeholderString = @"sk.blade()  -- press Enter to execute";
    inputField.delegate = self;
    inputField.target = self;
    inputField.action = @selector(inputSubmitted:);
    [bottomBar addSubview:inputField];
    self.inputField = inputField;

    // Buttons
    NSButton *runFileButton = [NSButton buttonWithTitle:@"Run File..."
                                                target:self
                                                action:@selector(runFileClicked:)];
    runFileButton.translatesAutoresizingMaskIntoConstraints = NO;
    runFileButton.bezelStyle = NSBezelStyleRounded;
    [bottomBar addSubview:runFileButton];

    NSButton *resetButton = [NSButton buttonWithTitle:@"Reset VM"
                                               target:self
                                               action:@selector(resetClicked:)];
    resetButton.translatesAutoresizingMaskIntoConstraints = NO;
    resetButton.bezelStyle = NSBezelStyleRounded;
    [bottomBar addSubview:resetButton];

    NSButton *clearButton = [NSButton buttonWithTitle:@"Clear"
                                               target:self
                                               action:@selector(clearClicked:)];
    clearButton.translatesAutoresizingMaskIntoConstraints = NO;
    clearButton.bezelStyle = NSBezelStyleRounded;
    [bottomBar addSubview:clearButton];

    // --- Layout ---
    [NSLayoutConstraint activateConstraints:@[
        // Output fills top area
        [self.scrollView.topAnchor constraintEqualToAnchor:content.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:bottomBar.topAnchor constant:-4.0],

        // Bottom bar
        [bottomBar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:8.0],
        [bottomBar.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-8.0],
        [bottomBar.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8.0],
        [bottomBar.heightAnchor constraintEqualToConstant:30.0],

        // Prompt
        [prompt.leadingAnchor constraintEqualToAnchor:bottomBar.leadingAnchor],
        [prompt.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],
        [prompt.widthAnchor constraintEqualToConstant:16.0],

        // Input field
        [inputField.leadingAnchor constraintEqualToAnchor:prompt.trailingAnchor constant:2.0],
        [inputField.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],

        // Buttons (right side)
        [clearButton.trailingAnchor constraintEqualToAnchor:bottomBar.trailingAnchor],
        [clearButton.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],

        [resetButton.trailingAnchor constraintEqualToAnchor:clearButton.leadingAnchor constant:-6.0],
        [resetButton.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],

        [runFileButton.trailingAnchor constraintEqualToAnchor:resetButton.leadingAnchor constant:-6.0],
        [runFileButton.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],

        // Input stretches between prompt and buttons
        [inputField.trailingAnchor constraintEqualToAnchor:runFileButton.leadingAnchor constant:-8.0],
    ]];

    // Welcome message
    [self appendOutput:@"Lua REPL — type Lua code and press Enter\n"
                 color:[NSColor colorWithRed:0.5 green:0.5 blue:0.55 alpha:1.0]];
    [self appendOutput:@"Use sk.blade(), sk.clips(), sk.seek(5.0), sk.rpc(...), etc.\n"
                 color:[NSColor colorWithRed:0.5 green:0.5 blue:0.55 alpha:1.0]];
    [self appendOutput:@"Type 'sk' to see available functions.\n\n"
                 color:[NSColor colorWithRed:0.5 green:0.5 blue:0.55 alpha:1.0]];
}

@end
