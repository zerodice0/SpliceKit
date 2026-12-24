//
//  SpliceKitAssemblyPlan.m
//  Selects clips and builds segments along the requested beat grid.
//

#import "SpliceKitAssemblyInternal.h"

NSDictionary *SpliceKit_planAssemblySegments(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates, SpliceKit_AssemblyPlan *assemblyPlan) {
    NSString *grid = options->grid;
    NSString *buildMode = options->buildMode;
    NSInteger segmentMinStep = options->segmentMinStep;
    NSInteger segmentMaxStep = options->segmentMaxStep;
    NSInteger maxSegments = options->maxSegments;
    long long randomSeed = options->randomSeed;
    BOOL allowClipReuse = options->allowClipReuse;
    NSDictionary<NSNumber *, NSNumber *> *stepWeights = options->stepWeights;
    NSArray<NSNumber *> *sortedBoundaries = candidates->sortedBoundaries;
    NSArray<NSMutableDictionary *> *clipPool = candidates->clipPool;
    NSString *sourceMediaURL = candidates->sourceMediaURL;
    SpliceKit_BrowserClipLookup *browserLookup = &candidates->browserLookup;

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
            requestedStep = SpliceKit_chooseRandomAssemblyStep(segmentMinStep, segmentMaxStep, stepWeights, &rngState);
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

        for (NSInteger step = requestedStep; step >= 1; step--) {
            NSUInteger candidateNextIndex = MIN(sortedBoundaries.count - 1, boundaryIndex + (NSUInteger)step);
            if (candidateNextIndex <= boundaryIndex) continue;

            double candidateEndSec = [sortedBoundaries[candidateNextIndex] doubleValue];
            double candidateDuration = candidateEndSec - startSec;
            if (candidateDuration <= 0.0001) continue;

            NSMutableArray<NSMutableDictionary *> *candidates = [NSMutableArray array];
            for (NSMutableDictionary *candidate in clipPool) {
                if (!allowClipReuse && [usedClipKeys containsObject:candidate[@"pointerKey"]]) continue;
                if ([candidate[@"durationSeconds"] doubleValue] + 0.0001 < candidateDuration) continue;
                [candidates addObject:candidate];
            }
            if (candidates.count > 0) {
                eligible = candidates;
                segmentDuration = candidateDuration;
                endSec = candidateEndSec;
                nextBoundaryIndex = candidateNextIndex;
                requestedStep = step;
                break;
            }
        }

        if (!eligible || nextBoundaryIndex == NSNotFound) {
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
            NSString *mediaURL = candidate[@"mediaURL"];
            if (![mediaURL isKindOfClass:[NSString class]] || mediaURL.length == 0) {
                NSString *resolved = SpliceKit_assemblyMediaURLForClip(browserLookup, candidate[@"clip"], NULL);
                if (resolved.length > 0) {
                    if (sourceMediaURL.length > 0 && [resolved isEqualToString:sourceMediaURL]) {
                        [eligible removeObjectAtIndex:choiceIndex];
                        continue;
                    }
                    if (SpliceKit_mediaURLLooksAudioOnly(resolved)) {
                        [eligible removeObjectAtIndex:choiceIndex];
                        continue;
                    }
                    candidate[@"mediaURL"] = resolved;
                    mediaURL = resolved;
                }
            }

            if ([buildMode isEqualToString:@"fcpxml"] && mediaURL.length == 0) {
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
