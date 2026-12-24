//
//  SpliceKitDialogs.m
//  Finds and describes open dialogs and automatically dismisses known blockers.
//

#import "SpliceKitDialogsInternal.h"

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

// Safe subview accessor - returns a COPY of the subviews array to avoid mutation crashes
NSArray *SpliceKit_safeSubviews(NSView *view) {
    if (!view) return nil;
    @try {
        NSArray *subs = [view subviews];
        return subs ? [subs copy] : nil; // copy to avoid mutation during iteration
    } @catch (NSException *e) {
        return nil;
    }
}

void SpliceKit_collectUIElements(NSView *view, NSMutableArray *buttons,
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
