//
//  SpliceKitLogPanelInteraction.m
//  Traces application actions and UI events for the interaction log.
//

#import "SpliceKitLogPanelInternal.h"

static NSUInteger const kSKLogPanelMaxInteractionLines = 1000;

static BOOL (*sSKLogPanelOriginalSendAction)(id, SEL, SEL, id, id) = NULL;

NSString *SpliceKitLogPanel_timestampString(void) {
    return [NSDateFormatter localizedStringFromDate:[NSDate date]
                                          dateStyle:NSDateFormatterNoStyle
                                          timeStyle:NSDateFormatterMediumStyle];
}

static NSString *SpliceKitLogPanel_titleOrPlaceholder(NSString *value, NSString *placeholder) {
    NSString *trimmed = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length > 0 ? trimmed : placeholder;
}

static NSString *SpliceKitLogPanel_menuPath(NSMenu *menu) {
    if (!menu) return @"";

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMenu *current = menu;
    while (current) {
        NSString *title = SpliceKitLogPanel_titleOrPlaceholder(current.title, @"");
        if (title.length > 0) [parts insertObject:title atIndex:0];
        current = current.supermenu;
    }
    return [parts componentsJoinedByString:@" > "];
}

static NSString *SpliceKitLogPanel_menuItemPath(NSMenuItem *item) {
    if (!item) return @"";
    NSString *menuPath = SpliceKitLogPanel_menuPath(item.menu);
    NSString *itemTitle = SpliceKitLogPanel_titleOrPlaceholder(item.title, @"<untitled item>");
    return menuPath.length > 0
        ? [NSString stringWithFormat:@"%@ > %@", menuPath, itemTitle]
        : itemTitle;
}

static NSString *SpliceKitLogPanel_windowDescription(NSWindow *window) {
    if (!window) return @"<window>";
    NSString *title = SpliceKitLogPanel_titleOrPlaceholder(window.title, NSStringFromClass(window.class));
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithObject:title];
    if (window.isSheet) [parts addObject:@"sheet"];
    if ([window isKindOfClass:[NSPanel class]]) [parts addObject:@"panel"];
    return [parts componentsJoinedByString:@" / "];
}

static NSString *SpliceKitLogPanel_stateDescriptionForObject(id obj) {
    if ([obj isKindOfClass:[NSMenuItem class]]) {
        NSMenuItem *item = obj;
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        if (item.state != NSControlStateValueOff) {
            [parts addObject:[NSString stringWithFormat:@"state=%@",
                              item.state == NSControlStateValueOn ? @"on" : @"mixed"]];
        }
        if ([item respondsToSelector:@selector(keyEquivalent)] && item.keyEquivalent.length > 0) {
            [parts addObject:[NSString stringWithFormat:@"key=%@", item.keyEquivalent]];
        }
        return parts.count > 0 ? [parts componentsJoinedByString:@" "] : nil;
    }
    if ([obj isKindOfClass:[NSButton class]]) {
        NSButton *button = obj;
        if (button.state != NSControlStateValueOff) {
            return [NSString stringWithFormat:@"state=%@",
                    button.state == NSControlStateValueOn ? @"on" :
                    button.state == NSControlStateValueMixed ? @"mixed" : @"off"];
        }
        return nil;
    }
    if ([obj isKindOfClass:[NSPopUpButton class]]) {
        NSString *title = SpliceKitLogPanel_titleOrPlaceholder([(NSPopUpButton *)obj titleOfSelectedItem],
                                                               @"<none>");
        return [NSString stringWithFormat:@"selected=%@", title];
    }
    if ([obj isKindOfClass:[NSSegmentedControl class]]) {
        NSSegmentedControl *control = obj;
        NSInteger segment = control.selectedSegment;
        if (segment < 0) return @"selected=<none>";
        NSString *label = [control labelForSegment:segment] ?: [NSString stringWithFormat:@"%ld", (long)segment];
        return [NSString stringWithFormat:@"selected=%@", label];
    }
    if ([obj isKindOfClass:[NSSlider class]]) {
        return [NSString stringWithFormat:@"value=%.3f", [(NSSlider *)obj doubleValue]];
    }
    if ([obj isKindOfClass:[NSTextField class]]) {
        NSString *value = SpliceKitLogPanel_titleOrPlaceholder([(NSTextField *)obj stringValue], @"");
        if (value.length == 0) return nil;
        if (value.length > 48) value = [[value substringToIndex:48] stringByAppendingString:@"..."];
        return [NSString stringWithFormat:@"value=\"%@\"", value];
    }
    return nil;
}

static NSString *SpliceKitLogPanel_viewPath(NSView *view) {
    if (!view) return @"";

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSView *current = view;
    NSUInteger depth = 0;
    while (current && depth < 7) {
        NSMutableString *piece = [NSMutableString stringWithString:NSStringFromClass(current.class)];
        if (current.identifier.length > 0) {
            [piece appendFormat:@"#%@", current.identifier];
        }
        if ([current isKindOfClass:[NSButton class]]) {
            NSString *title = SpliceKitLogPanel_titleOrPlaceholder([(NSButton *)current title], @"");
            if (title.length > 0) [piece appendFormat:@"(\"%@\")", title];
        } else if ([current isKindOfClass:[NSTextField class]]) {
            NSString *value = SpliceKitLogPanel_titleOrPlaceholder([(NSTextField *)current stringValue], @"");
            if (value.length > 0 && value.length < 24) [piece appendFormat:@"(\"%@\")", value];
        }
        [parts insertObject:piece atIndex:0];
        current = current.superview;
        depth += 1;
    }
    return [parts componentsJoinedByString:@" > "];
}

static NSString *SpliceKitLogPanel_objectContextDescription(id obj) {
    if (!obj) return @"";

    if ([obj isKindOfClass:[NSMenuItem class]]) {
        NSString *path = SpliceKitLogPanel_menuItemPath(obj);
        NSString *state = SpliceKitLogPanel_stateDescriptionForObject(obj);
        return state.length > 0 ? [NSString stringWithFormat:@"%@ %@", path, state] : path;
    }
    if ([obj isKindOfClass:[NSToolbarItem class]]) {
        NSToolbarItem *item = obj;
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        NSString *label = SpliceKitLogPanel_titleOrPlaceholder(item.label, item.itemIdentifier ?: @"<toolbar item>");
        [parts addObject:[NSString stringWithFormat:@"toolbar \"%@\"", label]];
        if (item.itemIdentifier.length > 0) [parts addObject:[NSString stringWithFormat:@"id=%@", item.itemIdentifier]];
        return [parts componentsJoinedByString:@" "];
    }
    if ([obj isKindOfClass:[NSWindow class]]) {
        return SpliceKitLogPanel_windowDescription(obj);
    }
    if ([obj isKindOfClass:[NSView class]]) {
        NSView *view = obj;
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        NSString *className = NSStringFromClass(view.class);
        [parts addObject:className];
        NSString *state = SpliceKitLogPanel_stateDescriptionForObject(view);
        if (state.length > 0) [parts addObject:state];
        NSString *window = SpliceKitLogPanel_windowDescription(view.window);
        if (window.length > 0) [parts addObject:[NSString stringWithFormat:@"window=%@", window]];
        NSString *path = SpliceKitLogPanel_viewPath(view);
        if (path.length > 0) [parts addObject:[NSString stringWithFormat:@"path=%@", path]];
        return [parts componentsJoinedByString:@" "];
    }
    return NSStringFromClass([obj class]) ?: @"<object>";
}

static NSString *SpliceKitLogPanel_eventTypeName(NSEventType type) {
    switch (type) {
        case NSEventTypeLeftMouseDown: return @"leftMouseDown";
        case NSEventTypeLeftMouseUp: return @"leftMouseUp";
        case NSEventTypeRightMouseDown: return @"rightMouseDown";
        case NSEventTypeRightMouseUp: return @"rightMouseUp";
        case NSEventTypeMouseMoved: return @"mouseMoved";
        case NSEventTypeLeftMouseDragged: return @"leftMouseDragged";
        case NSEventTypeRightMouseDragged: return @"rightMouseDragged";
        case NSEventTypeMouseEntered: return @"mouseEntered";
        case NSEventTypeMouseExited: return @"mouseExited";
        case NSEventTypeKeyDown: return @"keyDown";
        case NSEventTypeKeyUp: return @"keyUp";
        case NSEventTypeFlagsChanged: return @"flagsChanged";
        case NSEventTypeScrollWheel: return @"scrollWheel";
        case NSEventTypeTabletPoint: return @"tabletPoint";
        case NSEventTypeApplicationDefined: return @"applicationDefined";
        case NSEventTypePeriodic: return @"periodic";
        default: return [NSString stringWithFormat:@"event(%ld)", (long)type];
    }
}

static NSString *SpliceKitLogPanel_eventDescription(NSEvent *event) {
    if (!event) return @"";

    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithObject:SpliceKitLogPanel_eventTypeName(event.type)];
    if (event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) {
        NSString *chars = event.charactersIgnoringModifiers ?: @"";
        if (chars.length > 0) [parts addObject:[NSString stringWithFormat:@"chars=%@", chars]];
    } else if (event.type == NSEventTypeLeftMouseDown ||
               event.type == NSEventTypeLeftMouseUp ||
               event.type == NSEventTypeRightMouseDown ||
               event.type == NSEventTypeRightMouseUp) {
        NSPoint point = event.locationInWindow;
        [parts addObject:[NSString stringWithFormat:@"@%.0f,%.0f", point.x, point.y]];
    }
    if (event.modifierFlags & NSEventModifierFlagCommand) [parts addObject:@"cmd"];
    if (event.modifierFlags & NSEventModifierFlagOption) [parts addObject:@"opt"];
    if (event.modifierFlags & NSEventModifierFlagControl) [parts addObject:@"ctrl"];
    if (event.modifierFlags & NSEventModifierFlagShift) [parts addObject:@"shift"];
    return [parts componentsJoinedByString:@" "];
}

@implementation SpliceKitLogPanel (Interaction)

- (BOOL)isInteractionTracingEnabled {
    return self.isVisible && self.includeInteractionLogs;
}

- (NSString *)interactionHistoryText {
    if (!self.includeInteractionLogs || self.interactionLines.count == 0) return @"";
    NSMutableString *text = [NSMutableString stringWithString:@"[Trace] Interaction history\n"];
    for (NSString *line in self.interactionLines) {
        if ([self lineMatchesFilter:line source:SKLogLineSourceInteraction]) {
            [text appendString:line];
        }
    }
    if ([text isEqualToString:@"[Trace] Interaction history\n"]) return @"";
    return text;
}

- (BOOL)isInternalLogPanelObject:(id)obj {
    if (!obj) return NO;
    if (obj == self || obj == self.panel) return YES;
    if ([obj isKindOfClass:[NSWindow class]]) return obj == self.panel;
    if ([obj isKindOfClass:[NSView class]]) return ((NSView *)obj).window == self.panel;
    return NO;
}

- (void)recordInteractionMessage:(NSString *)message {
    if (!message.length) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *line = [NSString stringWithFormat:@"[%@] [Trace] %@\n",
                          SpliceKitLogPanel_timestampString(), message];
        [self.interactionLines addObject:line];
        while (self.interactionLines.count > kSKLogPanelMaxInteractionLines) {
            [self.interactionLines removeObjectAtIndex:0];
        }

        if (!self.isInteractionTracingEnabled) return;
        if ([self lineMatchesFilter:line source:SKLogLineSourceInteraction]) {
            [self enqueueDisplayedText:line wantsScroll:YES];
        }
    });
}

- (void)recordApplicationAction:(SEL)action target:(id)target sender:(id)sender handled:(BOOL)handled {
    if (!self.isInteractionTracingEnabled) return;
    if ([self isInternalLogPanelObject:sender] || [self isInternalLogPanelObject:target]) return;

    NSString *actionName = NSStringFromSelector(action) ?: @"<unknown>";
    NSString *senderDescription = SpliceKitLogPanel_objectContextDescription(sender);
    NSString *targetDescription = SpliceKitLogPanel_objectContextDescription(target);
    NSString *eventDescription = SpliceKitLogPanel_eventDescription(NSApp.currentEvent);

    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"Action %@", actionName]];
    if (senderDescription.length > 0) [parts addObject:[NSString stringWithFormat:@"from %@", senderDescription]];
    if (targetDescription.length > 0) [parts addObject:[NSString stringWithFormat:@"target=%@", targetDescription]];
    if (eventDescription.length > 0) [parts addObject:[NSString stringWithFormat:@"event=%@", eventDescription]];
    [parts addObject:[NSString stringWithFormat:@"handled=%@", handled ? @"YES" : @"NO"]];
    [self recordInteractionMessage:[parts componentsJoinedByString:@" | "]];
}

- (void)handleMenuTrackingBegan:(NSNotification *)note {
    if (!self.isInteractionTracingEnabled) return;
    NSMenu *menu = note.object;
    NSString *path = SpliceKitLogPanel_menuPath(menu);
    if (path.length == 0) return;
    NSString *window = SpliceKitLogPanel_windowDescription(NSApp.keyWindow);
    [self recordInteractionMessage:[NSString stringWithFormat:
        @"Menu opened: %@ | items=%lu | window=%@",
        path, (unsigned long)menu.itemArray.count, window]];
}

- (void)handlePopoverDidShow:(NSNotification *)note {
    if (!self.isInteractionTracingEnabled) return;
    NSPopover *popover = note.object;
    NSString *behavior = @"application";
    switch (popover.behavior) {
        case NSPopoverBehaviorTransient: behavior = @"transient"; break;
        case NSPopoverBehaviorSemitransient: behavior = @"semitransient"; break;
        case NSPopoverBehaviorApplicationDefined: behavior = @"application"; break;
    }
    NSString *controller = popover.contentViewController
        ? NSStringFromClass([popover.contentViewController class]) : @"<none>";
    [self recordInteractionMessage:[NSString stringWithFormat:
        @"Popover shown: controller=%@ behavior=%@",
        controller, behavior]];
}

- (void)handleWindowWillClose:(NSNotification *)note {
    if (!self.isInteractionTracingEnabled) return;
    NSWindow *window = note.object;
    if ([self isInternalLogPanelObject:window]) return;
    [self recordInteractionMessage:[NSString stringWithFormat:@"Window closing: %@",
                                    SpliceKitLogPanel_windowDescription(window)]];
}

- (void)handleWindowBecameKey:(NSNotification *)note {
    if (!self.isInteractionTracingEnabled) return;
    NSWindow *window = note.object;
    if ([self isInternalLogPanelObject:window]) return;
    NSString *className = NSStringFromClass(window.class) ?: @"NSWindow";
    NSString *firstResponder = window.firstResponder ? NSStringFromClass([window.firstResponder class]) : @"<none>";
    [self recordInteractionMessage:[NSString stringWithFormat:
        @"Focused window: %@ | class=%@ | responder=%@",
        SpliceKitLogPanel_windowDescription(window), className, firstResponder]];
}

- (void)installActionTracingIfNeeded {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method method = class_getInstanceMethod([NSApplication class], @selector(sendAction:to:from:));
        if (!method) return;
        sSKLogPanelOriginalSendAction = (BOOL (*)(id, SEL, SEL, id, id))method_getImplementation(method);
        method_setImplementation(method, (IMP)SKLogPanel_sendAction);
    });
}

- (void)startInteractionTrace {
    if (!self.isInteractionTracingEnabled) return;
    if (self.interactionObserverTokens.count > 0) return;

    self.interactionObserverTokens = [NSMutableArray array];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    __weak typeof(self) weakSelf = self;

    id menuOpenToken = [center addObserverForName:NSMenuDidBeginTrackingNotification
                                           object:nil
                                            queue:[NSOperationQueue mainQueue]
                                       usingBlock:^(NSNotification *note) {
        [weakSelf handleMenuTrackingBegan:note];
    }];
    if (menuOpenToken) [self.interactionObserverTokens addObject:menuOpenToken];

    id keyWindowToken = [center addObserverForName:NSWindowDidBecomeKeyNotification
                                            object:nil
                                             queue:[NSOperationQueue mainQueue]
                                        usingBlock:^(NSNotification *note) {
        [weakSelf handleWindowBecameKey:note];
    }];
    if (keyWindowToken) [self.interactionObserverTokens addObject:keyWindowToken];

    id popoverToken = [center addObserverForName:NSPopoverDidShowNotification
                                          object:nil
                                           queue:[NSOperationQueue mainQueue]
                                      usingBlock:^(NSNotification *note) {
        [weakSelf handlePopoverDidShow:note];
    }];
    if (popoverToken) [self.interactionObserverTokens addObject:popoverToken];

    id windowCloseToken = [center addObserverForName:NSWindowWillCloseNotification
                                              object:nil
                                               queue:[NSOperationQueue mainQueue]
                                          usingBlock:^(NSNotification *note) {
        [weakSelf handleWindowWillClose:note];
    }];
    if (windowCloseToken) [self.interactionObserverTokens addObject:windowCloseToken];

    [self recordInteractionMessage:@"Interaction tracing enabled"];
}

- (void)stopInteractionTrace {
    if (self.interactionObserverTokens.count == 0) return;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    for (id token in self.interactionObserverTokens) {
        [center removeObserver:token];
    }
    self.interactionObserverTokens = nil;
}

static BOOL SKLogPanel_sendAction(id selfObj, SEL _cmd, SEL action, id target, id sender) {
    BOOL handled = sSKLogPanelOriginalSendAction
        ? sSKLogPanelOriginalSendAction(selfObj, _cmd, action, target, sender)
        : NO;
    [[SpliceKitLogPanel sharedPanel] recordApplicationAction:action
                                                      target:target
                                                      sender:sender
                                                     handled:handled];
    return handled;
}

@end
