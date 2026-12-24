//
//  SpliceKitFreezeExtendHold.m
//  Extends media with hold frames when an alert interrupts transition creation.
//

#import "SpliceKitFreezeExtendInternal.h"

// Helper: get all clip info from the timeline for debugging
static void SpliceKit_logTimelineClips(id timelineModule, NSString *label) {
    if (!timelineModule) return;
    id sequence = [timelineModule respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timelineModule, @selector(sequence))
        : nil;
    if (!sequence) return;
    id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
        : nil;
    if (!primaryObj) return;
    NSArray *items = [primaryObj respondsToSelector:@selector(containedItems)]
        ? ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems))
        : nil;
    if (![items isKindOfClass:[NSArray class]]) return;

    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    BOOL canGetRange = [primaryObj respondsToSelector:erSel];
    NSMutableString *desc = [NSMutableString stringWithFormat:@"[FreezeExtend] %@ (%lu items):", label, (unsigned long)items.count];

    for (id item in items) {
        NSString *cls = NSStringFromClass([item class]) ?: @"?";
        if (canGetRange) {
            @try {
                SpliceKit_CMTimeRange range =
                    ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(primaryObj, erSel, item);
                double s = (range.start.timescale > 0) ? (double)range.start.value / (double)range.start.timescale : 0;
                double d = (range.duration.timescale > 0) ? (double)range.duration.value / (double)range.duration.timescale : 0;
                [desc appendFormat:@" [%@ %.4f+%.4f]", cls, s, d];
            } @catch (NSException *e) {
                [desc appendFormat:@" [%@ ERR]", cls];
            }
        } else {
            [desc appendFormat:@" [%@]", cls];
        }
    }
    SpliceKit_log(@"%@", desc);
}

// Helper: apply retimeHold to a clip to create hidden media handles.
// retimeHold: (Shift+H) adds a hold segment at the playhead
// position, extending the clip's total duration. We DON'T trim back — the
// hold extension gives FCP the extra media it needs for the transition.
static BOOL SpliceKit_applyHoldFrameExtension(id timelineModule, double clipStart,
                                               double clipEnd, double frame,
                                               BOOL holdAtStart, double holdDuration) {
    if (!timelineModule) return NO;
    double clipDur = clipEnd - clipStart;
    SpliceKit_log(@"[FreezeExtend] === applyHold === clip=%.4f-%.4f holdAtStart=%@",
        clipStart, clipEnd, holdAtStart ? @"YES" : @"NO");

    id seq = [timelineModule respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timelineModule, @selector(sequence)) : nil;
    id prim = (seq && [seq respondsToSelector:@selector(primaryObject)])
        ? ((id (*)(id, SEL))objc_msgSend)(seq, @selector(primaryObject)) : nil;
    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    id targetClip = nil;
    if (prim && [prim respondsToSelector:erSel] && [prim respondsToSelector:@selector(containedItems)]) {
        NSArray *items = ((id (*)(id, SEL))objc_msgSend)(prim, @selector(containedItems));
        Class transCls = objc_getClass("FFAnchoredTransition");
        if ([items isKindOfClass:[NSArray class]]) {
            for (id item in items) {
                if (transCls && [item isKindOfClass:transCls]) continue;
                @try {
                    SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(prim, erSel, item);
                    double s = (range.start.timescale > 0) ? (double)range.start.value/(double)range.start.timescale : -1;
                    if (fabs(s - clipStart) < frame * 2.0) { targetClip = item; break; }
                } @catch (NSException *ex) { continue; }
            }
        }
    }
    if (!targetClip) { SpliceKit_log(@"[FreezeExtend] applyHold: CLIP NOT FOUND"); return NO; }

    // Step 1: Apply retimeHold: to extend the clip.
    // For holdAtStart (right clip): select by seeking INTO the clip first,
    // then navigate to the edit point with nextEdit. This matches how FCP
    // handles Shift+H when the user clicks a clip then moves the playhead.
    // For !holdAtStart (left clip): seek to the last frame of the clip.
    if (holdAtStart) {
        // Select the right clip by seeking into its midpoint
        SpliceKit_transitionSeekToSeconds(timelineModule, clipStart + (clipDur * 0.5));
        SpliceKit_sendTimelineSimpleAction(timelineModule, @"selectClipAtPlayhead:");
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
        // Navigate playhead to the edit point (clip's start) via prevEdit
        SpliceKit_transitionSeekToSeconds(timelineModule, clipEnd);
        SpliceKit_sendTimelineSimpleAction(timelineModule, @"previousEdit:");
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
    } else {
        SpliceKit_transitionSeekToSeconds(timelineModule, clipEnd - frame);
        SpliceKit_transitionSelectItem(timelineModule, targetClip);
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    }
    double actualPos = SpliceKit_transitionCurrentTimeSeconds(timelineModule);
    SpliceKit_log(@"[FreezeExtend] applyHold: playhead=%.4f holdAtStart=%@", actualPos, holdAtStart ? @"YES" : @"NO");

    SEL holdSel = NSSelectorFromString(@"retimeHold:");
    if ([timelineModule respondsToSelector:holdSel])
        ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, holdSel, nil);

    BOOL holdWorked = NO;
    double newDur = 0;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while ([deadline timeIntervalSinceNow] > 0.0) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        if (prim && [prim respondsToSelector:erSel]) {
            @try {
                SpliceKit_CMTimeRange curRange = ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(prim, erSel, targetClip);
                newDur = (curRange.duration.timescale > 0) ? (double)curRange.duration.value / (double)curRange.duration.timescale : 0;
                if (newDur > clipDur + frame) { holdWorked = YES; break; }
            } @catch (NSException *ex) {}
        }
    }
    if (!holdWorked) { SpliceKit_log(@"[FreezeExtend] applyHold: hold failed"); return NO; }
    SpliceKit_log(@"[FreezeExtend] applyHold: hold confirmed dur=%.4f (was %.4f)", newDur, clipDur);

    // Step 2: Trim back to original size.
    // For !holdAtStart (left clip): hold is at the END. Trim END back.
    // For holdAtStart (right clip): hold is at the START. The clip extends
    //   to the right. DON'T trim — the hold on the left edge is what the
    //   transition needs. We'll trim the excess after the transition.
    if (holdAtStart) {
        SpliceKit_log(@"[FreezeExtend] applyHold: skipping trim for holdAtStart (hold is on left edge)");
        SpliceKit_logTimelineClips(timelineModule, @"applyHold:done");
        SpliceKit_sendTimelineSimpleAction(timelineModule, @"deselectAll:");
        return holdWorked;
    }

    // Trim END back for left clip
    // FCP uses when manually dragging the clip edge (trimCommand=1, trimFlags=2).
    double holdAmount = newDur - clipDur;
    SEL trimSel = NSSelectorFromString(
        @"operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:trimFlags:temporalResolutionMode:animationHint:error:");
    if (seq && [seq respondsToSelector:trimSel]) {
        NSMethodSignature *sig = [seq methodSignatureForSelector:trimSel];
        if (sig) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:seq];
            [inv setSelector:trimSel];

            // For end trim: startEdits=nil, endEdits=[clip], delta=negative
            // For start trim: startEdits=[clip], endEdits=nil, delta=positive
            id clipArray = @[targetClip];
            id nilVal = nil;
            int edgeType = 0;
            int trimCommand = 1;  // ripple
            int trimFlags = 2;
            int temporalRes = 0;
            id animHint = nil;
            void *errorPtr = NULL;

            // The hold always extends the END of the clip on the timeline.
            // Trim the END back by the hold amount (negative delta).
            SpliceKit_CMTime delta;
            delta.timescale = 60000;
            delta.flags = 1;
            delta.epoch = 0;
            delta.value = -(int64_t)llround(holdAmount * 60000.0);

            SpliceKit_log(@"[FreezeExtend] applyHold: trimming end by delta=%.4f via operationTrimEdit (with beginEditing)", -holdAmount);

            // Wrap in beginEditing/endEditing like the manual drag does
            if ([seq respondsToSelector:@selector(beginEditing)])
                ((void (*)(id, SEL))objc_msgSend)(seq, @selector(beginEditing));

            // operationTrimEdit: has 9 params (with trimFlags):
            [inv setArgument:&nilVal atIndex:2];      // startEdits = nil
            [inv setArgument:&clipArray atIndex:3];    // endEdits = [clip]
            [inv setArgument:&edgeType atIndex:4];     // edgeType = 0
            [inv setArgument:&delta atIndex:5];        // byDelta = -holdAmount
            [inv setArgument:&trimCommand atIndex:6];  // trimCommand = 1 (ripple)
            [inv setArgument:&trimFlags atIndex:7];    // trimFlags = 2
            [inv setArgument:&temporalRes atIndex:8];  // temporalResolutionMode = 0
            [inv setArgument:&animHint atIndex:9];     // animationHint = nil
            [inv setArgument:&errorPtr atIndex:10];    // error = NULL

            @try {
                [inv invoke];
                BOOL ok = NO;
                [inv getReturnValue:&ok];
                SpliceKit_log(@"[FreezeExtend] applyHold: operationTrimEdit result=%@", ok ? @"YES" : @"NO");
            } @catch (NSException *e) {
                SpliceKit_log(@"[FreezeExtend] applyHold: operationTrimEdit exception: %@", e.reason);
            }

            if ([seq respondsToSelector:@selector(endEditing)])
                ((void (*)(id, SEL))objc_msgSend)(seq, @selector(endEditing));

            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
        }
    }

    SpliceKit_logTimelineClips(timelineModule, @"applyHold:done");
    SpliceKit_sendTimelineSimpleAction(timelineModule, @"deselectAll:");
    return holdWorked;
}

// State for the async hold-frame-then-retry workflow
static double sFreezeExtendEditPointTime = 0.0;
static NSString *sFreezeExtendPendingEffectID = nil;
static BOOL sFreezeExtendAsyncPending = NO;

// Replacement for -[FFAnchoredSequence displayTransitionAvailableMediaAlertDialog:]
// Instead of showing the "not enough extra media" dialog, cancel the current
// transition attempt, schedule hold-frame extensions on the short clips, then
// retry the transition on the next run-loop iteration.
char SpliceKit_swizzled_displayTransitionAlert(id self, SEL _cmd, char *result) {
    // Freeze-extend auto-hold is disabled pending further development.
    // Pass through to FCP's original dialog.
    if (!sFreezeExtendPendingAutoAccept) {
        return ((char (*)(id, SEL, char *))sOrigDisplayTransitionAlert)(self, _cmd, result);
    }

    SpliceKit_log(@"[FreezeExtend] Intercepted 'not enough media' dialog");

    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) {
        return ((char (*)(id, SEL, char *))sOrigDisplayTransitionAlert)(self, _cmd, result);
    }

    double frame = SpliceKit_transitionFrameDurationSeconds(timeline);
    double defaultDur = SpliceKit_defaultTransitionDurationSeconds(timeline);
    double halfTransition = defaultDur / 2.0;

    // Use the captured target clip start as the edit point — the playhead may
    // be elsewhere (e.g. when a transition is dragged from the browser).
    // Fall back to currentSequenceTime if no capture is available.
    double editPointTime = (sFreezeExtendTargetClipStart > 0)
        ? sFreezeExtendTargetClipStart
        : SpliceKit_transitionCurrentTimeSeconds(timeline);

    // Scan ALL clips via the sequence (self) -> primaryObject and find the
    // two clips adjacent to the edit point.
    id primaryObj = [self respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(primaryObject))
        : nil;
    NSArray *items = nil;
    if (primaryObj && [primaryObj respondsToSelector:@selector(containedItems)])
        items = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));

    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    BOOL canGetRange = primaryObj && [primaryObj respondsToSelector:erSel];
    Class transCls = objc_getClass("FFAnchoredTransition");

    typedef struct { double start; double end; double dur; BOOL found; } ClipInfo;
    ClipInfo leftClip = {0, 0, 0, NO};
    ClipInfo rightClip = {0, 0, 0, NO};

    if (canGetRange && [items isKindOfClass:[NSArray class]]) {
        for (id item in items) {
            if (transCls && [item isKindOfClass:transCls]) continue;
            @try {
                SpliceKit_CMTimeRange range =
                    ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                        primaryObj, erSel, item);
                if (range.duration.timescale <= 0 || range.duration.value <= 0) continue;
                double s = (double)range.start.value / (double)range.start.timescale;
                double d = (double)range.duration.value / (double)range.duration.timescale;
                double e = s + d;
                // Left clip: ends at or near the edit point
                if (fabs(e - editPointTime) < frame * 2.0) {
                    leftClip = (ClipInfo){s, e, d, YES};
                }
                // Right clip: starts at or near the edit point
                if (fabs(s - editPointTime) < frame * 2.0) {
                    rightClip = (ClipInfo){s, e, d, YES};
                }
            } @catch (NSException *ex) { continue; }
        }
    }

    SpliceKit_log(@"[FreezeExtend] Edit point=%.4f left=%@ (%.4f-%.4f, dur=%.4f) right=%@ (%.4f-%.4f, dur=%.4f) halfTrans=%.4f",
        editPointTime,
        leftClip.found ? @"YES" : @"NO", leftClip.start, leftClip.end, leftClip.dur,
        rightClip.found ? @"YES" : @"NO", rightClip.start, rightClip.end, rightClip.dur,
        halfTransition);

    BOOL needsExtension = (rightClip.found && rightClip.dur < halfTransition) ||
                           (leftClip.found && leftClip.dur < halfTransition);

    if (!needsExtension || sFreezeExtendAsyncPending) {
        if (sFreezeExtendPendingAutoAccept) {
            // Hold frames were already applied — just auto-accept
            SpliceKit_log(@"[FreezeExtend] Auto-accepting after hold extension");
            if (result) *result = 1;
            return 1;
        }
        SpliceKit_log(@"[FreezeExtend] No clips need extension (or retry pending), showing original dialog");
        return ((char (*)(id, SEL, char *))sOrigDisplayTransitionAlert)(self, _cmd, result);
    }

    // Cancel the current transition attempt (result=0), then schedule
    // hold-frame extension + transition retry asynchronously.
    if (result) *result = 0;
    sFreezeExtendEditPointTime = editPointTime;
    sFreezeExtendAsyncPending = YES;

    // Capture clip info for the async block
    __block ClipInfo asyncLeft = leftClip;
    __block ClipInfo asyncRight = rightClip;
    __block double asyncFrame = frame;
    __block double asyncHalf = halfTransition;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @try {
            id tl = SpliceKit_getActiveTimelineModule();
            if (!tl) {
                SpliceKit_log(@"[FreezeExtend] Async: no timeline module");
                sFreezeExtendAsyncPending = NO;
                return;
            }

            SpliceKit_log(@"[FreezeExtend] Async: starting hold extension workflow");
            SpliceKit_logTimelineClips(tl, @"Async start");

            // Undo the failed/cancelled transition attempt
            SpliceKit_log(@"[FreezeExtend] Async: undoing cancelled transition");
            SpliceKit_sendTimelineSimpleAction(tl, @"undo");
            [[NSRunLoop currentRunLoop] runUntilDate:
                [NSDate dateWithTimeIntervalSinceNow:0.3]];
            SpliceKit_logTimelineClips(tl, @"After undo");

            // Extend LEFT clip first — the right clip extension shifts timeline
            // positions, making it hard to select the left clip afterward.
            if (asyncLeft.found && asyncLeft.dur < asyncHalf) {
                SpliceKit_log(@"[FreezeExtend] Async: extending left clip (%.4f-%.4f, dur=%.4fs)",
                    asyncLeft.start, asyncLeft.end, asyncLeft.dur);
                SpliceKit_applyHoldFrameExtension(tl, asyncLeft.start, asyncLeft.end, asyncFrame, NO, asyncHalf);
                SpliceKit_logTimelineClips(tl, @"After left hold");
            }

            // Extend right clip — after left extension, the right clip's start
            // has shifted. Re-scan to find its new position.
            if (asyncRight.found && asyncRight.dur < asyncHalf) {
                // Re-scan timeline to find the right clip's new position
                double newEditPoint = sFreezeExtendEditPointTime;
                id seq = [tl respondsToSelector:@selector(sequence)]
                    ? ((id (*)(id, SEL))objc_msgSend)(tl, @selector(sequence)) : nil;
                id prim = (seq && [seq respondsToSelector:@selector(primaryObject)])
                    ? ((id (*)(id, SEL))objc_msgSend)(seq, @selector(primaryObject)) : nil;
                if (prim && [prim respondsToSelector:@selector(containedItems)]) {
                    NSArray *curItems = ((id (*)(id, SEL))objc_msgSend)(prim, @selector(containedItems));
                    SEL erS = NSSelectorFromString(@"effectiveRangeOfObject:");
                    if ([curItems isKindOfClass:[NSArray class]] && [prim respondsToSelector:erS]) {
                        // Find the second non-transition clip (the right one)
                        Class tCls = objc_getClass("FFAnchoredTransition");
                        int clipIdx = 0;
                        for (id itm in curItems) {
                            if (tCls && [itm isKindOfClass:tCls]) continue;
                            clipIdx++;
                            if (clipIdx == 2) {
                                @try {
                                    SpliceKit_CMTimeRange r =
                                        ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(prim, erS, itm);
                                    if (r.duration.timescale > 0) {
                                        double s = (double)r.start.value / (double)r.start.timescale;
                                        double d = (double)r.duration.value / (double)r.duration.timescale;
                                        double e = s + d;
                                        newEditPoint = s;
                                        SpliceKit_log(@"[FreezeExtend] Async: right clip now at %.4f-%.4f (dur=%.4f)", s, e, d);
                                        asyncRight = (ClipInfo){s, e, d, YES};
                                    }
                                } @catch (NSException *ex) {}
                                break;
                            }
                        }
                    }
                }
                sFreezeExtendEditPointTime = newEditPoint;
                SpliceKit_log(@"[FreezeExtend] Async: extending right clip (%.4f-%.4f, dur=%.4fs)",
                    asyncRight.start, asyncRight.end, asyncRight.dur);
                SpliceKit_applyHoldFrameExtension(tl, asyncRight.start, asyncRight.end, asyncFrame, YES, asyncHalf);
                SpliceKit_logTimelineClips(tl, @"After right hold");
            }

            // Navigate to edit point and retry the transition
            double seekTarget = MAX(0, sFreezeExtendEditPointTime - asyncFrame);
            SpliceKit_log(@"[FreezeExtend] Async: seeking to %.4f then nextEdit", seekTarget);
            SpliceKit_transitionSeekToSeconds(tl, seekTarget);
            SpliceKit_sendTimelineSimpleAction(tl, @"nextEdit:");
            [[NSRunLoop currentRunLoop] runUntilDate:
                [NSDate dateWithTimeIntervalSinceNow:0.2]];

            double retryPos = SpliceKit_transitionCurrentTimeSeconds(tl);
            SpliceKit_log(@"[FreezeExtend] Async: retrying addTransition at playhead=%.4f", retryPos);
            SpliceKit_logTimelineClips(tl, @"Before retry");

            // Temporarily reduce the default transition duration to fit within
            // the available hold handles. The holds are ~2s but we want the
            // transition to only use what's needed — sized to 2x the shorter clip
            // so the transition overlaps holds, not real content.
            double minClipDur = MIN(asyncLeft.dur, asyncRight.dur);
            double fitDuration = 2.0 * minClipDur;
            float origDurSetting = [[NSUserDefaults standardUserDefaults]
                floatForKey:@"FFSequenceTransDefaultDuration"];
            [[NSUserDefaults standardUserDefaults]
                setFloat:(float)fitDuration
                forKey:@"FFSequenceTransDefaultDuration"];
            SpliceKit_log(@"[FreezeExtend] Async: set transition duration to %.4f (2 x %.4f)", fitDuration, minClipDur);

            // Auto-accept if the dialog still appears
            sFreezeExtendPendingAutoAccept = YES;

            SEL addSel = @selector(addTransition:);
            if ([tl respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(tl, addSel, nil);
            } else {
                [[NSApplication sharedApplication] sendAction:addSel to:nil from:nil];
            }
            sFreezeExtendPendingAutoAccept = NO;

            // Restore original transition duration
            if (origDurSetting > 0.0f) {
                [[NSUserDefaults standardUserDefaults]
                    setFloat:origDurSetting forKey:@"FFSequenceTransDefaultDuration"];
            } else {
                [[NSUserDefaults standardUserDefaults]
                    removeObjectForKey:@"FFSequenceTransDefaultDuration"];
            }

            SpliceKit_logTimelineClips(tl, @"After transition added");

            SpliceKit_sendTimelineSimpleAction(tl, @"deselectAll:");
            SpliceKit_logTimelineClips(tl, @"Final result");
        } @catch (NSException *e) {
            SpliceKit_log(@"[FreezeExtend] Async hold+retry exception: %@", e.reason);
        }
        sFreezeExtendAsyncPending = NO;
    });

    SpliceKit_log(@"[FreezeExtend] Cancelled transition, scheduled async hold+retry");
    return 1;
}
