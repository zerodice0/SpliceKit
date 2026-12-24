//
//  SpliceKitBeatEditTiming.m
//  Reads clip timing metadata and collects visible timeline entries.
//

#import "SpliceKitBeatEditInternal.h"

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
