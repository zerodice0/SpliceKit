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

static id SpliceKit_directBladeItem(id timeline, id root, CMTime target, CMTimeRange *itemRange) {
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
    if (!CMTimeRangeContainsTime(range, target)) return nil;
    *itemRange = range;
    return item;
}

static NSString *const SpliceKitBladeActionName = @"Blade at Times";
static NSString *const SpliceKitBladeEmptyGroup = @"No cuts to commit";
static NSString *const SpliceKitBladeRetryGroup = @"Retry with the native split action";

static BOOL SpliceKit_bladeMethodMatches(id object, SEL selector, const char *expected) {
    if (![object respondsToSelector:selector]) return NO;
    Method method = class_getInstanceMethod(object_getClass(object), selector);
    const char *actual = method ? method_getTypeEncoding(method) : NULL;
    if (!actual) return NO;
    for (; *expected; actual++, expected++) {
        if (*actual != *expected && !(*expected == 'B' && *actual == @encode(BOOL)[0])) return NO;
    }
    return *actual == '\0';
}

static BOOL SpliceKit_supportsBladeOperation(id sequence, id root) {
    Class context = objc_getClass("FFLibraryContext");
    return [sequence respondsToSelector:@selector(library)] &&
        [context respondsToSelector:@selector(performBlockUsingLibrary:scopeLabel:block:)] &&
        SpliceKit_bladeMethodMatches(sequence, @selector(actionBegin:animationHint:deferUpdates:),
                                    "v36@0:8@16@24B32") &&
        SpliceKit_bladeMethodMatches(sequence, @selector(actionEnd:save:error:), "B36@0:8@16B24^@28") &&
        SpliceKit_bladeMethodMatches(sequence,
            @selector(operationSplitItem:atTime:forContainer:shouldBladeSplitAudio:isUserInitiatedBlade:newObjectsCreated:error:),
            "B80@0:8@16{?=qiIq}24@48B56B60@64^@72") &&
        SpliceKit_bladeMethodMatches(sequence, @selector(operationResolveLaneGapsInContainer:error:),
                                    "B32@0:8@16^@24") &&
        SpliceKit_bladeMethodMatches(root, @selector(floorTime:temporalResolutionMode:error:),
                                    "B36@0:8^{?=qiIq}16i24^@28");
}

static BOOL SpliceKit_prepareBladeOperation(id root, id item, CMTimeRange range, CMTime *target) {
    // The action recurses for spines and can floor audio-only edits to samples.
    if (![item respondsToSelector:@selector(isSpine)] || ![item respondsToSelector:@selector(hasVideo)] ||
        ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isSpine)) ||
        !((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(hasVideo))) return NO;

    // Leave edit points to the action, whose savepoint isolates rejected cuts.
    return ((BOOL (*)(id, SEL, CMTime *, int, NSError **))objc_msgSend)(
        root, @selector(floorTime:temporalResolutionMode:error:), target, 0, NULL) &&
        CMTimeCompare(*target, range.start) > 0 && CMTimeRangeContainsTime(range, *target);
}

static BOOL SpliceKit_bladeOperation(id sequence, id root, id item, CMTime target, NSError **error) {
    SEL split = @selector(operationSplitItem:atTime:forContainer:shouldBladeSplitAudio:isUserInitiatedBlade:newObjectsCreated:error:);
    BOOL cut = ((BOOL (*)(id, SEL, id, CMTime, id, BOOL, BOOL, id, NSError **))objc_msgSend)(
        sequence, split, item, target, root, YES, YES, nil, error);
    return cut && ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(
        sequence, @selector(operationResolveLaneGapsInContainer:error:), root, error);
}

static NSString *SpliceKit_runBladeGroup(id sequence, id root, NSUndoManager *undo, BOOL native,
                                        BOOL *changed, NSString *(^cuts)(void)) {
    NSString *(^edit)(void) = ^NSString *{
        NSString *failure = nil;
        NSError *laneError = nil;
        SpliceKit_beginLaneConflictBatch(root);
        @try {
            failure = cuts();
        } @finally {
            if (!SpliceKit_endLaneConflictBatch(&laneError) && !failure) {
                failure = laneError.localizedDescription ?: @"Failed to resolve lane conflicts";
            }
        }
        return failure ?: (*changed ? nil : SpliceKitBladeEmptyGroup);
    };

    SpliceKit_beginTimelineBurst();
    @try {
        NSString *failure = nil;
        if (native) {
            failure = SpliceKit_performLibraryEdit(sequence, SpliceKitBladeActionName, edit);
        } else {
            [undo beginUndoGrouping];
            @try {
                ((void (*)(id, SEL))objc_msgSend)(sequence, @selector(actionBeginEditing));
                BOOL save = NO, saved = NO;
                NSError *commitError = nil;
                @try {
                    failure = edit();
                    save = failure == nil;
                } @finally {
                    saved = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(
                        sequence, @selector(actionEndEditing:error:), save, &commitError);
                }
                if (save && !saved) failure = commitError.localizedDescription ?: @"Failed to commit cuts";
                if (!failure) [undo setActionName:SpliceKitBladeActionName];
            } @finally {
                [undo endUndoGrouping];
            }
        }
        return failure == SpliceKitBladeEmptyGroup ? nil : failure;
    } @finally {
        SpliceKit_endTimelineBurst();
    }
}

static CMTime SpliceKit_bladeTarget(NSNumber *number, int32_t scale, CMTime start, CMTime end) {
    double ticks = number.doubleValue * scale;
    if (!CMTIME_IS_NUMERIC(end) || !(ticks >= -0x1p63 && ticks < 0x1p63)) return kCMTimeInvalid;
    CMTime target = CMTimeMake((int64_t)ticks, scale);
    return CMTimeCompare(target, start) > 0 && CMTimeCompare(target, end) < 0 ? target : kCMTimeInvalid;
}

static void SpliceKit_appendCutResult(NSMutableArray *results, NSNumber *number, BOOL ok, NSString *error) {
    if (ok) [results addObject:@{@"time": number, @"success": @YES}];
    else [results addObject:@{@"time": number, @"success": @NO,
        @"error": error ?: @"No new edit point at cut time"}];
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

            __block NSUInteger index = 0, applied = 0;
            NSUInteger undoSteps = 0;
            __block NSString *stopReason = nil;
            NSMutableArray *results = [NSMutableArray arrayWithCapacity:sortedTimes.count];
            BOOL useOperation = supportsDirectBlade && SpliceKit_supportsBladeOperation(sequence, root);
            while (index < sortedTimes.count) {
                if (clock.systemUptime >= deadline) { stopReason = budgetStop; break; }
                if (!SpliceKit_bladeContextIsActive(timeline, sequence, root)) {
                    stopReason = @"The active timeline changed during Blade at Times";
                    break;
                }
                NSNumber *number = sortedTimes[index];
                CMTime target = SpliceKit_bladeTarget(number, scale, bounds.start, end);
                if (!CMTIME_IS_NUMERIC(target)) {
                    SpliceKit_appendCutResult(results, number, NO, @"Time is outside the sequence or at a sequence boundary");
                    index++;
                    continue;
                }
                CMTimeRange firstRange = kCMTimeRangeInvalid;
                id item = canSplitDirectly ? SpliceKit_directBladeItem(timeline, root, target, &firstRange) : nil;
                if (!item) {
                    // The fallback pumps the run loop and must run outside any open edit.
                    NSString *error = nil;
                    BOOL budgetReached = NO;
                    BOOL ok = SpliceKit_bladeThroughTimeline(timeline, sequence, root, target, frame,
                                                             deadline, &budgetReached, &error);
                    if (budgetReached) { stopReason = budgetStop; break; }
                    if (ok) { undoSteps++; applied++; }
                    SpliceKit_appendCutResult(results, number, ok, error);
                    index++;
                    canSplitDirectly = supportsDirectBlade &&
                        SpliceKit_bladeContextIsActive(timeline, sequence, root) && SpliceKit_canDirectBlade(timeline);
                    continue;
                }
                __block BOOL native = useOperation;
                __block BOOL replay = NO, changed = NO;
                __block CMTime lastDirectTime = kCMTimeInvalid;
                NSUInteger groupStart = index, appliedBefore = applied;
                NSString *(^cuts)(void) = ^NSString *{
                    while (index < sortedTimes.count) {
                        if (clock.systemUptime >= deadline) { stopReason = budgetStop; break; }
                        @autoreleasepool {
                            NSNumber *cutNumber = sortedTimes[index];
                            CMTime cutTime = index == groupStart ? target :
                                SpliceKit_bladeTarget(cutNumber, scale, bounds.start, end);
                            if (!CMTIME_IS_NUMERIC(cutTime)) {
                                SpliceKit_appendCutResult(results, cutNumber, NO,
                                    @"Time is outside the sequence or at a sequence boundary");
                                index++;
                                continue;
                            }
                            CMTimeRange range = firstRange;
                            id candidate = index == groupStart && !replay ? item :
                                SpliceKit_directBladeItem(timeline, root, cutTime, &range);
                            if (!candidate) break;
                            NSArray *items = @[candidate];
                            BOOL canSplit = ((BOOL (*)(id, SEL, id, CMTime, id))objc_msgSend)(
                                sequence, canSplitSel, items, cutTime, root);
                            if (clock.systemUptime >= deadline) { stopReason = budgetStop; break; }
                            lastDirectTime = cutTime;
                            NSError *splitError = nil;
                            BOOL ok = NO;
                            if (canSplit) {
                                NSUInteger before = [((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems)) count];
                                CMTime floored = cutTime;
                                BOOL operation = native && SpliceKit_prepareBladeOperation(root, candidate, range, &floored);
                                BOOL split = operation
                                    ? SpliceKit_bladeOperation(sequence, root, candidate, floored, &splitError)
                                    : ((BOOL (*)(id, SEL, id, CMTime, id, NSError **))objc_msgSend)(
                                        sequence, splitSel, items, cutTime, root, &splitError);
                                NSUInteger after = [((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems)) count];
                                // The action owns a savepoint. If the operation reports a real failure,
                                // roll back the group and let the action handle that cut and its error.
                                if (operation && !split) return SpliceKitBladeRetryGroup;
                                ok = split && after > before;
                            }
                            if (ok) { applied++; changed = YES; }
                            SpliceKit_appendCutResult(results, cutNumber, ok, splitError.localizedDescription);
                            index++;
                        }
                    }
                    return nil;
                };
                NSString *failure = SpliceKit_runBladeGroup(sequence, root, undo, native, &changed, cuts);
                if (failure == SpliceKitBladeRetryGroup) {
                    index = groupStart;
                    applied = appliedBefore;
                    [results removeObjectsInRange:NSMakeRange(groupStart, results.count - groupStart)];
                    native = changed = NO;
                    replay = YES;
                    lastDirectTime = kCMTimeInvalid;
                    failure = SpliceKit_runBladeGroup(sequence, root, undo, native, &changed, cuts);
                }
                if (failure) { result = @{@"error": failure}; return; }
                if (changed) undoSteps++;
                SpliceKit_setEditPlayhead(timeline, lastDirectTime);
                if (stopReason) break;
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
