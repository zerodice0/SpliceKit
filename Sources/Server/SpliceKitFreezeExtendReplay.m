//
//  SpliceKitFreezeExtendReplay.m
//  Captures transition requests and schedules replay after a synthetic repair.
//

#import "SpliceKitFreezeExtendInternal.h"

static BOOL sFreezeExtendRepairInProgress = NO;
static id sFreezeExtendTargetRightClip = nil;
double sFreezeExtendTargetClipStart = 0.0;
double sFreezeExtendTargetClipEnd = 0.0;
static id sFreezeExtendActionSequence = nil;
static id sFreezeExtendActionSpineObjects = nil;
static BOOL sFreezeExtendActionBefore = NO;
static BOOL sFreezeExtendActionAfter = NO;
static id sFreezeExtendActionEffects = nil;
static id sFreezeExtendActionRootItem = nil;
static BOOL sFreezeExtendActionReportErrors = NO;
static id sFreezeExtendOperationSequence = nil;
static id sFreezeExtendOperationSpineObject = nil;
static id sFreezeExtendOperationObjects = nil;
static BOOL sFreezeExtendOperationBefore = NO;
static BOOL sFreezeExtendOperationAfter = NO;
static id sFreezeExtendOperationEffects = nil;
CMTime sFreezeExtendOperationDuration = {0};
static id sFreezeExtendOperationSpareTransition = nil;
static int sFreezeExtendOperationReportErrors = 0;
BOOL sFreezeExtendHasOperationReplay = NO;

void SpliceKit_transitionCaptureTargetFromObjects(id objects, id context, NSString *source) {
    if (sFreezeExtendRepairInProgress) return;

    NSArray *items = SpliceKit_transitionCandidateItems(objects);
    if (items.count == 0) return;

    Class transitionClass = objc_getClass("FFAnchoredTransition");
    id bestItem = nil;
    double bestStart = -DBL_MAX;
    NSMutableArray<NSString *> *summaries = [NSMutableArray array];

    for (id item in items) {
        if (!item) continue;

        NSString *className = NSStringFromClass([item class]) ?: @"<unknown>";
        double start = 0.0;
        double end = 0.0;
        BOOL hasBounds = SpliceKit_transitionGetItemBoundsInContext(context, item, &start, &end);
        [summaries addObject:hasBounds
            ? [NSString stringWithFormat:@"%@ %.4f-%.4f", className, start, end]
            : className];

        if (transitionClass && [item isKindOfClass:transitionClass]) continue;
        if (!hasBounds) continue;
        if (start > bestStart) {
            bestStart = start;
            bestItem = item;
        }
    }

    SpliceKit_log(@"[FreezeExtend] %@ candidates: %@", source ?: @"transition",
        [summaries componentsJoinedByString:@", "]);

    if (!bestItem) return;

    double start = 0.0;
    double end = 0.0;
    if (!SpliceKit_transitionGetItemBoundsInContext(context, bestItem, &start, &end)) return;

    id timeline = SpliceKit_getActiveTimelineModule();
    double frame = timeline ? SpliceKit_transitionFrameDurationSeconds(timeline) : (1.0 / 60.0);
    NSArray *timelineItems = SpliceKit_transitionContainedItems(timeline);
    id rightNeighbor = SpliceKit_transitionFindRightClipInItems(timelineItems, end + (frame * 0.25), frame);
    if (rightNeighbor && rightNeighbor != bestItem) {
        double neighborStart = 0.0;
        double neighborEnd = 0.0;
        if (SpliceKit_transitionGetItemBounds(rightNeighbor, &neighborStart, &neighborEnd) &&
            fabs(neighborStart - end) <= (frame * 4.0)) {
            bestItem = rightNeighbor;
            start = neighborStart;
            end = neighborEnd;
        }
    }

    sFreezeExtendTargetRightClip = bestItem;
    sFreezeExtendTargetClipStart = start;
    sFreezeExtendTargetClipEnd = end;
    SpliceKit_log(@"[FreezeExtend] Captured target from %@ start=%.4f end=%.4f class=%@",
        source ?: @"transition",
        start,
        end,
        NSStringFromClass([bestItem class]) ?: @"<unknown>");
}

void SpliceKit_captureTransitionReplayRequest(id sequence, id spineObjects,
                                                     BOOL before, BOOL after, id effects,
                                                     id rootItem, BOOL reportErrors,
                                                     NSString *source) {
    if (sFreezeExtendRepairInProgress) return;
    if (!sequence || !spineObjects) return;

    sFreezeExtendActionSequence = sequence;
    sFreezeExtendActionSpineObjects = spineObjects;
    sFreezeExtendActionBefore = before;
    sFreezeExtendActionAfter = after;
    sFreezeExtendActionEffects = effects;
    sFreezeExtendActionRootItem = rootItem;
    sFreezeExtendActionReportErrors = reportErrors;

    SpliceKit_log(
        @"[FreezeExtend] Captured transition request from %@ before=%@ after=%@ reportErrors=%@ effects=%@ root=%@",
        source ?: @"transition",
        before ? @"YES" : @"NO",
        after ? @"YES" : @"NO",
        reportErrors ? @"YES" : @"NO",
        NSStringFromClass([effects class]) ?: @"<nil>",
        NSStringFromClass([rootItem class]) ?: @"<nil>");
}

void SpliceKit_captureOperationTransitionReplayRequest(
    id sequence, id spineObject, id spineObjectsToAddTransition, BOOL before, BOOL after,
    id effects, CMTime transitionDuration, id spareTransition, int reportErrors,
    NSString *source) {
    if (sFreezeExtendRepairInProgress) return;
    if (!sequence || !spineObjectsToAddTransition) return;

    sFreezeExtendOperationSequence = sequence;
    sFreezeExtendOperationSpineObject = spineObject;
    sFreezeExtendOperationObjects = spineObjectsToAddTransition;
    sFreezeExtendOperationBefore = before;
    sFreezeExtendOperationAfter = after;
    sFreezeExtendOperationEffects = effects;
    sFreezeExtendOperationDuration = transitionDuration;
    sFreezeExtendOperationSpareTransition = spareTransition;
    sFreezeExtendOperationReportErrors = reportErrors;
    sFreezeExtendHasOperationReplay = YES;

    double durationSeconds = 0.0;
    if (transitionDuration.timescale > 0) {
        durationSeconds = (double)transitionDuration.value / (double)transitionDuration.timescale;
    }

    SpliceKit_log(
        @"[FreezeExtend] Captured operation replay from %@ before=%@ after=%@ reportErrors=%d duration=%.4f spare=%@",
        source ?: @"transition",
        before ? @"YES" : @"NO",
        after ? @"YES" : @"NO",
        reportErrors,
        durationSeconds,
        NSStringFromClass([spareTransition class]) ?: @"<nil>");
}

static void SpliceKit_clearCapturedTransitionRequest(void) {
    sFreezeExtendActionSequence = nil;
    sFreezeExtendActionSpineObjects = nil;
    sFreezeExtendActionEffects = nil;
    sFreezeExtendActionRootItem = nil;
    sFreezeExtendActionReportErrors = NO;
    sFreezeExtendActionBefore = NO;
    sFreezeExtendActionAfter = NO;
    sFreezeExtendOperationSequence = nil;
    sFreezeExtendOperationSpineObject = nil;
    sFreezeExtendOperationObjects = nil;
    sFreezeExtendOperationBefore = NO;
    sFreezeExtendOperationAfter = NO;
    sFreezeExtendOperationEffects = nil;
    sFreezeExtendOperationDuration = (CMTime){0};
    sFreezeExtendOperationSpareTransition = nil;
    sFreezeExtendOperationReportErrors = 0;
    sFreezeExtendHasOperationReplay = NO;
}

static id SpliceKit_transitionSequenceForTimeline(id timeline) {
    if (!timeline) return nil;
    SEL seqSel = @selector(sequence);
    return [timeline respondsToSelector:seqSel]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel)
        : nil;
}

static id SpliceKit_transitionWrapReplayItemLikePrototype(id prototype, id item) {
    if (!item) return nil;
    if (!prototype) return item;

    if ([prototype isKindOfClass:[NSArray class]]) {
        return @[item];
    }
    if ([prototype isKindOfClass:[NSSet class]]) {
        return [NSSet setWithObject:item];
    }
    if ([prototype isKindOfClass:[NSOrderedSet class]]) {
        return [NSOrderedSet orderedSetWithObject:item];
    }

    return item;
}

static id SpliceKit_transitionResolveLiveRightClipForReplay(id timeline) {
    if (!timeline) return nil;
    double frame = SpliceKit_transitionFrameDurationSeconds(timeline);
    if (!(sFreezeExtendTargetClipEnd > sFreezeExtendTargetClipStart)) return nil;
    return SpliceKit_transitionFindRightClipNearTime(timeline,
        sFreezeExtendTargetClipStart, frame);
}

BOOL SpliceKit_replayCapturedTransitionRequest(id timeline, NSString **outReason) {
    if (!sOrigActionAddTransitions || !sFreezeExtendActionSequence || !sFreezeExtendActionSpineObjects) {
        return SpliceKit_failFreezeExtendRepair(outReason,
            @"missing captured transition request for replay");
    }

    id sequence = SpliceKit_transitionSequenceForTimeline(timeline) ?: sFreezeExtendActionSequence;
    id liveRightClip = SpliceKit_transitionResolveLiveRightClipForReplay(timeline);
    id spineObjects = liveRightClip
        ? SpliceKit_transitionWrapReplayItemLikePrototype(
            sFreezeExtendActionSpineObjects, liveRightClip)
        : sFreezeExtendActionSpineObjects;
    id rootItem = sFreezeExtendActionRootItem;
    if (liveRightClip && (!rootItem || [rootItem isKindOfClass:[liveRightClip class]])) {
        rootItem = liveRightClip;
    }

    SEL actionSel = NSSelectorFromString(
        @"actionAddTransitionsToSpineObjects:before:after:effects:transitionOverlapType:transitionsCreated:rootItem:reportErrors:error:");
    if (![sequence respondsToSelector:actionSel]) {
        return SpliceKit_failFreezeExtendRepair(outReason,
            @"captured sequence no longer responds to actionAddTransitionsToSpineObjects");
    }

    SpliceKit_log(
        @"[FreezeExtend] Action replay using sequence=%@ spineObjects=%@ root=%@ liveRight=%@",
        NSStringFromClass([sequence class]) ?: @"<nil>",
        NSStringFromClass([spineObjects class]) ?: @"<nil>",
        NSStringFromClass([rootItem class]) ?: @"<nil>",
        NSStringFromClass([liveRightClip class]) ?: @"<nil>");

    id transitionsCreated = nil;
    __autoreleasing id error = nil;
    // The repair always targets the cut before the captured right-hand clip.
    // Do not mirror clip-level "both edges" requests here or FCP will build
    // transitions on both sides of the clip and recreate the original bug.
    BOOL ok = ((BOOL (*)(id, SEL, id, BOOL, BOOL, id, int, id *, id, BOOL, id *))
        sOrigActionAddTransitions)(sequence,
            actionSel,
            spineObjects,
            YES,
            NO,
            sFreezeExtendActionEffects,
            2,
            &transitionsCreated,
            rootItem,
            sFreezeExtendActionReportErrors,
            &error);

    if (!ok) {
        NSString *reason = nil;
        if ([error respondsToSelector:@selector(localizedDescription)]) {
            reason = [error localizedDescription];
        }
        if (!reason && error) {
            reason = [error description];
        }
        return SpliceKit_failFreezeExtendRepair(outReason,
            reason ?: @"captured transition replay returned failure");
    }

    return YES;
}

static BOOL SpliceKit_callCapturedOperationTransitionRequest(id sequence, SEL selector,
                                                             id spineObject, id objects,
                                                             id effects, CMTime duration,
                                                             id spareTransition,
                                                             int reportErrors,
                                                             int *askedRetry,
                                                             id *error) {
    id created = nil;
    return ((BOOL (*)(id, SEL, id, id, BOOL, BOOL, id *, id, CMTime, int, id, int, int *, id *))
        sOrigOperationAddTransitionsAskedRetry)(
            sequence,
            selector,
            spineObject,
            objects,
            sFreezeExtendOperationBefore,
            sFreezeExtendOperationAfter,
            &created,
            effects,
            duration,
            2,
            spareTransition,
            reportErrors,
            askedRetry,
            error);
}

BOOL SpliceKit_replayCapturedOperationTransitionRequest(id timeline, NSString **outReason) {
    if (!sOrigOperationAddTransitionsAskedRetry || !sFreezeExtendHasOperationReplay ||
        !sFreezeExtendOperationSequence || !sFreezeExtendOperationObjects) {
        return SpliceKit_failFreezeExtendRepair(outReason,
            @"missing captured operation transition request for replay");
    }

    id sequence = SpliceKit_transitionSequenceForTimeline(timeline) ?: sFreezeExtendOperationSequence;
    id liveRightClip = SpliceKit_transitionResolveLiveRightClipForReplay(timeline);
    id spineObject = sFreezeExtendOperationSpineObject;
    if (liveRightClip && (!spineObject || [spineObject isKindOfClass:[liveRightClip class]])) {
        spineObject = liveRightClip;
    }
    id objects = liveRightClip
        ? SpliceKit_transitionWrapReplayItemLikePrototype(
            sFreezeExtendOperationObjects, liveRightClip)
        : sFreezeExtendOperationObjects;

    SEL opAddRetrySel = NSSelectorFromString(
        @"operationAddTransitionsToObjectsOnSpineObject:spineObjectsToAddTransition:before:after:spineTransitionClipsCreated:effects:transitionDuration:transitionOverlapType:spareTransition:reportErrors:askedRetry:error:");
    if (![sequence respondsToSelector:opAddRetrySel]) {
        return SpliceKit_failFreezeExtendRepair(outReason,
            @"captured sequence no longer responds to operationAddTransitions...askedRetry");
    }

    SpliceKit_log(@"%@", [NSString stringWithFormat:
        @"[FreezeExtend] Operation replay using sequence=%@ spineObject=%@ objects=%@ liveRight=%@ spare=%@",
        NSStringFromClass([sequence class]) ?: @"<nil>",
        NSStringFromClass([spineObject class]) ?: @"<nil>",
        NSStringFromClass([objects class]) ?: @"<nil>",
        NSStringFromClass([liveRightClip class]) ?: @"<nil>",
        NSStringFromClass([sFreezeExtendOperationSpareTransition class]) ?: @"<nil>"]);

    int askedRetry = 0;
    __autoreleasing id error = nil;
    BOOL ok = SpliceKit_callCapturedOperationTransitionRequest(
        sequence, opAddRetrySel, spineObject, objects, sFreezeExtendOperationEffects,
        sFreezeExtendOperationDuration, sFreezeExtendOperationSpareTransition,
        sFreezeExtendOperationReportErrors, &askedRetry, &error);
    if (!ok && sFreezeExtendOperationSpareTransition) {
        SpliceKit_log(@"[FreezeExtend] Operation replay failed with captured spareTransition; retrying with nil spareTransition");
        askedRetry = 0;
        error = nil;
        ok = SpliceKit_callCapturedOperationTransitionRequest(
            sequence, opAddRetrySel, spineObject, objects, sFreezeExtendOperationEffects,
            sFreezeExtendOperationDuration, nil,
            sFreezeExtendOperationReportErrors, &askedRetry, &error);
    }

    if (!ok) {
        NSString *reason = nil;
        if ([error respondsToSelector:@selector(localizedDescription)]) {
            reason = [error localizedDescription];
        }
        if (!reason && error) {
            reason = [error description];
        }
        if (!reason && askedRetry != 0) {
            reason = [NSString stringWithFormat:
                @"captured operation replay returned failure with askedRetry=%d", askedRetry];
        }
        return SpliceKit_failFreezeExtendRepair(outReason,
            reason ?: @"captured operation transition replay returned failure");
    }

    return YES;
}

static void SpliceKit_scheduleFreezeExtendRepairAttempt(NSInteger attemptNumber) {
    double delaySeconds = 0.25 * MAX((NSInteger)1, attemptNumber);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySeconds * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            NSString *reason = nil;
            BOOL ok = SpliceKit_attemptFreezeExtendRepairRightSide(&reason);
            if (ok) {
                sFreezeExtendDidApply = YES;
                SpliceKit_log(@"%@", [NSString stringWithFormat:
                    @"[FreezeExtend] Synthetic repair completed on attempt %ld",
                    (long)attemptNumber]);
                SpliceKit_clearCapturedTransitionRequest();
                sFreezeExtendTargetRightClip = nil;
                sFreezeExtendTargetClipStart = 0.0;
                sFreezeExtendTargetClipEnd = 0.0;
                SpliceKit_clearFreezeExtendTransientState();
                sFreezeExtendRepairInProgress = NO;
                return;
            }

            sFreezeExtendDidApply = NO;
            SpliceKit_log(@"%@", [NSString stringWithFormat:
                @"[FreezeExtend] Synthetic repair failed on attempt %ld: %@",
                (long)attemptNumber, reason ?: @"unknown reason"]);
            SpliceKit_clearCapturedTransitionRequest();
            sFreezeExtendTargetRightClip = nil;
            sFreezeExtendTargetClipStart = 0.0;
            sFreezeExtendTargetClipEnd = 0.0;
            SpliceKit_clearFreezeExtendTransientState();
            sFreezeExtendRepairInProgress = NO;
        });
}

static void SpliceKit_scheduleFreezeExtendRepair(void) {
    if (sFreezeExtendRepairInProgress) return;

    sFreezeExtendRepairInProgress = YES;
    sFreezeExtendDidApply = NO;
    SpliceKit_scheduleFreezeExtendRepairAttempt(1);
}
