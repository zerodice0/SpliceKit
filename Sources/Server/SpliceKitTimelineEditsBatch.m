//
//  SpliceKitTimelineEditsBatch.m
//  Applies batches of timeline and playback actions.
//

#import "SpliceKitServerInternal.h"
#import "../SpliceKitTimelineRefresh.h"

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

typedef struct {
    NSDictionary *entry;
    NSString *type;
    NSString *name;
    NSNumber *seekSeconds;
    NSInteger repeat;
    BOOL burstSafe;
} SpliceKit_BatchAction;

static BOOL SpliceKit_isBurstTimelineAction(NSString *name) {
    static NSSet<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithArray:@[
            @"blade", @"bladeAll", @"addMarker", @"addTodoMarker", @"addChapterMarker",
            @"undo", @"redo", @"deselectAll", @"nudgeLeft", @"nudgeRight", @"delete", @"replaceWithGap",
        ]];
    });
    return [names containsObject:name];
}

static SpliceKit_BatchAction SpliceKit_describeBatchAction(id entry) {
    SpliceKit_BatchAction action = { .type = @"", .name = @"" };
    if (![entry isKindOfClass:[NSDictionary class]]) return action;

    action.entry = entry;
    id type = action.entry[@"type"];
    id name = action.entry[@"action"];
    action.type = [type isKindOfClass:[NSString class]] ? type : (type ? @"" : @"timeline");
    action.name = [name isKindOfClass:[NSString class]] ? name : @"";
    if ([action.type isEqualToString:@"seek"]) {
        action.seekSeconds = SpliceKit_jsonNumber(action.entry[@"seconds"]);
        action.burstSafe = action.seekSeconds != nil;
    } else {
        BOOL timeline = [action.type isEqualToString:@"timeline"];
        if (timeline || [action.type isEqualToString:@"playback"]) {
            action.repeat = (NSInteger)MAX(1.0, [action.entry[@"repeat"] doubleValue]);
            action.burstSafe = timeline && SpliceKit_isBurstTimelineAction(action.name);
        }
    }
    return action;
}

static NSString *SpliceKit_batchActionSummary(SpliceKit_BatchAction action) {
    if (action.seekSeconds) return [NSString stringWithFormat:@"seek %.2fs", action.seekSeconds.doubleValue];
    return [NSString stringWithFormat:@"%@.%@%@", action.type, action.name,
            action.repeat > 1 ? [NSString stringWithFormat:@" x%ld", (long)action.repeat] : @""];
}

static NSDictionary *SpliceKit_batchActionError(NSUInteger index, SpliceKit_BatchAction action,
    NSString *failure, NSInteger completedRepeats) {
    return @{@"index": @(index), @"type": action.type, @"action": action.name,
             @"error": failure, @"completedRepeats": @(completedRepeats)};
}

static void SpliceKit_recordBatchAction(NSMutableArray *results, NSMutableArray *errors,
    NSUInteger index, SpliceKit_BatchAction action, NSString *summary, NSString *failure,
    NSInteger completedRepeats) {
    [results addObject:summary];
    if (failure) [errors addObject:SpliceKit_batchActionError(index, action, failure, completedRepeats)];
}

static NSString *SpliceKit_runBatchRepeats(NSDictionary *params, BOOL playback, NSInteger repeat,
    NSProcessInfo *clock, NSTimeInterval deadline, NSInteger *completed) {
    do {
        @autoreleasepool {
            @try {
                NSDictionary *response = playback ? SpliceKit_handlePlayback(params)
                                                  : SpliceKit_handleTimelineAction(params);
                if (!response || response[@"error"]) {
                    return response[@"error"] ?: @"Action did not return a result";
                }
                (*completed)++;
            } @catch (NSException *e) {
                return [NSString stringWithFormat:@"Exception: %@", e.reason];
            }
        }
    } while (*completed < repeat && clock.systemUptime < deadline);
    return nil;
}

static NSString *SpliceKit_runBurstSeek(NSNumber *seconds) {
    @autoreleasepool {
        @try {
            NSDictionary *response = SpliceKit_handlePlaybackSeek(@{@"seconds": seconds});
            return response ? response[@"error"] : @"Seek did not return a result";
        } @catch (NSException *e) {
            return [NSString stringWithFormat:@"Exception: %@", e.reason];
        }
    }
}

typedef struct {
    NSMutableArray *results;
    NSMutableArray *errors;
    NSInteger completedRepeats;
    BOOL started;
} SpliceKit_BatchBurst;

static void SpliceKit_recordBurstRefreshFailure(SpliceKit_BatchBurst *burst, NSArray *actions,
    NSUInteger nextIndex, NSException *exception) {
    // Attribute the refresh failure to the last attempted entry without replaying its edits.
    BOOL unfinished = burst->completedRepeats > 0;
    if (!unfinished && burst->results.count == 0) @throw exception;

    NSUInteger index = unfinished ? nextIndex : nextIndex - 1;
    NSNumber *lastErrorIndex = burst->errors.lastObject[@"index"];
    if (lastErrorIndex && lastErrorIndex.unsignedIntegerValue == index) return;

    SpliceKit_BatchAction action = SpliceKit_describeBatchAction(actions[index]);
    NSString *failure = [NSString stringWithFormat:@"Exception: %@", exception.reason];
    if (unfinished) {
        SpliceKit_recordBatchAction(burst->results, burst->errors, index, action,
            SpliceKit_batchActionSummary(action), failure, burst->completedRepeats);
        burst->completedRepeats = 0;
    } else {
        [burst->errors addObject:SpliceKit_batchActionError(index, action, failure, action.repeat)];
    }
}

static SpliceKit_BatchBurst SpliceKit_runBatchBurst(NSArray *actions, NSUInteger firstIndex,
    SpliceKit_BatchAction firstAction, NSInteger completedRepeats, NSProcessInfo *clock,
    NSTimeInterval batchDeadline) {
    __block SpliceKit_BatchBurst output = {0};
    SpliceKit_executeOnMainThread(^{
        NSTimeInterval now = clock.systemUptime;
        if (now >= batchDeadline) return;

        NSTimeInterval deadline = MIN(batchDeadline, now + 0.5);
        SpliceKit_BatchBurst burst = {
            .results = [NSMutableArray array], .errors = [NSMutableArray array],
            .completedRepeats = completedRepeats, .started = YES,
        };
        SpliceKit_BatchAction action = firstAction;
        NSUInteger index = firstIndex;
        SpliceKit_beginTimelineBurst();
        @try {
            do {
                NSString *failure;
                if (action.seekSeconds) {
                    failure = SpliceKit_runBurstSeek(action.seekSeconds);
                } else {
                    failure = SpliceKit_runBatchRepeats(@{@"action": action.name}, NO, action.repeat,
                        clock, deadline, &burst.completedRepeats);
                    if (!failure && burst.completedRepeats < action.repeat) break;
                }

                SpliceKit_recordBatchAction(burst.results, burst.errors, index, action,
                    SpliceKit_batchActionSummary(action), failure, burst.completedRepeats);
                burst.completedRepeats = 0;
                if (++index == actions.count || clock.systemUptime >= deadline) break;
                action = SpliceKit_describeBatchAction(actions[index]);
            } while (action.burstSafe && clock.systemUptime < deadline);
        } @finally {
            @try {
                SpliceKit_endTimelineBurst();
            } @catch (NSException *e) {
                SpliceKit_recordBurstRefreshFailure(&burst, actions, index, e);
            }
        }
        output = burst;
    });
    // A timed-out dispatch throws before the caller can read the burst's output.
    return output;
}

static NSString *SpliceKit_runOrdinaryRepeats(SpliceKit_BatchAction action, NSProcessInfo *clock,
    NSTimeInterval batchDeadline, NSString *stopReason, BOOL *budgetReached,
    NSInteger *completedRepeats) {
    BOOL playback = [action.type isEqualToString:@"playback"];
    NSDictionary *params = @{@"action": action.name};
    while (*completedRepeats < action.repeat) {
        if (clock.systemUptime >= batchDeadline) break;

        NSInteger remaining = action.repeat - *completedRepeats;
        __block NSInteger finished = 0;
        __block NSString *chunkFailure = nil;
        SpliceKit_executeOnMainThread(^{
            if (clock.systemUptime >= batchDeadline) return;
            if (playback && SpliceKit_tryStepFrames(action.name, remaining)) {
                finished = remaining;
                return;
            }
            NSTimeInterval deadline = MIN(batchDeadline, clock.systemUptime + 0.25);
            chunkFailure = SpliceKit_runBatchRepeats(params, playback, remaining, clock, deadline, &finished);
        });
        // Only a returned dispatch can publish completed repeats.
        *completedRepeats += finished;
        if (chunkFailure) return chunkFailure;
        if (finished == 0) break;
    }
    if (*completedRepeats == action.repeat) return nil;
    *budgetReached = YES;
    return stopReason;
}

static NSString *SpliceKit_runOrdinaryBatchAction(SpliceKit_BatchAction action, BOOL onMain,
    NSProcessInfo *clock, NSTimeInterval batchDeadline, NSString *stopReason,
    NSString *__strong *summary, BOOL *budgetReached, NSInteger *completedRepeats) {
    if (!action.entry) return @"Action must be an object";

    if ([action.type isEqualToString:@"wait"]) {
        double secs = [action.entry[@"seconds"] doubleValue];
        if (secs <= 0) secs = 0.5;
        *summary = [NSString stringWithFormat:@"wait %.2fs", secs];
        if (secs > batchDeadline - clock.systemUptime) {
            *budgetReached = YES;
            return stopReason;
        }
        if (onMain) {
            SpliceKit_spinUntil(secs, ^BOOL{ return clock.systemUptime >= batchDeadline; });
        } else {
            [NSThread sleepForTimeInterval:secs];
        }
        return nil;
    }
    if (action.repeat > 0) {
        *summary = SpliceKit_batchActionSummary(action);
        if (action.name.length == 0) return @"Action name required";
        return SpliceKit_runOrdinaryRepeats(action, clock, batchDeadline, stopReason,
            budgetReached, completedRepeats);
    }
    if ([action.type isEqualToString:@"seek"]) return @"Seek requires finite seconds";

    *summary = [NSString stringWithFormat:@"unknown type: %@", action.type];
    return *summary;
}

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
    NSInteger completedRepeats = 0;
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:actions.count];
    NSMutableArray *errors = [NSMutableArray array];

    while (results.count < actions.count) {
        stoppedAt = results.count;
        budgetReached = clock.systemUptime >= batchDeadline;
        if (budgetReached && completedRepeats == 0) break;

        SpliceKit_BatchAction action = SpliceKit_describeBatchAction(actions[stoppedAt]);
        NSString *summary = @"invalid action";
        NSString *failure = nil;
        NSString *timeout = nil;
        @try {
            if (action.burstSafe) {
                if (!budgetReached) {
                    SpliceKit_BatchBurst burst = SpliceKit_runBatchBurst(actions, stoppedAt, action,
                        completedRepeats, clock, batchDeadline);
                    if (burst.started) {
                        [results addObjectsFromArray:burst.results];
                        [errors addObjectsFromArray:burst.errors];
                        completedRepeats = burst.completedRepeats;
                        continue;
                    }
                    budgetReached = YES;
                }
                summary = SpliceKit_batchActionSummary(action);
                failure = stopReason;
            } else {
                failure = SpliceKit_runOrdinaryBatchAction(action, onMain, clock, batchDeadline,
                    stopReason, &summary, &budgetReached, &completedRepeats);
            }
        } @catch (NSException *e) {
            if (action.burstSafe) summary = SpliceKit_batchActionSummary(action);
            SpliceKitRPCWaitStatus state = SpliceKit_getRPCWaitStatus();
            if (state == SpliceKitRPCWaitNotStarted || state == SpliceKitRPCWaitStillRunning) {
                // The timed-out block may still be editing. Report only progress known before it.
                timeout = e.reason;
                failure = timeout;
            } else {
                failure = [NSString stringWithFormat:@"Exception: %@", e.reason];
            }
        }

        SpliceKit_recordBatchAction(results, errors, stoppedAt, action, summary, failure, completedRepeats);
        if (timeout) {
            return @{@"error": @{@"code": @(-32001), @"message": timeout, @"data": @{
                @"executed": @(results.count - errors.count), @"failed": @(errors.count),
                @"errors": errors, @"results": results, @"stoppedAt": @(stoppedAt),
            }}};
        }
        if (budgetReached) break;
        completedRepeats = 0;
    }

    if (budgetReached) {
        return @{@"status": @"partial", @"executed": @(results.count - errors.count),
                 @"failed": @(errors.count), @"errors": errors, @"results": results, @"stopReason": stopReason,
                 @"actionLimit": @(SpliceKit_batchWorkLimit),
                 @"timeBudgetSeconds": @(budget), @"stoppedAt": @(stoppedAt)};
    }
    return @{@"status": @"ok", @"executed": @(results.count - errors.count), @"failed": @(errors.count),
             @"errors": errors, @"results": results};
}
