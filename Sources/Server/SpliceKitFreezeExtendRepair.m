//
//  SpliceKitFreezeExtendRepair.m
//  Repairs short media handles and waits for transition insertion.
//

#import "SpliceKitFreezeExtendInternal.h"

BOOL SpliceKit_waitForTransitionInsertion(id timeline, NSUInteger previousCount,
                                                 NSTimeInterval timeoutSeconds) {
    if (!timeline) return NO;

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(timeoutSeconds, 0.0)];
    while ([deadline timeIntervalSinceNow] > 0.0) {
        if (SpliceKit_transitionCount(timeline) > previousCount) {
            return YES;
        }

        [[NSRunLoop currentRunLoop] runUntilDate:
            [NSDate dateWithTimeIntervalSinceNow:0.02]];
    }

    return SpliceKit_transitionCount(timeline) > previousCount;
}

static BOOL SpliceKit_waitForTransitionNearTime(id timeline, NSUInteger previousCount,
                                                double timeSeconds, double tolerance,
                                                NSTimeInterval timeoutSeconds) {
    if (!timeline) return NO;

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(timeoutSeconds, 0.0)];
    while ([deadline timeIntervalSinceNow] > 0.0) {
        BOOL inserted = SpliceKit_transitionCount(timeline) > previousCount;
        BOOL placed = SpliceKit_transitionExistsNearTime(timeline, timeSeconds, tolerance);
        if (inserted && placed) return YES;

        [[NSRunLoop currentRunLoop] runUntilDate:
            [NSDate dateWithTimeIntervalSinceNow:0.02]];
    }

    return SpliceKit_transitionCount(timeline) > previousCount &&
        SpliceKit_transitionExistsNearTime(timeline, timeSeconds, tolerance);
}

double SpliceKit_defaultTransitionDurationSeconds(id timeline) {
    double seconds = 1.0;
    SEL seqSel = @selector(sequence);
    if (![timeline respondsToSelector:seqSel]) return seconds;

    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
    if (!sequence) return seconds;

    SEL durSel = NSSelectorFromString(@"defaultTransitionDurationForVideo");
    if (![sequence respondsToSelector:durSel]) return seconds;

    SpliceKit_CMTime duration = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, durSel);
    if (duration.timescale > 0 && duration.value > 0) {
        seconds = (double)duration.value / (double)duration.timescale;
    }
    return MAX(seconds, 0.1);
}

BOOL SpliceKit_failFreezeExtendRepair(NSString **outReason, NSString *reason) {
    NSString *message = reason ?: @"unknown reason";
    if (outReason) *outReason = message;
    SpliceKit_log(@"%@", [NSString stringWithFormat:
        @"[FreezeExtend] Synthetic repair step failed: %@", message]);
    return NO;
}

static void SpliceKit_undoTimelineSteps(id timeline, NSUInteger steps) {
    for (NSUInteger idx = 0; idx < steps; idx++) {
        SpliceKit_sendTimelineSimpleAction(timeline, @"undo");
    }
}

BOOL SpliceKit_attemptFreezeExtendRepairRightSide(NSString **outReason) {
    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) {
        return SpliceKit_failFreezeExtendRepair(outReason, @"no active timeline module");
    }

    double frame = SpliceKit_transitionFrameDurationSeconds(timeline);
    double targetStart = sFreezeExtendTargetClipStart;
    double targetEnd = sFreezeExtendTargetClipEnd;
    if (!(targetEnd > targetStart)) {
        return SpliceKit_failFreezeExtendRepair(outReason,
            @"missing captured target clip bounds");
    }

    double rightStart = 0.0;
    double rightEnd = 0.0;
    id rightClip = nil;
    BOOL hasTransition = NO;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.8];
    while ([deadline timeIntervalSinceNow] > 0.0) {
        hasTransition = SpliceKit_transitionExistsNearTime(timeline, targetStart, frame * 4.0);
        rightClip = SpliceKit_transitionFindRightClipNearTime(timeline, targetStart, frame);
        if (rightClip && SpliceKit_transitionGetItemBounds(rightClip, &rightStart, &rightEnd)) {
            if (hasTransition) break;
        }
        [[NSRunLoop currentRunLoop] runUntilDate:
            [NSDate dateWithTimeIntervalSinceNow:0.02]];
    }

    // Compute a reduced transition duration that fits the shortest adjacent clip.
    // This mirrors the logic in SpliceKit_handleTransitionsApply but uses the
    // captured target bounds (which may have shifted after the first attempt).
    double targetDuration = targetEnd - targetStart;
    double defaultDur = SpliceKit_defaultTransitionDurationSeconds(timeline);
    id leftClipForDur = SpliceKit_transitionFindLeftClipNearTime(timeline, targetStart, frame);
    double leftDurForRepair = DBL_MAX;
    if (leftClipForDur) {
        double ls = 0, le = 0;
        if (SpliceKit_transitionGetItemBounds(leftClipForDur, &ls, &le))
            leftDurForRepair = le - ls;
    }
    double minClipDur = MIN(leftDurForRepair, targetDuration);
    double maxFeasible = MAX(2.0 * minClipDur, frame * 2.0);
    BOOL repairReducedDuration = NO;
    float repairOrigDurSetting = 0.0f;
    CMTime repairOrigOpDuration = sFreezeExtendOperationDuration;

    if (maxFeasible < defaultDur) {
        repairOrigDurSetting = [[NSUserDefaults standardUserDefaults]
            floatForKey:@"FFSequenceTransDefaultDuration"];
        [[NSUserDefaults standardUserDefaults]
            setFloat:(float)maxFeasible
            forKey:@"FFSequenceTransDefaultDuration"];
        repairReducedDuration = YES;
        // Also reduce the captured operation duration for direct replay
        if (sFreezeExtendHasOperationReplay && sFreezeExtendOperationDuration.timescale > 0) {
            double opDurSec = (double)sFreezeExtendOperationDuration.value /
                              (double)sFreezeExtendOperationDuration.timescale;
            if (maxFeasible < opDurSec) {
                sFreezeExtendOperationDuration = CMTimeMakeWithSeconds(
                    maxFeasible, sFreezeExtendOperationDuration.timescale);
            }
        }
        sForceOverlap = YES;
        SpliceKit_log(@"%@", [NSString stringWithFormat:
            @"[FreezeExtend] Repair: reduced duration from %.4f to %.4f "
            @"(left=%.4f target=%.4f minClip=%.4f)",
            defaultDur, maxFeasible, leftDurForRepair, targetDuration, minClipDur]);
    }

    if (!hasTransition) {
        NSUInteger transitionsBefore = SpliceKit_transitionCount(timeline);
        NSString *opReplayReason = nil;
        SpliceKit_log(@"[FreezeExtend] No transition after alert; replaying captured operation with forced overlap");
        BOOL opReplayed = SpliceKit_replayCapturedOperationTransitionRequest(timeline, &opReplayReason);
        if (opReplayed) {
            hasTransition = SpliceKit_waitForTransitionNearTime(
                timeline, transitionsBefore, targetStart, frame * 4.0, 0.8);
            if (hasTransition) {
                rightClip = SpliceKit_transitionFindRightClipNearTime(timeline, targetStart, frame);
                if (rightClip) {
                    SpliceKit_transitionGetItemBounds(rightClip, &rightStart, &rightEnd);
                }
            } else {
                SpliceKit_log(@"[FreezeExtend] Captured operation replay returned success but no transition appeared");
            }
        } else {
            SpliceKit_log(@"%@", [NSString stringWithFormat:
                @"[FreezeExtend] Captured operation replay failed: %@",
                opReplayReason ?: @"unknown reason"]);
        }
    }

    if (!hasTransition) {
        NSUInteger transitionsBefore = SpliceKit_transitionCount(timeline);
        NSString *replayReason = nil;
        SpliceKit_log(@"[FreezeExtend] No transition after alert; replaying captured request with forced overlap");
        BOOL replayed = SpliceKit_replayCapturedTransitionRequest(timeline, &replayReason);
        if (replayed) {
            hasTransition = SpliceKit_waitForTransitionNearTime(
                timeline, transitionsBefore, targetStart, frame * 4.0, 0.8);
            if (hasTransition) {
                rightClip = SpliceKit_transitionFindRightClipNearTime(timeline, targetStart, frame);
                if (rightClip) {
                    SpliceKit_transitionGetItemBounds(rightClip, &rightStart, &rightEnd);
                }
            } else {
                SpliceKit_log(@"[FreezeExtend] Captured replay returned success but no transition appeared");
            }
        } else {
            SpliceKit_log(@"%@", [NSString stringWithFormat:
                @"[FreezeExtend] Captured replay failed: %@",
                replayReason ?: @"unknown reason"]);
        }
    }

    if (!hasTransition) {
        SpliceKit_log(@"[FreezeExtend] No transition after alert; retrying addTransition once during repair");
        // `nextEdit:` advances strictly forward, so seeking to the exact cut can
        // skip past the intended edit and land on a newly created trailing split.
        double retrySeek = MAX(0.0, targetStart - (frame * 0.5));
        SpliceKit_transitionSeekToSeconds(timeline, retrySeek);
        SpliceKit_sendTimelineSimpleAction(timeline, @"nextEdit:");
        sFreezeExtendPendingAutoAccept = YES;
        SEL addSel = @selector(addTransition:);
        if ([timeline respondsToSelector:addSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, addSel, nil);
        } else {
            [[NSApplication sharedApplication] sendAction:addSel to:nil from:nil];
        }

        deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
        while ([deadline timeIntervalSinceNow] > 0.0) {
            hasTransition = SpliceKit_transitionExistsNearTime(timeline, targetStart, frame * 4.0);
            rightClip = SpliceKit_transitionFindRightClipNearTime(timeline, targetStart, frame);
            if (rightClip && SpliceKit_transitionGetItemBounds(rightClip, &rightStart, &rightEnd)) {
                if (hasTransition) break;
            }
            [[NSRunLoop currentRunLoop] runUntilDate:
                [NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        sFreezeExtendPendingAutoAccept = NO;
    }

    // All remaining return paths go through repair_cleanup to restore the
    // reduced transition duration and captured operation state.
    BOOL repairResult = NO;
    NSString *repairFailReason = nil;

    if (!hasTransition) {
        repairFailReason = @"transition did not appear after alert or repair retry";
        goto repair_cleanup;
    }
    if (!rightClip || rightEnd <= rightStart) {
        repairFailReason = @"failed to resolve right clip after transition insertion";
        goto repair_cleanup;
    }

    if (rightEnd <= targetEnd + (frame * 4.0)) {
        SpliceKit_log(@"%@", [NSString stringWithFormat:
            @"[FreezeExtend] Right clip already within captured bounds start=%.4f end=%.4f targetEnd=%.4f",
            rightStart, rightEnd, targetEnd]);
        repairResult = YES;
        goto repair_cleanup;
    }

    {
        id leftClip = SpliceKit_transitionFindLeftClipNearTime(timeline, targetStart, frame);
        if (!leftClip) {
            repairFailReason = @"failed to resolve left clip for corrective trim";
            goto repair_cleanup;
        }

        double leftStart = 0.0;
        double leftEnd = 0.0;
        SpliceKit_transitionGetItemBounds(leftClip, &leftStart, &leftEnd);
        SpliceKit_log(@"%@", [NSString stringWithFormat:
            @"[FreezeExtend] Corrective trim left=%.4f-%.4f right=%.4f-%.4f targetCut=%.4f targetEnd=%.4f",
            leftStart, leftEnd, rightStart, rightEnd, targetStart, targetEnd]);

        if (!SpliceKit_transitionSelectItem(timeline, leftClip)) {
            repairFailReason = @"failed to select left clip for corrective trim";
            goto repair_cleanup;
        }
        if (!SpliceKit_transitionSeekToSeconds(timeline, targetStart)) {
            repairFailReason = @"failed to seek to captured cut time";
            goto repair_cleanup;
        }
        if (!SpliceKit_sendTimelineSimpleAction(timeline, @"trimEnd:")) {
            repairFailReason = @"timeline missing trimEnd: for corrective trim";
            goto repair_cleanup;
        }

        id correctedRightClip = SpliceKit_transitionFindRightClipNearTime(timeline, targetStart, frame);
        double correctedRightStart = 0.0;
        double correctedRightEnd = 0.0;
        if (!correctedRightClip ||
            !SpliceKit_transitionGetItemBounds(correctedRightClip,
                &correctedRightStart, &correctedRightEnd)) {
            repairFailReason = @"failed to resolve right clip after corrective trim";
            goto repair_cleanup;
        }
        if (fabs(correctedRightEnd - targetEnd) > (frame * 4.0)) {
            repairFailReason = [NSString stringWithFormat:
                @"corrective trim left right clip end at %.4f instead of %.4f",
                correctedRightEnd, targetEnd];
            goto repair_cleanup;
        }

        SpliceKit_log(@"%@", [NSString stringWithFormat:
            @"[FreezeExtend] Corrective trim completed right=%.4f-%.4f",
            correctedRightStart, correctedRightEnd]);
        SpliceKit_sendTimelineSimpleAction(timeline, @"deselectAll:");
        repairResult = YES;
    }

repair_cleanup:
    // Restore reduced transition duration
    if (repairReducedDuration) {
        if (repairOrigDurSetting > 0.0f) {
            [[NSUserDefaults standardUserDefaults]
                setFloat:repairOrigDurSetting
                forKey:@"FFSequenceTransDefaultDuration"];
        } else {
            [[NSUserDefaults standardUserDefaults]
                removeObjectForKey:@"FFSequenceTransDefaultDuration"];
        }
        sFreezeExtendOperationDuration = repairOrigOpDuration;
    }

    if (!repairResult && repairFailReason) {
        return SpliceKit_failFreezeExtendRepair(outReason, repairFailReason);
    }
    return repairResult;
}
