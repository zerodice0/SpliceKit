//
//  SpliceKitDirectActionsMedia.m
//  Applies direct audio, multicam, effects, analysis, and alignment actions.
//

#import "SpliceKitDirectActionsInternal.h"
#include <float.h>

static BOOL SpliceKit_directItemFlag(id item, SEL flag) {
    return [item respondsToSelector:flag] && ((BOOL (*)(id, SEL))objc_msgSend)(item, flag);
}

BOOL SpliceKit_tryDirectAudioAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    NSString *action = context->action;
    NSDictionary *params = context->params;
    id sequence = context->sequence;
    id target = sequence;
    SEL sel;
    if ([action isEqualToString:@"changeAudioVolume"]) sel = @selector(actionChangeAudioVolume:byAmount:overRange:isRelative:error:);
    else if ([action isEqualToString:@"applyAudioFadesDirect"]) {
        sel = @selector(actionApplyAudioFades:objects:fadeInNotOut:fadeDuration:error:);
        target = context->timeline;
    } else if ([action isEqualToString:@"setBackgroundMusic"]) sel = @selector(actionSetBackgroundMusic:isBackgroundMusic:error:);
    else if ([action isEqualToString:@"detachAudioDirect"]) sel = @selector(actionDetachAudio:newDetachedEdits:error:);
    else if ([action isEqualToString:@"alignAudioToVideoDirect"]) sel = @selector(actionAlignAudioToVideo:endEdits:container:);
    else if ([action isEqualToString:@"setAudioPlayEnable"]) return SpliceKit_directUnavailable(result, action, @selector(actionSetAudioPlayEnable:error:));
    else return NO;
    if (![target respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);

    NSArray *items = SpliceKit_directSelection(context);
    if (!items.count) return SpliceKit_directFailure(result, @"Select clips for the audio edit");
    NSError *error = nil;
    BOOL ok;
    NSDictionary *success = @{@"action": action, @"status": @"ok"};
    if ([action isEqualToString:@"changeAudioVolume"]) {
        NSNumber *amount = SpliceKit_jsonNumber(params[@"amount"]);
        BOOL relative;
        if (!amount || !SpliceKit_directFlag(params, @"relative", YES, &relative)) {
            return SpliceKit_directFailure(result, @"amount must be a finite number and relative must be a boolean");
        }
        id clip = items.firstObject;
        if (items.count != 1 || !SpliceKit_directItemFlag(clip, @selector(hasAudio))) {
            return SpliceKit_directFailure(result, @"Select one clip with audio to change its volume");
        }
        id container = SpliceKit_directObject(clip, @selector(container));
        SEL rangeSel = @selector(effectiveAudioRangeOfObjectIncludingTransitions:);
        if (![container respondsToSelector:rangeSel]) return SpliceKit_directFailure(result, @"The clip has no editable audio range");
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(container, rangeSel, clip);
        if (!CMTIME_IS_NUMERIC(range.start) || !CMTIME_IS_NUMERIC(range.duration) || range.duration.value <= 0) {
            return SpliceKit_directFailure(result, @"The clip has no editable audio range");
        }
        typedef BOOL (*VolumeFn)(id, SEL, id, double, CMTimeRange, BOOL, NSError **);
        ok = ((VolumeFn)objc_msgSend)(sequence, sel, clip, amount.doubleValue, range, relative, &error);
        success = @{@"action": action, @"amount": amount, @"relative": @(relative), @"status": @"ok"};
    } else if ([action isEqualToString:@"applyAudioFadesDirect"]) {
        NSNumber *duration = SpliceKit_jsonNumber(params[@"duration"] ?: @0.5);
        BOOL fadeIn;
        if (!duration || duration.doubleValue < 0 || duration.doubleValue > FLT_MAX ||
            !SpliceKit_directFlag(params, @"fadeIn", YES, &fadeIn)) {
            return SpliceKit_directFailure(result, @"duration must be a non-negative number and fadeIn must be a boolean");
        }
        NSMutableArray *audio = [NSMutableArray array];
        for (id item in items) if (SpliceKit_directItemFlag(item, @selector(hasAudio))) [audio addObject:item];
        if (!audio.count) return SpliceKit_directFailure(result, @"Select clips with audio to apply fades");
        typedef BOOL (*FadesFn)(id, SEL, NSString *, id, BOOL, float, NSError **);
        ok = ((FadesFn)objc_msgSend)(target, sel, fadeIn ? @"Apply Audio Fade In" : @"Apply Audio Fade Out",
                                    audio, fadeIn, duration.floatValue, &error);
        success = @{@"action": action, @"fadeIn": @(fadeIn), @"duration": duration, @"status": @"ok"};
    } else if ([action isEqualToString:@"setBackgroundMusic"]) {
        BOOL enabled;
        if (!SpliceKit_directFlag(params, @"enabled", YES, &enabled)) return SpliceKit_directFailure(result, @"enabled must be a boolean");
        typedef BOOL (*BackgroundFn)(id, SEL, id, BOOL, NSError **);
        ok = ((BackgroundFn)objc_msgSend)(sequence, sel, items, enabled, &error);
        success = @{@"action": action, @"enabled": @(enabled), @"status": @"ok"};
    } else if ([action isEqualToString:@"alignAudioToVideoDirect"]) {
        if (!context->rootItem) return SpliceKit_directFailure(result, @"No active timeline root");
        typedef BOOL (*AlignFn)(id, SEL, id, id, id);
        ok = ((AlignFn)objc_msgSend)(sequence, sel, items, nil, context->rootItem);
    } else {
        ok = ((SpliceKitDirectTwoItemAction)objc_msgSend)(sequence, sel, items, [NSMutableArray array], &error);
    }
    *result = SpliceKit_directResult(ok, error, success);
    return YES;
}

BOOL SpliceKit_tryDirectMulticamAction(const SpliceKitDirectActionContext *context,
                                      NSDictionary *__strong *result) {
    NSString *action = context->action;
    BOOL rename = [action isEqualToString:@"renameAngle"];
    BOOL remove = [action isEqualToString:@"deleteMultiAngle"];
    if (!rename && !remove && ![action isEqualToString:@"audioSyncMultiAngle"]) return NO;
    SEL sel = rename ? @selector(actionRenameAngle:newName:error:) : remove ? @selector(actionDeleteMultiAngle:error:)
                                                                     : @selector(actionAudioSyncMultiAngleItems:rootItem:error:);
    if (![context->sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    NSArray *items = SpliceKit_directSelection(context);
    NSError *error = nil;
    BOOL ok;
    NSDictionary *success = @{@"action": action, @"status": @"ok"};
    if (rename || remove) {
        id angle = items.firstObject;
        if (items.count != 1 || ![angle isKindOfClass:objc_getClass("FFAnchoredAngle")]) {
            return SpliceKit_directFailure(result, @"Select one angle in the multicam angle editor");
        }
        if (rename) {
            NSString *name = SpliceKit_jsonString(context->params[@"name"]);
            if (!name.length) return SpliceKit_directFailure(result, @"name must be a non-empty string");
            ok = ((SpliceKitDirectTwoItemAction)objc_msgSend)(context->sequence, sel, angle, name, &error);
            success = @{@"action": action, @"name": name, @"status": @"ok"};
        } else {
            ok = ((SpliceKitDirectItemAction)objc_msgSend)(context->sequence, sel, angle, &error);
        }
    } else {
        if (!context->rootItem || !items.count) return SpliceKit_directFailure(result, @"Select items in the multicam angle editor");
        ok = ((SpliceKitDirectTwoItemAction)objc_msgSend)(context->sequence, sel, items, context->rootItem, &error);
    }
    *result = SpliceKit_directResult(ok, error, success);
    return YES;
}

BOOL SpliceKit_tryDirectEffectAction(const SpliceKitDirectActionContext *context,
                                    NSDictionary *__strong *result) {
    NSString *action = context->action;
    if ([action isEqualToString:@"invertEffectMasks"]) return SpliceKit_directUnavailable(result, action, @selector(actionInvertEffectMasks:actionName:error:));
    BOOL remove = [action isEqualToString:@"removeEffectByID"];
    if (!remove && ![action isEqualToString:@"toggleEnabled"]) return NO;
    SEL sel = remove ? @selector(actionRemoveEffectID:fromAnchoredObjects:error:) : @selector(actionToggleEnabled:error:);
    if (![context->sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    NSArray *items = SpliceKit_directSelection(context);
    if (!items.count) return SpliceKit_directFailure(result, @"Select clips to edit");
    NSError *error = nil;
    BOOL ok;
    NSDictionary *success = @{@"action": action, @"status": @"ok"};
    if (remove) {
        NSString *effectID = SpliceKit_jsonString(context->params[@"effectID"]);
        if (!effectID.length) return SpliceKit_directFailure(result, @"effectID must be a non-empty string");
        ok = ((SpliceKitDirectTwoItemAction)objc_msgSend)(context->sequence, sel, effectID, items, &error);
        success = @{@"action": action, @"effectID": effectID, @"status": @"ok"};
    } else {
        ok = ((SpliceKitDirectItemAction)objc_msgSend)(context->sequence, sel, items, &error);
    }
    *result = SpliceKit_directResult(ok, error, success);
    return YES;
}

BOOL SpliceKit_tryDirectAnalysisAndAlignmentAction(const SpliceKitDirectActionContext *context,
                                                   NSDictionary *__strong *result) {
    NSString *action = context->action;
    id sequence = context->sequence;
    id root = context->rootItem;
    if ([action isEqualToString:@"analyzeAndOptimize"]) return SpliceKit_directUnavailable(result, action, @selector(actionPerformAnalyzeAndOptimizeClips:options:error:));
    SEL sel;
    if ([action isEqualToString:@"autoReframeDirect"]) sel = @selector(actionAutoReframe:forContainer:error:);
    else if ([action isEqualToString:@"alignToMusicMarkers"]) sel = @selector(actionAlignToMusicMarkers:rootItem:error:);
    else if ([action isEqualToString:@"alignClipsAtMusicMarkers"]) sel = @selector(actionAlignClipsAtMusicMarkersOnItems:rootItem:asSplit:error:);
    else if ([action isEqualToString:@"addTransitionsDirect"]) sel = @selector(actionAddTransitionsToSpineObjects:before:after:effects:transitionOverlapType:transitionsCreated:rootItem:reportErrors:error:);
    else return NO;
    if (![sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    NSArray *items = SpliceKit_directSelection(context);
    if (!root || !items.count) return SpliceKit_directFailure(result, @"Select clips in the active timeline");
    NSError *error = nil;
    BOOL ok;
    NSDictionary *success = @{@"action": action, @"status": @"ok"};
    if ([action isEqualToString:@"alignClipsAtMusicMarkers"]) {
        BOOL split;
        if (!SpliceKit_directFlag(context->params, @"asSplit", NO, &split)) return SpliceKit_directFailure(result, @"asSplit must be a boolean");
        typedef BOOL (*AlignFn)(id, SEL, id, id, BOOL, NSError **);
        ok = ((AlignFn)objc_msgSend)(sequence, sel, items, root, split, &error);
        success = @{@"action": action, @"asSplit": @(split), @"status": @"ok"};
    } else if ([action isEqualToString:@"addTransitionsDirect"]) {
        NSMethodSignature *signature = [sequence methodSignatureForSelector:sel];
        if (signature.numberOfArguments != 11 || strcmp([signature getArgumentTypeAtIndex:9], @encode(int)) != 0) {
            return SpliceKit_directUnavailable(result, action, sel);
        }
        BOOL before, after, reportErrors;
        NSDictionary *params = context->params;
        if (!SpliceKit_directFlag(params, @"before", YES, &before) ||
            !SpliceKit_directFlag(params, @"after", YES, &after) ||
            !SpliceKit_directFlag(params, @"reportErrors", NO, &reportErrors) || (!before && !after)) {
            return SpliceKit_directFailure(result, @"Use boolean before, after, and reportErrors values; at least one edge is required");
        }
        id effects = SpliceKit_directObject(sequence, @selector(defaultTransitionTypes));
        SEL overlapSel = @selector(defaultTransitionOverlapType);
        if (!effects || ![sequence respondsToSelector:overlapSel]) return SpliceKit_directFailure(result, @"Could not resolve the default transition");
        int overlap = ((int (*)(id, SEL))objc_msgSend)(sequence, overlapSel);
        id created = nil;
        typedef BOOL (*TransitionsFn)(id, SEL, id, BOOL, BOOL, id, int, id *, id, int, NSError **);
        ok = ((TransitionsFn)objc_msgSend)(sequence, sel, items, before, after, effects, overlap, &created, root, reportErrors, &error);
    } else {
        ok = ((SpliceKitDirectTwoItemAction)objc_msgSend)(sequence, sel, items, root, &error);
    }
    *result = SpliceKit_directResult(ok, error, success);
    return YES;
}
