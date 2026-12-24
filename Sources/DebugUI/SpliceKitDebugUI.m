//
//  SpliceKitDebugUI.m
//  Owns the actions and settings shared by Final Cut Pro's rebuilt Debug
//  preferences pane and menu. Release builds retain PEAppDebugPreferencesModule
//  but omit its NIB, so LKPreferences silently drops the pane when
//  addPreferenceNamed:owner: cannot load the NIB.
//

#import "SpliceKitDebugUIInternal.h"

#pragma mark - Shared Helpers

// Some NSUserDefaults keys we need to read from the same helper set that
// SpliceKitServer already curates. Duplicating a tiny subset here keeps this
// file standalone rather than pulling in the server's header surface.
NSArray<NSString *> *SKDebug_tlkVisualFlags(void) {
    return @[
        @"TLKShowItemLaneIndex",
        @"TLKShowMisalignedEdges",
        @"TLKShowRenderBar",
        @"TLKShowHiddenGapItems",
        @"TLKShowHiddenItemHeaders",
        @"TLKShowInvalidLayoutRects",
        @"TLKShowContainerBounds",
        @"TLKShowContentLayers",
        @"TLKShowRulerBounds",
        @"TLKShowUsedRegion",
        @"TLKShowZeroHeightSpineItems",
        @"TLKDebugColorChangedObjects",
    ];
}

NSArray<NSString *> *SKDebug_tlkLoggingFlags(void) {
    return @[
        @"TLKLogVisibleLayerChanges",
        @"TLKLogParts",
        @"TLKLogReloadRequests",
        @"TLKLogRecyclingLayerChanges",
        @"TLKLogVisibleRectChanges",
        @"TLKLogSegmentationStatistics",
    ];
}

NSArray<NSString *> *SKDebug_renderFlags(void) {
    return @[
        @"TLKPerformanceMonitorEnabled",
        @"TLKDisableItemContents",
        @"DebugKeyItemVideoFilmstripsDisabled",
        @"DebugKeyItemBackgroundDisabled",
        @"DebugKeyItemAudioWaveformsDisabled",
        @"GPU_LOGGING",
    ];
}

NSArray<NSString *> *SKDebug_fcpBehaviorFlags(void) {
    return @[
        @"FFDontCoalesceGaps",
        @"FFDisableSnapping",
        @"FFDisableSkimming",
    ];
}

NSArray<NSString *> *SKDebug_logLevelNames(void) {
    return @[@"trace", @"debug", @"info", @"warning", @"error", @"failure"];
}

NSString *SKDebug_humanizeKey(NSString *key) {
    // TLKShowHiddenGapItems -> "Show Hidden Gap Items"
    if ([key hasPrefix:@"TLK"]) key = [key substringFromIndex:3];
    if ([key hasPrefix:@"DebugKey"]) key = [key substringFromIndex:8];
    if ([key hasPrefix:@"FF"]) key = [key substringFromIndex:2];
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < key.length; i++) {
        unichar c = [key characterAtIndex:i];
        if (i > 0 && c >= 'A' && c <= 'Z') {
            unichar prev = [key characterAtIndex:i - 1];
            if (prev >= 'a' && prev <= 'z') [out appendString:@" "];
        }
        [out appendFormat:@"%C", c];
    }
    return out;
}

// Sender-agnostic key lookup. NSView subclasses (NSButton, NSPopUpButton) use
// `identifier`; NSMenuItem uses `representedObject`. This returns whichever
// is set so action methods can be shared between views and menu items.
static NSString *SKDebug_senderKey(id sender) {
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        id obj = [(NSMenuItem *)sender representedObject];
        if ([obj isKindOfClass:[NSString class]]) return obj;
    }
    if ([sender isKindOfClass:[NSView class]]) {
        return [(NSView *)sender identifier];
    }
    return nil;
}

// After we change flags, reload FCP's TLK cache so they take effect live.
static void SKDebug_reloadTLKIfPossible(void) {
    Class tlkClass = NSClassFromString(@"TLKUserDefaults");
    if (tlkClass) {
        SEL sel = NSSelectorFromString(@"_loadUserDefaults");
        if ([tlkClass respondsToSelector:sel]) {
            ((void (*)(id, SEL))objc_msgSend)(tlkClass, sel);
        }
    }
}

static NSInteger SKDebug_currentLogLevelIndex(void) {
    id raw = [[NSUserDefaults standardUserDefaults] objectForKey:@"LogLevel"];
    if (!raw) return 2;  // FCP defaults to "info" when unset.
    NSInteger level = [raw integerValue];
    if (level < 0 || level >= (NSInteger)SKDebug_logLevelNames().count) return 2;
    return level;
}

static id SKDebug_vamlDebugMenu(void) {
    Class vamlClass = objc_getClass("FFVAMLDebugMenu");
    if (!vamlClass || ![vamlClass respondsToSelector:@selector(instance)]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(vamlClass, @selector(instance));
}

static NSInteger SKDebug_vamlMenuItemState(NSString *getterName, NSString *defaultsKey) {
    id vaml = SKDebug_vamlDebugMenu();
    SEL getter = NSSelectorFromString(getterName);
    if (vaml && [vaml respondsToSelector:getter]) {
        id item = ((id (*)(id, SEL))objc_msgSend)(vaml, getter);
        if ([item respondsToSelector:@selector(state)]) {
            return ((NSInteger (*)(id, SEL))objc_msgSend)(item, @selector(state));
        }
    }

    if (defaultsKey.length > 0) {
        return [[NSUserDefaults standardUserDefaults] boolForKey:defaultsKey]
            ? NSControlStateValueOn : NSControlStateValueOff;
    }
    return NSControlStateValueOff;
}

@implementation SpliceKitDebugController

+ (instancetype)shared {
    static SpliceKitDebugController *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[self alloc] init]; });
    return instance;
}

#pragma mark Checkbox actions
- (void)toggleBoolDefault:(id)sender {
    if (![sender isKindOfClass:[NSButton class]] && ![sender isKindOfClass:[NSMenuItem class]]) return;
    NSString *key = SKDebug_senderKey(sender);
    if (key.length == 0) return;

    BOOL current = [[NSUserDefaults standardUserDefaults] boolForKey:key];
    BOOL newValue = !current;
    [[NSUserDefaults standardUserDefaults] setBool:newValue forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];

    if ([sender isKindOfClass:[NSButton class]]) {
        [(NSButton *)sender setState:newValue ? NSControlStateValueOn : NSControlStateValueOff];
    } else {
        [(NSMenuItem *)sender setState:newValue ? NSControlStateValueOn : NSControlStateValueOff];
    }

    if ([key isEqualToString:@"LogUI"]) {
        if (newValue) [[SpliceKitLogPanel sharedPanel] showPanel];
        else [[SpliceKitLogPanel sharedPanel] hidePanel];
    }

    SKDebug_reloadTLKIfPossible();
    SpliceKit_log(@"Debug flag %@ -> %@", key, newValue ? @"YES" : @"NO");
}

- (void)setLogLevel:(id)sender {
    NSInteger level = -1;
    if ([sender isKindOfClass:[NSPopUpButton class]]) {
        level = [(NSPopUpButton *)sender indexOfSelectedItem];
    } else if ([sender isKindOfClass:[NSMenuItem class]]) {
        level = [(NSMenuItem *)sender tag];
    }
    if (level < 0 || level >= (NSInteger)SKDebug_logLevelNames().count) return;
    [[NSUserDefaults standardUserDefaults] setInteger:level forKey:@"LogLevel"];
    [[NSUserDefaults standardUserDefaults] synchronize];

    if ([sender isKindOfClass:[NSMenuItem class]]) {
        NSMenu *menu = [(NSMenuItem *)sender menu];
        for (NSMenuItem *item in menu.itemArray) {
            item.state = (item.tag == level) ? NSControlStateValueOn : NSControlStateValueOff;
        }
    }

    SpliceKit_log(@"ProAppSupport LogLevel -> %@", SKDebug_logLevelNames()[level]);
}

- (void)setIntDefault:(id)sender {
    // Used by CFPreferences integer popups (VideoDecoderLogLevelInNLE, FrameDropLogLevel).
    // The view's identifier stores the CFPreferences key; the popup's selected
    // index is the integer value (since items are titled 0..5).
    if (![sender isKindOfClass:[NSPopUpButton class]]) return;
    NSPopUpButton *popup = sender;
    NSString *key = SKDebug_senderKey(popup);
    if (key.length == 0) return;
    NSInteger value = popup.indexOfSelectedItem;
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)@(value),
                             kCFPreferencesCurrentApplication);
    CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
    SpliceKit_log(@"CFPreferences %@ -> %ld", key, (long)value);
}

#pragma mark Preset actions
- (void)applyPreset:(id)sender {
    NSString *preset = SKDebug_senderKey(sender);
    if (preset.length == 0) return;

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    void (^set)(NSString *, BOOL) = ^(NSString *key, BOOL val) {
        [d setBool:val forKey:key];
    };

    if ([preset isEqualToString:@"timeline_visual"]) {
        set(@"TLKShowItemLaneIndex", YES);
        set(@"TLKShowMisalignedEdges", YES);
        set(@"TLKShowRenderBar", YES);
        set(@"TLKShowHiddenGapItems", YES);
        set(@"TLKShowInvalidLayoutRects", YES);
        set(@"TLKDebugColorChangedObjects", YES);
    } else if ([preset isEqualToString:@"timeline_logging"]) {
        for (NSString *k in SKDebug_tlkLoggingFlags()) set(k, YES);
    } else if ([preset isEqualToString:@"performance"]) {
        set(@"TLKPerformanceMonitorEnabled", YES);
        CFPreferencesSetAppValue(CFSTR("VideoDecoderLogLevelInNLE"),
                                 (__bridge CFPropertyListRef)@(2),
                                 kCFPreferencesCurrentApplication);
        CFPreferencesSetAppValue(CFSTR("FrameDropLogLevel"),
                                 (__bridge CFPropertyListRef)@(2),
                                 kCFPreferencesCurrentApplication);
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
    } else if ([preset isEqualToString:@"render_debug"]) {
        set(@"DebugKeyItemVideoFilmstripsDisabled", YES);
        set(@"DebugKeyItemBackgroundDisabled", YES);
        set(@"DebugKeyItemAudioWaveformsDisabled", YES);
        set(@"TLKDisableItemContents", YES);
        set(@"GPU_LOGGING", YES);
    } else if ([preset isEqualToString:@"verbose_logging"]) {
        [d setInteger:0 forKey:@"LogLevel"];
        set(@"LogUI", YES);
        set(@"LogThread", YES);
        set(@"EnableScheduledReadAudioLogging", YES);
    } else if ([preset isEqualToString:@"all_off"]) {
        for (NSString *k in SKDebug_tlkVisualFlags()) [d removeObjectForKey:k];
        for (NSString *k in SKDebug_tlkLoggingFlags()) [d removeObjectForKey:k];
        for (NSString *k in SKDebug_renderFlags()) [d removeObjectForKey:k];
        for (NSString *k in SKDebug_fcpBehaviorFlags()) [d removeObjectForKey:k];
        [d removeObjectForKey:@"LogLevel"];
        [d removeObjectForKey:@"LogUI"];
        [d removeObjectForKey:@"LogThread"];
        [d removeObjectForKey:@"LogCategory"];
        [d removeObjectForKey:@"EnableScheduledReadAudioLogging"];
        // Clear CFPreferences keys set by the performance preset and popup UI
        CFPreferencesSetAppValue(CFSTR("VideoDecoderLogLevelInNLE"), NULL,
                                 kCFPreferencesCurrentApplication);
        CFPreferencesSetAppValue(CFSTR("FrameDropLogLevel"), NULL,
                                 kCFPreferencesCurrentApplication);
        CFPreferencesSetAppValue(CFSTR("GPU_LOGGING"), NULL,
                                 kCFPreferencesCurrentApplication);
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
    }

    [d synchronize];
    SKDebug_reloadTLKIfPossible();
    SpliceKit_log(@"Applied debug preset: %@", preset);
}

#pragma mark FCP-native debug actions
- (void)toggleCGContextDraw:(id)sender {
    // FCP 12.0 ships this selector as an empty stub in release builds, so keep
    // the behavior explicit instead of surfacing a dead-looking action.
    (void)sender;
    SpliceKit_log(@"PEAppController.toggleDebugCGContextDraw: is a no-op in this FCP build");
}

- (void)toggleSaveSearchResults:(id)sender {
    Class vamlClass = objc_getClass("FFVAMLDebugMenu");
    if (!vamlClass) return;
    id vaml = ((id (*)(id, SEL))objc_msgSend)(vamlClass, @selector(instance));
    SEL sel = NSSelectorFromString(@"toggleSaveSearchResults");
    if ([vaml respondsToSelector:sel]) {
        ((void (*)(id, SEL))objc_msgSend)(vaml, sel);
        if ([sender isKindOfClass:[NSMenuItem class]]) {
            [(NSMenuItem *)sender setState:SKDebug_vamlMenuItemState(@"saveSearchMenuItem", nil)];
        }
    }
}

- (void)toggleSaveTranscription:(id)sender {
    Class vamlClass = objc_getClass("FFVAMLDebugMenu");
    if (!vamlClass) return;
    id vaml = ((id (*)(id, SEL))objc_msgSend)(vamlClass, @selector(instance));
    SEL sel = NSSelectorFromString(@"toggleSaveTranscription");
    if ([vaml respondsToSelector:sel]) {
        ((void (*)(id, SEL))objc_msgSend)(vaml, sel);
        if ([sender isKindOfClass:[NSMenuItem class]]) {
            [(NSMenuItem *)sender setState:SKDebug_vamlMenuItemState(@"saveTranscriptionMenuItem",
                                                                    @"FFVAMLSaveTranscription")];
        }
    }
}

static const char kFramerateMonitorKey = '\0';

#pragma mark Framerate monitor
- (void)startFramerateMonitor:(id)sender {
    Class hmd = NSClassFromString(@"HMDFramerate");
    if (!hmd) {
        SpliceKit_log(@"HMDFramerate class not found");
        return;
    }
    id monitor = [[hmd alloc] init];
    SEL startSel = NSSelectorFromString(@"startLogging:");
    if ([monitor respondsToSelector:startSel]) {
        ((void (*)(id, SEL, float))objc_msgSend)(monitor, startSel, 2.0f);
        // Retain the monitor in an associated object so it's not deallocated.
        objc_setAssociatedObject(self, &kFramerateMonitorKey, monitor,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SpliceKit_log(@"HMD framerate monitor started (2.0s interval). ProCore only logs while HMD rendering is active.");
    }
}

- (void)stopFramerateMonitor:(id)sender {
    id monitor = objc_getAssociatedObject(self, &kFramerateMonitorKey);
    if (!monitor) return;
    SEL stopSel = NSSelectorFromString(@"stopLogging");
    if ([monitor respondsToSelector:stopSel]) {
        ((void (*)(id, SEL))objc_msgSend)(monitor, stopSel);
    }
    objc_setAssociatedObject(self, &kFramerateMonitorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SpliceKit_log(@"Framerate monitor stopped");
}

#pragma mark User defaults reset (from the module's own clearUserDefaults:)
- (void)clearAllDebugFlags:(id)sender {
    // Uses the module's own clearUserDefaults: if we have a handle to it;
    // otherwise falls through to our own per-key clear.
    id module = self.debugPrefsModule;
    SEL sel = NSSelectorFromString(@"clearUserDefaults:");
    if (module && [module respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(module, sel, sender);
        return;
    }
    // Direct clear fallback — mirrors the all_off preset logic exactly.
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    for (NSString *k in SKDebug_tlkVisualFlags()) [d removeObjectForKey:k];
    for (NSString *k in SKDebug_tlkLoggingFlags()) [d removeObjectForKey:k];
    for (NSString *k in SKDebug_renderFlags()) [d removeObjectForKey:k];
    for (NSString *k in SKDebug_fcpBehaviorFlags()) [d removeObjectForKey:k];
    [d removeObjectForKey:@"LogLevel"];
    [d removeObjectForKey:@"LogUI"];
    [d removeObjectForKey:@"LogThread"];
    [d removeObjectForKey:@"LogCategory"];
    [d removeObjectForKey:@"EnableScheduledReadAudioLogging"];
    [d synchronize];
    // Clear CFPreferences keys
    CFPreferencesSetAppValue(CFSTR("VideoDecoderLogLevelInNLE"), NULL,
                             kCFPreferencesCurrentApplication);
    CFPreferencesSetAppValue(CFSTR("FrameDropLogLevel"), NULL,
                             kCFPreferencesCurrentApplication);
    CFPreferencesSetAppValue(CFSTR("GPU_LOGGING"), NULL,
                             kCFPreferencesCurrentApplication);
    CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
    SKDebug_reloadTLKIfPossible();
}

#pragma mark NSMenuDelegate — sync checkbox state with NSUserDefaults
- (void)menuNeedsUpdate:(NSMenu *)menu {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSInteger currentLogLevel = SKDebug_currentLogLevelIndex();
    for (NSMenuItem *item in menu.itemArray) {
        NSString *key = [item representedObject];
        if ([key isKindOfClass:[NSString class]] && [key length] > 0 && item.action == @selector(toggleBoolDefault:)) {
            BOOL on = [d boolForKey:key];
            item.state = on ? NSControlStateValueOn : NSControlStateValueOff;
        } else if (item.action == @selector(setLogLevel:)) {
            item.state = (item.tag == currentLogLevel) ? NSControlStateValueOn : NSControlStateValueOff;
        } else if (item.action == @selector(toggleSaveSearchResults:)) {
            item.state = SKDebug_vamlMenuItemState(@"saveSearchMenuItem", nil);
        } else if (item.action == @selector(toggleSaveTranscription:)) {
            item.state = SKDebug_vamlMenuItemState(@"saveTranscriptionMenuItem",
                                                   @"FFVAMLSaveTranscription");
        }
    }
}

@end
