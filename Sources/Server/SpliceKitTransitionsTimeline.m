//
//  SpliceKitTransitionsTimeline.m
//  Resolves transition positions, timing, and adjacent timeline items.
//

#import "SpliceKitServerInternal.h"

double SpliceKit_transitionFrameDurationSeconds(id timeline) {
    double seconds = 1.0 / 30.0;
    SEL seqSel = @selector(sequence);
    if ([timeline respondsToSelector:seqSel]) {
        id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
        SEL fdSel = NSSelectorFromString(@"frameDuration");
        if (sequence && [sequence respondsToSelector:fdSel]) {
            SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, fdSel);
            if (fd.timescale > 0 && fd.value > 0) {
                seconds = (double)fd.value / (double)fd.timescale;
            }
        }
    }
    return MAX(seconds, 1.0 / 120.0);
}

double SpliceKit_transitionCurrentTimeSeconds(id timeline) {
    SEL currentTimeSel = NSSelectorFromString(@"currentSequenceTime");
    if (![timeline respondsToSelector:currentTimeSel]) return 0.0;
    SpliceKit_CMTime t = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(timeline, currentTimeSel);
    if (t.timescale <= 0) return 0.0;
    return (double)t.value / (double)t.timescale;
}

BOOL SpliceKit_transitionSeekToSeconds(id timeline, double seconds) {
    if (!timeline) return NO;

    int32_t timescale = 24000;
    SEL seqSel = @selector(sequence);
    if ([timeline respondsToSelector:seqSel]) {
        id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
        SEL fdSel = NSSelectorFromString(@"frameDuration");
        if (sequence && [sequence respondsToSelector:fdSel]) {
            SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, fdSel);
            if (fd.timescale > 0) timescale = fd.timescale;
        }
    }

    SEL setSel = @selector(setPlayheadTime:);
    if (![timeline respondsToSelector:setSel]) return NO;

    SpliceKit_CMTime targetTime;
    targetTime.value = (int64_t)llround(seconds * (double)timescale);
    targetTime.timescale = timescale;
    targetTime.flags = 1;
    targetTime.epoch = 0;
    ((void (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(timeline, setSel, targetTime);
    return YES;
}

BOOL SpliceKit_sendTimelineSimpleAction(id timeline, NSString *selectorName) {
    if (!timeline || selectorName.length == 0) return NO;
    SEL sel = NSSelectorFromString(selectorName);
    if (![timeline respondsToSelector:sel]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(timeline, sel, nil);
    return YES;
}

BOOL SpliceKit_transitionGetItemBounds(id item, double *outStart, double *outEnd) {
    if (!item || !outStart || !outEnd) return NO;

    SEL rangeSel = @selector(timelineRange);
    CMTimeRange range;
    if ([item respondsToSelector:rangeSel]) {
        range = ((CMTimeRange (*)(id, SEL))STRET_MSG)(item, rangeSel);
    } else {
        SEL startSel = @selector(timelineStartTime);
        SEL durSel = @selector(duration);
        if (![item respondsToSelector:startSel] || ![item respondsToSelector:durSel]) return NO;
        range.start = ((CMTime (*)(id, SEL))STRET_MSG)(item, startSel);
        range.duration = ((CMTime (*)(id, SEL))STRET_MSG)(item, durSel);
    }
    if (!CMTIME_IS_NUMERIC(range.start) || !CMTIME_IS_NUMERIC(range.duration) || range.duration.value <= 0) return NO;

    *outStart = CMTimeGetSeconds(range.start);
    *outEnd = CMTimeGetSeconds(CMTimeRangeGetEnd(range));
    return isfinite(*outEnd);
}

BOOL SpliceKit_transitionGetItemBoundsInContext(id context, id item,
                                                       double *outStart, double *outEnd) {
    if (!item || !outStart || !outEnd) return NO;
    if (SpliceKit_transitionGetItemBounds(item, outStart, outEnd)) return YES;

    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![context respondsToSelector:rangeSel]) return NO;

    SpliceKit_CMTimeRange range =
        ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(context, rangeSel, item);
    if (range.start.timescale <= 0 || range.duration.timescale <= 0) return NO;

    *outStart = (double)range.start.value / (double)range.start.timescale;
    *outEnd = *outStart + ((double)range.duration.value / (double)range.duration.timescale);
    return YES;
}

static NSArray *SpliceKit_transitionSelectedItems(id timeline) {
    if (!timeline) return nil;

    SEL richSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if ([timeline respondsToSelector:richSel]) {
        id items = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, richSel, NO, YES);
        if ([items isKindOfClass:[NSArray class]] && [(NSArray *)items count] > 0) {
            return items;
        }
    }

    SEL selSel = NSSelectorFromString(@"selectedItems");
    if ([timeline respondsToSelector:selSel]) {
        id items = ((id (*)(id, SEL))objc_msgSend)(timeline, selSel);
        if ([items isKindOfClass:[NSArray class]] && [(NSArray *)items count] > 0) {
            return items;
        }
    }

    return nil;
}

BOOL SpliceKit_transitionSelectItem(id timeline, id item) {
    if (!timeline || !item) return NO;

    SEL setSel = NSSelectorFromString(@"setSelectedItems:");
    if (![timeline respondsToSelector:setSel]) {
        setSel = NSSelectorFromString(@"_setSelectedItems:");
    }
    if (![timeline respondsToSelector:setSel]) return NO;

    ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSel, @[item]);
    return YES;
}

static NSArray *SpliceKit_transitionRangeContexts(id timeline) {
    if (!timeline) return @[];

    NSMutableArray *contexts = [NSMutableArray array];

    SEL seqSel = @selector(sequence);
    id sequence = [timeline respondsToSelector:seqSel]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel)
        : nil;
    if (sequence) {
        SEL primarySel = @selector(primaryObject);
        if ([sequence respondsToSelector:primarySel]) {
            id primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, primarySel);
            if (primaryObj) [contexts addObject:primaryObj];
        }
        [contexts addObject:sequence];
    }

    [contexts addObject:timeline];
    return contexts;
}

static BOOL SpliceKit_transitionGetSelectedClipBounds(id timeline, double *outStart, double *outEnd) {
    if (!timeline || !outStart || !outEnd) return NO;

    NSArray *items = SpliceKit_transitionSelectedItems(timeline);
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return NO;

    id selectedItem = [items objectAtIndex:0];
    if (SpliceKit_transitionGetItemBounds(selectedItem, outStart, outEnd)) return YES;

    for (id context in SpliceKit_transitionRangeContexts(timeline)) {
        if (SpliceKit_transitionGetItemBoundsInContext(context, selectedItem, outStart, outEnd)) {
            return YES;
        }
    }

    return NO;
}

static NSArray *SpliceKit_transitionContainedItemsForSequence(id sequence) {
    if (!sequence) return nil;

    id itemsSource = nil;
    if ([sequence respondsToSelector:@selector(primaryObject)]) {
        id primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        if (primaryObj && [primaryObj respondsToSelector:@selector(containedItems)]) {
            itemsSource = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
        }
    }
    if (!itemsSource && [sequence respondsToSelector:@selector(containedItems)]) {
        itemsSource = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(containedItems));
    }

    return [itemsSource isKindOfClass:[NSArray class]] ? itemsSource : nil;
}

NSArray *SpliceKit_transitionContainedItems(id timeline) {
    if (!timeline) return nil;

    SEL seqSel = @selector(sequence);
    id sequence = [timeline respondsToSelector:seqSel]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel)
        : nil;
    return SpliceKit_transitionContainedItemsForSequence(sequence);
}

id SpliceKit_transitionFindRightClipInItems(NSArray *items, double timeSeconds, double frame) {
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return nil;
    Class transitionClass = objc_getClass("FFAnchoredTransition");
    id bestItem = nil;
    double bestStart = -DBL_MAX;
    for (id item in items) {
        if (transitionClass && [item isKindOfClass:transitionClass]) continue;

        NSString *className = NSStringFromClass([item class]) ?: @"";
        if ([className containsString:@"Gap"]) continue;

        double start = 0.0;
        double end = 0.0;
        if (!SpliceKit_transitionGetItemBounds(item, &start, &end)) continue;
        if (end < timeSeconds - (frame * 2.0)) continue;
        if (start > timeSeconds + (frame * 2.0)) continue;
        if (start > bestStart) {
            bestStart = start;
            bestItem = item;
        }
    }

    return bestItem;
}

id SpliceKit_transitionFindRightClipNearTime(id timeline, double timeSeconds, double frame) {
    return SpliceKit_transitionFindRightClipInItems(
        SpliceKit_transitionContainedItems(timeline), timeSeconds, frame);
}

static id SpliceKit_transitionFindLeftClipInItems(NSArray *items, double timeSeconds, double frame) {
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return nil;
    Class transitionClass = objc_getClass("FFAnchoredTransition");
    id bestItem = nil;
    double bestEnd = -DBL_MAX;
    for (id item in items) {
        if (transitionClass && [item isKindOfClass:transitionClass]) continue;

        NSString *className = NSStringFromClass([item class]) ?: @"";
        if ([className containsString:@"Gap"]) continue;

        double start = 0.0;
        double end = 0.0;
        if (!SpliceKit_transitionGetItemBounds(item, &start, &end)) continue;
        if (start > timeSeconds + (frame * 2.0)) continue;
        if (end > timeSeconds + (frame * 2.0)) continue;
        if (end > bestEnd) {
            bestEnd = end;
            bestItem = item;
        }
    }

    return bestItem;
}

id SpliceKit_transitionFindLeftClipNearTime(id timeline, double timeSeconds, double frame) {
    return SpliceKit_transitionFindLeftClipInItems(
        SpliceKit_transitionContainedItems(timeline), timeSeconds, frame);
}

NSArray *SpliceKit_transitionCandidateItems(id objects) {
    if (!objects) return @[];
    if ([objects isKindOfClass:[NSArray class]]) return (NSArray *)objects;
    if ([objects respondsToSelector:@selector(allObjects)]) {
        id all = ((id (*)(id, SEL))objc_msgSend)(objects, @selector(allObjects));
        if ([all isKindOfClass:[NSArray class]]) return (NSArray *)all;
    }
    return @[objects];
}

NSUInteger SpliceKit_transitionCount(id timeline) {
    NSArray *items = SpliceKit_transitionContainedItems(timeline);
    if (![items isKindOfClass:[NSArray class]]) return 0;

    Class transitionClass = objc_getClass("FFAnchoredTransition");
    NSUInteger count = 0;
    for (id item in items) {
        if (transitionClass && [item isKindOfClass:transitionClass]) {
            count++;
        }
    }
    return count;
}

BOOL SpliceKit_transitionExistsNearTime(id timeline, double timeSeconds, double tolerance) {
    NSArray *items = SpliceKit_transitionContainedItems(timeline);
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return NO;

    Class transitionClass = objc_getClass("FFAnchoredTransition");
    for (id item in items) {
        if (!(transitionClass && [item isKindOfClass:transitionClass])) continue;

        double start = 0.0;
        double end = 0.0;
        if (!SpliceKit_transitionGetItemBounds(item, &start, &end)) continue;
        if (start <= timeSeconds + tolerance && end >= timeSeconds - tolerance) {
            return YES;
        }
    }

    return NO;
}
