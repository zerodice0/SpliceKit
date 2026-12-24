//
//  SpliceKitDebugUIPreferences.m
//  Builds the Debug preferences view without a NIB, gives it to the preferences
//  module with setPreferencesView:, and registers it in LKPreferences' internal
//  collections. Calls _setupToolbar to add the Settings tab without a relaunch.
//

#import "SpliceKitDebugUIInternal.h"

#pragma mark - Programmatic View Construction

// Builds a labeled checkbox row bound to a BOOL NSUserDefaults key.
static NSButton *SKDebug_makeCheckbox(NSString *key, NSString *title) {
    NSButton *cb = [NSButton checkboxWithTitle:title
                                        target:[SpliceKitDebugController shared]
                                        action:@selector(toggleBoolDefault:)];
    cb.identifier = key;  // toggleBoolDefault: reads this via SKDebug_senderKey
    cb.state = [[NSUserDefaults standardUserDefaults] boolForKey:key]
               ? NSControlStateValueOn : NSControlStateValueOff;
    cb.translatesAutoresizingMaskIntoConstraints = NO;
    return cb;
}

static NSTextField *SKDebug_makeSectionLabel(NSString *text) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.font = [NSFont boldSystemFontOfSize:13];
    label.textColor = [NSColor labelColor];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

static NSTextField *SKDebug_makeNoteLabel(NSString *text) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.font = [NSFont systemFontOfSize:11];
    label.textColor = [NSColor secondaryLabelColor];
    label.maximumNumberOfLines = 0;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    label.preferredMaxLayoutWidth = 520.0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

static NSBox *SKDebug_makeSeparator(void) {
    NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, 400, 1)];
    box.boxType = NSBoxSeparator;
    box.translatesAutoresizingMaskIntoConstraints = NO;
    return box;
}

static NSStackView *SKDebug_makeCheckboxGroup(NSArray<NSString *> *keys) {
    NSStackView *stack = [NSStackView stackViewWithViews:@[]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 4;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSString *key in keys) {
        [stack addArrangedSubview:SKDebug_makeCheckbox(key, SKDebug_humanizeKey(key))];
    }
    return stack;
}

static NSButton *SKDebug_makePresetButton(NSString *title, NSString *preset) {
    NSButton *btn = [NSButton buttonWithTitle:title
                                       target:[SpliceKitDebugController shared]
                                       action:@selector(applyPreset:)];
    btn.identifier = preset;  // applyPreset: reads this via SKDebug_senderKey
    btn.bezelStyle = NSBezelStyleRounded;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    return btn;
}

// Build the entire Debug preferences content view. Returned view has a fixed
// intrinsic size so LKPreferences can size its window around it.
static NSView *SKDebug_buildDebugPrefsView(void) {
    const CGFloat kWidth = 560.0;

    // The root doc view for a scroll view — it grows vertically as we add sections.
    NSView *doc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kWidth, 1200)];
    doc.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *root = [NSStackView stackViewWithViews:@[]];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 10;
    root.edgeInsets = NSEdgeInsetsMake(16, 20, 16, 20);
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [doc addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.topAnchor constraintEqualToAnchor:doc.topAnchor],
        [root.leadingAnchor constraintEqualToAnchor:doc.leadingAnchor],
        [root.trailingAnchor constraintEqualToAnchor:doc.trailingAnchor],
        [root.bottomAnchor constraintEqualToAnchor:doc.bottomAnchor],
    ]];

    // Header
    NSTextField *header = [NSTextField labelWithString:
        @"Debug — Reconstructed by SpliceKit. Flags mirror Final Cut Pro's "
        @"internal developer defaults (TLKUserDefaults, CFPreferences, "
        @"ProAppSupport log)."];
    header.font = [NSFont systemFontOfSize:11];
    header.textColor = [NSColor secondaryLabelColor];
    header.maximumNumberOfLines = 0;
    header.preferredMaxLayoutWidth = kWidth - 40;
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [root addArrangedSubview:header];
    [root addArrangedSubview:SKDebug_makeSeparator()];

    // --- Timeline Visual Overlays ---
    [root addArrangedSubview:SKDebug_makeSectionLabel(@"Timeline Visual Overlays")];
    [root addArrangedSubview:SKDebug_makeCheckboxGroup(SKDebug_tlkVisualFlags())];
    [root addArrangedSubview:SKDebug_makeSeparator()];

    // --- Timeline Logging ---
    [root addArrangedSubview:SKDebug_makeSectionLabel(@"Timeline Logging")];
    [root addArrangedSubview:SKDebug_makeCheckboxGroup(SKDebug_tlkLoggingFlags())];
    [root addArrangedSubview:SKDebug_makeSeparator()];

    // --- Performance & Rendering ---
    [root addArrangedSubview:SKDebug_makeSectionLabel(@"Performance & Rendering")];
    [root addArrangedSubview:SKDebug_makeCheckboxGroup(SKDebug_renderFlags())];
    [root addArrangedSubview:SKDebug_makeSeparator()];

    // --- FCP Behavior Overrides ---
    [root addArrangedSubview:SKDebug_makeSectionLabel(@"FCP Behavior Overrides")];
    [root addArrangedSubview:SKDebug_makeCheckboxGroup(SKDebug_fcpBehaviorFlags())];
    [root addArrangedSubview:SKDebug_makeSeparator()];

    // --- ProAppSupport Log ---
    [root addArrangedSubview:SKDebug_makeSectionLabel(@"ProAppSupport Log")];
    {
        NSStackView *row = [NSStackView stackViewWithViews:@[]];
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.alignment = NSLayoutAttributeCenterY;
        row.spacing = 8;
        row.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField *logLevelLabel = [NSTextField labelWithString:@"Log Level:"];
        [row addArrangedSubview:logLevelLabel];

        NSPopUpButton *levelPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        for (NSString *name in SKDebug_logLevelNames()) {
            [levelPopup addItemWithTitle:[name capitalizedString]];
        }
        NSInteger currentLevel = [[NSUserDefaults standardUserDefaults] integerForKey:@"LogLevel"];
        if (currentLevel < 0 || currentLevel >= (NSInteger)SKDebug_logLevelNames().count) currentLevel = 2;
        [levelPopup selectItemAtIndex:currentLevel];
        levelPopup.target = [SpliceKitDebugController shared];
        levelPopup.action = @selector(setLogLevel:);
        [row addArrangedSubview:levelPopup];
        [row addArrangedSubview:SKDebug_makeCheckbox(@"LogUI", @"Show In-App Log Panel")];
        [row addArrangedSubview:SKDebug_makeCheckbox(@"LogThread", @"Include Thread Info")];
        [root addArrangedSubview:row];
        [root addArrangedSubview:SKDebug_makeNoteLabel(
            @"SpliceKit hosts this panel inside FCP. It combines "
             @"~/Library/Logs/SpliceKit/splicekit.log, live Final Cut Pro unified logs, "
             @"and interaction tracing for menus, windows, popovers, and actions. "
             @"Use the panel toggles to choose sources and dial unified-log noise from "
             @"Important to Verbose. `LogThread` adds the current thread label to emitted "
             @"SpliceKit lines.")];
    }

    // --- CFPreferences integer popups ---
    {
        NSStackView *row = [NSStackView stackViewWithViews:@[]];
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.alignment = NSLayoutAttributeCenterY;
        row.spacing = 8;

        NSTextField *label1 = [NSTextField labelWithString:@"Video Decoder Log:"];
        [row addArrangedSubview:label1];
        NSPopUpButton *p1 = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        for (int i = 0; i <= 5; i++) [p1 addItemWithTitle:[@(i) stringValue]];
        {
            CFPropertyListRef raw = CFPreferencesCopyAppValue(CFSTR("VideoDecoderLogLevelInNLE"),
                                                              kCFPreferencesCurrentApplication);
            NSInteger idx = raw ? [(__bridge_transfer NSNumber *)raw integerValue] : 0;
            if (idx < 0 || idx > 5) idx = 0;
            [p1 selectItemAtIndex:idx];
        }
        p1.identifier = @"VideoDecoderLogLevelInNLE";
        p1.target = [SpliceKitDebugController shared];
        p1.action = @selector(setIntDefault:);
        [row addArrangedSubview:p1];

        NSTextField *label2 = [NSTextField labelWithString:@"Frame Drop Log:"];
        [row addArrangedSubview:label2];
        NSPopUpButton *p2 = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        for (int i = 0; i <= 5; i++) [p2 addItemWithTitle:[@(i) stringValue]];
        {
            CFPropertyListRef raw = CFPreferencesCopyAppValue(CFSTR("FrameDropLogLevel"),
                                                              kCFPreferencesCurrentApplication);
            NSInteger idx = raw ? [(__bridge_transfer NSNumber *)raw integerValue] : 0;
            if (idx < 0 || idx > 5) idx = 0;
            [p2 selectItemAtIndex:idx];
        }
        p2.identifier = @"FrameDropLogLevel";
        p2.target = [SpliceKitDebugController shared];
        p2.action = @selector(setIntDefault:);
        [row addArrangedSubview:p2];

        [root addArrangedSubview:row];
    }
    [root addArrangedSubview:SKDebug_makeSeparator()];

    // --- Presets (row of buttons) ---
    [root addArrangedSubview:SKDebug_makeSectionLabel(@"Presets")];
    {
        NSStackView *row1 = [NSStackView stackViewWithViews:@[
            SKDebug_makePresetButton(@"Timeline Visual", @"timeline_visual"),
            SKDebug_makePresetButton(@"Timeline Logging", @"timeline_logging"),
            SKDebug_makePresetButton(@"Performance", @"performance"),
        ]];
        row1.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row1.spacing = 8;
        [root addArrangedSubview:row1];

        NSStackView *row2 = [NSStackView stackViewWithViews:@[
            SKDebug_makePresetButton(@"Render Debug", @"render_debug"),
            SKDebug_makePresetButton(@"Verbose Logging", @"verbose_logging"),
            SKDebug_makePresetButton(@"All Off", @"all_off"),
        ]];
        row2.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row2.spacing = 8;
        [root addArrangedSubview:row2];
    }
    [root addArrangedSubview:SKDebug_makeSeparator()];

    // --- Actions ---
    [root addArrangedSubview:SKDebug_makeSectionLabel(@"Actions")];
    {
        NSStackView *row = [NSStackView stackViewWithViews:@[]];
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.spacing = 8;

        NSButton *fpsStart = [NSButton buttonWithTitle:@"Start HMD Framerate Monitor"
                                                target:[SpliceKitDebugController shared]
                                                action:@selector(startFramerateMonitor:)];
        [row addArrangedSubview:fpsStart];

        NSButton *fpsStop = [NSButton buttonWithTitle:@"Stop HMD Framerate Monitor"
                                               target:[SpliceKitDebugController shared]
                                               action:@selector(stopFramerateMonitor:)];
        [row addArrangedSubview:fpsStop];

        NSButton *clearBtn = [NSButton buttonWithTitle:@"Clear User Defaults…"
                                                target:[SpliceKitDebugController shared]
                                                action:@selector(clearAllDebugFlags:)];
        [row addArrangedSubview:clearBtn];

        [root addArrangedSubview:row];
    }

    return doc;
}

// Wrap the programmatic doc view in a scroll view so the panel stays usable
// even if the content grows taller than the screen.
static NSView *SKDebug_buildScrollableDebugView(void) {
    NSView *content = SKDebug_buildDebugPrefsView();

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 600, 520)];
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSNoBorder;
    scroll.drawsBackground = NO;

    // The scroll view's documentView is what it scrolls inside its bounds.
    // content's intrinsicContentSize comes from the stack view's constraints,
    // so we let Auto Layout drive its height.
    content.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = content;

    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:scroll.contentView.topAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentView.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentView.trailingAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
    ]];

    return scroll;
}

#pragma mark - Preferences Panel Installation

// Reads an ivar by name using runtime APIs instead of KVC, since LKPreferences'
// ivars are underscored and KVC-illegal.
static id SKDebug_getIvar(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return nil;
    return object_getIvar(obj, iv);
}

static _Atomic(BOOL) sDebugPrefsInstalled = NO;

BOOL SpliceKit_installDebugSettingsPanel(void) {
    __block BOOL success = NO;

    dispatch_block_t work = ^{
        if (sDebugPrefsInstalled) { success = YES; return; }
        Class moduleClass = objc_getClass("PEAppDebugPreferencesModule");
        if (!moduleClass) {
            SpliceKit_log(@"PEAppDebugPreferencesModule class not found — cannot install Debug panel");
            return;
        }

        Class prefsClass = objc_getClass("LKPreferences");
        if (!prefsClass) {
            SpliceKit_log(@"LKPreferences class not found");
            return;
        }

        id shared = ((id (*)(id, SEL))objc_msgSend)((id)prefsClass, @selector(sharedPreferences));
        if (!shared) {
            SpliceKit_log(@"LKPreferences sharedPreferences returned nil");
            return;
        }

        // Instantiate the module
        id module = [[moduleClass alloc] init];
        if (!module) {
            SpliceKit_log(@"Failed to init PEAppDebugPreferencesModule");
            return;
        }
        [SpliceKitDebugController shared].debugPrefsModule = module;

        // Build our programmatic view
        NSView *view = SKDebug_buildScrollableDebugView();
        [SpliceKitDebugController shared].debugPrefsView = view;

        // Hand the view to the module (so it behaves like a normal NIB-owned module)
        SEL setViewSel = @selector(setPreferencesView:);
        if ([module respondsToSelector:setViewSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(module, setViewSel, view);
        }

        // Direct mutation of LKPreferences state — bypasses the silent NIB filter.
        NSMutableArray *titles  = SKDebug_getIvar(shared, "_preferenceTitles");
        NSMutableArray *modules = SKDebug_getIvar(shared, "_preferenceModules");
        NSMutableDictionary *master = SKDebug_getIvar(shared, "_masterPreferenceViews");

        if (![titles isKindOfClass:[NSMutableArray class]] ||
            ![modules isKindOfClass:[NSMutableArray class]] ||
            ![master isKindOfClass:[NSMutableDictionary class]]) {
            SpliceKit_log(@"LKPreferences ivars have unexpected types — aborting install");
            return;
        }

        NSString *title = @"Debug";

        if ([titles containsObject:title]) {
            SpliceKit_log(@"Debug pane already registered");
            sDebugPrefsInstalled = YES;
            success = YES;
            return;
        }

        [titles addObject:title];
        [modules addObject:module];
        master[title] = view;

        // Rebuild the toolbar so the Debug tab appears. Private but stable — it's
        // the same method LKPreferences calls from addPreferenceNamed:owner:.
        SEL setupToolbar = NSSelectorFromString(@"_setupToolbar");
        if ([shared respondsToSelector:setupToolbar]) {
            ((void (*)(id, SEL))objc_msgSend)(shared, setupToolbar);
        }

        // Also update the panel's size constraint if it's open
        SEL updateFrame = @selector(updatePanelFrameAnimated:);
        if ([shared respondsToSelector:updateFrame]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(shared, updateFrame, NO);
        }

        sDebugPrefsInstalled = YES;
        success = YES;
        SpliceKit_log(@"Debug preferences pane installed");
    };

    @try {
        SpliceKit_executeOnMainThread(work);
    } @catch (NSException *exception) {
        SpliceKit_log(@"Debug preferences installation failed: %@", exception.reason);
        return NO;
    }
    return success;
}

BOOL SpliceKit_uninstallDebugSettingsPanel(void) {
    __block BOOL success = NO;
    dispatch_block_t work = ^{
        if (!sDebugPrefsInstalled) { success = YES; return; }
        Class prefsClass = objc_getClass("LKPreferences");
        if (!prefsClass) return;
        id shared = ((id (*)(id, SEL))objc_msgSend)((id)prefsClass, @selector(sharedPreferences));
        if (!shared) return;

        NSMutableArray *titles  = SKDebug_getIvar(shared, "_preferenceTitles");
        NSMutableArray *modules = SKDebug_getIvar(shared, "_preferenceModules");
        NSMutableDictionary *master = SKDebug_getIvar(shared, "_masterPreferenceViews");

        NSUInteger idx = [titles indexOfObject:@"Debug"];
        if (idx != NSNotFound) {
            [titles removeObjectAtIndex:idx];
            if (idx < modules.count) [modules removeObjectAtIndex:idx];
            [master removeObjectForKey:@"Debug"];
        }

        SEL setupToolbar = NSSelectorFromString(@"_setupToolbar");
        if ([shared respondsToSelector:setupToolbar]) {
            ((void (*)(id, SEL))objc_msgSend)(shared, setupToolbar);
        }

        [SpliceKitDebugController shared].debugPrefsModule = nil;
        [SpliceKitDebugController shared].debugPrefsView = nil;
        sDebugPrefsInstalled = NO;
        success = YES;
    };

    @try {
        SpliceKit_executeOnMainThread(work);
    } @catch (NSException *exception) {
        SpliceKit_log(@"Debug preferences removal failed: %@", exception.reason);
        return NO;
    }
    return success;
}

BOOL SpliceKit_isDebugSettingsPanelInstalled(void) {
    return sDebugPrefsInstalled;
}
