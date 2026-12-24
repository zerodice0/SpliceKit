//
//  SpliceKitDirectActionsEditing.m
//  Retimes, trims, nudges, and rearranges timeline clips.
//

#import "SpliceKitDirectActionsInternal.h"
#include <limits.h>

static NSArray *SpliceKit_directRetimeEdits(id timeline) {
    return SpliceKit_mixerArrayFromContainer(SpliceKit_directObject(timeline, @selector(_objectsAndRangesToRetime)));
}

static BOOL SpliceKit_directRetimeInterpolation(const SpliceKitDirectActionContext *context,
                                                 NSDictionary *__strong *result) {
    id value = context->params[@"interpolation"];
    NSString *name = SpliceKit_jsonString(value);
    NSString *samplingSelector = nil;
    NSNumber *mode = nil;
    if (name) {
        static NSDictionary<NSString *, NSNumber *> *curves;
        static NSDictionary<NSString *, NSString *> *sampling;
        if (!curves) {
            curves = @{@"linear": @0, @"smoothBezier": @1, @"smoothTransition": @2};
            sampling = @{
                @"floorFrameSampling": @"actionRetimeTurnOnFloorFrameSampling:",
                @"nearestNeighbor": @"actionRetimeTurnOnNearestNeighbor:",
                @"frameBlending": @"actionRetimeTurnOnFrameBlending:",
                @"opticalFlow": @"actionRetimeTurnOnOpticalFlow:",
                @"optical": @"actionRetimeTurnOnOpticalFlow:",
                @"opticalFlowMedium": @"actionRetimeTurnOnOpticalFlowMedium:",
                @"opticalFlowHigh": @"actionRetimeTurnOnOpticalFlowHigh:",
                @"opticalFlowFRC": @"actionRetimeTurnOnOpticalFlowFRC:",
            };
        }
        mode = curves[name];
        samplingSelector = sampling[name];
    } else {
        mode = SpliceKit_jsonNumber(value);
    }
    if (!samplingSelector && (!mode || mode.doubleValue < 0 || mode.doubleValue > 2 ||
                              mode.doubleValue != mode.longLongValue)) {
        return SpliceKit_directFailure(result, @"interpolation must be a speed-transition mode (linear, smoothBezier, smoothTransition, or 0–2) or a named frame sampling mode");
    }

    SEL sel = samplingSelector ? NSSelectorFromString(samplingSelector) : @selector(actionRetimeSetInterpolation:edits:);
    id sequence = context->sequence;
    if (![sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, context->action, sel);
    NSArray *clips = SpliceKit_directSelection(context);
    if (!clips.count) return SpliceKit_directFailure(result, @"Select a clip to retime");

    if (samplingSelector) {
        typedef void (*SamplingFn)(id, SEL, id);
        ((SamplingFn)objc_msgSend)(sequence, sel, clips);
    } else {
        typedef void (*InterpolationFn)(id, SEL, long long, id);
        ((InterpolationFn)objc_msgSend)(sequence, sel, mode.longLongValue, clips);
    }
    *result = @{@"action": context->action, @"status": @"ok"};
    return YES;
}

BOOL SpliceKit_tryDirectRetimeAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    NSString *action = context->action;
    if (![action hasPrefix:@"retime"]) return NO;
    if ([action isEqualToString:@"retimeSetInterpolation"]) return SpliceKit_directRetimeInterpolation(context, result);
    NSDictionary *params = context->params;
    id sequence = context->sequence;
    static NSDictionary *selectors;
    if (!selectors) selectors = @{
        @"retimeSetRate": @"actionRetimeSetRatePreset:rate:ripple:allowVariableSpeedRetiming:objectsAndNewRanges:error:",
        @"retimeHoldPreset": @"actionRetimeHoldPreset:holdComponentTime:duration:newHoldComponentTime:error:",
        @"retimeReverse": @"actionRetimeReverseClipPreset:error:",
        @"retimeBladeSpeedPreset": @"actionRetimeBladeSpeedPreset:componentTime:newComponentTime:error:",
        @"retimeSpeedRamp": @"actionRetimeSpeedRampPreset:startComponentTime:endComponentTime:toZero:fromZero:error:",
        @"retimeInstantReplay": @"actionRetimeInstantReplayPreset:range:rate:allowVariableSpeedRetiming:addTitle:objectsAndNewRanges:error:",
        @"retimeJumpCut": @"actionRetimeJumpCutPreset:framesToJump:allowVariableSpeedRetiming:error:",
        @"retimeRewind": @"actionRetimeRewindPreset:rewindSpeed:allowVariableSpeedRetiming:objectsAndNewRanges:error:",
    };
    NSString *selectorName = selectors[action];
    if (!selectorName) return NO;
    SEL sel = NSSelectorFromString(selectorName);
    if (![sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);

    NSError *error = nil;
    BOOL ok = NO;
    BOOL allowVariable;
    if (!SpliceKit_directFlag(params, @"allowVariableSpeed", YES, &allowVariable)) {
        return SpliceKit_directFailure(result, @"allowVariableSpeed must be a boolean");
    }
    NSDictionary *success = @{@"action": action, @"status": @"ok"};

    if ([action isEqualToString:@"retimeHoldPreset"] || [action isEqualToString:@"retimeBladeSpeedPreset"] ||
        [action isEqualToString:@"retimeSpeedRamp"] || [action isEqualToString:@"retimeInstantReplay"]) {
        SEL objectSel = @selector(_objectToRetimeWithRange:);
        if (![context->timeline respondsToSelector:objectSel]) return SpliceKit_directUnavailable(result, action, objectSel);
        CMTimeRange range = kCMTimeRangeInvalid;
        typedef id (*RetimeObjectFn)(id, SEL, CMTimeRange *);
        id clip = ((RetimeObjectFn)objc_msgSend)(context->timeline, objectSel, &range);
        if (clip && !CMTIMERANGE_IS_VALID(range) && [clip respondsToSelector:@selector(clippedRange)]) {
            range = ((CMTimeRange (*)(id, SEL))STRET_MSG)(clip, @selector(clippedRange));
        }
        if (!clip || !CMTIME_IS_NUMERIC(range.start) || !CMTIME_IS_NUMERIC(range.duration) || range.duration.value <= 0) {
            return SpliceKit_directFailure(result, @"Select a clip or a range to retime");
        }
        NSArray *items = @[clip];
        if ([action isEqualToString:@"retimeSpeedRamp"]) {
            BOOL toZero, fromZero;
            if (!SpliceKit_directFlag(params, @"toZero", NO, &toZero) ||
                !SpliceKit_directFlag(params, @"fromZero", NO, &fromZero)) {
                return SpliceKit_directFailure(result, @"toZero and fromZero must be booleans");
            }
            typedef BOOL (*RampFn)(id, SEL, id, CMTime, CMTime, BOOL, BOOL, NSError **);
            ok = ((RampFn)objc_msgSend)(sequence, sel, items, range.start, CMTimeRangeGetEnd(range), toZero, fromZero, &error);
            success = @{@"action": action, @"toZero": @(toZero), @"fromZero": @(fromZero), @"status": @"ok"};
        } else if ([action isEqualToString:@"retimeInstantReplay"]) {
            NSNumber *rate = SpliceKit_jsonNumber(params[@"rate"] ?: @0.5);
            BOOL addTitle;
            if (!rate || rate.doubleValue <= 0 || !SpliceKit_directFlag(params, @"addTitle", YES, &addTitle)) {
                return SpliceKit_directFailure(result, @"rate must be positive and addTitle must be a boolean");
            }
            id newRanges = nil;
            typedef BOOL (*ReplayFn)(id, SEL, id, CMTimeRange, double, BOOL, BOOL, id *, NSError **);
            ok = ((ReplayFn)objc_msgSend)(sequence, sel, items, range, rate.doubleValue, allowVariable, addTitle, &newRanges, &error);
            success = @{@"action": action, @"rate": rate, @"status": @"ok"};
        } else {
            CMTime component = kCMTimeInvalid;
            if (params[@"componentTime"]) {
                component = SpliceKit_directSeconds(params[@"componentTime"]);
            } else {
                CMTime time = SpliceKit_directPlayhead(context);
                SEL local = @selector(containerToLocalTime:container:);
                if (CMTIME_IS_NUMERIC(time) && [clip respondsToSelector:local]) {
                    component = ((CMTime (*)(id, SEL, CMTime, id))STRET_MSG)(clip, local, time, context->rootItem);
                }
            }
            if (!CMTIME_IS_NUMERIC(component) || !CMTimeRangeContainsTime(range, component)) {
                return SpliceKit_directFailure(result, @"The component time or playhead must fall inside the retime range");
            }
            CMTime editedTime = kCMTimeInvalid;
            if ([action isEqualToString:@"retimeHoldPreset"]) {
                CMTime duration = SpliceKit_directSeconds(params[@"duration"] ?: @2);
                if (!CMTIME_IS_NUMERIC(duration) || duration.value <= 0) return SpliceKit_directFailure(result, @"duration must be positive");
                typedef BOOL (*HoldFn)(id, SEL, id, CMTime, CMTime, CMTime *, NSError **);
                ok = ((HoldFn)objc_msgSend)(sequence, sel, items, component, duration, &editedTime, &error);
            } else {
                typedef BOOL (*BladeFn)(id, SEL, id, CMTime, CMTime *, NSError **);
                ok = ((BladeFn)objc_msgSend)(sequence, sel, items, component, &editedTime, &error);
            }
        }
    } else if ([action isEqualToString:@"retimeReverse"]) {
        NSArray *clips = SpliceKit_directSelection(context);
        if (!clips.count) return SpliceKit_directFailure(result, @"Select a clip to retime");
        ok = ((SpliceKitDirectItemAction)objc_msgSend)(sequence, sel, clips, &error);
    } else {
        NSArray *edits = SpliceKit_directRetimeEdits(context->timeline);
        if (!edits.count) return SpliceKit_directFailure(result, @"Select a clip or a range to retime");
        id newRanges = nil;
        if ([action isEqualToString:@"retimeSetRate"]) {
            NSNumber *rate = SpliceKit_jsonNumber(params[@"rate"]);
            BOOL ripple;
            if (!rate || rate.doubleValue <= 0 || !SpliceKit_directFlag(params, @"ripple", NO, &ripple)) {
                return SpliceKit_directFailure(result, @"rate must be positive and ripple must be a boolean");
            }
            typedef BOOL (*RateFn)(id, SEL, id, double, BOOL, BOOL, id *, NSError **);
            ok = ((RateFn)objc_msgSend)(sequence, sel, edits, rate.doubleValue, ripple, allowVariable, &newRanges, &error);
            success = @{@"action": action, @"rate": rate, @"ripple": @(ripple), @"status": @"ok"};
        } else if ([action isEqualToString:@"retimeRewind"]) {
            NSNumber *speed = SpliceKit_jsonNumber(params[@"speed"] ?: @2.0);
            if (!speed || speed.doubleValue <= 0) return SpliceKit_directFailure(result, @"speed must be positive");
            typedef BOOL (*RewindFn)(id, SEL, id, double, BOOL, id *, NSError **);
            ok = ((RewindFn)objc_msgSend)(sequence, sel, edits, speed.doubleValue, allowVariable, &newRanges, &error);
            success = @{@"action": action, @"speed": speed, @"status": @"ok"};
        } else if ([action isEqualToString:@"retimeJumpCut"]) {
            NSNumber *frames = SpliceKit_jsonNumber(params[@"framesToJump"] ?: @5);
            if (!frames || frames.doubleValue < 1 || frames.doubleValue > INT_MAX || frames.doubleValue != frames.intValue) {
                return SpliceKit_directFailure(result, @"framesToJump must be a positive integer");
            }
            typedef BOOL (*JumpFn)(id, SEL, id, int, BOOL, NSError **);
            ok = ((JumpFn)objc_msgSend)(sequence, sel, edits, frames.intValue, allowVariable, &error);
            success = @{@"action": action, @"framesToJump": frames, @"status": @"ok"};
        }
    }
    *result = SpliceKit_directResult(ok, error, success);
    return YES;
}

BOOL SpliceKit_tryDirectTrimAndNudgeAction(const SpliceKitDirectActionContext *context,
                                         NSDictionary *__strong *result) {
    NSString *action = context->action;
    if (!action) return NO;
    NSDictionary *params = context->params;
    id sequence = context->sequence;
    id root = context->rootItem;
    static NSDictionary *selectors;
    if (!selectors) selectors = @{
        @"splitAtTime": @"actionSplitItems:atTime:forContainer:error:",
        @"trimDuration": @"actionTrimDuration:forEdits:isDelta:error:",
        @"extendOverNextClip": @"actionExtendOverNextClip:error:",
        @"joinThroughEdits": @"actionJoinThroughEdits:onEdges:onLeft:error:",
        @"removeEdits": @"actionRemoveEdits:replaceWithGap:removeOperation:rootItem:error:",
        @"insertGapDirect": @"actionInsertGap:rootItem:error:",
        @"insertFreezeFrame": @"actionInsertFreezeFrameAtTime:rootItem:toItems:endTime:error:",
        @"nudgeAnchoredItems": @"actionNudgeAnchoredItems:rootItem:nudgeAmount:error:",
        @"nudgeSpineItems": @"actionNudgeSpineItems:rootItem:nudgeAmount:error:",
    };
    NSString *selectorName = selectors[action];
    if (!selectorName) return NO;
    SEL sel = NSSelectorFromString(selectorName);
    if (![sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    if (!root) return SpliceKit_directFailure(result, @"No active timeline root");

    BOOL split = [action isEqualToString:@"splitAtTime"];
    NSArray *items = [action isEqualToString:@"insertGapDirect"] ? nil : SpliceKit_directSelection(context);
    if (!items.count && !split && ![action isEqualToString:@"insertGapDirect"] && ![action isEqualToString:@"insertFreezeFrame"]) {
        return SpliceKit_directFailure(result, @"Select clips to edit");
    }
    NSError *error = nil;
    BOOL ok = NO;
    NSDictionary *success = @{@"action": action, @"status": @"ok"};
    if (split) {
        CMTime time = SpliceKit_directSeconds(params[@"time"]);
        if (!CMTIME_IS_NUMERIC(time) || time.value < 0) return SpliceKit_directFailure(result, @"time must be a non-negative number of seconds");
        if (!items.count) items = SpliceKit_itemsAtTime(root, time, 0).allObjects;
        if (!items.count) return SpliceKit_directFailure(result, @"No clips to split at that time");
        typedef BOOL (*SplitFn)(id, SEL, id, CMTime, id, NSError **);
        ok = ((SplitFn)objc_msgSend)(sequence, sel, items, time, root, &error);
    } else if ([action isEqualToString:@"trimDuration"]) {
        CMTime duration = SpliceKit_directSeconds(params[@"duration"]);
        BOOL delta;
        if (!SpliceKit_directFlag(params, @"isDelta", NO, &delta) || !CMTIME_IS_NUMERIC(duration) ||
            (!delta && duration.value <= 0)) return SpliceKit_directFailure(result, @"Provide a valid duration and a boolean isDelta");
        typedef BOOL (*TrimFn)(id, SEL, CMTime, id, BOOL, NSError **);
        ok = ((TrimFn)objc_msgSend)(sequence, sel, duration, items, delta, &error);
    } else if ([action isEqualToString:@"joinThroughEdits"]) {
        BOOL edges, left;
        if (!SpliceKit_directFlag(params, @"onEdges", YES, &edges) || !SpliceKit_directFlag(params, @"onLeft", YES, &left)) {
            return SpliceKit_directFailure(result, @"onEdges and onLeft must be booleans");
        }
        typedef BOOL (*JoinFn)(id, SEL, id, BOOL, BOOL, NSError **);
        ok = ((JoinFn)objc_msgSend)(sequence, sel, items, edges, left, &error);
    } else if ([action isEqualToString:@"removeEdits"]) {
        BOOL gap;
        if (!SpliceKit_directFlag(params, @"replaceWithGap", NO, &gap)) return SpliceKit_directFailure(result, @"replaceWithGap must be a boolean");
        typedef BOOL (*RemoveFn)(id, SEL, id, BOOL, int, id, NSError **);
        ok = ((RemoveFn)objc_msgSend)(sequence, sel, items, gap, 0, root, &error);
        success = @{@"action": action, @"replaceWithGap": @(gap), @"status": @"ok"};
    } else if ([action isEqualToString:@"insertGapDirect"] || [action isEqualToString:@"insertFreezeFrame"]) {
        CMTime time = params[@"time"] ? SpliceKit_directSeconds(params[@"time"]) : SpliceKit_directPlayhead(context);
        if (!CMTIME_IS_NUMERIC(time) || time.value < 0) return SpliceKit_directFailure(result, @"Provide a valid time or move the playhead to the insertion point");
        if ([action isEqualToString:@"insertGapDirect"]) {
            typedef BOOL (*GapFn)(id, SEL, CMTime, id, NSError **);
            ok = ((GapFn)objc_msgSend)(sequence, sel, time, root, &error);
        } else {
            CMTime end = kCMTimeInvalid;
            typedef BOOL (*FreezeFn)(id, SEL, CMTime, id, id, CMTime *, NSError **);
            ok = ((FreezeFn)objc_msgSend)(sequence, sel, time, root, items, &end, &error);
            ok = ok && CMTIME_IS_NUMERIC(end);
        }
    } else if ([action hasPrefix:@"nudge"]) {
        CMTime amount = SpliceKit_directSeconds(params[@"amount"] ?: params[@"nudgeAmount"]);
        if (!CMTIME_IS_NUMERIC(amount) || amount.value == 0) return SpliceKit_directFailure(result, @"amount must be a nonzero number of seconds");
        typedef BOOL (*NudgeFn)(id, SEL, id, id, CMTime, NSError **);
        ok = ((NudgeFn)objc_msgSend)(sequence, sel, items, root, amount, &error);
    } else {
        if (items.count != 1 || !SpliceKit_directObject(items.firstObject, @selector(container))) {
            return SpliceKit_directFailure(result, @"Select one clip to extend over the next clip");
        }
        ok = ((SpliceKitDirectItemAction)objc_msgSend)(sequence, sel, items.firstObject, &error);
    }
    *result = SpliceKit_directResult(ok, error, success);
    return YES;
}

BOOL SpliceKit_tryDirectClipAction(const SpliceKitDirectActionContext *context,
                                  NSDictionary *__strong *result) {
    NSString *action = context->action;
    id sequence = context->sequence;
    SEL sel;
    if ([action isEqualToString:@"breakApartClipItems"]) sel = @selector(actionBreakApartClipItems:error:);
    else if ([action isEqualToString:@"createCompoundClipDirect"]) sel = @selector(actionCreateCompoundClip:multiClip:spine:error:);
    else if ([action isEqualToString:@"liftAnchoredEdits"]) sel = @selector(actionLiftAnchoredEdits:rootItem:error:);
    else if ([action isEqualToString:@"renameDirect"]) return SpliceKit_directUnavailable(result, action, @selector(actionRename:actionName:error:));
    else if ([action isEqualToString:@"deleteItemsInArray"]) return SpliceKit_directUnavailable(result, action, @selector(actionDeleteItemsInArray:error:));
    else if ([action isEqualToString:@"moveClipsToTrash"]) return SpliceKit_directUnavailable(result, action, @selector(actionMoveClipsToTrash:mediaRefsToDelete:error:));
    else return NO;
    if (![sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    NSArray *items = SpliceKit_directSelection(context);
    if (!items.count) return SpliceKit_directFailure(result, @"Select clips to edit");

    NSError *error = nil;
    BOOL ok;
    NSDictionary *success = @{@"action": action, @"status": @"ok"};
    if ([action isEqualToString:@"liftAnchoredEdits"]) {
        if (!context->rootItem) return SpliceKit_directFailure(result, @"No active timeline root");
        ok = ((SpliceKitDirectTwoItemAction)objc_msgSend)(sequence, sel, items, context->rootItem, &error);
    } else {
        id editedItems = items;
        if ([action isEqualToString:@"createCompoundClipDirect"]) {
            BOOL multicam;
            if (!SpliceKit_directFlag(context->params, @"multicam", NO, &multicam)) return SpliceKit_directFailure(result, @"multicam must be a boolean");
            typedef BOOL (*CompoundFn)(id, SEL, id *, BOOL, BOOL, NSError **);
            ok = ((CompoundFn)objc_msgSend)(sequence, sel, &editedItems, multicam, NO, &error);
            success = @{@"action": action, @"multicam": @(multicam), @"status": @"ok"};
        } else {
            typedef BOOL (*BreakFn)(id, SEL, id *, NSError **);
            ok = ((BreakFn)objc_msgSend)(sequence, sel, &editedItems, &error);
        }
    }
    *result = SpliceKit_directResult(ok, error, success);
    return YES;
}

BOOL SpliceKit_tryDirectAuditionAction(const SpliceKitDirectActionContext *context,
                                      NSDictionary *__strong *result) {
    NSString *action = context->action;
    if ([action isEqualToString:@"addVariants"]) return SpliceKit_directUnavailable(result, action, @selector(actionAddVariants:error:));
    if ([action isEqualToString:@"removeVariants"]) return SpliceKit_directUnavailable(result, action, @selector(actionRemoveVariants:error:));
    if (![action isEqualToString:@"finalizeVariant"]) return NO;
    SEL sel = @selector(actionFinalizePickFromVariant:rootItem:error:);
    if (![context->sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    id audition = SpliceKit_directSelection(context).firstObject;
    if (!context->rootItem || !SpliceKit_directObject(audition, @selector(activeVariant))) return SpliceKit_directFailure(result, @"Select an audition with an active take");
    NSError *error = nil;
    typedef id (*FinalizeFn)(id, SEL, id, id, NSError **);
    id finalized = ((FinalizeFn)objc_msgSend)(context->sequence, sel, audition, context->rootItem, &error);
    *result = SpliceKit_directResult(finalized != nil, error, @{@"action": action, @"status": @"ok"});
    return YES;
}

BOOL SpliceKit_tryDirectLaneAction(const SpliceKitDirectActionContext *context,
                                  NSDictionary *__strong *result) {
    NSString *action = context->action;
    BOOL conflicts = [action isEqualToString:@"resolveLaneConflicts"];
    if (!conflicts && ![action isEqualToString:@"resolveLaneGaps"]) return NO;
    SEL sel = conflicts ? @selector(actionResolveLaneConflictsInContainer:excludedItems:error:)
                        : @selector(actionResolveLaneGapsInContainer:error:);
    if (![context->sequence respondsToSelector:sel]) return SpliceKit_directUnavailable(result, action, sel);
    if (!context->rootItem) return SpliceKit_directFailure(result, @"No active timeline root");
    NSError *error = nil;
    BOOL ok = conflicts ? ((SpliceKitDirectTwoItemAction)objc_msgSend)(context->sequence, sel, context->rootItem, nil, &error)
                        : ((SpliceKitDirectItemAction)objc_msgSend)(context->sequence, sel, context->rootItem, &error);
    *result = SpliceKit_directResult(ok, error, @{@"action": action, @"status": @"ok"});
    return YES;
}
