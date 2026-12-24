//
//  SpliceKitAppUI.m
//  Handles panels, workspaces, roles, timeline focus, and tools.
//

#import "SpliceKitServerInternal.h"

NSDictionary *SpliceKit_handleDualTimelineStatus(NSDictionary *params) {
    return SpliceKit_dualTimelineStatus();
}

NSDictionary *SpliceKit_handleDualTimelineOpen(NSDictionary *params) {
    return SpliceKit_dualTimelineOpen(params ?: @{});
}

NSDictionary *SpliceKit_handleDualTimelineSyncRoot(NSDictionary *params) {
    return SpliceKit_dualTimelineSyncRoot(params ?: @{});
}

NSDictionary *SpliceKit_handleDualTimelineOpenSelectedInSecondary(NSDictionary *params) {
    return SpliceKit_dualTimelineOpenSelectedInSecondary(params ?: @{});
}

NSDictionary *SpliceKit_handleDualTimelineFocus(NSDictionary *params) {
    return SpliceKit_dualTimelineFocus(params ?: @{});
}

NSDictionary *SpliceKit_handleDualTimelineClose(NSDictionary *params) {
    return SpliceKit_dualTimelineClose(params ?: @{});
}

NSDictionary *SpliceKit_handleDualTimelineTogglePanel(NSDictionary *params) {
    return SpliceKit_dualTimelineTogglePanel(params ?: @{});
}

#pragma mark - View/Panel Toggle Handler
NSDictionary *SpliceKit_handleViewToggle(NSDictionary *params) {
    NSString *panel = params[@"panel"];
    if (!panel) return @{@"error": @"panel parameter required"};

    // Map panel names to selectors
    NSDictionary *panelMap = @{
        @"inspector":       @"toggleInspector:",
        @"timeline":        @"toggleTimeline:",
        @"browser":         @"toggleBrowser:",
        @"eventViewer":     @"toggleEventViewer:",
        @"effectsBrowser":  @"toggleEffectsBrowser:",
        @"transitionsBrowser": @"toggleTransitionsBrowser:",
        @"videoScopes":     @"toggleVideoScopes:",
        @"histogram":       @"toggleHistogram:",
        @"vectorscope":     @"toggleVectorscope:",
        @"waveform":        @"toggleWaveformMonitor:",
        @"audioMeter":      @"toggleAudioMeters:",
        @"keywordEditor":   @"toggleKeywordEditor:",
        @"timelineIndex":   @"toggleTimelineIndex:",
        @"precisionEditor": @"showPrecisionEditor:",
        @"retimeEditor":    @"toggleRetimeEditor:",
        @"audioCurves":     @"toggleAudioCurves:",
        @"videoAnimation":  @"showTimelineCurveEditor:",
        @"audioAnimation":  @"showTimelineCurveEditor:",
        @"multicamViewer":  @"toggleAngleViewer:",
        @"360viewer":       @"toggle360Viewer:",
        @"fullscreenViewer": @"toggleFullScreenViewer:",
        @"backgroundTasks": @"goToBackgroundTaskList:",
        @"voiceover":       @"toggleVoiceoverRecordView:",
        @"comparisonViewer": @"toggleComparisonViewer:",
    };

    NSString *selector = panelMap[panel];
    if (!selector) {
        return @{@"error": [NSString stringWithFormat:@"Unknown panel '%@'. Available: %@",
                    panel, [[panelMap allKeys] componentsJoinedByString:@", "]]};
    }

    return SpliceKit_sendAppAction(selector);
}

#pragma mark - Workspace Handler
NSDictionary *SpliceKit_handleWorkspace(NSDictionary *params) {
    NSString *workspace = params[@"workspace"];
    if (!workspace) return @{@"error": @"workspace parameter required"};

    NSDictionary *workspaceMap = @{
        @"default":       @"Default",
        @"organize":      @"Organize",
        @"colorEffects":  @"Color & Effects",
        @"dualDisplays":  @"Dual Displays",
    };

    NSString *menuTitle = workspaceMap[workspace];
    if (!menuTitle) {
        return @{@"error": [NSString stringWithFormat:@"Unknown workspace '%@'. Available: default, organize, colorEffects, dualDisplays", workspace]};
    }

    return SpliceKit_handleMenuExecute(@{@"menuPath": @[@"Window", @"Workspaces", menuTitle]});
}

#pragma mark - Roles Handler
NSDictionary *SpliceKit_handleRolesAssign(NSDictionary *params) {
    NSString *roleType = params[@"type"]; // "audio", "video", "caption"
    NSString *roleName = params[@"role"]; // e.g. "Dialogue", "Music", "Effects"
    if (!roleType || !roleName) {
        return @{@"error": @"type and role parameters required"};
    }

    // Build the menu path
    NSString *menuCategory;
    if ([roleType isEqualToString:@"audio"]) menuCategory = @"Assign Audio Roles";
    else if ([roleType isEqualToString:@"video"]) menuCategory = @"Assign Video Roles";
    else if ([roleType isEqualToString:@"caption"]) menuCategory = @"Assign Caption Roles";
    else return @{@"error": @"type must be 'audio', 'video', or 'caption'"};

    return SpliceKit_handleMenuExecute(@{@"menuPath": @[@"Modify", menuCategory, roleName]});
}

#pragma mark - Tool Selection Handler
NSDictionary *SpliceKit_handleToolSelect(NSDictionary *params) {
    NSString *tool = params[@"tool"];
    if (!tool) return @{@"error": @"tool parameter required"};

    NSDictionary *toolMap = @{
        @"select":    @"selectToolArrow:",
        @"trim":      @"selectToolTrim:",
        @"blade":     @"selectToolBlade:",
        @"position":  @"selectToolPlacement:",
        @"hand":      @"selectToolHand:",
        @"zoom":      @"selectToolZoom:",
        @"range":     @"selectToolRangeSelection:",
    };

    NSString *selector = toolMap[tool];
    if (!selector) {
        return @{@"error": [NSString stringWithFormat:@"Unknown tool '%@'. Available: %@",
                    tool, [[toolMap allKeys] componentsJoinedByString:@", "]]};
    }

    return SpliceKit_sendAppAction(selector);
}

#pragma mark - Spring-Loaded Blade Tool
//
// Hold Option to temporarily switch to the blade tool. Release to revert to the
// previous tool. Uses NSEvent flagsChanged monitor — no UI automation.
//
static NSString * const kSpliceKitSpringLoadedBlade = @"SpliceKitSpringLoadedBlade";
static id sSpringLoadedBladeMonitor = nil;
static BOOL sSpringLoadedBladeActive = NO;       // Option is held, blade tool is engaged
static NSString *sSpringLoadedBladePreviousTool = nil;  // tool selector to restore on release

// Map from selectTool* selectors back to tool names (for logging)
static NSString *SpliceKit_currentToolSelector(void) {
    // Query the timeline module's edit mode to determine current tool.
    // FFAnchoredTimelineModule tracks editMode as an int:
    //   0=arrow, 1=trim, 2=placement, 3=range, 4=zoom, 5=hand, 6=blade
    // We read it via the validate pattern: check which selectTool* action is "on".
    __block NSString *currentSelector = @"selectToolArrow:";

    SpliceKit_executeOnMainThread(^{
        @try {
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));

            // Try each tool selector — the one that validates as "on" is current.
            // FCP uses NSMenuItem validation to track tool state.
            NSArray *toolSelectors = @[
                @"selectToolArrow:",
                @"selectToolTrim:",
                @"selectToolBlade:",
                @"selectToolPlacement:",
                @"selectToolHand:",
                @"selectToolZoom:",
                @"selectToolRangeSelection:",
            ];

            for (NSString *selName in toolSelectors) {
                SEL sel = NSSelectorFromString(selName);
                // Create a temporary menu item to validate against
                NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"" action:sel keyEquivalent:@""];
                // Find the target responder
                id target = ((id (*)(id, SEL, SEL, id, id))objc_msgSend)(
                    app, @selector(targetForAction:to:from:), sel, nil, nil);
                if (target && [target respondsToSelector:@selector(validateMenuItem:)]) {
                    BOOL valid = ((BOOL (*)(id, SEL, id))objc_msgSend)(
                        target, @selector(validateMenuItem:), item);
                    if (valid && item.state == NSControlStateValueOn) {
                        currentSelector = selName;
                        break;
                    }
                }
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[SpringBlade] Failed to detect current tool: %@", e.reason);
        }
    });

    return currentSelector;
}

void SpliceKit_installSpringLoadedBlade(void) {
    if (sSpringLoadedBladeMonitor) return;  // Already installed

    sSpringLoadedBladeMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged
        handler:^NSEvent *(NSEvent *event) {
            BOOL optionDown = (event.modifierFlags & NSEventModifierFlagOption) != 0;

            if (optionDown && !sSpringLoadedBladeActive) {
                // Option just pressed — save current tool and switch to blade
                NSString *current = SpliceKit_currentToolSelector();
                if (![current isEqualToString:@"selectToolBlade:"]) {
                    sSpringLoadedBladePreviousTool = current;
                    sSpringLoadedBladeActive = YES;
                    SpliceKit_sendAppAction(@"selectToolBlade:");
                    SpliceKit_log(@"[SpringBlade] Option held — switched to blade (was %@)", current);
                }
            } else if (!optionDown && sSpringLoadedBladeActive) {
                // Option released — restore previous tool
                sSpringLoadedBladeActive = NO;
                if (sSpringLoadedBladePreviousTool) {
                    SpliceKit_sendAppAction(sSpringLoadedBladePreviousTool);
                    SpliceKit_log(@"[SpringBlade] Option released — restored %@", sSpringLoadedBladePreviousTool);
                    sSpringLoadedBladePreviousTool = nil;
                }
            }

            return event;  // Always pass through — don't consume modifier events
        }];

    SpliceKit_log(@"[SpringBlade] Installed: hold Option for blade, release to revert");
}

void SpliceKit_uninstallSpringLoadedBlade(void) {
    if (sSpringLoadedBladeMonitor) {
        [NSEvent removeMonitor:sSpringLoadedBladeMonitor];
        sSpringLoadedBladeMonitor = nil;
    }
    // If blade is currently active, restore previous tool
    if (sSpringLoadedBladeActive && sSpringLoadedBladePreviousTool) {
        SpliceKit_sendAppAction(sSpringLoadedBladePreviousTool);
    }
    sSpringLoadedBladeActive = NO;
    sSpringLoadedBladePreviousTool = nil;
    SpliceKit_log(@"[SpringBlade] Uninstalled");
}

BOOL SpliceKit_isSpringLoadedBladeEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id storedValue = [defaults objectForKey:kSpliceKitSpringLoadedBlade];
    if (!storedValue) return YES;  // Default enabled
    return [defaults boolForKey:kSpliceKitSpringLoadedBlade];
}

void SpliceKit_setSpringLoadedBladeEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kSpliceKitSpringLoadedBlade];
    if (enabled) {
        SpliceKit_installSpringLoadedBlade();
    } else {
        SpliceKit_uninstallSpringLoadedBlade();
    }
}
