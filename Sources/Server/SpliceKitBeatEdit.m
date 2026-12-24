//
//  SpliceKitBeatEdit.m
//  Timing metadata of timeline clips, and trimming clips to the beat grid.
//

#import "SpliceKitServerInternal.h"

double SpliceKit_secondsFromTime(SpliceKit_CMTime t) {
    if (t.timescale <= 0) return 0.0;
    return (double)t.value / (double)t.timescale;
}

static BOOL SpliceKit_tryReadTimelineRange(id primaryObj, id item, SpliceKit_CMTimeRange *outRange) {
    if (!primaryObj || !item || !outRange) return NO;
    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primaryObj respondsToSelector:erSel]) return NO;
    @try {
        *outRange = ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(primaryObj, erSel, item);
        return outRange->start.timescale > 0 && outRange->duration.timescale > 0;
    } @catch (NSException *e) {}
    return NO;
}

static BOOL SpliceKit_tryReadLocalAudioRange(id item, SpliceKit_CMTimeRange *outRange) {
    if (!item || !outRange) return NO;

    SEL audioSel = NSSelectorFromString(@"audioClippedRange");
    if ([item respondsToSelector:audioSel]) {
        @try {
            SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(item, audioSel);
            if (range.start.timescale > 0 && range.duration.timescale > 0) {
                *outRange = range;
                return YES;
            }
        } @catch (NSException *e) {}
    }

    SEL clipSel = NSSelectorFromString(@"clippedRange");
    if ([item respondsToSelector:clipSel]) {
        @try {
            SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(item, clipSel);
            if (range.start.timescale > 0 && range.duration.timescale > 0) {
                *outRange = range;
                return YES;
            }
        } @catch (NSException *e) {}
    }

    return NO;
}

NSArray<NSNumber *> *SpliceKit_sortedUniqueSeconds(NSArray<NSNumber *> *values, double epsilon) {
    if (!values || values.count == 0) return @[];

    NSArray<NSNumber *> *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSNumber *> *unique = [NSMutableArray arrayWithCapacity:sorted.count];
    double last = 0.0;
    BOOL hasLast = NO;
    for (NSNumber *num in sorted) {
        double value = [num doubleValue];
        if (!isfinite(value)) continue;
        if (!hasLast || fabs(value - last) > epsilon) {
            [unique addObject:@(value)];
            last = value;
            hasLast = YES;
        }
    }
    return unique;
}

static NSArray<NSNumber *> *SpliceKit_copyTimingMetadataSecondsForType(id clip, NSInteger type) {
    if (!clip || ![clip respondsToSelector:@selector(newTimingMetadata)]) return @[];

    id timing = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(newTimingMetadata));
    if (!timing) return @[];

    SEL typeSel = NSSelectorFromString(@"newTimingMetadataForType:");
    if (![timing respondsToSelector:typeSel]) return @[];

    id entriesValue = ((id (*)(id, SEL, NSInteger))objc_msgSend)(timing, typeSel, type);
    NSArray *entries = SpliceKit_mixerArrayFromContainer(entriesValue);
    if (!entries || entries.count == 0) return @[];

    SEL timeSel = NSSelectorFromString(@"time");
    NSMutableArray<NSNumber *> *times = [NSMutableArray arrayWithCapacity:entries.count];
    for (id entry in entries) {
        if (![entry respondsToSelector:timeSel]) continue;
        @try {
            SpliceKit_CMTime time = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(entry, timeSel);
            double seconds = SpliceKit_secondsFromTime(time);
            if (isfinite(seconds)) [times addObject:@(seconds)];
        } @catch (NSException *e) {}
    }

    return SpliceKit_sortedUniqueSeconds(times, 0.0001);
}

static double SpliceKit_copyTimingMetadataTempo(id clip) {
    if (!clip || ![clip respondsToSelector:@selector(newTimingMetadata)]) return 0.0;

    id timing = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(newTimingMetadata));
    if (!timing) return 0.0;

    SEL typeSel = NSSelectorFromString(@"newTimingMetadataForType:");
    if (![timing respondsToSelector:typeSel]) return 0.0;

    id entriesValue = ((id (*)(id, SEL, NSInteger))objc_msgSend)(timing, typeSel, 8);
    NSArray *entries = SpliceKit_mixerArrayFromContainer(entriesValue);
    if (!entries || entries.count == 0) return 0.0;

    id first = entries.firstObject;
    if (!first) return 0.0;

    SEL dataSel = NSSelectorFromString(@"data");
    if (![first respondsToSelector:dataSel]) return 0.0;

    id data = ((id (*)(id, SEL))objc_msgSend)(first, dataSel);
    SEL valueSel = NSSelectorFromString(@"value");
    if (!data || ![data respondsToSelector:valueSel]) return 0.0;

    @try {
        return ((float (*)(id, SEL))objc_msgSend)(data, valueSel);
    } @catch (NSException *e) {}
    return 0.0;
}

NSArray<NSNumber *> *SpliceKit_translateTimingMetadataToTimeline(id clip,
                                                                        id primaryObj,
                                                                        NSString *gridMode,
                                                                        double *outStartSec,
                                                                        double *outEndSec,
                                                                        double *outTempo) {
    if (!clip || !primaryObj) return @[];

    SpliceKit_CMTimeRange timelineRange;
    if (!SpliceKit_tryReadTimelineRange(primaryObj, clip, &timelineRange)) return @[];

    SpliceKit_CMTimeRange localRange;
    if (!SpliceKit_tryReadLocalAudioRange(clip, &localRange)) return @[];

    double timelineStartSec = SpliceKit_secondsFromTime(timelineRange.start);
    double timelineDurationSec = SpliceKit_secondsFromTime(timelineRange.duration);
    double timelineEndSec = timelineStartSec + timelineDurationSec;
    double localStartSec = SpliceKit_secondsFromTime(localRange.start);
    double localDurationSec = SpliceKit_secondsFromTime(localRange.duration);
    double localEndSec = localStartSec + localDurationSec;

    if (outStartSec) *outStartSec = timelineStartSec;
    if (outEndSec) *outEndSec = timelineEndSec;
    if (outTempo) *outTempo = SpliceKit_copyTimingMetadataTempo(clip);

    NSArray<NSNumber *> *beats = SpliceKit_copyTimingMetadataSecondsForType(clip, 1);
    NSArray<NSNumber *> *bars = SpliceKit_copyTimingMetadataSecondsForType(clip, 2);
    NSArray<NSNumber *> *sections = SpliceKit_copyTimingMetadataSecondsForType(clip, 4);

    NSMutableArray<NSNumber *> *timelinePoints = [NSMutableArray array];
    NSString *mode = (gridMode ?: @"beat").lowercaseString;
    BOOL useBars = [mode isEqualToString:@"bar"];
    BOOL useSections = [mode isEqualToString:@"section"];
    BOOL useHalfBeats = [mode isEqualToString:@"half"] || [mode isEqualToString:@"half_beat"];
    BOOL useQuarterBeats = [mode isEqualToString:@"quarter"] || [mode isEqualToString:@"quarter_beat"];

    NSArray<NSNumber *> *base = beats;
    if (useBars) base = bars;
    if (useSections) base = sections;

    for (NSNumber *num in base) {
        double localSec = [num doubleValue];
        if (localSec + 0.0001 < localStartSec || localSec - 0.0001 > localEndSec) continue;
        double timelineSec = timelineStartSec + (localSec - localStartSec);
        if (timelineSec + 0.0001 < timelineStartSec || timelineSec - 0.0001 > timelineEndSec) continue;
        [timelinePoints addObject:@(timelineSec)];
    }

    if (useQuarterBeats && beats.count > 1) {
        for (NSUInteger i = 0; i + 1 < beats.count; i++) {
            double left = [beats[i] doubleValue];
            double right = [beats[i + 1] doubleValue];
            if (right <= left) continue;
            double delta = right - left;
            double quarter = left + (delta * 0.25);
            double midpoint = left + (delta * 0.5);
            double threeQuarter = left + (delta * 0.75);
            for (NSNumber *subdivision in @[@(quarter), @(midpoint), @(threeQuarter)]) {
                double localSec = [subdivision doubleValue];
                if (localSec + 0.0001 < localStartSec || localSec - 0.0001 > localEndSec) continue;
                double timelineSec = timelineStartSec + (localSec - localStartSec);
                if (timelineSec + 0.0001 < timelineStartSec || timelineSec - 0.0001 > timelineEndSec) continue;
                [timelinePoints addObject:@(timelineSec)];
            }
        }
    } else if (useHalfBeats && beats.count > 1) {
        for (NSUInteger i = 0; i + 1 < beats.count; i++) {
            double left = [beats[i] doubleValue];
            double right = [beats[i + 1] doubleValue];
            if (right <= left) continue;
            double midpoint = left + ((right - left) * 0.5);
            if (midpoint + 0.0001 < localStartSec || midpoint - 0.0001 > localEndSec) continue;
            double timelineSec = timelineStartSec + (midpoint - localStartSec);
            if (timelineSec + 0.0001 < timelineStartSec || timelineSec - 0.0001 > timelineEndSec) continue;
            [timelinePoints addObject:@(timelineSec)];
        }
    }

    return SpliceKit_sortedUniqueSeconds(timelinePoints, 0.0001);
}

BOOL SpliceKit_boolForSelector(id item, NSString *selectorName) {
    if (!item || selectorName.length == 0) return NO;
    SEL sel = NSSelectorFromString(selectorName);
    if (![item respondsToSelector:sel]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(item, sel);
    } @catch (NSException *e) {}
    return NO;
}

static NSInteger SpliceKit_laneForItem(id item) {
    if (!item) return 0;
    SEL laneSel = NSSelectorFromString(@"anchoredLane");
    if (![item respondsToSelector:laneSel]) return 0;
    @try {
        return (NSInteger)((long long (*)(id, SEL))objc_msgSend)(item, laneSel);
    } @catch (NSException *e) {}
    return 0;
}

NSString *SpliceKit_displayNameForItem(id item) {
    if (!item || ![item respondsToSelector:@selector(displayName)]) return @"";
    @try {
        id name = ((id (*)(id, SEL))objc_msgSend)(item, @selector(displayName));
        return name ?: @"";
    } @catch (NSException *e) {}
    return @"";
}

void SpliceKit_collectVisibleTimelineEntries(id item,
                                                    id primaryObj,
                                                    NSMutableArray<NSDictionary *> *out,
                                                    NSMutableSet<NSString *> *visited) {
    if (!item || !out || !visited) return;

    NSString *pointerKey = SpliceKit_handlePointerKey(item);
    if (pointerKey.length == 0 || [visited containsObject:pointerKey]) return;
    [visited addObject:pointerKey];
    BOOL skipSelf = SpliceKit_mixerIsSkippableItem(item);
    BOOL hasVideo = NO;
    BOOL isConnectedStoryline = NO;

    if (!skipSelf) {
        SpliceKit_CMTimeRange range;
        if (SpliceKit_tryReadTimelineRange(primaryObj, item, &range)) {
            double startSec = SpliceKit_secondsFromTime(range.start);
            double durationSec = SpliceKit_secondsFromTime(range.duration);
            double endSec = startSec + durationSec;
            if (isfinite(startSec) && isfinite(endSec) && endSec > startSec + 0.0001) {
                hasVideo = SpliceKit_boolForSelector(item, @"hasVideo");
                BOOL hasAudio = SpliceKit_boolForSelector(item, @"hasAudio");
                BOOL isAudioOnly = SpliceKit_boolForSelector(item, @"isAudioOnly");
                isConnectedStoryline = SpliceKit_boolForSelector(item, @"isConnectedStoryline");
                BOOL hasTimingMetadata = SpliceKit_boolForSelector(item, @"hasTimingMetadata");
                BOOL beatGridEnabled = SpliceKit_boolForSelector(item, @"beatGridEnabled");

                [out addObject:@{
                    @"item": item,
                    @"pointerKey": pointerKey,
                    @"name": SpliceKit_displayNameForItem(item),
                    @"start": @(startSec),
                    @"end": @(endSec),
                    @"lane": @(SpliceKit_laneForItem(item)),
                    @"hasVideo": @(hasVideo),
                    @"hasAudio": @(hasAudio),
                    @"isAudioOnly": @(isAudioOnly),
                    @"isConnectedStoryline": @(isConnectedStoryline),
                    @"hasTimingMetadata": @(hasTimingMetadata),
                    @"beatGridEnabled": @(beatGridEnabled),
                }];
            }
        }
    }

    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    NSArray *anchored = [item respondsToSelector:anchoredSel]
        ? SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(item, anchoredSel))
        : nil;

    SEL containedSel = NSSelectorFromString(@"containedItems");
    NSArray *contained = [item respondsToSelector:containedSel]
        ? SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(item, containedSel))
        : nil;

    BOOL recurseContained = isConnectedStoryline || (!hasVideo && SpliceKit_mixerIsCollectionLike(item));
    if (recurseContained) {
        for (id child in contained) {
            SpliceKit_collectVisibleTimelineEntries(child, primaryObj, out, visited);
        }
    }
    for (id child in anchored) {
        SpliceKit_collectVisibleTimelineEntries(child, primaryObj, out, visited);
    }
}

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

static NSDictionary *SpliceKit_buildVisibleEntryContextForSequence(id sequence) {
    if (!sequence) {
        return @{@"error": @"Missing sequence"};
    }

    id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    if (!primaryObj) {
        return @{@"error": @"Sequence has no primary storyline"};
    }

    NSArray *rootItems = SpliceKit_mixerArrayFromContainer(
        ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems))) ?: @[];
    NSMutableArray<NSDictionary *> *visibleEntries = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    for (id item in rootItems) {
        SpliceKit_collectVisibleTimelineEntries(item, primaryObj, visibleEntries, visited);
    }

    return @{
        @"sequence": sequence,
        @"primaryObject": primaryObj,
        @"visibleEntries": visibleEntries,
        @"sequenceName": SpliceKit_displayNameForItem(sequence) ?: @"",
    };
}

NSDictionary *SpliceKit_findVisibleEntryContextNamed(NSString *projectName) {
    if (projectName.length == 0) {
        return @{@"error": @"Missing project name"};
    }

    id sequence = SpliceKit_findSequenceNamedInActiveLibraries(projectName);
    if (!sequence) {
        return @{@"error": [NSString stringWithFormat:@"Couldn't find sequence named \"%@\"", projectName]};
    }

    return SpliceKit_buildVisibleEntryContextForSequence(sequence);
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

NSDictionary *SpliceKit_handleTrimClipsToBeats(NSDictionary *params) {
    NSString *sourceHandle = [params[@"sourceHandle"] isKindOfClass:[NSString class]] ? params[@"sourceHandle"] : nil;
    NSArray *targetHandles = [params[@"targetHandles"] isKindOfClass:[NSArray class]] ? params[@"targetHandles"] : nil;
    NSString *grid = [params[@"grid"] isKindOfClass:[NSString class]] ? [params[@"grid"] lowercaseString] : @"beat";
    NSString *targetMode = [params[@"targetMode"] isKindOfClass:[NSString class]]
        ? [params[@"targetMode"] lowercaseString] : @"auto";
    BOOL randomize = [params[@"randomize"] boolValue];
    BOOL dryRun = [params[@"dryRun"] boolValue];
    NSInteger randomMinStep = params[@"randomMinStep"] ? [params[@"randomMinStep"] integerValue] : 1;
    NSInteger randomMaxStep = params[@"randomMaxStep"] ? [params[@"randomMaxStep"] integerValue] : 4;
    long long randomSeed = params[@"randomSeed"] ? [params[@"randomSeed"] longLongValue] : 1337;
    double minTrimSeconds = params[@"minTrimSeconds"] ? [params[@"minTrimSeconds"] doubleValue] : -1.0;
    double minResultDuration = params[@"minResultDuration"] ? [params[@"minResultDuration"] doubleValue] : -1.0;
    __block double effectiveMinTrimSeconds = minTrimSeconds;
    __block double effectiveMinResultDuration = minResultDuration;

    if ([grid isEqualToString:@"random"]) {
        grid = @"beat";
        randomize = YES;
    } else if ([grid isEqualToString:@"random_half"] || [grid isEqualToString:@"random_half_beat"]) {
        grid = @"half_beat";
        randomize = YES;
    } else if ([grid isEqualToString:@"random_quarter"] || [grid isEqualToString:@"random_quarter_beat"]) {
        grid = @"quarter_beat";
        randomize = YES;
    }

    NSSet *allowed = [NSSet setWithArray:@[@"beat", @"half", @"half_beat", @"quarter", @"quarter_beat", @"bar", @"section"]];
    if (![allowed containsObject:grid]) {
        return @{@"error": @"grid must be one of: beat, half_beat, quarter_beat, bar, section, random, random_half_beat, random_quarter_beat"};
    }
    if (![@[@"auto", @"selected", @"overlay", @"all"] containsObject:targetMode]) {
        return @{@"error": @"targetMode must be one of: auto, selected, overlay, all"};
    }

    if (randomMinStep < 1) randomMinStep = 1;
    if (randomMaxStep < randomMinStep) randomMaxStep = randomMinStep;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            id sequence = [timeline respondsToSelector:@selector(sequence)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
            if (!sequence) { result = @{@"error": @"No sequence in timeline"}; return; }

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
            if (!primaryObj) { result = @{@"error": @"Cannot access primary storyline"}; return; }

            SpliceKit_CMTime frameDuration = {100, 3000, 1, 0};
            SEL fdSel = NSSelectorFromString(@"frameDuration");
            if ([sequence respondsToSelector:fdSel]) {
                SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, fdSel);
                if (fd.timescale > 0 && fd.value > 0) frameDuration = fd;
            }
            double frameSeconds = MAX(0.001, SpliceKit_secondsFromTime(frameDuration));
            if (effectiveMinTrimSeconds < 0.0) effectiveMinTrimSeconds = frameSeconds;
            if (effectiveMinResultDuration < 0.0) effectiveMinResultDuration = frameSeconds * 2.0;

            NSArray *rootItems = SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems)));
            if (!rootItems || rootItems.count == 0) {
                result = @{@"error": @"No clips found in timeline"};
                return;
            }

            NSMutableArray<NSDictionary *> *visibleEntries = [NSMutableArray array];
            NSMutableSet<NSString *> *visited = [NSMutableSet set];
            for (id item in rootItems) {
                SpliceKit_collectVisibleTimelineEntries(item, primaryObj, visibleEntries, visited);
            }
            if (visibleEntries.count == 0) {
                result = @{@"error": @"No visible timeline items found"};
                return;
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
                    result = @{@"error": [NSString stringWithFormat:@"Source handle not found: %@", sourceHandle]};
                    return;
                }
                sourceKey = SpliceKit_handlePointerKey(sourceObj);
                for (NSDictionary *entry in visibleEntries) {
                    if ([entry[@"pointerKey"] isEqualToString:sourceKey]) {
                        sourceEntry = entry;
                        break;
                    }
                }
                if (!sourceEntry) {
                    result = @{@"error": @"Source clip is not visible in the active timeline"};
                    return;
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
                    result = @{@"error": @"No beat-detected audio clip found in the active timeline. Select one or pass sourceHandle."};
                    return;
                }
                sourceKey = sourceEntry[@"pointerKey"];
            }

            id sourceItem = sourceEntry[@"item"];
            if (!SpliceKit_boolForSelector(sourceItem, @"hasTimingMetadata")) {
                result = @{@"error": @"Source clip does not have Apple timing metadata. Run beat detection on it first."};
                return;
            }
            SpliceKit_CMTimeRange sourceClipRange = SpliceKit_clipRangeForItem(sourceItem);

            double sourceStartSec = 0.0;
            double sourceEndSec = 0.0;
            double tempo = 0.0;
            NSArray<NSNumber *> *rawTimelineGrid = SpliceKit_translateTimingMetadataToTimeline(
                sourceItem, primaryObj, grid, &sourceStartSec, &sourceEndSec, &tempo);
            if (rawTimelineGrid.count == 0) {
                result = @{@"error": @"Source clip has no usable timing metadata for the requested grid"};
                return;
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
                result = @{@"error": @"Source clip has no frame-quantized timing metadata for the requested grid"};
                return;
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
                result = @{@"error": @"No target video clips found to trim"};
                return;
            }

            [targetEntries sortUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
                NSComparisonResult startCmp = [lhs[@"start"] compare:rhs[@"start"]];
                if (startCmp != NSOrderedSame) return startCmp;
                return [lhs[@"lane"] compare:rhs[@"lane"]];
            }];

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
                double maxMarker = clipEnd - effectiveMinTrimSeconds + 0.0001;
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
                    return !(marker - clipStart >= effectiveMinResultDuration);
                });
                end = SpliceKit_beatGridPartition(timelineGrid, first, end, ^BOOL(double marker) {
                    return clipEnd - marker >= effectiveMinTrimSeconds;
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

            NSUInteger applied = 0;
            SEL trimSel = NSSelectorFromString(
                @"operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:trimFlags:temporalResolutionMode:animationHint:error:");
            if (!dryRun && planned > 0 && [sequence respondsToSelector:trimSel]) {
                if ([sequence respondsToSelector:@selector(beginEditing)]) {
                    ((void (*)(id, SEL))objc_msgSend)(sequence, @selector(beginEditing));
                }

                NSMethodSignature *sig = [sequence methodSignatureForSelector:trimSel];
                for (NSMutableDictionary *entry in plan) {
                    if (![entry[@"status"] isEqualToString:@"planned"]) continue;

                    id item = entry[@"item"];
                    NSArray *clipArray = @[item];
                    id nilValue = nil;
                    int edgeType = 0;
                    int trimCommand = 1;
                    int trimFlags = 2;
                    int temporalRes = 0;
                    id animHint = nil;
                    void *errorPtr = NULL;
                    double trimAmount = [entry[@"trimAmount"] doubleValue];
                    SpliceKit_CMTime delta = SpliceKit_buildCMTime(-trimAmount, timeline);

                    BOOL ok = NO;
                    @try {
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:sequence];
                        [inv setSelector:trimSel];
                        [inv setArgument:&nilValue atIndex:2];
                        [inv setArgument:&clipArray atIndex:3];
                        [inv setArgument:&edgeType atIndex:4];
                        [inv setArgument:&delta atIndex:5];
                        [inv setArgument:&trimCommand atIndex:6];
                        [inv setArgument:&trimFlags atIndex:7];
                        [inv setArgument:&temporalRes atIndex:8];
                        [inv setArgument:&animHint atIndex:9];
                        [inv setArgument:&errorPtr atIndex:10];
                        [inv invoke];
                        [inv getReturnValue:&ok];
                    } @catch (NSException *e) {
                        entry[@"status"] = @"failed";
                        entry[@"reason"] = e.reason ?: @"trim invocation failed";
                    }

                    if (ok) {
                        entry[@"status"] = @"applied";
                        applied++;
                    } else if (!entry[@"reason"]) {
                        entry[@"status"] = @"failed";
                        entry[@"reason"] = @"operationTrimEdit returned NO";
                    }
                    [entry removeObjectForKey:@"item"];
                }

                if ([sequence respondsToSelector:@selector(endEditing)]) {
                    ((void (*)(id, SEL))objc_msgSend)(sequence, @selector(endEditing));
                }
            } else {
                for (NSMutableDictionary *entry in plan) {
                    [entry removeObjectForKey:@"item"];
                }
            }

            NSMutableArray *gridPreview = [NSMutableArray array];
            NSUInteger previewCount = MIN((NSUInteger)12, timelineGrid.count);
            for (NSUInteger i = 0; i < previewCount; i++) {
                [gridPreview addObject:timelineGrid[i]];
            }

            result = @{
                @"status": @"ok",
                @"dryRun": @(dryRun),
                @"grid": grid,
                @"targetMode": targetMode,
                @"randomize": @(randomize),
                @"randomSeed": @(randomSeed),
                @"source": @{
                    @"handle": SpliceKit_storeHandle(sourceItem),
                    @"name": sourceEntry[@"name"] ?: @"",
                    @"start": @(sourceStartSec),
                    @"end": @(sourceEndSec),
                    @"tempo": @(tempo),
                    @"beatGridEnabled": sourceEntry[@"beatGridEnabled"] ?: @NO,
                },
                @"gridPointCount": @(timelineGrid.count),
                @"gridPreview": gridPreview,
                @"targetCount": @(targetEntries.count),
                @"planned": @(planned),
                @"applied": @(applied),
                @"plan": plan,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to trim clips to beats"};
}
