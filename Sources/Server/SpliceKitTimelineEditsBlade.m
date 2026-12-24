//
//  SpliceKitTimelineEditsBlade.m
//  Blades timeline clips at requested times.
//

#import "SpliceKitServerInternal.h"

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

static BOOL SpliceKit_bladeThroughTimeline(id timeline, id root, CMTime target, CMTime frame, NSString **error) {
    if (!SpliceKit_setEditPlayhead(timeline, target) ||
        !SpliceKit_waitForEditPlayhead(timeline, target, 0.03)) {
        if (error) *error = @"Playhead did not reach cut time";
        return NO;
    }

    CMTime probe = target;
    CMTime skim = SpliceKit_readEditTime(timeline, @selector(skimmingTime));
    if (CMTIME_IS_NUMERIC(skim) && SpliceKit_editTimelineIsPaused(timeline)) probe = skim;
    CMTime previous = CMTimeSubtract(probe, frame);
    CMTime next = CMTimeAdd(probe, frame);
    NSSet *before = SpliceKit_itemsAtTime(root, probe, SpliceKitBladeIncludeConnectedItems);
    NSSet *beforeNext = SpliceKit_itemsAtTime(root, next, SpliceKitBladeIncludeConnectedItems);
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

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            id root = [timeline respondsToSelector:@selector(rootItem)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
            if (!sequence || !root) { result = @{@"error": @"No active timeline sequence"}; return; }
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
            __block NSUInteger undoSteps = 0;
            NSMutableArray *results = [NSMutableArray arrayWithCapacity:sortedTimes.count];
            __block BOOL editOpen = NO, changed = NO;
            __block CMTime lastDirectTime = kCMTimeInvalid;
            __block NSString *commitFailure = nil;
            void (^closeEdit)(void) = ^{
                if (!editOpen) return;
                editOpen = NO;
                NSError *commitError = nil;
                BOOL saved = NO;
                @try {
                    if (changed && [sequence respondsToSelector:@selector(forceUpdate)]) {
                        ((void (*)(id, SEL))objc_msgSend)(sequence, @selector(forceUpdate));
                    }
                } @finally {
                    @try {
                        saved = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(
                            sequence, endSel, changed, &commitError);
                        if (saved && changed) [undo setActionName:@"Blade at Times"];
                    } @finally {
                        [undo endUndoGrouping];
                    }
                }
                if (changed && !saved) {
                    commitFailure = commitError.localizedDescription ?: @"Failed to commit cuts";
                    return;
                }
                if (changed) {
                    undoSteps++;
                    if ([timeline respondsToSelector:@selector(reloadTimelineView:)]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(timeline, @selector(reloadTimelineView:), nil);
                    }
                }
                changed = NO;
                SpliceKit_setEditPlayhead(timeline, lastDirectTime);
            };

            @try {
                for (NSNumber *number in sortedTimes) {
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
                            // Don't pump the UI run loop inside a native edit.
                            closeEdit();
                            if (commitFailure) break;
                            ok = SpliceKit_bladeThroughTimeline(timeline, root, target, frame, &error);
                            if (ok) undoSteps++;
                            canSplitDirectly = supportsDirectBlade && SpliceKit_canDirectBlade(timeline);
                        } else {
                            lastDirectTime = target;
                            NSArray *items = @[item];
                            if (((BOOL (*)(id, SEL, id, CMTime, id))objc_msgSend)(
                                    sequence, canSplitSel, items, target, root)) {
                                if (!editOpen) {
                                    [undo beginUndoGrouping];
                                    @try {
                                        ((void (*)(id, SEL))objc_msgSend)(sequence, beginSel);
                                        editOpen = YES;
                                    } @finally {
                                        if (!editOpen) [undo endUndoGrouping];
                                    }
                                }
                                NSUInteger before = [((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems)) count];
                                NSError *splitError = nil;
                                BOOL split = ((BOOL (*)(id, SEL, id, CMTime, id, NSError **))objc_msgSend)(
                                    sequence, splitSel, items, target, root, &splitError);
                                ok = split && [((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems)) count] > before;
                                changed = changed || ok;
                                error = splitError.localizedDescription;
                            } else if (!editOpen) {
                                SpliceKit_setEditPlayhead(timeline, target);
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
            } @finally {
                closeEdit();
            }
            if (commitFailure) {
                result = @{@"error": commitFailure};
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
