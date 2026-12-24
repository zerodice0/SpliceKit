//
//  SpliceKitAssemblyPlan.m
//  Selects clips and builds segments along the requested beat grid.
//

#import "SpliceKitAssemblyInternal.h"

typedef struct {
    NSInteger step;
    __uint128_t cumulativeWeight;
} SpliceKit_WeightedStep;

static NSInteger SpliceKit_chooseAssemblyStep(NSInteger minStep, NSInteger maxStep,
    const SpliceKit_WeightedStep *steps, NSUInteger count, uint64_t *state) {
    if (!count) {
        if (minStep == maxStep) return minStep;
        return minStep + (NSInteger)(SpliceKit_nextRandom(state) % (uint64_t)(maxStep - minStep + 1));
    }
    __uint128_t total = steps[count - 1].cumulativeWeight;
    __uint128_t pick = SpliceKit_nextRandom(state);
    if (total > UINT64_MAX) pick = (pick << 64) | SpliceKit_nextRandom(state);
    pick %= total;
    NSUInteger first = 0;
    while (first < count) {
        NSUInteger mid = first + (count - first) / 2;
        if (pick >= steps[mid].cumulativeWeight) first = mid + 1;
        else count = mid;
    }
    return steps[first].step;
}

NSDictionary *SpliceKit_planAssemblySegments(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates, SpliceKit_AssemblyPlan *assemblyPlan) {
    NSString *grid = options->grid;
    NSString *buildMode = options->buildMode;
    NSInteger stepLimit = (NSInteger)(candidates->sortedBoundaries.count - 1);
    NSInteger segmentMinStep = MIN(options->segmentMinStep, stepLimit);
    NSInteger segmentMaxStep = MIN(options->segmentMaxStep, stepLimit);
    NSInteger maxSegments = options->maxSegments;
    long long randomSeed = options->randomSeed;
    BOOL allowClipReuse = options->allowClipReuse;
    NSDictionary<NSNumber *, NSNumber *> *stepWeights = options->stepWeights;
    NSArray<NSNumber *> *sortedBoundaries = candidates->sortedBoundaries;
    NSArray<NSMutableDictionary *> *clipPool = candidates->clipPool;
    NSMutableArray<NSNumber *> *keys = [NSMutableArray array];
    for (NSNumber *key in stepWeights) {
        if (key.integerValue >= segmentMinStep && key.integerValue <= segmentMaxStep) [keys addObject:key];
    }
    [keys sortUsingSelector:@selector(compare:)];
    __attribute__((objc_precise_lifetime)) NSMutableData *weights = keys.count
        ? [NSMutableData dataWithLength:keys.count * sizeof(SpliceKit_WeightedStep)] : nil;
    SpliceKit_WeightedStep *steps = weights.mutableBytes;
    __uint128_t totalWeight = 0;
    for (NSUInteger i = 0; i < keys.count; i++) {
        NSNumber *key = keys[i];
        totalWeight += [stepWeights[key] unsignedLongLongValue];
        steps[i] = (SpliceKit_WeightedStep){key.integerValue, totalWeight};
    }

    NSMutableArray<NSMutableDictionary *> *plan = [NSMutableArray array];
    NSMutableSet<NSString *> *usedClipKeys = [NSMutableSet set];
    NSUInteger assignedClipCount = 0;
    NSUInteger gapCount = 0;
    uint64_t rngState = (uint64_t)randomSeed;
    BOOL isHalfBeatGrid = [grid isEqualToString:@"half_beat"] || [grid isEqualToString:@"half"];
    BOOL forceNextHalfBeat = NO;
    for (NSUInteger boundaryIndex = 0; boundaryIndex + 1 < sortedBoundaries.count;) {
        NSInteger requestedStep;
        if (forceNextHalfBeat) {
            // Second half of a half-beat pair — force step=1 so the pair
            // resolves on a whole-beat boundary.
            requestedStep = 1;
            forceNextHalfBeat = NO;
        } else {
            requestedStep = SpliceKit_chooseAssemblyStep(segmentMinStep, segmentMaxStep, steps, keys.count, &rngState);
            if (requestedStep == 1 && isHalfBeatGrid && segmentMaxStep > 1) {
                // Half-beats always come in pairs.
                forceNextHalfBeat = YES;
            }
        }
        NSUInteger maxRemaining = sortedBoundaries.count - 1 - boundaryIndex;
        if ((NSUInteger)requestedStep > maxRemaining) requestedStep = (NSInteger)maxRemaining;

        double startSec = [sortedBoundaries[boundaryIndex] doubleValue];
        NSMutableArray<NSMutableDictionary *> *eligible = nil;
        double segmentDuration = 0.0;
        double endSec = startSec;
        NSUInteger nextBoundaryIndex = NSNotFound;

        double longest = 0;
        for (NSDictionary *candidate in clipPool) {
            if (!allowClipReuse && [usedClipKeys containsObject:candidate[@"pointerKey"]]) continue;
            longest = MAX(longest, [candidate[@"durationSeconds"] doubleValue]);
        }
        NSUInteger first = boundaryIndex + 1, end = boundaryIndex + (NSUInteger)requestedStep + 1;
        while (first < end) {
            NSUInteger mid = first + (end - first) / 2;
            if ([sortedBoundaries[mid] doubleValue] - startSec <= longest + 0.0001) first = mid + 1;
            else end = mid;
        }
        if (first > boundaryIndex + 1) {
            nextBoundaryIndex = first - 1;
            endSec = [sortedBoundaries[nextBoundaryIndex] doubleValue];
            segmentDuration = endSec - startSec;
            requestedStep = (NSInteger)(nextBoundaryIndex - boundaryIndex);
            eligible = [NSMutableArray array];
            for (NSMutableDictionary *candidate in clipPool) {
                if (!allowClipReuse && [usedClipKeys containsObject:candidate[@"pointerKey"]]) continue;
                if ([candidate[@"durationSeconds"] doubleValue] + 0.0001 >= segmentDuration) {
                    [eligible addObject:candidate];
                }
            }
        }

        if (eligible.count == 0) {
            NSUInteger fallbackNextIndex = MIN(sortedBoundaries.count - 1, boundaryIndex + 1);
            if (fallbackNextIndex <= boundaryIndex) break;

            gapCount++;
            [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                @"segmentIndex": @(plan.count),
                @"timelineStartSeconds": @(startSec),
                @"durationSeconds": @([sortedBoundaries[fallbackNextIndex] doubleValue] - startSec),
                @"clipName": [NSString stringWithFormat:@"Gap %lu", (unsigned long)(plan.count + 1)],
                @"status": @"gap",
            }]];
            boundaryIndex = fallbackNextIndex;
            if (maxSegments > 0 && (NSInteger)plan.count >= maxSegments) break;
            continue;
        }

        NSMutableDictionary *chosen = nil;
        while (eligible.count > 0) {
            NSUInteger choiceIndex = (NSUInteger)(SpliceKit_nextRandom(&rngState) % (uint64_t)eligible.count);
            NSMutableDictionary *candidate = eligible[choiceIndex];
            if ([buildMode isEqualToString:@"fcpxml"] && [candidate[@"mediaURL"] length] == 0) {
                [eligible removeObjectAtIndex:choiceIndex];
                continue;
            }

            chosen = candidate;
            break;
        }

        if (!chosen) {
            gapCount++;
            [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                @"segmentIndex": @(plan.count),
                @"timelineStartSeconds": @(startSec),
                @"durationSeconds": @(segmentDuration),
                @"clipName": [NSString stringWithFormat:@"Gap %lu", (unsigned long)(plan.count + 1)],
                @"status": @"gap",
            }]];
            boundaryIndex = nextBoundaryIndex;
            if (maxSegments > 0 && (NSInteger)plan.count >= maxSegments) break;
            continue;
        }

        if (!allowClipReuse) {
            [usedClipKeys addObject:chosen[@"pointerKey"]];
        }

        double clipDuration = [chosen[@"durationSeconds"] doubleValue];
        double maxIn = MAX(0.0, clipDuration - segmentDuration);
        double inPoint = 0.0;
        if (maxIn > 0.0001) {
            double unit = (double)(SpliceKit_nextRandom(&rngState) % 1000000ULL) / 1000000.0;
            inPoint = unit * maxIn;
        }

        assignedClipCount++;
        [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
            @"segmentIndex": @(plan.count),
            @"timelineStartSeconds": @(startSec),
            @"durationSeconds": @(segmentDuration),
            @"clipHandle": chosen[@"handle"] ?: @"",
            @"clipName": chosen[@"name"] ?: @"Clip",
            @"clipEvent": chosen[@"event"] ?: @"",
            @"inSeconds": @(inPoint),
            @"outSeconds": @(inPoint + segmentDuration),
            @"mediaURL": chosen[@"mediaURL"] ?: @"",
            @"step": @(requestedStep),
            @"status": @"planned",
        }]];
        boundaryIndex = nextBoundaryIndex;
        if (maxSegments > 0 && (NSInteger)plan.count >= maxSegments) break;
    }

    if (plan.count == 0) {
        return @{@"error": @"Unable to derive any assembly segments from the beat map"};
    }
    if (gapCount > 0) {
        return @{@"error": @"Could not cover the full song length with the current clip pool at the requested pacing. Use shorter spans or provide longer video clips."};
    }

    assemblyPlan->entries = plan;
    assemblyPlan->assignedClipCount = assignedClipCount;
    assemblyPlan->gapCount = gapCount;
    return nil;
}
