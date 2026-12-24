//
//  SpliceKitBeatEdit.m
//  Validates beat trim requests, applies edits and reports results.
//

#import "SpliceKitBeatEditInternal.h"

static NSDictionary *SpliceKit_parseBeatTrimOptions(NSDictionary *params, SpliceKit_BeatTrimOptions *options,
    double *effectiveMinTrimSeconds, double *effectiveMinResultDuration) {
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
    *effectiveMinTrimSeconds = minTrimSeconds;
    *effectiveMinResultDuration = minResultDuration;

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

    options->sourceHandle = sourceHandle;
    options->targetHandles = targetHandles;
    options->grid = grid;
    options->targetMode = targetMode;
    options->randomize = randomize;
    options->dryRun = dryRun;
    options->randomMinStep = randomMinStep;
    options->randomMaxStep = randomMaxStep;
    options->randomSeed = randomSeed;
    return nil;
}

static NSString *SpliceKit_applyBeatTrims(id plannedSequence, NSArray<NSDictionary *> *plan) {
    SEL trimSel = @selector(operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:trimFlags:temporalResolutionMode:animationHint:error:);
    return SpliceKit_performTimelineEdit(@"Trim Clips to Beats", ^NSString *(id timeline, id sequence, __unused id root) {
        if (sequence != plannedSequence) return @"The active sequence changed before trimming";
        NSMethodSignature *signature = [sequence methodSignatureForSelector:trimSel];
        const char *argumentTypes[] = {"@", "@", "i", @encode(SpliceKit_CMTime), "i", "i", "i", "@", "^@"};
        if (signature.numberOfArguments != 2 + sizeof(argumentTypes) / sizeof(argumentTypes[0]) ||
            (signature.methodReturnType[0] != 'B' && signature.methodReturnType[0] != 'c')) {
            return @"Final Cut Pro cannot trim clips directly";
        }
        for (NSUInteger i = 2; i < signature.numberOfArguments; i++) {
            if (strcmp([signature getArgumentTypeAtIndex:i], argumentTypes[i - 2])) {
                return @"Final Cut Pro exposes an unsupported trim operation signature";
            }
        }

        for (NSMutableDictionary *entry in plan) {
            if (![entry[@"status"] isEqualToString:@"planned"]) continue;

            SpliceKit_CMTime delta = SpliceKit_buildCMTime(-[entry[@"trimAmount"] doubleValue], timeline);
            if (delta.timescale <= 0) return @"Invalid trim delta";
            NSError *error = nil;
            BOOL ok = ((BOOL (*)(id, SEL, id, id, int, SpliceKit_CMTime, int, int, int, id, NSError **))objc_msgSend)(
                sequence, trimSel, nil, @[entry[@"item"]], 0, delta, 1, 2, 0, nil, &error);
            if (!ok) return error.localizedDescription ?: @"Final Cut Pro could not trim a clip to the beat grid";
            entry[@"status"] = @"applied";
        }
        return nil;
    });
}

static NSDictionary *SpliceKit_reportBeatTrims(const SpliceKit_BeatTrimOptions *options,
    const SpliceKit_BeatTrimTargets *targets, NSArray<NSDictionary *> *plan, NSUInteger planned, NSUInteger applied) {
    NSString *grid = options->grid;
    NSString *targetMode = options->targetMode;
    BOOL randomize = options->randomize;
    BOOL dryRun = options->dryRun;
    long long randomSeed = options->randomSeed;
    NSDictionary *sourceEntry = targets->sourceEntry;
    id sourceItem = targets->sourceItem;
    double sourceStartSec = targets->sourceStartSec;
    double sourceEndSec = targets->sourceEndSec;
    double tempo = targets->tempo;
    NSArray<NSNumber *> *timelineGrid = targets->timelineGrid;
    NSArray<NSDictionary *> *targetEntries = targets->targetEntries;

    NSMutableArray *gridPreview = [NSMutableArray array];
    NSUInteger previewCount = MIN((NSUInteger)12, timelineGrid.count);
    for (NSUInteger i = 0; i < previewCount; i++) {
        [gridPreview addObject:timelineGrid[i]];
    }

    return @{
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
}

NSDictionary *SpliceKit_handleTrimClipsToBeats(NSDictionary *params) {
    SpliceKit_BeatTrimOptions options = {0};
    __block double effectiveMinTrimSeconds = 0.0;
    __block double effectiveMinResultDuration = 0.0;
    NSDictionary *error = SpliceKit_parseBeatTrimOptions(params, &options, &effectiveMinTrimSeconds, &effectiveMinResultDuration);
    if (error) return error;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            SpliceKit_BeatTrimTargets targets = {0};
            result = SpliceKit_collectBeatTrimTargets(&options, &effectiveMinTrimSeconds, &effectiveMinResultDuration, &targets);
            if (result) return;

            NSUInteger planned = 0;
            NSMutableArray<NSDictionary *> *plan = SpliceKit_planBeatTrims(&options, &targets,
                &effectiveMinTrimSeconds, &effectiveMinResultDuration, &planned);
            NSUInteger applied = 0;
            if (!options.dryRun && planned > 0) {
                NSString *failure = SpliceKit_applyBeatTrims(targets.sequence, plan);
                if (failure) { result = @{@"error": failure}; return; }
                applied = planned;
            }
            for (NSMutableDictionary *entry in plan) [entry removeObjectForKey:@"item"];
            result = SpliceKit_reportBeatTrims(&options, &targets, plan, planned, applied);
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to trim clips to beats"};
}
