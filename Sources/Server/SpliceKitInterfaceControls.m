//
//  SpliceKitInterfaceControls.m
//  Lists and operates the controls in any Final Cut Pro window, including plugin windows.
//

#import "SpliceKitDialogsInternal.h"

static NSString *SpliceKit_controlKind(NSView *view) {
    if ([view isKindOfClass:[NSPopUpButton class]]) return @"popup";
    if ([view isKindOfClass:[NSButton class]]) return @"button";
    if ([view isKindOfClass:[NSSegmentedControl class]]) return @"segmented";
    if ([view isKindOfClass:[NSSlider class]]) return @"slider";
    if ([view isKindOfClass:[NSStepper class]]) return @"stepper";
    if ([view isKindOfClass:[NSColorWell class]]) return @"color";
    if ([view isKindOfClass:[NSTextField class]]) return ((NSTextField *)view).editable ? @"field" : nil;
    if ([view isKindOfClass:[NSTableView class]]) return @"table";
    return [view isKindOfClass:[NSControl class]] && ((NSControl *)view).action ? @"control" : nil;
}

static NSMenu *SpliceKit_popupMenu(NSPopUpButton *popup) {
    NSMenu *menu = popup.menu;
    if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
    return menu;
}

static void SpliceKit_addMenuItems(NSMenu *menu, NSString *path, NSMutableArray *items) {
    for (NSMenuItem *item in menu.itemArray) {
        if (item.isSeparatorItem) continue;
        NSString *label = path.length ? [path stringByAppendingFormat:@"/%@", item.title] : item.title;
        if (item.submenu) SpliceKit_addMenuItems(item.submenu, label, items);
        else if (label.length) [items addObject:@{@"label": label, @"item": item}];
    }
}

// A label for a control without text: its accessibility text, or the static text beside it.
static NSString *SpliceKit_controlLabel(NSView *view) {
    for (NSString *text in @[view.accessibilityLabel ?: @"", view.toolTip ?: @"", view.accessibilityTitle ?: @""]) {
        if (text.length) return text;
    }
    NSString *nearest = @"";
    CGFloat best = CGFLOAT_MAX;
    for (NSView *sibling in SpliceKit_safeSubviews(view.superview)) {
        if (![sibling isKindOfClass:[NSTextField class]] || ((NSTextField *)sibling).editable) continue;
        NSString *text = ((NSTextField *)sibling).stringValue;
        CGFloat distance = NSMinX(view.frame) - NSMaxX(sibling.frame);
        if (!text.length || distance < -1 || distance >= best ||
            fabs(NSMidY(sibling.frame) - NSMidY(view.frame)) > 12) continue;
        nearest = text;
        best = distance;
    }
    return nearest;
}

static NSDictionary *SpliceKit_controlRow(NSView *view, NSString *kind) {
    NSMutableDictionary *row = [@{@"kind": kind, @"class": NSStringFromClass([view class]),
                                  @"label": SpliceKit_controlLabel(view)} mutableCopy];
    if (view.identifier) row[@"identifier"] = view.identifier;
    NSControl *control = [view isKindOfClass:[NSControl class]] ? (NSControl *)view : nil;
    row[@"enabled"] = @(control ? control.enabled : YES);
    if (control.action) row[@"action"] = NSStringFromSelector(control.action);
    if ([kind isEqualToString:@"popup"]) {
        NSMutableArray *items = [NSMutableArray array];
        SpliceKit_addMenuItems(SpliceKit_popupMenu((NSPopUpButton *)view), @"", items);
        row[@"options"] = [items valueForKey:@"label"];
        row[@"value"] = ((NSPopUpButton *)view).titleOfSelectedItem ?: @"";
    } else if ([kind isEqualToString:@"button"]) {
        NSButton *button = (NSButton *)view;
        row[@"title"] = button.title ?: @"";
        row[@"value"] = @(button.state);
    } else if ([kind isEqualToString:@"segmented"]) {
        NSSegmentedControl *segments = (NSSegmentedControl *)view;
        NSMutableArray *labels = [NSMutableArray array];
        for (NSInteger i = 0; i < segments.segmentCount; i++) {
            [labels addObject:[segments labelForSegment:i] ?: [segments toolTipForSegment:i] ?: @""];
        }
        row[@"options"] = labels;
        row[@"value"] = @(segments.selectedSegment);
    } else if ([kind isEqualToString:@"slider"]) {
        NSSlider *slider = (NSSlider *)view;
        row[@"value"] = @(slider.doubleValue);
        row[@"min"] = @(slider.minValue);
        row[@"max"] = @(slider.maxValue);
    } else if ([kind isEqualToString:@"field"]) {
        BOOL secret = [view isKindOfClass:[NSSecureTextField class]];
        row[@"value"] = secret ? @"" : control.stringValue ?: @"";
    } else if ([kind isEqualToString:@"stepper"]) {
        row[@"value"] = @(control.doubleValue);
    } else if ([kind isEqualToString:@"table"]) {
        row[@"value"] = @(((NSTableView *)view).selectedRow);
        row[@"rows"] = @(((NSTableView *)view).numberOfRows);
    }
    return row;
}

static void SpliceKit_collectControls(NSView *view, NSString *query, NSUInteger limit,
                                      NSMutableArray *rows, NSUInteger *total) {
    if (view.hiddenOrHasHiddenAncestor) return;
    @try {
        NSString *kind = SpliceKit_controlKind(view);
        if (kind) {
            NSMutableDictionary *row = [SpliceKit_controlRow(view, kind) mutableCopy];
            NSString *text = [NSString stringWithFormat:@"%@\n%@\n%@\n%@\n%@", row[@"label"], row[@"title"] ?: @"",
                              row[@"identifier"] ?: @"", row[@"class"], row[@"action"] ?: @""].lowercaseString;
            if (!query.length || [text containsString:query]) {
                (*total)++;
                if (rows.count < limit) {
                    row[@"handle"] = SpliceKit_storeHandle(view);
                    [rows addObject:row];
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[UI] Skipped a control: %@", e.reason);
    }
    for (NSView *child in SpliceKit_safeSubviews(view)) SpliceKit_collectControls(child, query, limit, rows, total);
}

NSDictionary *SpliceKit_handleUIList(NSDictionary *params) {
    NSString *query = SpliceKit_jsonString(params[@"query"]).lowercaseString;
    NSString *windowName = SpliceKit_jsonString(params[@"window"]).lowercaseString;
    NSNumber *limit = SpliceKit_jsonNumber(params[@"limit"] ?: @200);
    if (!limit || limit.integerValue < 0) return @{@"error": @"limit must be a nonnegative number"};
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        NSMutableArray *windows = [NSMutableArray array], *rows = [NSMutableArray array];
        NSUInteger total = 0;
        for (NSWindow *window in NSApp.windows) {
            if (!window.visible) continue;
            NSString *title = window.title ?: @"", *cls = NSStringFromClass([window class]);
            NSUInteger number = (NSUInteger)window.windowNumber;
            [windows addObject:@{@"title": title, @"class": cls, @"number": @(number), @"key": @(window.keyWindow),
                                 @"sheet": @(window.sheet)}];
            NSString *text = [NSString stringWithFormat:@"%@\n%@\n%lu", title, cls, (unsigned long)number].lowercaseString;
            if (windowName.length && ![text containsString:windowName]) continue;
            NSUInteger first = rows.count;
            SpliceKit_collectControls(window.contentView, query, limit.unsignedIntegerValue, rows, &total);
            for (NSUInteger i = first; i < rows.count; i++) rows[i][@"window"] = @(number);
        }
        result = @{@"windows": windows, @"controls": rows, @"count": @(rows.count), @"total": @(total)};
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

static NSString *SpliceKit_chooseMenuItem(NSMenu *menu, NSString *wanted, NSPopUpButton *popup) {
    NSMutableArray *items = [NSMutableArray array];
    SpliceKit_addMenuItems(menu, @"", items);
    for (NSDictionary *entry in items) {
        NSMenuItem *item = entry[@"item"];
        if ([entry[@"label"] caseInsensitiveCompare:wanted] != NSOrderedSame) continue;
        if (!item.enabled) return @"That option is disabled";
        if (item.menu == popup.menu) [popup selectItem:item];
        if (item.action) [NSApp sendAction:item.action to:item.target from:item];
        else [popup sendAction:popup.action to:popup.target];
        return nil;
    }
    return [NSString stringWithFormat:@"No option is named '%@'", wanted];
}

static NSString *SpliceKit_setControl(NSView *view, NSString *kind, id value) {
    NSNumber *number = SpliceKit_jsonNumber(value);
    NSString *text = SpliceKit_jsonString(value);
    if ([kind isEqualToString:@"popup"]) {
        return text ? SpliceKit_chooseMenuItem(SpliceKit_popupMenu((NSPopUpButton *)view), text, (NSPopUpButton *)view)
                    : @"value must be an option label";
    }
    if ([kind isEqualToString:@"table"]) {
        NSTableView *table = (NSTableView *)view;
        if (!number || number.integerValue < 0 || number.integerValue >= table.numberOfRows) return @"value must be a row number";
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:number.unsignedIntegerValue] byExtendingSelection:NO];
        return nil;
    }
    NSControl *control = (NSControl *)view;
    if ([kind isEqualToString:@"field"]) {
        if (!text && !number) return @"value must be text or a number";
        control.stringValue = text ?: number.stringValue;
    } else if (!number) {
        return @"value must be a number";
    } else if ([kind isEqualToString:@"segmented"]) {
        NSSegmentedControl *segments = (NSSegmentedControl *)view;
        if (number.integerValue < 0 || number.integerValue >= segments.segmentCount) return @"value must be a segment number";
        segments.selectedSegment = number.integerValue;
    } else if ([kind isEqualToString:@"button"]) {
        if (((NSButton *)view).state == number.integerValue) return nil;
        [(NSButton *)view performClick:nil];
        return nil;
    } else {
        control.doubleValue = number.doubleValue;
    }
    [control sendAction:control.action to:control.target];
    return nil;
}

NSDictionary *SpliceKit_handleUIAct(NSDictionary *params) {
    NSString *handle = SpliceKit_jsonString(params[@"control"]);
    if (!handle) return @{@"error": @"control (a handle from ui.list) is required"};
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSView *view = SpliceKit_resolveHandle(handle);
            NSString *kind = [view isKindOfClass:[NSView class]] && view.window ? SpliceKit_controlKind(view) : nil;
            if (!kind) { result = @{@"error": @"The control is no longer on screen. Call ui.list again."}; return; }
            if ([view isKindOfClass:[NSControl class]] && !((NSControl *)view).enabled) {
                result = @{@"error": @"The control is disabled"};
                return;
            }
            NSString *error = nil;
            if (params[@"value"]) {
                error = SpliceKit_setControl(view, kind, params[@"value"]);
            } else if ([@[@"popup", @"table", @"field"] containsObject:kind]) {
                error = @"value is required for this control";
            } else {
                [(NSControl *)view performClick:nil];
            }
            result = error ? @{@"error": error}
                : view.window ? @{@"status": @"ok", @"control": SpliceKit_controlRow(view, kind)} : @{@"status": @"ok"};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro did not finish. The control may have opened a dialog. Check dialog.detect."};
}
