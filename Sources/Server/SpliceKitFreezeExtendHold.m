//
//  SpliceKitFreezeExtendHold.m
//  Extends media with hold frames when the legacy transition alert is raised.
//

#import "SpliceKitFreezeExtendInternal.h"
#import "SpliceKitTimelineEdit.h"

static NSString *SpliceKit_applyHoldFrameExtension(id sequence, id clip, CMTime frame, CMTime holdDuration, BOOL atStart) {
    SEL hold = @selector(operationRetimeHoldPreset:holdComponentTime:duration:newHoldComponentTime:error:);
    SEL resolve = @selector(operationResolveLaneConflictsAfterRetimeExcludingObjects:error:);
    SEL trim = @selector(operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:trimFlags:temporalResolutionMode:animationHint:error:);
    if (![sequence respondsToSelector:hold] || ![sequence respondsToSelector:resolve] ||
        (!atStart && ![sequence respondsToSelector:trim])) {
        return @"This Final Cut Pro version cannot extend a clip with hold frames";
    }
    if (((id (*)(id, SEL))objc_msgSend)(clip, @selector(sequence)) != sequence ||
        ![clip respondsToSelector:@selector(clippedRange)] || ![clip respondsToSelector:@selector(duration)]) {
        return @"The clip changed before its hold frame could be applied";
    }

    CMTimeRange range = ((CMTimeRange (*)(id, SEL))STRET_MSG)(clip, @selector(clippedRange));
    CMTime previousDuration = ((CMTime (*)(id, SEL))STRET_MSG)(clip, @selector(duration));
    if (!CMTIME_IS_NUMERIC(range.start) || !CMTIME_IS_NUMERIC(range.duration) || range.duration.value <= 0 ||
        !CMTIME_IS_NUMERIC(previousDuration) || previousDuration.value <= 0) return @"Invalid clip range for a hold frame";
    CMTime componentTime = atStart ? range.start : CMTimeMaximum(range.start, CMTimeSubtract(CMTimeRangeGetEnd(range), frame));
    CMTime newComponentTime = kCMTimeInvalid;
    NSError *error = nil;
    NSArray *items = @[clip];
    typedef BOOL (*HoldFn)(id, SEL, id, CMTime, CMTime, CMTime *, NSError **);
    if (!((HoldFn)objc_msgSend)(sequence, hold, items, componentTime, holdDuration, &newComponentTime, &error)) {
        return error.localizedDescription ?: @"Could not extend the clip with a hold frame";
    }

    CMTime duration = ((CMTime (*)(id, SEL))STRET_MSG)(clip, @selector(duration));
    CMTime extension = CMTimeSubtract(duration, previousDuration);
    if (!CMTIME_IS_NUMERIC(extension) || extension.value <= 0) return @"The hold frame did not extend the clip";
    if (!atStart) {
        CMTime delta = CMTimeSubtract(kCMTimeZero, extension);
        typedef BOOL (*TrimFn)(id, SEL, id, id, int, CMTime, int, int, int, id, NSError **);
        if (!((TrimFn)objc_msgSend)(sequence, trim, nil, items, 0, delta, 1, 2, 0, nil, &error)) {
            return error.localizedDescription ?: @"Could not trim the hold frame";
        }
    }
    typedef BOOL (*ResolveFn)(id, SEL, id, NSError **);
    return ((ResolveFn)objc_msgSend)(sequence, resolve, items, &error) ? nil
        : error.localizedDescription ?: @"Could not resolve lanes after extending the clip";
}

static BOOL sHoldPending;

char SpliceKit_swizzled_displayTransitionAlert(id self, SEL cmd, char *result) {
    typedef char (*AlertFn)(id, SEL, char *);
    if (!SpliceKit_isFreezeExtendSequence(self)) {
        return ((AlertFn)sOrigDisplayTransitionAlert)(self, cmd, result);
    }

    id timeline = SpliceKit_getActiveTimelineModule();
    if (((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) != self) {
        return ((AlertFn)sOrigDisplayTransitionAlert)(self, cmd, result);
    }

    double frame = SpliceKit_transitionFrameDurationSeconds(timeline);
    double cut = isfinite(sFreezeExtendTargetClipStart) ? sFreezeExtendTargetClipStart
        : SpliceKit_transitionCurrentTimeSeconds(timeline);
    double halfDuration = SpliceKit_defaultTransitionDurationSeconds(timeline) / 2;
    id left = SpliceKit_transitionFindLeftClipNearTime(timeline, cut, frame);
    id right = SpliceKit_transitionFindRightClipNearTime(timeline, cut, frame);
    double ls = 0, le = 0, rs = 0, re = 0;
    BOOL hasLeft = SpliceKit_transitionGetItemBounds(left, &ls, &le);
    BOOL hasRight = SpliceKit_transitionGetItemBounds(right, &rs, &re);
    BOOL extendLeft = hasLeft && le - ls < halfDuration;
    BOOL extendRight = hasRight && re - rs < halfDuration;
    if (sHoldPending || (!extendLeft && !extendRight)) {
        sFreezeExtendForceOverlap = YES;
        if (result) *result = 1;
        return 1;
    }

    if (result) *result = 0;
    sHoldPending = YES;
    SpliceKit_executeOnMainThreadAsync(^{
        @try {
            if (!SpliceKit_isFreezeExtendSequence(self) || SpliceKit_getActiveTimelineModule() != timeline ||
                ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) != self || SpliceKit_openEditError(self)) return;
            NSString *failure = SpliceKit_performTimelineEdit(@"Extend Transition with Hold Frames", ^NSString *(id active, id sequence, id root) {
                if (active != timeline || sequence != self) return @"The transition's timeline is no longer active";
                CMTime frameTime = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(sequenceFrameDuration));
                if (!CMTIME_IS_NUMERIC(frameTime) || frameTime.value <= 0) return @"Could not read the project frame duration";
                CMTime duration = CMTimeMakeWithSeconds(MAX(2.0, halfDuration), frameTime.timescale);
                NSString *error = extendLeft ? SpliceKit_applyHoldFrameExtension(sequence, left, frameTime, duration, NO) : nil;
                if (!error && extendRight) error = SpliceKit_applyHoldFrameExtension(sequence, right, frameTime, duration, YES);
                return error;
            });
            if (failure) {
                SpliceKit_log(@"[FreezeExtend] %@", failure);
                return;
            }

            double newCut = cut;
            double rightEnd;
            if (hasRight) SpliceKit_transitionGetItemBounds(right, &newCut, &rightEnd);
            SpliceKit_transitionSeekToSeconds(timeline, MAX(0, newCut - frame));
            SpliceKit_sendTimelineSimpleAction(timeline, @"deselectAll:");
            SpliceKit_sendTimelineSimpleAction(timeline, @"nextEdit:");

            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            NSString *key = @"FFSequenceTransDefaultDuration";
            id saved = [defaults objectForKey:key];
            NSUInteger before = SpliceKit_transitionCount(timeline);
            @try {
                double shortest = MIN(hasLeft ? le - ls : DBL_MAX, hasRight ? re - rs : DBL_MAX);
                [defaults setFloat:(float)MAX(frame * 2, shortest * 2) forKey:key];
                sFreezeExtendForceOverlap = YES;
                SpliceKit_sendTimelineSimpleAction(timeline, @"addTransition:");
                sFreezeExtendDidApply = SpliceKit_transitionCount(timeline) > before;
            } @finally {
                if (saved) [defaults setObject:saved forKey:key];
                else [defaults removeObjectForKey:key];
            }
        } @finally {
            sHoldPending = NO;
        }
    });
    return 1;
}
