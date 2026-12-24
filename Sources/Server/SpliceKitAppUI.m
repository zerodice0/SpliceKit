//
//  SpliceKitAppUI.m
//  Command palette, menus, panels, workspaces, roles and tools.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Command Palette Handlers
NSDictionary *SpliceKit_handleCommandShow(NSDictionary *params) {
    SpliceKit_executeOnMainThread(^{
        [[SpliceKitCommandPalette sharedPalette] showPalette];
    });
    return @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleCommandHide(NSDictionary *params) {
    SpliceKit_executeOnMainThread(^{
        [[SpliceKitCommandPalette sharedPalette] hidePalette];
    });
    return @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleCommandSearch(NSDictionary *params) {
    NSString *query = params[@"query"] ?: @"";
    NSArray<SpliceKitCommand *> *results = [[SpliceKitCommandPalette sharedPalette] searchCommands:query];
    NSMutableArray *items = [NSMutableArray array];
    NSUInteger limit = [params[@"limit"] unsignedIntegerValue] ?: 20;
    for (NSUInteger i = 0; i < MIN(results.count, limit); i++) {
        SpliceKitCommand *cmd = results[i];
        [items addObject:@{
            @"name": cmd.name ?: @"",
            @"action": cmd.action ?: @"",
            @"type": cmd.type ?: @"",
            @"category": cmd.categoryName ?: @"",
            @"detail": cmd.detail ?: @"",
            @"shortcut": cmd.shortcut ?: @"",
            @"score": @(cmd.score),
        }];
    }
    return @{@"commands": items, @"total": @(results.count)};
}

NSDictionary *SpliceKit_handleCommandExecute(NSDictionary *params) {
    NSString *action = params[@"action"];
    NSString *type = params[@"type"] ?: @"timeline";
    if (!action) return @{@"error": @"action parameter required"};
    return [[SpliceKitCommandPalette sharedPalette] executeCommand:action type:type];
}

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

NSDictionary *SpliceKit_handleCommandAI(NSDictionary *params) {
    NSString *query = params[@"query"];
    if (!query) return @{@"error": @"query parameter required"};

    // Allow overriding the engine via params: "engine": "standard" | "agentic" | "gemma"
    NSString *engineOverride = params[@"engine"];
    SpliceKitAIEngine engine = [SpliceKitCommandPalette sharedPalette].aiEngine;
    if ([engineOverride isEqualToString:@"standard"]) {
        engine = SpliceKitAIEngineAppleIntelligence;
    } else if ([engineOverride isEqualToString:@"agentic"]) {
        engine = SpliceKitAIEngineAppleAgentic;
    } else if ([engineOverride isEqualToString:@"gemma"]) {
        engine = SpliceKitAIEngineGemma4;
    }

    // Route to the configured AI engine
    if (engine == SpliceKitAIEngineAppleAgentic) {
        return SpliceKit_handleCommandAIAppleAgentic(params);
    }
    if (engine == SpliceKitAIEngineGemma4) {
        return SpliceKit_handleCommandAIGemma(params);
    }

    // Default: non-agentic Apple Intelligence
    __block NSDictionary *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    [[SpliceKitCommandPalette sharedPalette] executeNaturalLanguage:query
        completion:^(NSArray<NSDictionary *> *actions, NSString *error) {
            if (error) {
                result = @{@"error": error};
            } else {
                result = @{@"actions": actions ?: @[], @"count": @(actions.count)};
            }
            dispatch_semaphore_signal(sem);
        }];

    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
    return result ?: @{@"error": @"AI request timed out"};
}

NSDictionary *SpliceKit_handleCommandAIGemma(NSDictionary *params) {
    NSString *query = params[@"query"];
    if (!query) return @{@"error": @"query parameter required"};

    NSString *model = params[@"model"];
    if (model) {
        [SpliceKitCommandPalette sharedPalette].gemmaModel = model;
    }

    __block NSDictionary *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    [[SpliceKitCommandPalette sharedPalette] executeNaturalLanguageGemma:query
        completion:^(NSString *summary, NSString *error) {
            if (error) {
                result = @{@"error": error};
            } else {
                result = @{@"summary": summary ?: @"Done."};
            }
            dispatch_semaphore_signal(sem);
        }];

    // 5 minute timeout — multi-turn loops take longer than single-shot AI
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC));
    return result ?: @{@"error": @"Gemma AI request timed out"};
}

NSDictionary *SpliceKit_handleCommandAIAppleAgentic(NSDictionary *params) {
    NSString *query = params[@"query"];
    if (!query) return @{@"error": @"query parameter required"};

    __block NSDictionary *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    [[SpliceKitCommandPalette sharedPalette] executeNaturalLanguageAppleAgentic:query
        completion:^(NSString *summary, NSString *error) {
            if (error) {
                result = @{@"error": error};
            } else {
                result = @{@"summary": summary ?: @"Done."};
            }
            dispatch_semaphore_signal(sem);
        }];

    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC));
    return result ?: @{@"error": @"Apple Intelligence+ request timed out"};
}

#pragma mark - Menu Execute Handler
//
// Navigate and click any FCP menu item by path, e.g. ["File", "New", "Project..."].
// This is the escape hatch for actions that don't have a known ObjC selector.
//
NSDictionary *SpliceKit_handleMenuExecute(NSDictionary *params) {
    NSArray *menuPath = params[@"menuPath"];
    if (!menuPath || menuPath.count < 2) {
        return @{@"error": @"menuPath array required (e.g. [\"File\", \"New\", \"Project...\"])"};
    }

    BOOL dryRun = [params[@"dry_run"] boolValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));
            NSMenu *mainMenu = ((id (*)(id, SEL))objc_msgSend)(app, @selector(mainMenu));
            if (!mainMenu) {
                result = @{@"error": @"No main menu found"};
                return;
            }

            // Navigate through the menu hierarchy
            NSMenu *currentMenu = mainMenu;
            NSMenuItem *targetItem = nil;

            for (NSUInteger i = 0; i < menuPath.count; i++) {
                NSString *title = menuPath[i];
                NSMenuItem *item = nil;

                // Search for matching menu item (case-insensitive, trimmed)
                for (NSInteger j = 0; j < [currentMenu numberOfItems]; j++) {
                    NSMenuItem *candidate = [currentMenu itemAtIndex:j];
                    NSString *candidateTitle = [candidate title];
                    // Match exact or without trailing ellipsis/dots
                    if ([candidateTitle caseInsensitiveCompare:title] == NSOrderedSame ||
                        [[candidateTitle stringByReplacingOccurrencesOfString:@"…" withString:@""]
                            caseInsensitiveCompare:
                            [title stringByReplacingOccurrencesOfString:@"..." withString:@""]] == NSOrderedSame ||
                        [[candidateTitle stringByReplacingOccurrencesOfString:@"…" withString:@""]
                            caseInsensitiveCompare:title] == NSOrderedSame) {
                        item = candidate;
                        break;
                    }
                }

                if (!item) {
                    // Build list of available items for error message
                    NSMutableArray *available = [NSMutableArray array];
                    for (NSInteger j = 0; j < [currentMenu numberOfItems]; j++) {
                        NSMenuItem *candidate = [currentMenu itemAtIndex:j];
                        if (![candidate isSeparatorItem]) {
                            [available addObject:[candidate title]];
                        }
                    }
                    result = @{@"error": [NSString stringWithFormat:@"Menu item '%@' not found. Available: %@",
                                title, [available componentsJoinedByString:@", "]]};
                    return;
                }

                if (i == menuPath.count - 1) {
                    // Last item - this is the target
                    targetItem = item;
                } else {
                    // Navigate into submenu
                    NSMenu *submenu = [item submenu];
                    if (!submenu) {
                        result = @{@"error": [NSString stringWithFormat:@"'%@' has no submenu", title]};
                        return;
                    }
                    currentMenu = submenu;
                }
            }

            if (!targetItem) {
                result = @{@"error": @"Target menu item not found"};
                return;
            }

            SEL action = [targetItem action];
            id target = [targetItem target];
            NSString *itemTitle = [targetItem title];
            BOOL enabled = [targetItem isEnabled];

            // dry_run=true: describe what would fire without firing it. Use
            // validateMenuItem: to probe the intended target; modal detection
            // is a heuristic based on trailing ellipsis in the menu title.
            if (dryRun) {
                BOOL validates = enabled;
                id validateTarget = target;
                if (action) {
                    if (target && [target respondsToSelector:@selector(validateMenuItem:)]) {
                        @try {
                            validates = ((BOOL (*)(id, SEL, id))objc_msgSend)(
                                target, @selector(validateMenuItem:), targetItem);
                        } @catch (NSException *e) { validates = enabled; }
                    } else if (!target) {
                        // Responder-chain action — walk the chain to see who'd handle it.
                        id responder = [[app keyWindow] firstResponder];
                        while (responder) {
                            if ([responder respondsToSelector:action]) {
                                validateTarget = responder;
                                break;
                            }
                            responder = [responder nextResponder];
                        }
                    }
                }
                BOOL likelyModal = [itemTitle hasSuffix:@"…"] || [itemTitle hasSuffix:@"..."];
                result = @{
                    @"dry_run": @YES,
                    @"menuItem": itemTitle ?: @"",
                    @"enabled": @(enabled),
                    @"validates": @(validates),
                    @"action": action ? NSStringFromSelector(action) : [NSNull null],
                    @"target_class": validateTarget
                                     ? NSStringFromClass([validateTarget class])
                                     : @"responder chain",
                    @"likely_modal": @(likelyModal),
                    @"would_fire": @(enabled && action != NULL),
                    @"note": @"No action was performed. Remove dry_run=true to execute.",
                };
                return;
            }

            if (!enabled) {
                result = @{@"error": [NSString stringWithFormat:@"Menu item '%@' is disabled",
                            itemTitle]};
                return;
            }

            // Execute the menu item's action
            if (action) {
                if (target) {
                    ((void (*)(id, SEL, id))objc_msgSend)(target, action, targetItem);
                } else {
                    // Send through responder chain
                    ((BOOL (*)(id, SEL, SEL, id, id))objc_msgSend)(
                        app, @selector(sendAction:to:from:), action, nil, targetItem);
                }
                result = @{@"status": @"ok", @"menuItem": itemTitle ?: @"",
                          @"action": NSStringFromSelector(action)};
            } else {
                result = @{@"error": @"Menu item has no action"};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Menu execute failed"};
}

NSDictionary *SpliceKit_handleMenuList(NSDictionary *params) {
    NSString *menuName = params[@"menu"]; // optional: specific top-level menu
    NSNumber *depth = params[@"depth"] ?: @(2);

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));
            NSMenu *mainMenu = ((id (*)(id, SEL))objc_msgSend)(app, @selector(mainMenu));
            if (!mainMenu) {
                result = @{@"error": @"No main menu found"};
                return;
            }

            // Recursive helper to build menu tree
            __block id __weak (^weakBuildMenu)(NSMenu *, int);
            __block id (^buildMenu)(NSMenu *, int);
            weakBuildMenu = buildMenu = ^id(NSMenu *menu, int maxDepth) {
                NSMutableArray *items = [NSMutableArray array];
                for (NSInteger i = 0; i < [menu numberOfItems]; i++) {
                    NSMenuItem *item = [menu itemAtIndex:i];
                    if ([item isSeparatorItem]) continue;

                    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
                    entry[@"title"] = [item title];
                    entry[@"enabled"] = @([item isEnabled]);
                    entry[@"checked"] = @([item state] == NSControlStateValueOn);

                    NSString *shortcut = [item keyEquivalent];
                    if (shortcut.length > 0) {
                        NSMutableString *combo = [NSMutableString string];
                        NSEventModifierFlags mods = [item keyEquivalentModifierMask];
                        if (mods & NSEventModifierFlagCommand) [combo appendString:@"⌘"];
                        if (mods & NSEventModifierFlagShift) [combo appendString:@"⇧"];
                        if (mods & NSEventModifierFlagOption) [combo appendString:@"⌥"];
                        if (mods & NSEventModifierFlagControl) [combo appendString:@"⌃"];
                        [combo appendString:shortcut];
                        entry[@"shortcut"] = combo;
                    }

                    if ([item hasSubmenu] && maxDepth > 0) {
                        entry[@"submenu"] = weakBuildMenu([item submenu], maxDepth - 1);
                    } else if ([item hasSubmenu]) {
                        entry[@"hasSubmenu"] = @YES;
                    }

                    [items addObject:entry];
                }
                return items;
            };

            if (menuName) {
                // Find specific top-level menu
                for (NSInteger i = 0; i < [mainMenu numberOfItems]; i++) {
                    NSMenuItem *item = [mainMenu itemAtIndex:i];
                    if ([[item title] caseInsensitiveCompare:menuName] == NSOrderedSame && [item hasSubmenu]) {
                        result = @{@"menu": menuName, @"items": buildMenu([item submenu], depth.intValue)};
                        return;
                    }
                }
                result = @{@"error": [NSString stringWithFormat:@"Menu '%@' not found", menuName]};
            } else {
                // List all top-level menus
                result = @{@"menus": buildMenu(mainMenu, depth.intValue)};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Menu list failed"};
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
