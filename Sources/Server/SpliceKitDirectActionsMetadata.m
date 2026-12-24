//
//  SpliceKitDirectActionsMetadata.m
//  Changes markers, keywords, roles, and caption metadata.
//

#import "SpliceKitDirectActionsInternal.h"
#import "SpliceKitTimelineEdit.h"

BOOL SpliceKit_tryDirectMarkerAction(const SpliceKitDirectActionContext *context,
                                    NSDictionary *__strong *result) {
    NSString *action = context->action;
    BOOL changeType = [action isEqualToString:@"changeMarkerType"];
    BOOL rename = [action isEqualToString:@"changeMarkerName"];
    BOOL markCompleted = [action isEqualToString:@"markMarkerCompleted"];
    BOOL remove = [action isEqualToString:@"removeMarker"];
    if (!changeType && !rename && !markCompleted && !remove) return NO;

    NSDictionary *params = context->params;
    NSString *handle = SpliceKit_jsonString(params[@"marker"]);
    if ((params[@"marker"] && !handle.length) || (remove && !handle.length)) {
        return SpliceKit_directFailure(result, @"marker must be a non-empty handle string");
    }
    NSString *name = SpliceKit_jsonString(params[@"name"]);
    if (rename && !name) return SpliceKit_directFailure(result, @"name must be a string");

    id marker = handle ? SpliceKit_resolveHandle(handle)
                       : SpliceKit_directObject(context->timeline, @selector(_preferredMarkerForPlayhead));
    if (![marker isKindOfClass:objc_getClass("FFAnchoredTimeMarker")] ||
        SpliceKit_directObject(marker, @selector(sequence)) != context->sequence) {
        return SpliceKit_directFailure(result, @"No time marker in this sequence at the playhead or at the supplied handle");
    }

    if (rename) {
        NSString *failure = SpliceKit_renameMarker(context->sequence, marker, name);
        *result = failure ? @{@"error": failure} : @{@"action": action, @"name": name, @"status": @"ok"};
        return YES;
    }

    SEL sel;
    NSString *type = nil;
    BOOL completed = NO;
    if (changeType) {
        type = SpliceKit_jsonString(params[@"type"] ?: @"note");
        if ([type isEqualToString:@"chapter"]) sel = @selector(actionChangeMarkerTypeToChapter:error:);
        else if ([type isEqualToString:@"todo"]) sel = @selector(actionChangeMarkerTypeToTodo:error:);
        else if ([type isEqualToString:@"note"]) sel = @selector(actionChangeMarkerTypeToNote:error:);
        else return SpliceKit_directFailure(result, @"type must be chapter, todo, or note");
    } else if (markCompleted) {
        sel = @selector(actionMarkMarkerAsCompleted:marker:error:);
        if (!SpliceKit_directFlag(params, @"completed", NO, &completed)) {
            return SpliceKit_directFailure(result, @"completed must be a boolean");
        }
        if (![marker respondsToSelector:@selector(isTodo)] || !((BOOL (*)(id, SEL))objc_msgSend)(marker, @selector(isTodo))) {
            return SpliceKit_directFailure(result, @"Only a to-do marker can be marked completed");
        }
    } else {
        sel = @selector(actionRemoveMarker:error:);
    }
    id sequence = context->sequence;
    if (![sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    NSError *error = nil;
    BOOL ok;
    if (markCompleted) {
        typedef BOOL (*CompleteFn)(id, SEL, BOOL, id, NSError **);
        ok = ((CompleteFn)objc_msgSend)(sequence, sel, completed, marker, &error);
    } else {
        ok = ((SpliceKitDirectItemAction)objc_msgSend)(sequence, sel, marker, &error);
    }
    *result = SpliceKit_directResult(ok, error, type ? @{@"action": action, @"type": type, @"status": @"ok"}
                                                    : @{@"action": action, @"status": @"ok"});
    return YES;
}

BOOL SpliceKit_tryDirectKeywordAndRoleAction(const SpliceKitDirectActionContext *context,
                                            NSDictionary *__strong *result) {
    NSString *action = context->action;
    if ([action isEqualToString:@"setRole"]) return SpliceKit_directUnavailable(result, action, @selector(actionSetRole:error:));
    BOOL add = [action isEqualToString:@"addKeywords"];
    if (!add && ![action isEqualToString:@"removeKeywords"]) return NO;
    SEL sel = add ? @selector(actionAddKeywordsWithNames:forRange:animationHint:error:)
                  : @selector(actionRemoveKeywordsWithNames:error:);
    if (![context->sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    NSArray *keywords = context->params[@"keywords"];
    if (![keywords isKindOfClass:NSArray.class] || !keywords.count) return SpliceKit_directFailure(result, @"keywords must be a non-empty array of strings");
    for (id word in keywords) {
        if (!SpliceKit_jsonString(word).length) return SpliceKit_directFailure(result, @"Every keyword must be a non-empty string");
    }
    NSSet *names = [NSSet setWithArray:keywords];
    NSError *error = nil;
    BOOL ok;
    if (add) {
        id primary = SpliceKit_directObject(context->sequence, @selector(primaryObject));
        if (![primary respondsToSelector:@selector(clippedRange)]) return SpliceKit_directFailure(result, @"No clip range to tag");
        CMTimeRange range = ((CMTimeRange (*)(id, SEL))STRET_MSG)(primary, @selector(clippedRange));
        if (!CMTIME_IS_NUMERIC(range.start) || !CMTIME_IS_NUMERIC(range.duration) || range.duration.value <= 0) {
            return SpliceKit_directFailure(result, @"No clip range to tag");
        }
        typedef BOOL (*AddKeywordsFn)(id, SEL, id, CMTimeRange, id, NSError **);
        ok = ((AddKeywordsFn)objc_msgSend)(context->sequence, sel, names, range, nil, &error);
    } else {
        ok = ((SpliceKitDirectItemAction)objc_msgSend)(context->sequence, sel, names, &error);
    }
    *result = SpliceKit_directResult(ok, error, add ? @{@"action": action, @"keywords": keywords, @"status": @"ok"}
                                                   : @{@"action": action, @"status": @"ok"});
    return YES;
}

BOOL SpliceKit_tryDirectCaptionAction(const SpliceKitDirectActionContext *context,
                                     NSDictionary *__strong *result) {
    NSString *action = context->action;
    if (![action isEqualToString:@"duplicateCaptions"]) return NO;
    SEL sel = @selector(actionDuplicateCaptions:toLanguageIdentifier:andCaptionFormat:);
    if (![context->sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    NSString *language = SpliceKit_jsonString(context->params[@"language"] ?: @"en");
    NSString *format = SpliceKit_jsonString(context->params[@"format"] ?: @"ITT");
    NSString *nativeFormat = SpliceKit_captionFormatName(format);
    if (!language.length || !nativeFormat) return SpliceKit_directFailure(result, @"Provide a language identifier and caption format ITT, SRT, or CEA608");
    NSMutableArray *captions = [NSMutableArray array];
    for (id item in SpliceKit_directSelection(context)) {
        if ([item respondsToSelector:@selector(isCaption)] && ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isCaption))) {
            [captions addObject:item];
        }
    }
    if (!captions.count) return SpliceKit_directFailure(result, @"Select captions to duplicate");
    typedef NSArray *(*DuplicateFn)(id, SEL, NSArray *, NSString *, NSString *);
    NSArray *duplicates = ((DuplicateFn)objc_msgSend)(context->sequence, sel, captions, language, nativeFormat);
    *result = SpliceKit_directResult(duplicates.count > 0, nil,
        @{@"action": action, @"language": language, @"format": format, @"status": @"ok"});
    return YES;
}
