//
//  SpliceKitTimelineEditsBlade.m
//  Blades timeline clips at requested times.
//

#import "SpliceKitServerInternal.h"
#import "../SpliceKitTimelineRefresh.h"

static id SpliceKit_editTimelineView(id timeline) {
    return [timeline respondsToSelector:@selector(timelineView)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(timelineView)) : nil;
}

BOOL SpliceKit_editTimelineIsPaused(id timeline) {
    id view = SpliceKit_editTimelineView(timeline);
    return [view respondsToSelector:@selector(playing)] &&
        !((BOOL (*)(id, SEL))objc_msgSend)(view, @selector(playing));
}

enum { SpliceKitBladeIncludeConnectedItems = 3 };

static BOOL SpliceKit_newBladeBoundary(id root, CMTime probe, CMTime from, CMTime through, NSSet *before) {
    if (!before) return NO;
    NSSet *after = SpliceKit_itemsAtTime(root, probe, SpliceKitBladeIncludeConnectedItems);
    SEL rangeSel = @selector(clippedRangeInContainerSpace:);
    for (id item in after) {
        if ([before containsObject:item] || ![item respondsToSelector:rangeSel]) continue;
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(item, rangeSel, root);
        if (CMTIME_IS_NUMERIC(range.start) && CMTimeCompare(range.start, from) >= 0 &&
            CMTimeCompare(range.start, through) <= 0) return YES;
    }
    return NO;
}

static BOOL SpliceKit_bladeContextIsActive(id timeline, id sequence, id root) {
    return SpliceKit_getActiveTimelineModule() == timeline &&
        ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) == sequence &&
        ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) == root;
}

static BOOL SpliceKit_bladeThroughTimeline(id timeline, id sequence, id root, CMTime target, CMTime frame,
                                          NSTimeInterval deadline, BOOL *budgetReached, NSString **error) {
    NSProcessInfo *clock = NSProcessInfo.processInfo;
    BOOL ready = SpliceKit_setEditPlayhead(timeline, target) &&
        SpliceKit_waitForEditPlayhead(timeline, target, MIN(0.03, deadline - clock.systemUptime));
    if (clock.systemUptime >= deadline) {
        *budgetReached = YES;
        return NO;
    }
    if (!ready) {
        if (error) *error = @"Playhead did not reach cut time";
        return NO;
    }

    if (!SpliceKit_bladeContextIsActive(timeline, sequence, root)) {
        if (error) *error = @"The active timeline changed before the cut";
        return NO;
    }
    NSString *openEdit = SpliceKit_openEditError(sequence);
    if (openEdit) {
        if (error) *error = openEdit;
        return NO;
    }

    CMTime probe = target;
    CMTime skim = SpliceKit_readEditTime(timeline, @selector(skimmingTime));
    if (CMTIME_IS_NUMERIC(skim) && SpliceKit_editTimelineIsPaused(timeline)) probe = skim;
    CMTime previous = CMTimeSubtract(probe, frame);
    CMTime next = CMTimeAdd(probe, frame);
    NSSet *before = SpliceKit_itemsAtTime(root, probe, SpliceKitBladeIncludeConnectedItems);
    NSSet *beforeNext = SpliceKit_itemsAtTime(root, next, SpliceKitBladeIncludeConnectedItems);
    if (clock.systemUptime >= deadline) {
        *budgetReached = YES;
        return NO;
    }
    NSDictionary *response = SpliceKit_handleTimelineAction(@{@"action": @"blade"});
    if (!response || response[@"error"]) {
        if (error) *error = response[@"error"] ?: @"Blade action failed";
        return NO;
    }

    // A responder accepting the action is not evidence of a cut. Compare
    // identities both at the requested time and one frame later in case FCP
    // conformed an unaligned request before splitting.
    BOOL changed = SpliceKit_spinUntil(0.03, ^BOOL{
        return SpliceKit_newBladeBoundary(root, probe, previous, next, before) ||
            SpliceKit_newBladeBoundary(root, next, previous, next, beforeNext);
    });
    if (!changed && error) *error = @"No new edit point at cut time";
    return changed;
}

static BOOL SpliceKit_canDirectBlade(id timeline) {
    if (!SpliceKit_editTimelineIsPaused(timeline) ||
        ![timeline respondsToSelector:@selector(isToolSkimming)] ||
        ![timeline respondsToSelector:@selector(selectedItems:)] ||
        ![timeline respondsToSelector:@selector(selectedRangesOfMedia)] ||
        ((BOOL (*)(id, SEL))objc_msgSend)(timeline, @selector(isToolSkimming)) ||
        [((id (*)(id, SEL, BOOL))objc_msgSend)(timeline, @selector(selectedItems:), NO) count] != 0 ||
        [((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedRangesOfMedia)) count] != 0)
        return NO;

    // Blade cuts at skimmingTime while paused; direct cuts are only
    // equivalent when that still follows the playhead.
    CMTime skim = SpliceKit_readEditTime(timeline, @selector(skimmingTime));
    CMTime playhead = SpliceKit_readEditTime(timeline, @selector(playheadTime));
    return CMTIME_IS_NUMERIC(skim) && CMTIME_IS_NUMERIC(playhead) && CMTimeCompare(skim, playhead) == 0;
}

static id SpliceKit_directBladeItem(id timeline, id root, CMTime target) {
    // Match Flexo's candidate query for Blade without a selection. When it
    // finds multiple candidates, leave the playhead-dependent routing to FCP.
    static NSSet *types;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        types = [NSSet setWithArray:@[@"clip", @"angle", @"transition", @"stack",
                                     @"component", @"audioComponent", @"collection"]];
    });
    SEL itemsSel = @selector(itemsAtTime:ofItemTypes:iterationFlags:);
    SEL audioSel = @selector(itemIsAudioComponent:);
    if (![root respondsToSelector:itemsSel] || ![root respondsToSelector:@selector(isMultiAngle)] ||
        ((BOOL (*)(id, SEL))objc_msgSend)(root, @selector(isMultiAngle)) ||
        ![timeline respondsToSelector:audioSel]) return nil;

    NSSet *items = ((id (*)(id, SEL, CMTime, id, int))objc_msgSend)(root, itemsSel, target, types, 12);
    if (items.count != 1) return nil;
    id item = items.anyObject;
    SEL rangeSel = @selector(clippedRangeInContainerSpace:);
    if (![item respondsToSelector:@selector(container)] ||
        ![item respondsToSelector:@selector(isTransition)] ||
        ![item respondsToSelector:rangeSel] ||
        ((id (*)(id, SEL))objc_msgSend)(item, @selector(container)) != root ||
        ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isTransition)) ||
        ((BOOL (*)(id, SEL, id))objc_msgSend)(timeline, audioSel, item)) return nil;
    CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(item, rangeSel, root);
    return CMTimeRangeContainsTime(range, target) ? item : nil;
}

NSDictionary *SpliceKit_handleBladeAtTimes(NSDictionary *params) {
    NSArray *times = params[@"times"];
    if (![times isKindOfClass:[NSArray class]]) {
        return @{@"error": @"times array required (list of seconds, e.g. [3.0, 6.0, 9.0])"};
    }
    const NSUInteger cutLimit = 2000;
    const NSTimeInterval budget = 17.5;
    NSString *budgetStop = [NSString stringWithFormat:@"Blade at Times stopped after %.1f seconds", budget];
    if (times.count > cutLimit) return @{@"error": @"Blade at Times accepts at most 2000 cut times"};
    for (id number in times) {
        if (![number isKindOfClass:[NSNumber class]] || !isfinite([number doubleValue])) {
            return @{@"error": @"times must contain finite numbers"};
        }
    }
    if (times.count == 0) {
        return @{@"status": @"ok", @"count": @0, @"applied": @0, @"cuts": @[], @"undoSteps": @0};
    }

    // Sort times ascending so we blade left-to-right (avoids offset issues)
    NSArray *sortedTimes = [times sortedArrayUsingSelector:@selector(compare:)];

    NSProcessInfo *clock = NSProcessInfo.processInfo;
    NSTimeInterval deadline = clock.systemUptime + budget;
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            id root = [timeline respondsToSelector:@selector(rootItem)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
            if (!sequence || !root) { result = @{@"error": @"No active timeline sequence"}; return; }
            NSString *openEdit = SpliceKit_openEditError(sequence);
            if (openEdit) { result = @{@"error": openEdit}; return; }
            SEL rangeSel = @selector(clippedRange);
            if (![sequence respondsToSelector:rangeSel]) {
                result = @{@"error": @"Cannot read timeline bounds"};
                return;
            }
            CMTimeRange bounds = ((CMTimeRange (*)(id, SEL))STRET_MSG)(sequence, rangeSel);
            CMTime end = CMTimeRangeGetEnd(bounds);
            CMTime frame = SpliceKit_readEditTime(sequence, @selector(frameDuration));
            if (!CMTIME_IS_NUMERIC(frame) || frame.value <= 0) frame = CMTimeMake(1, 24);
            int32_t scale = frame.timescale;

            SEL beginSel = @selector(actionBeginEditing);
            SEL endSel = @selector(actionEndEditing:error:);
            SEL splitSel = @selector(actionSplitItems:atTime:forContainer:error:);
            SEL canSplitSel = @selector(actionCanSplitItems:atTime:forContainer:);
            SEL undoHandlerSel = @selector(undoHandler);
            id undoHandler = [sequence respondsToSelector:undoHandlerSel]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, undoHandlerSel) : nil;
            NSUndoManager *undo = [undoHandler respondsToSelector:@selector(undoManager)]
                ? ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager)) : nil;
            BOOL supportsDirectBlade = undo.isUndoRegistrationEnabled &&
                [root respondsToSelector:@selector(containedItems)] &&
                [sequence respondsToSelector:beginSel] && [sequence respondsToSelector:endSel] &&
                [sequence respondsToSelector:splitSel] && [sequence respondsToSelector:canSplitSel];
            BOOL canSplitDirectly = supportsDirectBlade && SpliceKit_canDirectBlade(timeline);

            NSUInteger applied = 0;
            NSString *stopReason = nil;
            __block NSUInteger undoSteps = 0;
            NSMutableArray *results = [NSMutableArray arrayWithCapacity:sortedTimes.count];
            __block BOOL editOpen = NO, changed = NO;
            __block BOOL burstOpen = NO, laneBatchOpen = NO;
            __block CMTime lastDirectTime = kCMTimeInvalid;
            __block NSString *commitFailure = nil;
            void (^closeEdit)(void) = ^{
                if (!editOpen) return;
                editOpen = NO;
                NSError *commitError = nil;
                BOOL save = NO, saved = NO;
                @try {
                    @try {
                        if (laneBatchOpen) {
                            laneBatchOpen = NO;
                            NSError *laneError = nil;
                            if (!SpliceKit_endLaneConflictBatch(&laneError)) {
                                commitFailure = laneError.localizedDescription ?: @"Failed to resolve lane conflicts";
                            }
                        }
                        save = changed && !commitFailure;
                    } @finally {
                        saved = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(
                            sequence, endSel, save, &commitError);
                        if (saved && save) [undo setActionName:@"Blade at Times"];
                    }
                } @finally {
                    @try {
                        [undo endUndoGrouping];
                    } @finally {
                        if (burstOpen) {
                            burstOpen = NO;
                            SpliceKit_endTimelineBurst();
                        }
                    }
                }
                if (commitFailure) return;
                if (save && !saved) {
                    commitFailure = commitError.localizedDescription ?: @"Failed to commit cuts";
                    return;
                }
                if (save) undoSteps++;
                changed = NO;
                SpliceKit_setEditPlayhead(timeline, lastDirectTime);
            };

            @try {
                for (NSNumber *number in sortedTimes) {
                    if (clock.systemUptime >= deadline) {
                        stopReason = budgetStop;
                        break;
                    }
                    if (!editOpen && !SpliceKit_bladeContextIsActive(timeline, sequence, root)) {
                        stopReason = @"The active timeline changed during Blade at Times";
                        break;
                    }
                    @autoreleasepool {
                        double ticks = number.doubleValue * scale;
                        CMTime target = ticks >= -0x1p63 && ticks < 0x1p63
                            ? CMTimeMake((int64_t)ticks, scale) : kCMTimeInvalid;
                        NSString *error = nil;
                        BOOL ok = NO;
                        if (!CMTIME_IS_NUMERIC(target) || !CMTIME_IS_NUMERIC(end) ||
                            CMTimeCompare(target, bounds.start) <= 0 || CMTimeCompare(target, end) >= 0) {
                            error = @"Time is outside the sequence or at a sequence boundary";
                        } else {
                            id item = canSplitDirectly ? SpliceKit_directBladeItem(timeline, root, target) : nil;
                            if (!item) {
                                // The fallback pumps the run loop and must run after the burst.
                                closeEdit();
                                if (commitFailure) break;
                                BOOL budgetReached = NO;
                                ok = SpliceKit_bladeThroughTimeline(timeline, sequence, root, target, frame,
                                                                    deadline, &budgetReached, &error);
                                if (budgetReached) { stopReason = budgetStop; break; }
                                if (ok) undoSteps++;
                                canSplitDirectly = supportsDirectBlade &&
                                    SpliceKit_bladeContextIsActive(timeline, sequence, root) && SpliceKit_canDirectBlade(timeline);
                            } else {
                                NSArray *items = @[item];
                                if (((BOOL (*)(id, SEL, id, CMTime, id))objc_msgSend)(
                                        sequence, canSplitSel, items, target, root)) {
                                    if (clock.systemUptime >= deadline) { stopReason = budgetStop; break; }
                                    if (!editOpen) {
                                        [undo beginUndoGrouping];
                                        @try {
                                            ((void (*)(id, SEL))objc_msgSend)(sequence, beginSel);
                                            editOpen = YES;
                                            burstOpen = YES;
                                            SpliceKit_beginTimelineBurst();
                                            laneBatchOpen = YES;
                                            SpliceKit_beginLaneConflictBatch(root);
                                        } @finally {
                                            if (!editOpen) [undo endUndoGrouping];
                                        }
                                    }
                                    NSUInteger before = [((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems)) count];
                                    if (clock.systemUptime >= deadline) { stopReason = budgetStop; break; }
                                    lastDirectTime = target;
                                    NSError *splitError = nil;
                                    BOOL split = ((BOOL (*)(id, SEL, id, CMTime, id, NSError **))objc_msgSend)(
                                        sequence, splitSel, items, target, root, &splitError);
                                    ok = split && [((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems)) count] > before;
                                    changed = changed || ok;
                                    error = splitError.localizedDescription;
                                } else {
                                    if (clock.systemUptime >= deadline) { stopReason = budgetStop; break; }
                                    lastDirectTime = target;
                                    if (!editOpen) SpliceKit_setEditPlayhead(timeline, target);
                                }
                            }
                        }
                        if (ok) {
                            applied++;
                            [results addObject:@{@"time": number, @"success": @YES}];
                        } else {
                            [results addObject:@{@"time": number, @"success": @NO,
                                @"error": error ?: @"No new edit point at cut time"}];
                        }
                    }
                }
            } @catch (NSException *exception) {
                // An interrupted direct group may contain an incomplete cut.
                changed = NO;
                @throw exception;
            } @finally {
                closeEdit();
            }
            if (commitFailure) {
                result = @{@"error": commitFailure};
                return;
            }

            if (stopReason) {
                result = @{@"status": @"partial", @"count": @(sortedTimes.count), @"applied": @(applied),
                    @"cuts": results, @"undoSteps": @(undoSteps), @"stopReason": stopReason,
                    @"cutLimit": @(cutLimit), @"timeBudgetSeconds": @(budget), @"stoppedAt": @(results.count)};
                return;
            }
            result = @{
                @"status": @"ok",
                @"count": @(sortedTimes.count),
                @"applied": @(applied),
                @"cuts": results,
                @"undoSteps": @(undoSteps),
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to blade at times"};
}
