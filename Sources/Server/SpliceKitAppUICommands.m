//
//  SpliceKitAppUICommands.m
//  Exposes application menus and the command palette, including AI commands.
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
    NSString *query = SpliceKit_jsonString(params[@"query"] ?: @"");
    if (!query) return @{@"error": @"query must be a string"};
    NSNumber *limitValue = SpliceKit_jsonNumber(params[@"limit"] ?: @20);
    if (!limitValue || limitValue.doubleValue < 0) return @{@"error": @"limit must be a nonnegative number"};
    NSUInteger limit = limitValue.unsignedIntegerValue ?: 20;
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        NSArray<SpliceKitCommand *> *matches = [[SpliceKitCommandPalette sharedPalette] searchCommands:query];
        NSUInteger count = MIN(matches.count, limit);
        NSMutableArray *items = [NSMutableArray arrayWithCapacity:count];
        for (NSUInteger i = 0; i < count; i++) {
            SpliceKitCommand *cmd = matches[i];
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
        result = @{@"commands": items, @"total": @(matches.count)};
    });
    return result ?: @{@"error": @"Could not search commands"};
}

NSDictionary *SpliceKit_handleCommandExecute(NSDictionary *params) {
    NSString *action = SpliceKit_jsonString(params[@"action"]);
    NSString *type = SpliceKit_jsonString(params[@"type"] ?: @"timeline");
    if (!action) return @{@"error": @"action parameter required"};
    if (!type) return @{@"error": @"type must be a string"};
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        result = [[SpliceKitCommandPalette sharedPalette] executeCommand:action type:type];
    });
    return result ?: @{@"error": @"Could not execute command"};
}

NSDictionary *SpliceKit_handleCommandAI(NSDictionary *params) {
    NSString *query = SpliceKit_jsonString(params[@"query"]);
    if (!query) return @{@"error": @"query parameter required"};
    if ([NSThread isMainThread]) return @{@"error": @"Command AI cannot wait on the main thread"};

    // Allow overriding the engine via params: "engine": "standard" | "agentic" | "gemma"
    NSString *engineOverride = SpliceKit_jsonString(params[@"engine"]);
    if (params[@"engine"] && !engineOverride) return @{@"error": @"engine must be a string"};
    __block SpliceKitCommandPalette *palette = nil;
    __block SpliceKitAIEngine engine;
    SpliceKit_executeOnMainThread(^{
        palette = [SpliceKitCommandPalette sharedPalette];
        engine = palette.aiEngine;
    });
    if (!palette) return @{@"error": @"Command palette unavailable"};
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

    [palette executeNaturalLanguage:query
        completion:^(NSArray<NSDictionary *> *actions, NSString *error) {
            if (error) {
                result = @{@"error": error};
            } else {
                result = @{@"actions": actions ?: @[], @"count": @(actions.count)};
            }
            dispatch_semaphore_signal(sem);
        }];

    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 60LL * NSEC_PER_SEC)) != 0) {
        return @{@"error": @"AI request timed out"};
    }
    return result;
}

NSDictionary *SpliceKit_handleCommandAIGemma(NSDictionary *params) {
    NSString *query = SpliceKit_jsonString(params[@"query"]);
    if (!query) return @{@"error": @"query parameter required"};
    NSString *model = SpliceKit_jsonString(params[@"model"]);
    if (params[@"model"] && !model.length) return @{@"error": @"model must be a nonempty string"};
    if ([NSThread isMainThread]) return @{@"error": @"Gemma AI cannot wait on the main thread"};

    __block NSDictionary *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    SpliceKit_executeOnMainThread(^{
        SpliceKitCommandPalette *palette = [SpliceKitCommandPalette sharedPalette];
        if (model) palette.gemmaModel = model;
        [palette executeNaturalLanguageGemma:query completion:^(NSString *summary, NSString *error) {
            result = error ? @{@"error": error} : @{@"summary": summary ?: @"Done."};
            dispatch_semaphore_signal(sem);
        }];
    });

    // Multi-turn loops take longer than single-shot AI.
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300LL * NSEC_PER_SEC)) != 0) {
        return @{@"error": @"Gemma AI request timed out"};
    }
    return result;
}

NSDictionary *SpliceKit_handleCommandAIAppleAgentic(NSDictionary *params) {
    NSString *query = SpliceKit_jsonString(params[@"query"]);
    if (!query) return @{@"error": @"query parameter required"};
    if ([NSThread isMainThread]) return @{@"error": @"Apple Intelligence+ cannot wait on the main thread"};

    __block NSDictionary *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    SpliceKit_executeOnMainThread(^{
        [[SpliceKitCommandPalette sharedPalette] executeNaturalLanguageAppleAgentic:query
            completion:^(NSString *summary, NSString *error) {
                result = error ? @{@"error": error} : @{@"summary": summary ?: @"Done."};
                dispatch_semaphore_signal(sem);
            }];
    });

    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300LL * NSEC_PER_SEC)) != 0) {
        return @{@"error": @"Apple Intelligence+ request timed out"};
    }
    return result;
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
