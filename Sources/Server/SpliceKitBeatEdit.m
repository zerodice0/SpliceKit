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

static NSUInteger SpliceKit_applyBeatTrims(id sequence, id timeline, NSArray<NSDictionary *> *plan,
    NSUInteger planned, BOOL dryRun) {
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
    return applied;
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
            NSUInteger applied = SpliceKit_applyBeatTrims(targets.sequence, targets.timeline, plan, planned, options.dryRun);
            result = SpliceKit_reportBeatTrims(&options, &targets, plan, planned, applied);
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to trim clips to beats"};
}
