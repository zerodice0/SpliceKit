//
//  SpliceKitTimelineEditsBatch.m
//  Applies batches of timeline actions and clip edits.
//

#import "SpliceKitServerInternal.h"

// The time limit equals the longest time the MCP client waits for a batch.
enum { SpliceKit_batchWorkLimit = 10000, SpliceKit_batchTimeLimit = 300 };

static NSString *SpliceKit_batchLimitsError(NSArray *actions) {
    if (actions.count > SpliceKit_batchWorkLimit) return @"Batch limit is 10000 actions including repeats";
    NSUInteger work = actions.count;
    for (id entry in actions) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *action = entry;
        id type = action[@"type"] ?: @"timeline";
        if ([type isEqual:@"wait"]) {
            NSNumber *seconds = SpliceKit_jsonNumber(action[@"seconds"] ?: @0);
            if (!seconds || seconds.doubleValue > SpliceKit_batchTimeLimit) {
                return @"Each batch wait must be finite and at most 300 seconds";
            }
        } else if ([type isEqual:@"timeline"] || [type isEqual:@"playback"]) {
            NSNumber *repeat = SpliceKit_jsonNumber(action[@"repeat"] ?: @1);
            if (!repeat || floor(repeat.doubleValue) != repeat.doubleValue) {
                return @"Batch repeat must be a finite integer";
            }
            double count = MAX(1.0, repeat.doubleValue);
            if (count > SpliceKit_batchWorkLimit - work + 1) {
                return @"Batch limit is 10000 actions including repeats";
            }
            work += (NSUInteger)count - 1;
        }
    }
    return nil;
}

// Batch timeline/playback actions executed server-side (no per-action round-trip)
NSDictionary *SpliceKit_handleBatchActions(NSDictionary *params) {
    NSArray *actions = params[@"actions"];
    if (![actions isKindOfClass:[NSArray class]] || actions.count == 0) {
        return @{@"error": @"actions array required"};
    }

    NSString *limitsError = SpliceKit_batchLimitsError(actions);
    if (limitsError) return @{@"error": limitsError};
    BOOL onMain = [NSThread isMainThread];
    NSTimeInterval budget = onMain ? 17.5 : SpliceKit_batchTimeLimit;
    NSProcessInfo *clock = NSProcessInfo.processInfo;
    NSTimeInterval batchDeadline = clock.systemUptime + budget;
    NSString *stopReason = [NSString stringWithFormat:@"Batch stopped after %.1f seconds", budget];
    BOOL budgetReached = NO;
    NSUInteger stoppedAt = 0;
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:actions.count];
    NSMutableArray *errors = [NSMutableArray array];
    NSUInteger executed = 0;

    for (id entry in actions) {
        stoppedAt = results.count;
        if (clock.systemUptime >= batchDeadline) { budgetReached = YES; break; }
        NSString *summary = @"invalid action";
        NSString *type = @"";
        NSString *actionName = @"";
        NSString *failure = nil;
        NSString *timeout = nil;
        NSInteger completedRepeats = 0;
        @try {
            if (![entry isKindOfClass:[NSDictionary class]]) {
                failure = @"Action must be an object";
            } else {
                NSDictionary *act = entry;
                type = [act[@"type"] isKindOfClass:[NSString class]] ? act[@"type"] : (act[@"type"] ? @"" : @"timeline");
                actionName = [act[@"action"] isKindOfClass:[NSString class]] ? act[@"action"] : @"";
                BOOL playback = [type isEqualToString:@"playback"];
                if ([type isEqualToString:@"wait"]) {
                    double secs = [act[@"seconds"] doubleValue];
                    if (secs <= 0) secs = 0.5;
                    summary = [NSString stringWithFormat:@"wait %.2fs", secs];
                    NSTimeInterval timeLeft = batchDeadline - clock.systemUptime;
                    if (secs > timeLeft) {
                        budgetReached = YES;
                        failure = stopReason;
                    } else if (onMain) {
                        SpliceKit_spinUntil(secs, ^BOOL{ return clock.systemUptime >= batchDeadline; });
                    } else {
                        [NSThread sleepForTimeInterval:secs];
                    }
                } else if (playback || [type isEqualToString:@"timeline"]) {
                    NSInteger repeat = (NSInteger)MAX(1.0, [act[@"repeat"] doubleValue]);
                    summary = [NSString stringWithFormat:@"%@.%@%@", type, actionName,
                               repeat > 1 ? [NSString stringWithFormat:@" x%ld", (long)repeat] : @""];
                    if (actionName.length == 0) {
                        failure = @"Action name required";
                    } else {
                        NSDictionary *actionParams = @{@"action": actionName};
                        while (completedRepeats < repeat) {
                            if (clock.systemUptime >= batchDeadline) {
                                budgetReached = YES;
                                failure = stopReason;
                                break;
                            }
                            NSInteger remaining = repeat - completedRepeats;
                            __block NSInteger finished = 0;
                            __block NSString *chunkFailure = nil;
                            SpliceKit_executeOnMainThread(^{
                                if (clock.systemUptime >= batchDeadline) return;
                                if (playback && SpliceKit_tryStepFrames(actionName, remaining)) {
                                    finished = remaining;
                                    return;
                                }
                                NSTimeInterval deadline = MIN(batchDeadline, clock.systemUptime + 0.25);
                                do {
                                    @autoreleasepool {
                                        @try {
                                            NSDictionary *response = playback ? SpliceKit_handlePlayback(actionParams)
                                                                             : SpliceKit_handleTimelineAction(actionParams);
                                            if (!response || response[@"error"]) {
                                                chunkFailure = response[@"error"] ?: @"Action did not return a result";
                                                return;
                                            }
                                            finished++;
                                        } @catch (NSException *e) {
                                            chunkFailure = [NSString stringWithFormat:@"Exception: %@", e.reason];
                                            return;
                                        }
                                    }
                                } while (finished < remaining && clock.systemUptime < deadline);
                            });
                            // Only a returned dispatch can publish completed repeats.
                            completedRepeats += finished;
                            if (chunkFailure) {
                                failure = chunkFailure;
                                break;
                            }
                            if (finished == 0) {
                                budgetReached = YES;
                                failure = stopReason;
                                break;
                            }
                        }
                    }
                } else if ([type isEqualToString:@"seek"]) {
                    NSNumber *seconds = SpliceKit_jsonNumber(act[@"seconds"]);
                    if (!seconds) {
                        failure = @"Seek requires finite seconds";
                    } else {
                        summary = [NSString stringWithFormat:@"seek %.2fs", seconds.doubleValue];
                        __block NSDictionary *response = nil;
                        __block BOOL started = NO;
                        SpliceKit_executeOnMainThread(^{
                            if (clock.systemUptime >= batchDeadline) return;
                            started = YES;
                            response = SpliceKit_handlePlaybackSeek(@{@"seconds": seconds});
                        });
                        if (!started) {
                            budgetReached = YES;
                            failure = stopReason;
                        } else {
                            failure = response ? response[@"error"] : @"Seek did not return a result";
                        }
                    }
                } else {
                    summary = [NSString stringWithFormat:@"unknown type: %@", type];
                    failure = summary;
                }
            }
        } @catch (NSException *e) {
            SpliceKitRPCWaitStatus state = SpliceKit_getRPCWaitStatus();
            if (state == SpliceKitRPCWaitNotStarted || state == SpliceKitRPCWaitStillRunning) {
                // The timed-out block may still be editing; don't read its
                // outputs or schedule another block.
                timeout = e.reason;
                failure = timeout;
            } else {
                failure = [NSString stringWithFormat:@"Exception: %@", e.reason];
            }
        }
        NSUInteger index = results.count;
        [results addObject:summary];
        if (failure) {
            [errors addObject:@{@"index": @(index), @"type": type,
                                @"action": actionName, @"error": failure,
                                @"completedRepeats": @(completedRepeats)}];
        } else {
            executed++;
        }
        if (timeout) {
            return @{@"error": @{@"code": @(-32001), @"message": timeout, @"data": @{
                @"executed": @(executed), @"failed": @(errors.count), @"errors": errors,
                @"results": results, @"stoppedAt": @(index),
            }}};
        }
        if (budgetReached) break;
    }

    if (budgetReached) {
        return @{@"status": @"partial", @"executed": @(executed), @"failed": @(errors.count),
                 @"errors": errors, @"results": results, @"stopReason": stopReason,
                 @"actionLimit": @(SpliceKit_batchWorkLimit),
                 @"timeBudgetSeconds": @(budget), @"stoppedAt": @(stoppedAt)};
    }
    return @{@"status": @"ok", @"executed": @(executed), @"failed": @(errors.count),
             @"errors": errors, @"results": results};
}

static NSUInteger SpliceKit_batchClipEffectCount(id clip, BOOL audio) {
    id stack = audio ? SpliceKit_mixerBusEffectStackForObject(clip) : SpliceKit_effectDragVideoEffectsTarget(clip);
    if (!audio && !stack && [clip respondsToSelector:@selector(effectStack)]) {
        stack = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(effectStack));
    }
    id effects = [stack respondsToSelector:@selector(effects)]
        ? ((id (*)(id, SEL))objc_msgSend)(stack, @selector(effects)) : nil;
    if (![effects respondsToSelector:@selector(count)] &&
        [stack respondsToSelector:@selector(visibleEffects)]) {
        effects = ((id (*)(id, SEL))objc_msgSend)(stack, @selector(visibleEffects));
    }
    if (!audio && ![effects respondsToSelector:@selector(count)] && [clip respondsToSelector:@selector(effects)]) {
        effects = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(effects));
    }
    return [effects respondsToSelector:@selector(count)] ? [effects count] : 0;
}

static CMTimeRange SpliceKit_batchClipRange(id item, id root) {
    SEL clippedSel = @selector(clippedRangeInContainerSpace:);
    if ([item respondsToSelector:clippedSel]) {
        // Clip and playhead coordinates must both be relative to the active
        // root item, including its nonzero timeline start.
        return ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(item, clippedSel, root);
    }
    SEL effectiveSel = @selector(effectiveRangeOfObject:);
    return [root respondsToSelector:effectiveSel]
        ? ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, effectiveSel, item)
        : kCMTimeRangeInvalid;
}

static NSArray *SpliceKit_batchClipSelection(id timeline) {
    SEL sel = @selector(selectedItems:includeItemBeforePlayheadIfLast:);
    if ([timeline respondsToSelector:sel]) {
        return ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, sel, NO, NO);
    }
    return [timeline respondsToSelector:@selector(selectedItems)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedItems)) : nil;
}

NSDictionary *SpliceKit_handleBatchClipEdit(NSDictionary *params) {
    NSNumber *clipCount = params[@"clipCount"];
    if (![clipCount isKindOfClass:[NSNumber class]] || CFGetTypeID((__bridge CFTypeRef)clipCount) == CFBooleanGetTypeID()) {
        return @{@"error": @"clipCount must be a nonnegative integer"};
    }
    double count = clipCount.doubleValue;
    if (!(count >= 0 && count < 0x1p63 && floor(count) == count)) {
        return @{@"error": @"clipCount must be a nonnegative integer"};
    }
    NSUInteger limit = clipCount.unsignedIntegerValue ?: NSUIntegerMax;
    NSString *effectID = params[@"effectID"];
    NSString *name = params[@"name"];
    NSString *action = params[@"action"];
    if ((effectID != nil) + (name != nil) + (action != nil) != 1) {
        return @{@"error": @"Specify exactly one of effectID, name, or action"};
    }
    if ([@"" isEqual:effectID]) return @{@"error": @"effectID must not be empty"};
    NSString *selectorName = nil;
    if ([action isKindOfClass:[NSString class]]) selectorName = SpliceKit_colorCorrectionSelectorName(action);
    if (action && !selectorName) return @{@"error": @"Unsupported color correction action"};
    SEL correctionSelector = selectorName ? NSSelectorFromString(selectorName) : NULL;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            id spine = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
            id root = [timeline respondsToSelector:@selector(rootItem)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : spine;
            if (root != spine) {
                result = @{@"error": @"The opened clip has no primary storyline to edit. Go back to the project."};
                return;
            }
            NSArray *items = [spine respondsToSelector:@selector(containedItems)]
                ? ((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems)) : nil;
            CMTime playhead = SpliceKit_readEditTime(timeline, @selector(playheadTime));
            if (!root || ![items isKindOfClass:[NSArray class]] || !CMTIME_IS_NUMERIC(playhead)) {
                result = @{@"error": @"Cannot read primary storyline or playhead"};
                return;
            }

            Class gapClass = objc_getClass("FFAnchoredGapGeneratorComponent");
            Class transitionClass = objc_getClass("FFAnchoredTransition");
            NSUInteger itemCount = items.count;
            id itemAtPlayhead = nil;
            NSUInteger first = 0;
            for (; first < itemCount; first++) {
                id item = items[first];
                CMTimeRange range = SpliceKit_batchClipRange(item, root);
                CMTime end = CMTimeRangeGetEnd(range);
                if (!CMTIME_IS_NUMERIC(end)) {
                    result = @{@"error": @"Cannot read primary-storyline item range"};
                    return;
                }
                if (CMTimeCompare(playhead, end) >= 0) continue;

                BOOL isGap = [item isKindOfClass:gapClass];
                BOOL isTransition = [item isKindOfClass:transitionClass];
                if (CMTimeRangeContainsTime(range, playhead) && (!itemAtPlayhead || isGap || isTransition)) {
                    itemAtPlayhead = item;
                }
                if (isGap || isTransition) continue;

                // A transition can overlap the outgoing clip's range.
                if (first + 1 < itemCount && [items[first + 1] isKindOfClass:transitionClass] &&
                    CMTimeRangeContainsTime(SpliceKit_batchClipRange(items[first + 1], root), playhead)) {
                    continue;
                }
                break;
            }
            if (first == itemCount) {
                result = @{@"error": @"No primary-storyline clip at or after the playhead"};
                return;
            }

            NSMutableArray *targets = [NSMutableArray arrayWithCapacity:MIN(limit, itemCount - first)];
            NSUInteger last = first;
            for (NSUInteger i = first; i < itemCount && targets.count < limit; i++) {
                id item = items[i];
                if ([item isKindOfClass:gapClass] || [item isKindOfClass:transitionClass]) continue;
                [targets addObject:item];
                last = i;
            }

            id nextItem = last + 1 < itemCount ? items[last + 1] : nil;
            CMTime nextTime = nextItem ? SpliceKit_batchClipRange(nextItem, root).start : kCMTimeInvalid;
            if (nextItem && (!CMTIME_IS_NUMERIC(nextTime) || ![timeline respondsToSelector:@selector(setPlayheadTime:)])) {
                result = @{@"error": @"Cannot move the playhead to the next storyline item"};
                return;
            }
            SEL setSelection = NSSelectorFromString(@"setSelectedItems:");
            if (![timeline respondsToSelector:setSelection]) setSelection = NSSelectorFromString(@"_setSelectedItems:");
            if (![timeline respondsToSelector:setSelection]) {
                result = @{@"error": @"Cannot set timeline selection"};
                return;
            }

            NSDictionary *effect = nil;
            if (!correctionSelector) {
                effect = SpliceKit_resolveEffectDescriptor(effectID, name, SpliceKitEffectScopeClip);
                if (effect[@"error"]) { result = effect; return; }
                if ([effect[@"type"] isEqualToString:@"effect.video.transition"]) {
                    result = @{@"error": @"A transition is not a clip effect"};
                    return;
                }
            }
            BOOL audio = [effect[@"type"] isEqualToString:@"effect.audio.effect"];
            __attribute__((objc_precise_lifetime)) NSMutableData *beforeCounts =
                [NSMutableData dataWithLength:targets.count * sizeof(NSUInteger)];
            NSUInteger *before = beforeCounts.mutableBytes;
            for (NSUInteger i = 0; i < targets.count; i++) {
                before[i] = SpliceKit_batchClipEffectCount(targets[i], audio);
            }

            BOOL handled = NO;
            NSString *applyError = nil;
            if (correctionSelector) {
                NSArray *previousSelection = SpliceKit_batchClipSelection(timeline);
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSelection, targets);
                    NSArray *selection = SpliceKit_batchClipSelection(timeline);
                    if (selection.count != targets.count ||
                        (![selection isEqualToArray:targets] &&
                         ![[NSSet setWithArray:selection] isEqualToSet:[NSSet setWithArray:targets]])) {
                        result = @{@"error": @"Could not select exactly the target clips"};
                        return;
                    }
                    handled = [NSApp sendAction:correctionSelector to:timeline from:nil];
                } @finally {
                    if (!handled) {
                        ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSelection, previousSelection ?: @[]);
                    }
                }
                if (!handled) { result = @{@"error": @"Color correction action was not handled"}; return; }
            } else {
                handled = SpliceKit_executeAddEffectCommand(effect[@"effectID"], targets, &applyError);
            }

            NSString *labelKey = action ? @"correction" : @"effect";
            NSString *label = action ?: effect[@"name"];
            NSMutableArray *results = [NSMutableArray arrayWithCapacity:targets.count];
            NSUInteger applied = 0;
            for (NSUInteger i = 0; i < targets.count; i++) {
                BOOL success = SpliceKit_batchClipEffectCount(targets[i], audio) > before[i];
                if (success) applied++;
                [results addObject:@{@"clip": @(i), @"success": @(success), labelKey: label}];
            }
            if (!handled && applied == 0) {
                result = @{@"error": applyError ?: [NSString stringWithFormat:@"Failed to apply effect '%@'", label]};
                return;
            }

            if (nextItem) SpliceKit_setEditPlayhead(timeline, nextTime);
            id finalSelection = nextItem ?: itemAtPlayhead;
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSelection, finalSelection ? @[finalSelection] : @[]);

            NSMutableDictionary *summary = [@{
                @"applied": @(applied), @"errors": @(targets.count - applied), @"total": @(targets.count),
                @"results": results, labelKey: label,
            } mutableCopy];
            if (effect) summary[@"effectID"] = effect[@"effectID"];
            result = summary;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to edit timeline clips"};
}
