//
//  SpliceKitDirectActions.m
//  timeline.directAction: Flexo action* methods called with explicit arguments.
//

#import "SpliceKitDirectActionsInternal.h"
#import "SpliceKitTimelineEdit.h"

NSString *SpliceKit_renameMarker(id sequence, id marker, NSString *name) {
    if (!SpliceKit_jsonString(name)) return @"name must be a string";
    SEL isMarker = @selector(isTimeMarker);
    if (![marker respondsToSelector:isMarker] ||
        !((BOOL (*)(id, SEL))objc_msgSend)(marker, isMarker) ||
        SpliceKit_directObject(marker, @selector(sequence)) != sequence) return @"The marker is not in the active sequence";
    SEL rename = @selector(actionChangeMarkerDisplayName:marker:error:);
    if (![sequence respondsToSelector:rename]) return @"This Final Cut Pro version cannot rename timeline markers";
    NSError *error = nil;
    BOOL ok = ((SpliceKitDirectTwoItemAction)objc_msgSend)(sequence, rename, name, marker, &error);
    return ok ? nil : error.localizedDescription ?: @"Failed to rename marker";
}

static BOOL SpliceKit_tryDirectProjectAction(const SpliceKitDirectActionContext *context,
                                             NSDictionary *__strong *result) {
    NSString *action = context->action;
    BOOL project = [action isEqualToString:@"newProject"];
    if (!project && ![action isEqualToString:@"newEvent"]) return NO;
    NSString *title = project ? @"New Project" : @"New Event";
    NSString *name = SpliceKit_jsonString(context->params[@"name"] ?: (project ? @"Untitled" : title));
    if (!name.length) return SpliceKit_directFailure(result, @"name must be a non-empty string");
    id document = objc_getClass("FFProjectDocument");
    SEL sel = project ? @selector(actionNewProject:name:sequence:actionName:error:)
                      : @selector(actionNewEvent:name:actionName:error:);
    if (![document respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);

    NSError *error = nil;
    id created;
    id library = SpliceKit_directObject(context->sequence, @selector(library));
    if (!library) return SpliceKit_directFailure(result, @"The current project has no open library");
    NSString *busy = SpliceKit_openEditError(library);
    if (busy) return SpliceKit_directFailure(result, busy);
    if (project) {
        id projectItem = SpliceKit_directObject(SpliceKit_directObject(context->sequence, @selector(project)), @selector(libraryItem));
        id item = projectItem ?: SpliceKit_directObject(context->sequence, @selector(libraryItem));
        Class eventClass = objc_getClass("FFEventRecord");
        while (item && ![item isKindOfClass:eventClass]) item = SpliceKit_directObject(item, @selector(parentItem));
        if (!item) return SpliceKit_directFailure(result, @"Could not find the event containing the current project");
        typedef id (*CreateProjectFn)(id, SEL, id, NSString *, id, NSString *, NSError **);
        created = ((CreateProjectFn)objc_msgSend)(document, sel, item, name, nil, title, &error);
    } else {
        typedef id (*CreateEventFn)(id, SEL, id, NSString *, NSString *, NSError **);
        created = ((CreateEventFn)objc_msgSend)(document, sel, library, name, title, &error);
    }
    *result = SpliceKit_directResult(created != nil, error, @{@"action": action, @"name": name, @"status": @"ok"});
    return YES;
}

static NSDictionary *SpliceKit_directRawAction(id timeline, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    NSString *failure = SpliceKit_actionSignatureError(timeline, selector, YES);
    if (failure) return @{@"error": failure};
    NSMethodSignature *signature = [timeline methodSignatureForSelector:selector];
    NSUInteger count = signature.numberOfArguments;
    if (count > 2 && strcmp([signature getArgumentTypeAtIndex:2], @encode(id)) != 0) {
        return @{@"error": @"Raw direct actions only accept an object sender and an optional error pointer"};
    }
    NSInvocation *call = [NSInvocation invocationWithMethodSignature:signature];
    call.selector = selector;
    if (count > 2) {
        __unsafe_unretained id sender = nil;
        [call setArgument:&sender atIndex:2];
    }
    __autoreleasing NSError *error = nil;
    if (count == 4) {
        NSError *__autoreleasing *outError = &error;
        [call setArgument:&outError atIndex:3];
    }
    [call invokeWithTarget:timeline];
    return SpliceKit_directResult(YES, error, @{@"selector": name, @"status": @"ok"});
}

NSDictionary *SpliceKit_handleDirectTimelineAction(NSDictionary *params) {
    NSString *action = SpliceKit_jsonString(params[@"action"]);
    NSString *raw = SpliceKit_jsonString(params[@"selector"]);
    if ((params[@"action"] && !action.length) || (params[@"selector"] && !raw.length) || (!action && !raw)) {
        return @{@"error": @"Provide an action or selector as a non-empty string"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = SpliceKit_directObject(timeline, @selector(sequence));
            if (!sequence) { result = @{@"error": @"No active timeline. Open a project first."}; return; }
            NSString *busy = SpliceKit_openEditError(sequence);
            if (busy) { result = @{@"error": busy}; return; }

            SEL validate = @selector(actionValidateAndRepair:validateMode:error:);
            if ([action isEqualToString:@"validateAndRepair"] || (!action && [raw isEqualToString:NSStringFromSelector(validate)])) {
                BOOL repair;
                NSNumber *mode = SpliceKit_jsonNumber(params[@"validateMode"] ?: @0);
                if (!SpliceKit_directFlag(params, @"repair", NO, &repair) || !mode || mode.doubleValue != 0) {
                    result = @{@"error": @"repair must be a boolean and the supported validateMode is 0"};
                } else if (![sequence respondsToSelector:validate]) {
                    SpliceKit_directUnavailable(&result, action ?: raw, validate);
                } else {
                    NSError *error = nil;
                    typedef BOOL (*ValidateFn)(id, SEL, BOOL, int, NSError **);
                    BOOL ok = ((ValidateFn)objc_msgSend)(sequence, validate, repair, mode.intValue, &error);
                    result = SpliceKit_directResult(ok, error, action ? @{@"action": action, @"status": @"ok"}
                                                                      : @{@"selector": raw, @"status": @"ok"});
                }
                return;
            }

            SpliceKitDirectActionContext context = {
                .params = params,
                .action = action,
                .timeline = timeline,
                .sequence = sequence,
                .rootItem = SpliceKit_directObject(timeline, @selector(rootItem)) ?: SpliceKit_directObject(sequence, @selector(primaryObject)),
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
                SpliceKit_tryDirectLaneAction(&context, &result)) return;

            result = raw ? SpliceKit_directRawAction(timeline, raw)
                         : @{@"error": [NSString stringWithFormat:@"Unknown direct action: %@", action]};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason ?: e.name]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}
