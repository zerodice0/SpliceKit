//
//  SpliceKitTimelineActions.m
//  timeline.action: named editing commands sent to the active timeline.
//

#import "SpliceKitTimelineActionsInternal.h"

#pragma mark - Timeline Helpers
//
// The path to the timeline is: NSApp -> delegate (PEAppController) ->
// activeEditorContainer (PEEditorContainerModule) -> timelineModule
// (FFAnchoredTimelineModule). That last one has 1400+ methods and is
// where all the editing magic happens.
//
id SpliceKit_getActiveTimelineModule(void) {
    id editorContainer = nil;
    id delegate = nil;

    // Only walk the dual timeline focus chain if the feature is actually installed.
    // Without this check, the focus chain can dereference stale or invalid state
    // on platforms where the dual timeline swizzles failed to install.
    if (SpliceKit_isDualTimelineInstalled()) {
        editorContainer = SpliceKit_dualTimelineFocusedEditorContainer();
    }

    if (!editorContainer) {
        id app = ((id (*)(id, SEL))objc_msgSend)(
            objc_getClass("NSApplication"), @selector(sharedApplication));
        delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
        if (!delegate) return nil;

        SEL aecSel = @selector(activeEditorContainer);
        if (![delegate respondsToSelector:aecSel]) return nil;
        editorContainer = ((id (*)(id, SEL))objc_msgSend)(delegate, aecSel);
    }
    if (!editorContainer) return nil;

    // Get timeline module from editor container
    SEL tmSel = NSSelectorFromString(@"timelineModule");
    if ([editorContainer respondsToSelector:tmSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(editorContainer, tmSel);
    }

    // Fallback: try activeEditorModule
    SEL aemSel = @selector(activeEditorModule);
    if (!delegate) {
        id app = ((id (*)(id, SEL))objc_msgSend)(
            objc_getClass("NSApplication"), @selector(sharedApplication));
        delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
    }
    if ([delegate respondsToSelector:aemSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(delegate, aemSel);
    }

    return nil;
}

id SpliceKit_getEditorContainer(void) {
    id editorContainer = SpliceKit_dualTimelineFocusedEditorContainer();
    if (editorContainer) return editorContainer;

    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
    if (!delegate) return nil;

    SEL aecSel = @selector(activeEditorContainer);
    if (![delegate respondsToSelector:aecSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(delegate, aecSel);
}

// Fire an IBAction-style method on the timeline module.
// Most FCP editing commands are -(void)something:(id)sender methods
// on FFAnchoredTimelineModule. We just call them with sender=nil.
static NSDictionary *SpliceKit_sendTimelineAction(NSString *selectorName) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module. Is a project open?"};
                return;
            }

            SEL sel = NSSelectorFromString(selectorName);
            if (![timeline respondsToSelector:sel]) {
                result = @{@"error": [NSString stringWithFormat:
                    @"Timeline module does not respond to %@", selectorName]};
                return;
            }

            NSString *error = SpliceKit_actionSignatureError(timeline, sel, NO);
            if (error) {
                result = @{@"error": error};
                return;
            }

            ((void (*)(id, SEL, id))objc_msgSend)(timeline, sel, nil);
            result = @{@"action": selectorName, @"status": @"ok"};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

// Send an IBAction to the editor container (for playback)
static NSDictionary *SpliceKit_sendEditorAction(NSString *selectorName) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id container = SpliceKit_getEditorContainer();
            if (!container) {
                result = @{@"error": @"No active editor container"};
                return;
            }

            SEL sel = NSSelectorFromString(selectorName);
            if (![container respondsToSelector:sel]) {
                result = @{@"error": [NSString stringWithFormat:
                    @"Editor container does not respond to %@", selectorName]};
                return;
            }

            NSString *error = SpliceKit_actionSignatureError(container, sel, NO);
            if (error) {
                result = @{@"error": error};
                return;
            }

            ((void (*)(id, SEL, id))objc_msgSend)(container, sel, nil);
            result = @{@"action": selectorName, @"status": @"ok"};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

// The actionMap below is essentially a reverse-engineered API surface of
// FCP's editing engine. These were found by disassembling Flexo.framework
// and looking at IB action connections, responder chain handlers, and
// menu item targets.
// Check immediately, then let AppKit process events only while the state is pending.
BOOL SpliceKit_spinUntil(NSTimeInterval maxWait, BOOL (^condition)(void)) {
    NSProcessInfo *process = [NSProcessInfo processInfo];
    NSTimeInterval deadline = process.systemUptime + MAX(0.0, maxWait);
    for (;;) {
        @autoreleasepool {
            if (condition()) return YES;
            NSTimeInterval remaining = deadline - process.systemUptime;
            if (remaining <= 0.0) return NO;
            // Unrelated work runs here too. Its exceptions, such as the one Final Cut Pro raises
            // while showing a tip, say nothing about the state being waited for.
            @try {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, MIN(remaining, 0.005), true);
            } @catch (NSException *e) {
                SpliceKit_log(@"Exception while waiting for Final Cut Pro: %@", e.reason);
            }
        }
    }
}

static BOOL SpliceKit_tryTimelinePasteAction(NSString *action, NSDictionary *__strong *result) {
    // Paste gets special treatment: FCP's own paste: only knows about its native
    // pasteboard format (FFPasteboardItem). If someone put FCPXML on the clipboard
    // instead, we need to route it through our XML import path or it'll be silently ignored.
    if ([action isEqualToString:@"paste"]) {
        __block BOOL hasXML = NO;
        SpliceKit_executeOnMainThread(^{
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            SEL containsXMLSel = NSSelectorFromString(@"containsXML");
            if ([pb respondsToSelector:containsXMLSel]) {
                hasXML = ((BOOL (*)(id, SEL))objc_msgSend)(pb, containsXMLSel);
            }
            // Also check if it's NOT native (native takes priority)
            if (hasXML) {
                NSString *nativeType = @"com.apple.flexo.proFFPasteboardUTI";
                if ([[pb types] containsObject:nativeType]) {
                    hasXML = NO; // Native data present, use normal paste path
                }
            }
        });
        if (hasXML) {
            *result = SpliceKit_handlePasteboardImportXML(@{});
            return YES;
        }
    }
    return NO;
}

NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params) {
    SpliceKit_installEffectDragSwizzlesNow();

    NSString *action = SpliceKit_jsonString(params[@"action"]);
    if (!action) return @{@"error": @"action parameter required"};

    // dry_run=true: report what would fire without firing. Returns the resolved
    // selector, safety classification, and whether a project/selection is present.
    if ([params[@"dry_run"] boolValue]) {
        NSDictionary *dryMeta = SpliceKit_builtinMetadataForMethod(@"timeline.action");
        __block BOOL hasProject = NO;
        __block BOOL hasSelection = NO;
        SpliceKit_executeOnMainThread(^{
            id timeline = SpliceKit_getActiveTimelineModule();
            hasProject = (timeline != nil);
            if (timeline) {
                id sel = SpliceKit_getSelectedTimelineItem(timeline);
                hasSelection = (sel != nil);
            }
        });
        BOOL needsSelection = ([action hasPrefix:@"addColor"]
                               || [action hasPrefix:@"retime"]
                               || [action hasPrefix:@"detach"]
                               || [action hasPrefix:@"expand"]
                               || [action hasPrefix:@"freeze"]
                               || [action isEqualToString:@"solo"]
                               || [action isEqualToString:@"disable"]
                               || [action isEqualToString:@"favorite"]
                               || [action isEqualToString:@"reject"]);
        return @{
            @"dry_run": @YES,
            @"action": action,
            @"safety": dryMeta[@"safety"] ?: @"state_dependent",
            @"requires_project": @YES,
            @"requires_selection": @(needsSelection),
            @"project_loaded": @(hasProject),
            @"clip_selected": @(hasSelection),
            @"would_fire": @(hasProject && (!needsSelection || hasSelection)),
            @"note": @"No action was performed. Remove dry_run=true to execute.",
        };
    }

    NSDictionary *actionMap = SpliceKit_timelineActionMap();

    NSDictionary *result = nil;
    if (SpliceKit_tryTimelineHistoryAction(action, &result) ||
        SpliceKit_tryTimelineTransitionAction(action, &result) ||
        SpliceKit_tryTimelineKeyframeAction(action, &result) ||
        SpliceKit_tryTimelineAudioAction(action, &result)) {
        return result;
    }

    NSString *selector = actionMap[action] ?: SpliceKit_colorCorrectionSelectorName(action);
    if (!selector) {
        // Allow passing raw selector names too
        selector = action;
        if (![selector hasSuffix:@":"]) {
            selector = [selector stringByAppendingString:@":"];
        }
    }

    if (SpliceKit_tryTimelinePasteAction(action, &result)) return result;

    // First try on the timeline module directly (fastest, most specific)
    result = SpliceKit_sendTimelineAction(selector);
    if (result && !result[@"error"] && [action isEqualToString:@"addTodoMarker"]) {
        return @{@"action": action, @"status": @"ok"};
    }

    // If timeline module doesn't respond, fall back to responder chain
    if (result[@"error"]) {
        NSString *errMsg = result[@"error"];
        if ([errMsg containsString:@"does not respond"] || [errMsg containsString:@"No active"]) {
            return SpliceKit_sendAppAction(selector);
        }
    }

    return result;
}
