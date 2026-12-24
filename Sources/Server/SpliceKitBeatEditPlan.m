//
//  SpliceKitBeatEditPlan.m
//  Selects beat trim targets and computes their new clip ends.
//

#import "SpliceKitBeatEditInternal.h"

uint64_t SpliceKit_nextRandom(uint64_t *state) {
    *state = (*state * 6364136223846793005ULL) + 1442695040888963407ULL;
    return *state;
}

NSInteger SpliceKit_chooseRandomAssemblyStep(NSInteger segmentMinStep,
                                                    NSInteger segmentMaxStep,
                                                    NSDictionary<NSNumber *, NSNumber *> *stepWeights,
                                                    uint64_t *rngState) {
    if (segmentMinStep < 1) segmentMinStep = 1;
    if (segmentMaxStep < segmentMinStep) segmentMaxStep = segmentMinStep;

    NSInteger totalWeight = 0;
    if (stepWeights.count > 0) {
        for (NSInteger step = segmentMinStep; step <= segmentMaxStep; step++) {
            NSInteger weight = [stepWeights[@(step)] integerValue];
            if (weight > 0) totalWeight += weight;
        }
    }

    if (totalWeight > 0) {
        NSInteger pick = (NSInteger)(SpliceKit_nextRandom(rngState) % (uint64_t)totalWeight);
        NSInteger cumulative = 0;
        for (NSInteger step = segmentMinStep; step <= segmentMaxStep; step++) {
            NSInteger weight = [stepWeights[@(step)] integerValue];
            if (weight <= 0) continue;
            cumulative += weight;
            if (pick < cumulative) return step;
        }
    }

    if (segmentMaxStep <= segmentMinStep) return segmentMinStep;
    NSInteger span = segmentMaxStep - segmentMinStep + 1;
    return segmentMinStep + (NSInteger)(SpliceKit_nextRandom(rngState) % (uint64_t)span);
}

static NSUInteger SpliceKit_beatGridPartition(NSArray<NSNumber *> *grid, NSUInteger first, NSUInteger end,
                                               BOOL (^beforeBoundary)(double)) {
    while (first < end) {
        NSUInteger mid = first + (end - first) / 2;
        if (beforeBoundary([grid[mid] doubleValue])) first = mid + 1;
        else end = mid;
    }
    return first;
}

NSDictionary *SpliceKit_collectBeatTrimTargets(const SpliceKit_BeatTrimOptions *options,
    double *effectiveMinTrimSeconds, double *effectiveMinResultDuration, SpliceKit_BeatTrimTargets *targets) {
    NSString *sourceHandle = options->sourceHandle;
    NSArray *targetHandles = options->targetHandles;
    NSString *grid = options->grid;
    NSString *targetMode = options->targetMode;

    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) { return @{@"error": @"No active timeline module"}; }

    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
    if (!sequence) { return @{@"error": @"No sequence in timeline"}; }

    id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    if (!primaryObj) { return @{@"error": @"Cannot access primary storyline"}; }

    SpliceKit_CMTime frameDuration = {100, 3000, 1, 0};
    SEL fdSel = NSSelectorFromString(@"frameDuration");
    if ([sequence respondsToSelector:fdSel]) {
        SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, fdSel);
        if (fd.timescale > 0 && fd.value > 0) frameDuration = fd;
    }
    double frameSeconds = MAX(0.001, SpliceKit_secondsFromTime(frameDuration));
    if (*effectiveMinTrimSeconds < 0.0) *effectiveMinTrimSeconds = frameSeconds;
    if (*effectiveMinResultDuration < 0.0) *effectiveMinResultDuration = frameSeconds * 2.0;

    NSArray *rootItems = SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems)));
    if (!rootItems || rootItems.count == 0) {
        return @{@"error": @"No clips found in timeline"};
    }

    NSMutableArray<NSDictionary *> *visibleEntries = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    for (id item in rootItems) {
        SpliceKit_collectVisibleTimelineEntries(item, primaryObj, visibleEntries, visited);
    }
    if (visibleEntries.count == 0) {
        return @{@"error": @"No visible timeline items found"};
    }

    NSArray *selectedItems = nil;
    NSMutableSet<NSString *> *selectedKeys = [NSMutableSet set];
    SEL selectedSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if ([timeline respondsToSelector:selectedSel]) {
        id selItems = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, selectedSel, NO, NO);
        selectedItems = SpliceKit_mixerArrayFromContainer(selItems);
    } else if ([timeline respondsToSelector:@selector(selectedItems)]) {
        selectedItems = SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedItems)));
    }
    for (id selectedItem in selectedItems) {
        NSString *pointerKey = SpliceKit_handlePointerKey(selectedItem);
        if (pointerKey.length > 0) [selectedKeys addObject:pointerKey];
    }

    NSDictionary *sourceEntry = nil;
    NSString *sourceKey = nil;
    if (sourceHandle.length > 0) {
        id sourceObj = SpliceKit_resolveHandle(sourceHandle);
        if (!sourceObj) {
            return @{@"error": [NSString stringWithFormat:@"Source handle not found: %@", sourceHandle]};
        }
        sourceKey = SpliceKit_handlePointerKey(sourceObj);
        for (NSDictionary *entry in visibleEntries) {
            if ([entry[@"pointerKey"] isEqualToString:sourceKey]) {
                sourceEntry = entry;
                break;
            }
        }
        if (!sourceEntry) {
            return @{@"error": @"Source clip is not visible in the active timeline"};
        }
    } else {
        NSArray *orderedEntries = [visibleEntries sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
            return [lhs[@"start"] compare:rhs[@"start"]];
        }];
        for (NSDictionary *entry in orderedEntries) {
            if (![selectedKeys containsObject:entry[@"pointerKey"]]) continue;
            if (![entry[@"hasTimingMetadata"] boolValue] || ![entry[@"hasAudio"] boolValue]) continue;
            sourceEntry = entry;
            break;
        }
        if (!sourceEntry) {
            for (NSDictionary *entry in orderedEntries) {
                if (![entry[@"hasTimingMetadata"] boolValue] || ![entry[@"hasAudio"] boolValue]) continue;
                if (![entry[@"beatGridEnabled"] boolValue]) continue;
                sourceEntry = entry;
                break;
            }
        }
        if (!sourceEntry) {
            for (NSDictionary *entry in orderedEntries) {
                if ([entry[@"hasTimingMetadata"] boolValue] && [entry[@"hasAudio"] boolValue]) {
                    sourceEntry = entry;
                    break;
                }
            }
        }
        if (!sourceEntry) {
            return @{@"error": @"No beat-detected audio clip found in the active timeline. Select one or pass sourceHandle."};
        }
        sourceKey = sourceEntry[@"pointerKey"];
    }

    id sourceItem = sourceEntry[@"item"];
    if (!SpliceKit_boolForSelector(sourceItem, @"hasTimingMetadata")) {
        return @{@"error": @"Source clip does not have Apple timing metadata. Run beat detection on it first."};
    }
    SpliceKit_CMTimeRange sourceClipRange = SpliceKit_clipRangeForItem(sourceItem);

    double sourceStartSec = 0.0;
    double sourceEndSec = 0.0;
    double tempo = 0.0;
    NSArray<NSNumber *> *rawTimelineGrid = SpliceKit_translateTimingMetadataToTimeline(
        sourceItem, primaryObj, grid, &sourceStartSec, &sourceEndSec, &tempo);
    if (rawTimelineGrid.count == 0) {
        return @{@"error": @"Source clip has no usable timing metadata for the requested grid"};
    }

    NSMutableArray<NSNumber *> *quantizedTimelineGrid = [NSMutableArray arrayWithCapacity:rawTimelineGrid.count];
    for (NSNumber *markerNum in rawTimelineGrid) {
        double markerSec = SpliceKit_quantizeSecondsToFrameGrid([markerNum doubleValue], frameSeconds);
        if (markerSec > 0.0) [quantizedTimelineGrid addObject:@(markerSec)];
    }
    double alignmentTolerance = frameSeconds * 0.25;
    NSArray<NSNumber *> *timelineGrid = SpliceKit_sortedUniqueSeconds(
        quantizedTimelineGrid, alignmentTolerance);
    if (timelineGrid.count == 0) {
        return @{@"error": @"Source clip has no frame-quantized timing metadata for the requested grid"};
    }

    NSMutableSet<NSString *> *requestedTargetKeys = [NSMutableSet set];
    for (id handleValue in targetHandles) {
        if (![handleValue isKindOfClass:[NSString class]]) continue;
        id targetObj = SpliceKit_resolveHandle(handleValue);
        NSString *pointerKey = SpliceKit_handlePointerKey(targetObj);
        if (pointerKey.length > 0) [requestedTargetKeys addObject:pointerKey];
    }

    BOOL haveSelectedVideoTargets = NO;
    BOOL haveOverlayTargets = NO;
    NSInteger sourceLane = [sourceEntry[@"lane"] integerValue];
    BOOL sourceIsAudioOnly = [sourceEntry[@"hasAudio"] boolValue] && ![sourceEntry[@"hasVideo"] boolValue];
    for (NSDictionary *entry in visibleEntries) {
        if ([entry[@"pointerKey"] isEqualToString:sourceKey]) continue;
        if (![entry[@"hasVideo"] boolValue]) continue;
        if ([entry[@"isConnectedStoryline"] boolValue]) continue;
        if ([selectedKeys containsObject:entry[@"pointerKey"]]) haveSelectedVideoTargets = YES;
        if ([entry[@"lane"] integerValue] != sourceLane) haveOverlayTargets = YES;
    }

    NSMutableArray<NSDictionary *> *targetEntries = [NSMutableArray array];
    for (NSDictionary *entry in visibleEntries) {
        NSString *pointerKey = entry[@"pointerKey"];
        if ([pointerKey isEqualToString:sourceKey]) continue;
        if (![entry[@"hasVideo"] boolValue]) continue;
        if ([entry[@"isConnectedStoryline"] boolValue]) continue;

        if (requestedTargetKeys.count > 0) {
            if (![requestedTargetKeys containsObject:pointerKey]) continue;
        } else if ([targetMode isEqualToString:@"selected"]) {
            if (![selectedKeys containsObject:pointerKey]) continue;
        } else if ([targetMode isEqualToString:@"overlay"]) {
            if ([entry[@"lane"] integerValue] == sourceLane) continue;
        } else if ([targetMode isEqualToString:@"auto"]) {
            if (haveSelectedVideoTargets) {
                if (![selectedKeys containsObject:pointerKey]) continue;
            } else if (sourceIsAudioOnly && haveOverlayTargets) {
                if ([entry[@"lane"] integerValue] == sourceLane) continue;
            }
        }

        [targetEntries addObject:entry];
    }

    if (targetEntries.count == 0) {
        return @{@"error": @"No target video clips found to trim"};
    }

    [targetEntries sortUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
        NSComparisonResult startCmp = [lhs[@"start"] compare:rhs[@"start"]];
        if (startCmp != NSOrderedSame) return startCmp;
        return [lhs[@"lane"] compare:rhs[@"lane"]];
    }];

    targets->timeline = timeline;
    targets->sequence = sequence;
    targets->sourceEntry = sourceEntry;
    targets->sourceItem = sourceItem;
    targets->sourceStartSec = sourceStartSec;
    targets->sourceEndSec = sourceEndSec;
    targets->tempo = tempo;
    targets->alignmentTolerance = alignmentTolerance;
    targets->timelineGrid = timelineGrid;
    targets->targetEntries = targetEntries;
    return nil;
}

NSMutableArray<NSDictionary *> *SpliceKit_planBeatTrims(const SpliceKit_BeatTrimOptions *options,
    const SpliceKit_BeatTrimTargets *targets, const double *effectiveMinTrimSeconds,
    const double *effectiveMinResultDuration, NSUInteger *plannedOut) {
    BOOL randomize = options->randomize;
    NSInteger randomMinStep = options->randomMinStep;
    NSInteger randomMaxStep = options->randomMaxStep;
    long long randomSeed = options->randomSeed;
    double alignmentTolerance = targets->alignmentTolerance;
    NSArray<NSNumber *> *timelineGrid = targets->timelineGrid;
    NSArray<NSDictionary *> *targetEntries = targets->targetEntries;

    NSMutableArray<NSDictionary *> *plan = [NSMutableArray array];
    uint64_t rngState = (uint64_t)randomSeed;
    NSUInteger planned = 0;
    NSUInteger beatCount = timelineGrid.count;

    for (NSDictionary *entry in targetEntries) {
        double clipStart = [entry[@"start"] doubleValue];
        double clipEnd = [entry[@"end"] doubleValue];
        double currentDuration = clipEnd - clipStart;
        NSString *name = entry[@"name"] ?: @"";
        NSString *handle = SpliceKit_storeHandle(entry[@"item"]);

        NSUInteger endBeat = SpliceKit_beatGridPartition(timelineGrid, 0, beatCount, ^BOOL(double marker) {
            return marker < clipEnd;
        });
        BOOL alreadyAligned =
            (endBeat < beatCount && fabs([timelineGrid[endBeat] doubleValue] - clipEnd) <= alignmentTolerance) ||
            (endBeat > 0 && fabs([timelineGrid[endBeat - 1] doubleValue] - clipEnd) <= alignmentTolerance);
        if (alreadyAligned) {
            [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                @"handle": handle,
                @"name": name,
                @"start": @(clipStart),
                @"end": @(clipEnd),
                @"status": @"skipped",
                @"reason": @"Clip already ends on a beat boundary",
            }]];
            continue;
        }

        // The sorted grid is already deduplicated at the same tolerance.
        double minMarker = clipStart + 0.0001;
        double maxMarker = clipEnd - *effectiveMinTrimSeconds + 0.0001;
        NSUInteger first = SpliceKit_beatGridPartition(timelineGrid, 0, beatCount, ^BOOL(double marker) {
            return marker <= minMarker;
        });
        NSUInteger end = SpliceKit_beatGridPartition(timelineGrid, first, beatCount, ^BOOL(double marker) {
            return marker < maxMarker;
        });

        if (first == end) {
            [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                @"handle": handle,
                @"name": name,
                @"start": @(clipStart),
                @"end": @(clipEnd),
                @"status": @"skipped",
                @"reason": @"No beat boundary falls inside the current clip range",
            }]];
            continue;
        }

        if (randomize) {
            NSInteger lastIndex = (NSInteger)(end - first) - 1;
            NSInteger minDistanceFromEnd = MAX(1, randomMinStep);
            NSInteger maxDistanceFromEnd = MAX(minDistanceFromEnd, randomMaxStep);
            NSInteger minIndex = MAX(0, lastIndex - maxDistanceFromEnd + 1);
            NSInteger maxIndex = MAX(minIndex, lastIndex - minDistanceFromEnd + 1);
            end = first + (NSUInteger)maxIndex + 1;
            first += (NSUInteger)minIndex;
        }

        // Apply the exact duration checks after selecting the random step window.
        first = SpliceKit_beatGridPartition(timelineGrid, first, end, ^BOOL(double marker) {
            return !(marker - clipStart >= *effectiveMinResultDuration);
        });
        end = SpliceKit_beatGridPartition(timelineGrid, first, end, ^BOOL(double marker) {
            return clipEnd - marker >= *effectiveMinTrimSeconds;
        });
        if (first == end) {
            [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                @"handle": handle,
                @"name": name,
                @"start": @(clipStart),
                @"end": @(clipEnd),
                @"status": @"skipped",
                @"reason": randomize ? @"No random beat candidate satisfied the duration constraints"
                                     : @"The available beat boundaries would create a clip that is too short",
            }]];
            continue;
        }

        NSUInteger targetIndex = randomize
            ? first + (NSUInteger)(SpliceKit_nextRandom(&rngState) % (end - first))
            : end - 1;
        double targetSec = [timelineGrid[targetIndex] doubleValue];
        double trimAmount = clipEnd - targetSec;
        [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
            @"handle": handle,
            @"name": name,
            @"start": @(clipStart),
            @"end": @(clipEnd),
            @"targetEnd": @(targetSec),
            @"oldDuration": @(currentDuration),
            @"newDuration": @(targetSec - clipStart),
            @"trimAmount": @(trimAmount),
            @"status": @"planned",
            @"item": entry[@"item"],
        }]];
        planned++;
    }

    *plannedOut = planned;
    return plan;
}
