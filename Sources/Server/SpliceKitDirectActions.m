//
//  SpliceKitDirectActions.m
//  timeline.directAction: Flexo action* methods called with explicit arguments.
//

#import "SpliceKitDirectActionsInternal.h"

#pragma mark - Direct Flexo Action Methods (Parameterized)
//
// The actionMap above handles simple IBAction-style methods (void return, sender arg).
// But many of Flexo's editing methods take real parameters — rates, time values,
// error pointers, item arrays. This handler provides access to those richer APIs.
//
// Clients can either use friendly names ("retimeSetRate" with rate/ripple params)
// or pass raw selectors for full control. The friendly names are preferred because
// they handle parameter marshaling and validation.
//

// Renames a marker through its sequence, which owns the undoable action.
// Returns nil on success, otherwise the reason it failed.
NSString *SpliceKit_renameMarker(id sequence, id marker, NSString *name) {
    SEL isMarkerSel = NSSelectorFromString(@"isTimeMarker");
    if (![marker respondsToSelector:isMarkerSel] ||
        !((BOOL (*)(id, SEL))objc_msgSend)(marker, isMarkerSel)) {
        return @"Object is not a marker";
    }
    SEL renameSel = NSSelectorFromString(@"actionChangeMarkerDisplayName:marker:error:");
    if (![sequence respondsToSelector:renameSel]) {
        return @"Sequence does not support actionChangeMarkerDisplayName:";
    }
    NSError *error = nil;
    BOOL ok = ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(
        sequence, renameSel, name, marker, &error);
    return ok ? nil : (error.localizedDescription ?: @"Failed to rename marker");
}

static BOOL SpliceKit_tryDirectProjectAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;

    // === Project / Library ===

    if ([action isEqualToString:@"newProject"]) {
        NSString *name = params[@"name"] ?: @"Untitled";
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionNewProject:name:sequence:actionName:error:");
        ((void (*)(id, SEL, id, id, id, id, NSError **))objc_msgSend)(
            timeline, sel, nil, name, nil, @"New Project", &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"name": name, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"newEvent"]) {
        NSString *name = params[@"name"] ?: @"New Event";
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionNewEvent:name:actionName:error:");
        ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
            timeline, sel, nil, name, @"New Event", &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"name": name, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"validateAndRepair"]) {
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionValidateAndRepair:validateMode:error:");
        ((void (*)(id, SEL, id, int, NSError **))objc_msgSend)(
            timeline, sel, nil, 0, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

NSDictionary *SpliceKit_handleDirectTimelineAction(NSDictionary *params) {
    NSString *action = params[@"action"];
    NSString *rawSelector = params[@"selector"];

    if (!action && !rawSelector) {
        return @{@"error": @"action or selector parameter required"};
    }

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        SpliceKitDirectActionContext context = {0};
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module. Is a project open?"};
                return;
            }

            // Get the root item (primaryObject of the sequence) - needed by most action methods
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline,
                NSSelectorFromString(@"sequence"));
            id rootItem = nil;
            if (sequence) {
                rootItem = ((id (*)(id, SEL))objc_msgSend)(sequence,
                    NSSelectorFromString(@"primaryObject"));
            }

            // Helper: get selected items
            id (^getSelectedItems)(void) = ^{
                SEL selSel = NSSelectorFromString(@"selectedItems");
                if ([timeline respondsToSelector:selSel]) {
                    return ((id (*)(id, SEL))objc_msgSend)(timeline, selSel);
                }
                return (id)nil;
            };

            context = (SpliceKitDirectActionContext){
                .params = params,
                .action = action,
                .timeline = timeline,
                .sequence = sequence,
                .rootItem = rootItem,
                .getSelectedItems = getSelectedItems,
            };
            if (SpliceKit_tryDirectMarkerAction(&context, &result) ||
                SpliceKit_tryDirectRetimeAction(&context, &result) ||
                SpliceKit_tryDirectTrimAndNudgeAction(&context, &result) ||
                SpliceKit_tryDirectAudioAction(&context, &result) ||
                SpliceKit_tryDirectMulticamAction(&context, &result) ||
                SpliceKit_tryDirectKeywordAndRoleAction(&context, &result) ||
                SpliceKit_tryDirectEffectAction(&context, &result) ||
                SpliceKit_tryDirectClipAction(&context, &result) ||
                SpliceKit_tryDirectCaptionAction(&context, &result) ||
                SpliceKit_tryDirectAuditionAction(&context, &result) ||
                SpliceKit_tryDirectProjectAction(&context, &result) ||
                SpliceKit_tryDirectAnalysisAndAlignmentAction(&context, &result) ||
                SpliceKit_tryDirectLaneAction(&context, &result)) {
                return;
            }

            // === Fallback: raw selector invocation ===
            // If a selector string is provided directly, try to call it on the timeline module
            if (rawSelector) {
                SEL sel = NSSelectorFromString(rawSelector);
                if (![timeline respondsToSelector:sel]) {
                    result = @{@"error": [NSString stringWithFormat:@"Timeline module does not respond to %@", rawSelector]};
                    return;
                }
                // Count colons to determine argument count
                NSUInteger colonCount = [[rawSelector componentsSeparatedByString:@":"] count] - 1;
                if (colonCount == 0) {
                    ((void (*)(id, SEL))objc_msgSend)(timeline, sel);
                } else if (colonCount == 1) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timeline, sel, nil);
                } else if (colonCount == 2) {
                    NSError *error = nil;
                    ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, nil, &error);
                    if (error) { result = @{@"error": error.localizedDescription}; return; }
                } else {
                    // For 3+ args, pass nils - caller should use call_method for full control
                    ((void (*)(id, SEL, id, id, id))objc_msgSend)(timeline, sel, nil, nil, nil);
                }
                result = @{@"selector": rawSelector, @"status": @"ok"};
                return;
            }

            result = @{@"error": [NSString stringWithFormat:@"Unknown direct action: %@", action]};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}
