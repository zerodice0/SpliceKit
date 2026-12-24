//
//  SpliceKitDialogs.m
//  dialog.* handlers, and automatic dismissal of known dialogs.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Auto-Dismiss Known Dialogs

// Check for and auto-dismiss known blocking dialogs (e.g. "video properties not recognized").
// Called before UI requests to clear stale dialogs that block interaction.
void SpliceKit_autoDismissBlockingDialogs(void) {
    SpliceKit_executeOnMainThread(^{
        @try {
            // Check for sheets on all windows
            for (NSWindow *window in [NSApp windows]) {
                NSWindow *sheet = [window attachedSheet];
                if (!sheet) continue;

                // Scan text labels in the sheet for known blocking messages
                NSMutableArray *labels = [NSMutableArray array];
                NSMutableArray *buttons = [NSMutableArray array];

                NSView *contentView = sheet.contentView;
                if (!contentView) continue;
                NSMutableArray *queue = [NSMutableArray arrayWithObject:contentView];
                for (NSUInteger idx = 0; idx < queue.count; idx++) {
                    NSView *view = queue[idx];

                    if ([view isKindOfClass:[NSTextField class]] && ![(NSTextField *)view isEditable]) {
                        NSString *val = [(NSTextField *)view stringValue];
                        if (val.length > 0) [labels addObject:val];
                    }
                    if ([view isKindOfClass:[NSButton class]]) {
                        [buttons addObject:(NSButton *)view];
                    }
                    NSArray *subs = [view subviews];
                    if (subs) [queue addObjectsFromArray:subs];
                }

                // Check for "video properties" dialog
                BOOL isVideoPropsDialog = NO;
                for (NSString *label in labels) {
                    if ([label localizedCaseInsensitiveContainsString:@"video properties"] &&
                        [label localizedCaseInsensitiveContainsString:@"not recognized"]) {
                        isVideoPropsDialog = YES;
                        break;
                    }
                }

                if (isVideoPropsDialog) {
                    // Click "Continue" or "OK" or the default button
                    for (NSButton *btn in buttons) {
                        NSString *title = [btn title] ?: @"";
                        if ([title localizedCaseInsensitiveContainsString:@"continue"] ||
                            [title localizedCaseInsensitiveContainsString:@"ok"] ||
                            [[btn keyEquivalent] isEqualToString:@"\r"]) {
                            [btn performClick:nil];
                            SpliceKit_log(@"Auto-dismissed 'video properties not recognized' dialog");
                            break;
                        }
                    }
                }
            }

            // Also check modal windows
            NSWindow *modalWindow = [NSApp modalWindow];
            NSView *modalContentView = modalWindow.contentView;
            if (modalContentView) {
                NSMutableArray *labels = [NSMutableArray array];
                NSMutableArray *queue = [NSMutableArray arrayWithObject:modalContentView];
                for (NSUInteger idx = 0; idx < queue.count; idx++) {
                    NSView *view = queue[idx];
                    if ([view isKindOfClass:[NSTextField class]] && ![(NSTextField *)view isEditable]) {
                        NSString *val = [(NSTextField *)view stringValue];
                        if (val.length > 0) [labels addObject:val];
                    }
                    NSArray *subs = [view subviews];
                    if (subs) [queue addObjectsFromArray:subs];
                }

                for (NSString *label in labels) {
                    if ([label localizedCaseInsensitiveContainsString:@"video properties"] &&
                        [label localizedCaseInsensitiveContainsString:@"not recognized"]) {
                        // Try to end the modal session
                        [NSApp stopModal];
                        [modalWindow close];
                        SpliceKit_log(@"Auto-dismissed modal 'video properties' dialog");
                        break;
                    }
                }
            }
        } @catch (NSException *e) {
            // Silently ignore - auto-dismiss is best-effort
        }
    });
}

#pragma mark - Dialog Detection & Interaction
//
// FCP shows modal dialogs (sheets) for various operations. These handlers detect
// open dialogs, read their buttons/fields/checkboxes, and interact with them
// programmatically — so MCP clients can handle dialogs without user intervention.
//

// Recursively collect UI elements from a view hierarchy
// Forward declarations for dialog helpers
static NSArray<NSButton *> *SpliceKit_findButtonsInView(NSView *root);

// Safe subview accessor - returns a COPY of the subviews array to avoid mutation crashes
static NSArray *SpliceKit_safeSubviews(NSView *view) {
    if (!view) return nil;
    @try {
        NSArray *subs = [view subviews];
        return subs ? [subs copy] : nil; // copy to avoid mutation during iteration
    } @catch (NSException *e) {
        return nil;
    }
}

static void SpliceKit_collectUIElements(NSView *view, NSMutableArray *buttons,
                                         NSMutableArray *textFields, NSMutableArray *labels,
                                         NSMutableArray *checkboxes, NSMutableArray *popups,
                                         int depth) {
    if (!view || depth > 15) return;

    NSArray *subviews = SpliceKit_safeSubviews(view);
    if (!subviews) return;

    for (NSView *subview in subviews) {
        if (!subview) continue;
        @try {
        if ([subview isKindOfClass:[NSButton class]]) {
            NSButton *btn = (NSButton *)subview;
            NSString *title = [btn title] ?: @"";
            NSInteger bezelStyle = [btn bezelStyle];
            BOOL isCheckbox = ([[btn className] containsString:@"Checkbox"] || [btn allowsMixedState]);
            if (isCheckbox) {
                [checkboxes addObject:@{
                    @"title": title,
                    @"checked": @([btn state] == NSControlStateValueOn),
                    @"enabled": @([btn isEnabled]),
                    @"tag": @([btn tag])
                }];
            } else if (title.length > 0) {
                [buttons addObject:@{
                    @"title": title,
                    @"enabled": @([btn isEnabled]),
                    @"tag": @([btn tag]),
                    @"keyEquivalent": [btn keyEquivalent] ?: @"",
                    @"bezelStyle": @(bezelStyle)
                }];
            }
        } else if ([subview isKindOfClass:[NSTextField class]]) {
            NSTextField *tf = (NSTextField *)subview;
            if ([tf isEditable]) {
                [textFields addObject:@{
                    @"value": [tf stringValue] ?: @"",
                    @"placeholder": [tf placeholderString] ?: @"",
                    @"editable": @YES,
                    @"tag": @([tf tag])
                }];
            } else {
                NSString *text = [tf stringValue] ?: @"";
                if (text.length > 0) {
                    [labels addObject:@{
                        @"text": text,
                        @"tag": @([tf tag])
                    }];
                }
            }
        } else if ([subview isKindOfClass:[NSPopUpButton class]]) {
            NSPopUpButton *popup = (NSPopUpButton *)subview;
            NSMutableArray *items = [NSMutableArray array];
            for (NSMenuItem *item in [popup itemArray]) {
                if (![item isSeparatorItem]) {
                    [items addObject:@{
                        @"title": [item title] ?: @"",
                        @"selected": @([popup selectedItem] == item)
                    }];
                }
            }
            [popups addObject:@{
                @"selectedTitle": [[popup titleOfSelectedItem] ?: @"" copy],
                @"items": items,
                @"tag": @([popup tag])
            }];
        } else if ([subview isKindOfClass:[NSSegmentedControl class]]) {
            NSSegmentedControl *seg = (NSSegmentedControl *)subview;
            NSMutableArray *segments = [NSMutableArray array];
            for (NSInteger i = 0; i < seg.segmentCount; i++) {
                [segments addObject:@{
                    @"label": [seg labelForSegment:i] ?: @"",
                    @"selected": @(seg.selectedSegment == i),
                    @"index": @(i)
                }];
            }
            [labels addObject:@{@"text": @"[segmented control]", @"segments": segments}];
        } else if ([subview isKindOfClass:[NSSlider class]]) {
            NSSlider *slider = (NSSlider *)subview;
            [labels addObject:@{
                @"text": @"[slider]",
                @"value": @([slider doubleValue]),
                @"min": @([slider minValue]),
                @"max": @([slider maxValue])
            }];
        }

        } @catch (NSException *e) {
            // Skip any view that throws when accessed
        }

        // Recurse into subviews
        SpliceKit_collectUIElements(subview, buttons, textFields, labels,
                                    checkboxes, popups, depth + 1);
    }
}

static NSDictionary *SpliceKit_describeWindow(NSWindow *window) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"title"] = [window title] ?: @"";
    info[@"class"] = NSStringFromClass([window class]);
    info[@"visible"] = @([window isVisible]);
    info[@"isSheet"] = @([window isSheet]);
    info[@"isModal"] = @(window == [NSApp modalWindow]);
    info[@"frame"] = NSStringFromRect([window frame]);

    NSMutableArray *buttons = [NSMutableArray array];
    NSMutableArray *textFields = [NSMutableArray array];
    NSMutableArray *labels = [NSMutableArray array];
    NSMutableArray *checkboxes = [NSMutableArray array];
    NSMutableArray *popups = [NSMutableArray array];

    SpliceKit_collectUIElements([window contentView], buttons, textFields,
                                labels, checkboxes, popups, 0);

    info[@"buttons"] = buttons;
    info[@"textFields"] = textFields;
    info[@"labels"] = labels;
    info[@"checkboxes"] = checkboxes;
    info[@"popups"] = popups;

    return info;
}

NSDictionary *SpliceKit_handleDialogDetect(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));

            NSMutableArray *dialogs = [NSMutableArray array];

            // Check for modal window
            NSWindow *modalWindow = [NSApp modalWindow];
            if (modalWindow) {
                NSMutableDictionary *d = [SpliceKit_describeWindow(modalWindow) mutableCopy];
                d[@"type"] = @"modal";
                [dialogs addObject:d];
            }

            // Check for sheets on all windows
            for (NSWindow *window in [NSApp windows]) {
                NSWindow *sheet = [window attachedSheet];
                if (sheet) {
                    NSMutableDictionary *d = [SpliceKit_describeWindow(sheet) mutableCopy];
                    d[@"type"] = @"sheet";
                    d[@"parentWindow"] = [window title] ?: @"";
                    [dialogs addObject:d];
                }
            }

            // Check for any visible panels (alerts, floating windows, etc.)
            for (NSWindow *window in [NSApp windows]) {
                if (![window isVisible]) continue;
                if (modalWindow && window == modalWindow) continue;

                // Check if this is a panel/alert type window
                BOOL isPanel = [window isKindOfClass:[NSPanel class]];
                BOOL isAlert = [window isKindOfClass:NSClassFromString(@"NSAlertPanel") ?: [NSNull class]];
                BOOL isSheet = [window isSheet];
                BOOL isProgressPanel = [[window className] containsString:@"Progress"];
                BOOL isSharePanel = [[window className] containsString:@"Share"];

                // Check FCP-specific dialog classes
                NSString *className = NSStringFromClass([window class]);
                BOOL isFCPDialog = [className hasPrefix:@"FF"] && (
                    [className containsString:@"Panel"] ||
                    [className containsString:@"Sheet"] ||
                    [className containsString:@"Alert"] ||
                    [className containsString:@"Dialog"] ||
                    [className containsString:@"Progress"] ||
                    [className containsString:@"Window"] // Custom windows
                );

                if (isAlert || isProgressPanel || isSharePanel || isFCPDialog) {
                    NSMutableDictionary *d = [SpliceKit_describeWindow(window) mutableCopy];
                    d[@"type"] = isAlert ? @"alert" : (isProgressPanel ? @"progress" :
                                  (isSharePanel ? @"share" : @"panel"));
                    // Avoid duplicates
                    BOOL isDupe = NO;
                    for (NSDictionary *existing in dialogs) {
                        if ([existing[@"title"] isEqualToString:d[@"title"]] &&
                            [existing[@"class"] isEqualToString:d[@"class"]]) {
                            isDupe = YES; break;
                        }
                    }
                    if (!isDupe) [dialogs addObject:d];
                }

                // Also check for NSAlert-style windows (they have specific structure)
                if (isPanel && !isSheet) {
                    NSArray *buttons = [window contentView].subviews;
                    BOOL hasAlertButton = NO;
                    for (NSView *v in buttons) {
                        if ([v isKindOfClass:[NSButton class]] &&
                            [[(NSButton *)v keyEquivalent] isEqualToString:@"\r"]) {
                            hasAlertButton = YES;
                            break;
                        }
                    }
                    if (hasAlertButton) {
                        NSMutableDictionary *d = [SpliceKit_describeWindow(window) mutableCopy];
                        d[@"type"] = @"alert";
                        BOOL isDupe = NO;
                        for (NSDictionary *existing in dialogs) {
                            if ([existing[@"title"] isEqualToString:d[@"title"]]) {
                                isDupe = YES; break;
                            }
                        }
                        if (!isDupe) [dialogs addObject:d];
                    }
                }
            }

            result = @{
                @"hasDialog": @(dialogs.count > 0),
                @"dialogCount": @(dialogs.count),
                @"dialogs": dialogs
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Dialog detect failed"};
}

NSDictionary *SpliceKit_handleDialogClick(NSDictionary *params) {
    NSString *buttonTitle = params[@"button"]; // button title to click
    NSNumber *buttonIndex = params[@"index"];   // or button index (0-based)
    if (!buttonTitle && !buttonIndex) {
        return @{@"error": @"button (title) or index parameter required"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Find the dialog window (modal > sheet > panel)
            NSWindow *dialogWindow = [NSApp modalWindow];

            if (!dialogWindow) {
                // Check for sheets
                for (NSWindow *window in [NSApp windows]) {
                    NSWindow *sheet = [window attachedSheet];
                    if (sheet) { dialogWindow = sheet; break; }
                }
            }

            if (!dialogWindow) {
                // Check for visible panels
                for (NSWindow *window in [NSApp windows]) {
                    if (![window isVisible]) continue;
                    if ([window isKindOfClass:[NSPanel class]] && ![window isSheet]) {
                        NSString *className = NSStringFromClass([window class]);
                        if ([className hasPrefix:@"FF"] || [className containsString:@"Alert"]) {
                            dialogWindow = window;
                            break;
                        }
                    }
                }
            }

            if (!dialogWindow) {
                result = @{@"error": @"No dialog found to interact with"};
                return;
            }

            // Use BFS to safely find all buttons
            NSArray<NSButton *> *buttonObjects = SpliceKit_findButtonsInView([dialogWindow contentView]);

            NSButton *targetButton = nil;

            if (buttonTitle) {
                // Find button by title (case-insensitive)
                for (NSButton *btn in buttonObjects) {
                    if ([[btn title] caseInsensitiveCompare:buttonTitle] == NSOrderedSame) {
                        targetButton = btn;
                        break;
                    }
                }
                if (!targetButton) {
                    // Try partial match
                    for (NSButton *btn in buttonObjects) {
                        if ([[btn title] localizedCaseInsensitiveContainsString:buttonTitle]) {
                            targetButton = btn;
                            break;
                        }
                    }
                }
            } else if (buttonIndex) {
                NSInteger idx = [buttonIndex integerValue];
                if (idx >= 0 && idx < (NSInteger)buttonObjects.count) {
                    targetButton = buttonObjects[idx];
                }
            }

            if (!targetButton) {
                NSMutableArray *available = [NSMutableArray array];
                for (NSButton *btn in buttonObjects) {
                    [available addObject:[btn title]];
                }
                result = @{@"error": [NSString stringWithFormat:@"Button '%@' not found. Available: %@",
                            buttonTitle ?: [buttonIndex stringValue],
                            [available componentsJoinedByString:@", "]]};
                return;
            }

            if (![targetButton isEnabled]) {
                result = @{@"error": [NSString stringWithFormat:@"Button '%@' is disabled", [targetButton title]]};
                return;
            }

            // Click the button
            [targetButton performClick:nil];

            result = @{@"status": @"ok", @"clicked": [targetButton title],
                      @"dialog": [dialogWindow title] ?: @""};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Dialog click failed"};
}

NSDictionary *SpliceKit_handleDialogFill(NSDictionary *params) {
    NSString *value = params[@"value"];
    NSNumber *fieldIndex = params[@"index"] ?: @(0);
    if (!value) return @{@"error": @"value parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Find dialog window
            NSWindow *dialogWindow = [NSApp modalWindow];
            if (!dialogWindow) {
                for (NSWindow *window in [NSApp windows]) {
                    @try {
                        NSWindow *sheet = [window attachedSheet];
                        if (sheet) { dialogWindow = sheet; break; }
                    } @catch (NSException *e) {}
                }
            }
            if (!dialogWindow) {
                result = @{@"error": @"No dialog found"};
                return;
            }

            // Use the collectUIElements function which has full safety
            NSMutableArray *buttons = [NSMutableArray array];
            NSMutableArray *textFields = [NSMutableArray array];
            NSMutableArray *labels = [NSMutableArray array];
            NSMutableArray *checkboxes = [NSMutableArray array];
            NSMutableArray *popups = [NSMutableArray array];

            SpliceKit_collectUIElements([dialogWindow contentView], buttons, textFields,
                                        labels, checkboxes, popups, 0);

            // textFields array already contains only editable fields (from collectUIElements)
            // But we need the actual NSTextField objects, not dicts.
            // So let's find them differently - use the first responder chain.

            // Simple approach: find editable text fields using a breadth-first search
            // with maximum safety
            NSMutableArray *editableFields = [NSMutableArray array];
            NSMutableArray *queue = [NSMutableArray arrayWithObject:[dialogWindow contentView]];

            while (queue.count > 0 && editableFields.count < 20) {
                NSView *current = queue[0];
                [queue removeObjectAtIndex:0];
                if (!current) continue;

                @try {
                    if ([current isKindOfClass:[NSTextField class]]) {
                        NSTextField *tf = (NSTextField *)current;
                        // Use respondsToSelector as extra safety
                        if ([tf respondsToSelector:@selector(isEditable)] &&
                            [tf respondsToSelector:@selector(setStringValue:)]) {
                            BOOL editable = NO;
                            @try { editable = [tf isEditable]; } @catch (NSException *e) {}
                            if (editable) {
                                [editableFields addObject:tf];
                            }
                        }
                    }

                    // Add child views to queue (BFS)
                    NSArray *subs = SpliceKit_safeSubviews(current);
                    if (subs) {
                        [queue addObjectsFromArray:subs];
                    }
                } @catch (NSException *e) {
                    // Skip this view entirely
                }
            }

            NSInteger idx = [fieldIndex integerValue];
            if (idx >= 0 && idx < (NSInteger)editableFields.count) {
                NSTextField *field = editableFields[idx];
                @try {
                    [field setStringValue:value];
                    result = @{@"status": @"ok", @"field": @(idx), @"value": value};
                } @catch (NSException *e) {
                    result = @{@"error": [NSString stringWithFormat:@"Cannot set field: %@", e.reason]};
                }
            } else {
                result = @{@"error": [NSString stringWithFormat:@"Field index %ld not found (have %lu fields)",
                            (long)idx, (unsigned long)editableFields.count]};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Dialog fill failed"};
}

NSDictionary *SpliceKit_handleDialogCheckbox(NSDictionary *params) {
    NSString *checkboxTitle = params[@"checkbox"];
    NSNumber *checked = params[@"checked"]; // YES/NO
    if (!checkboxTitle) return @{@"error": @"checkbox (title) parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSWindow *dialogWindow = [NSApp modalWindow];
            if (!dialogWindow) {
                for (NSWindow *window in [NSApp windows]) {
                    NSWindow *sheet = [window attachedSheet];
                    if (sheet) { dialogWindow = sheet; break; }
                }
            }
            if (!dialogWindow) { result = @{@"error": @"No dialog found"}; return; }

            __block NSButton *targetCB = nil;
            __block void (^findCB)(NSView *);
            __weak void (^weakCB)(NSView *);
            weakCB = findCB = ^(NSView *view) {
                if (!view) return;
                NSArray *subs = SpliceKit_safeSubviews(view);
                if (!subs) return;
                for (NSView *subview in subs) {
                    if (!subview) continue;
                    if ([subview isKindOfClass:[NSButton class]]) {
                        NSButton *btn = (NSButton *)subview;
                        if (([[btn className] containsString:@"Checkbox"] || [btn allowsMixedState]) &&
                            [[btn title] localizedCaseInsensitiveContainsString:checkboxTitle]) {
                            targetCB = btn;
                            return;
                        }
                    }
                    if (!targetCB) weakCB(subview);
                }
            };
            findCB([dialogWindow contentView]);

            if (!targetCB) {
                result = @{@"error": [NSString stringWithFormat:@"Checkbox '%@' not found", checkboxTitle]};
                return;
            }

            if (checked) {
                [targetCB setState:[checked boolValue] ? NSControlStateValueOn : NSControlStateValueOff];
            } else {
                // Toggle
                [targetCB performClick:nil];
            }
            result = @{@"status": @"ok", @"checkbox": [targetCB title],
                      @"checked": @([targetCB state] == NSControlStateValueOn)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Checkbox toggle failed"};
}

NSDictionary *SpliceKit_handleDialogPopup(NSDictionary *params) {
    NSString *selection = params[@"select"]; // item title to select
    NSNumber *popupIndex = params[@"popupIndex"] ?: @(0); // which popup (if multiple)
    if (!selection) return @{@"error": @"select parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSWindow *dialogWindow = [NSApp modalWindow];
            if (!dialogWindow) {
                for (NSWindow *window in [NSApp windows]) {
                    NSWindow *sheet = [window attachedSheet];
                    if (sheet) { dialogWindow = sheet; break; }
                }
            }
            if (!dialogWindow) { result = @{@"error": @"No dialog found"}; return; }

            NSMutableArray *popups = [NSMutableArray array];
            __block void (^findPopups)(NSView *);
            __weak void (^weakPU)(NSView *);
            weakPU = findPopups = ^(NSView *view) {
                if (!view) return;
                NSArray *subs = SpliceKit_safeSubviews(view);
                if (!subs) return;
                for (NSView *subview in subs) {
                    if (!subview) continue;
                    if ([subview isKindOfClass:[NSPopUpButton class]]) {
                        [popups addObject:subview];
                    }
                    weakPU(subview);
                }
            };
            findPopups([dialogWindow contentView]);

            NSInteger idx = [popupIndex integerValue];
            if (idx >= 0 && idx < (NSInteger)popups.count) {
                NSPopUpButton *popup = popups[idx];
                [popup selectItemWithTitle:selection];
                if ([popup selectedItem]) {
                    // Trigger the action
                    if ([popup action]) {
                        ((void (*)(id, SEL, id))objc_msgSend)([popup target], [popup action], popup);
                    }
                    result = @{@"status": @"ok", @"selected": selection, @"popupIndex": @(idx)};
                } else {
                    NSMutableArray *available = [NSMutableArray array];
                    for (NSMenuItem *item in [popup itemArray]) {
                        if (![item isSeparatorItem]) [available addObject:[item title]];
                    }
                    result = @{@"error": [NSString stringWithFormat:@"Item '%@' not found. Available: %@",
                                selection, [available componentsJoinedByString:@", "]]};
                }
            } else {
                result = @{@"error": [NSString stringWithFormat:@"Popup index %ld not found (have %lu)",
                            (long)idx, (unsigned long)popups.count]};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Popup select failed"};
}

// BFS helper to find buttons safely in a view hierarchy
static NSArray<NSButton *> *SpliceKit_findButtonsInView(NSView *root) {
    NSMutableArray<NSButton *> *found = [NSMutableArray array];
    if (!root) return found;
    NSMutableArray<NSView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0 && found.count < 50) {
        NSView *current = queue[0];
        [queue removeObjectAtIndex:0];
        if (!current) continue;
        @try {
            if ([current isKindOfClass:[NSButton class]]) {
                NSButton *btn = (NSButton *)current;
                if ([btn respondsToSelector:@selector(title)] && [btn title].length > 0) {
                    [found addObject:btn];
                }
            }
            NSArray *subs = SpliceKit_safeSubviews(current);
            if (subs) [queue addObjectsFromArray:subs];
        } @catch (NSException *e) {}
    }
    return found;
}

NSDictionary *SpliceKit_handleDialogDismiss(NSDictionary *params) {
    NSString *action = params[@"action"] ?: @"default";

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSWindow *dialogWindow = [NSApp modalWindow];
            if (!dialogWindow) {
                for (NSWindow *window in [NSApp windows]) {
                    @try {
                        NSWindow *sheet = [window attachedSheet];
                        if (sheet) { dialogWindow = sheet; break; }
                    } @catch (NSException *e) {}
                }
            }
            if (!dialogWindow) {
                result = @{@"error": @"No dialog to dismiss"};
                return;
            }

            NSArray<NSButton *> *allButtons = SpliceKit_findButtonsInView([dialogWindow contentView]);

            if ([action isEqualToString:@"cancel"]) {
                NSButton *cancelBtn = nil;
                for (NSButton *btn in allButtons) {
                    @try {
                        NSString *keyEq = [btn keyEquivalent] ?: @"";
                        NSString *title = [btn title] ?: @"";
                        if ([keyEq isEqualToString:@"\033"] ||
                            [title caseInsensitiveCompare:@"Cancel"] == NSOrderedSame ||
                            [title caseInsensitiveCompare:@"Don't Save"] == NSOrderedSame) {
                            cancelBtn = btn; break;
                        }
                    } @catch (NSException *e) {}
                }
                if (cancelBtn) {
                    [cancelBtn performClick:nil];
                    result = @{@"status": @"ok", @"action": @"cancel", @"clicked": [cancelBtn title]};
                } else {
                    [dialogWindow performClose:nil];
                    result = @{@"status": @"ok", @"action": @"close"};
                }
            } else {
                NSButton *targetBtn = nil;
                for (NSButton *btn in allButtons) {
                    @try {
                        if ([[btn keyEquivalent] isEqualToString:@"\r"] && [btn isEnabled]) {
                            targetBtn = btn; break;
                        }
                    } @catch (NSException *e) {}
                }
                if (!targetBtn) {
                    for (NSButton *btn in allButtons) {
                        @try {
                            NSString *title = [btn title] ?: @"";
                            if (([title caseInsensitiveCompare:@"OK"] == NSOrderedSame ||
                                 [title caseInsensitiveCompare:@"Done"] == NSOrderedSame ||
                                 [title caseInsensitiveCompare:@"Share"] == NSOrderedSame) &&
                                [btn isEnabled]) {
                                targetBtn = btn; break;
                            }
                        } @catch (NSException *e) {}
                    }
                }
                if (targetBtn) {
                    [targetBtn performClick:nil];
                    result = @{@"status": @"ok", @"action": action, @"clicked": [targetBtn title]};
                } else {
                    result = @{@"error": @"No default/OK button found"};
                }
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Dismiss failed"};
}
