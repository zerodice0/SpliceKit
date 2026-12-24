//
//  SpliceKitAssembly.m
//  Validates requests and coordinates random beat assembly.
//

#import "SpliceKitAssemblyInternal.h"

// Helper: build a CMTime from seconds at timescale 600
SpliceKit_CMTime SpliceKit_cmtimeFromSeconds(double seconds) {
    SpliceKit_CMTime t;
    t.value = (int64_t)(seconds * 600.0);
    t.timescale = 600;
    t.flags = 1; // kCMTimeFlags_Valid
    t.epoch = 0;
    return t;
}

// Helper: convert CMTime to double seconds
double SpliceKit_cmtimeToSeconds(SpliceKit_CMTime t) {
    if (t.timescale <= 0) return 0.0;
    return (double)t.value / (double)t.timescale;
}

double SpliceKit_quantizeSecondsToFrameGrid(double seconds, double frameSeconds) {
    if (!isfinite(seconds) || seconds <= 0.0) return 0.0;
    if (!isfinite(frameSeconds) || frameSeconds <= 0.000001) return seconds;
    long long frames = llround(seconds / frameSeconds);
    return (double)frames * frameSeconds;
}

SpliceKit_CMTime SpliceKit_makeCMTimeWithTimescale(double seconds, int32_t timescale) {
    if (!isfinite(seconds)) seconds = 0.0;
    if (timescale <= 0) timescale = 6000;
    return (SpliceKit_CMTime){
        .value = (int64_t)llround(seconds * (double)timescale),
        .timescale = timescale,
        .flags = 1,
        .epoch = 0,
    };
}

SpliceKit_CMTime SpliceKit_addSecondsToCMTime(SpliceKit_CMTime base, double seconds) {
    double baseSeconds = (base.timescale > 0) ? ((double)base.value / (double)base.timescale) : 0.0;
    int32_t timescale = base.timescale > 0 ? base.timescale : 6000;
    return SpliceKit_makeCMTimeWithTimescale(baseSeconds + seconds, timescale);
}

static NSDictionary *SpliceKit_parseAssemblyOptions(NSDictionary *params, SpliceKit_AssemblyOptions *options) {
    NSString *sourceHandle = [params[@"sourceHandle"] isKindOfClass:[NSString class]] ? params[@"sourceHandle"] : nil;
    NSString *sourceProjectName = [params[@"sourceProjectName"] isKindOfClass:[NSString class]] ? params[@"sourceProjectName"] : nil;
    NSString *clipSourceProjectName = [params[@"clipSourceProjectName"] isKindOfClass:[NSString class]] ? params[@"clipSourceProjectName"] : nil;
    NSArray *clipHandles = [params[@"clipHandles"] isKindOfClass:[NSArray class]] ? params[@"clipHandles"] : nil;
    NSString *eventName = [params[@"eventName"] isKindOfClass:[NSString class]] ? params[@"eventName"] : nil;
    NSString *grid = [params[@"grid"] isKindOfClass:[NSString class]] ? [params[@"grid"] lowercaseString] : @"bar";
    NSString *buildMode = [params[@"buildMode"] isKindOfClass:[NSString class]]
        ? [params[@"buildMode"] lowercaseString] : @"native";
    NSString *projectName = [params[@"projectName"] isKindOfClass:[NSString class]]
        ? params[@"projectName"] : @"Beat Random Cut";
    NSInteger segmentMinStep = params[@"segmentMinStep"] ? [params[@"segmentMinStep"] integerValue] : 1;
    NSInteger segmentMaxStep = params[@"segmentMaxStep"] ? [params[@"segmentMaxStep"] integerValue] : segmentMinStep;
    NSInteger maxSegments = params[@"maxSegments"] ? [params[@"maxSegments"] integerValue] : 0;
    long long randomSeed = params[@"randomSeed"] ? [params[@"randomSeed"] longLongValue] : 1337;
    BOOL allowClipReuse = params[@"allowClipReuse"] ? [params[@"allowClipReuse"] boolValue] : YES;
    BOOL includeAudio = params[@"includeAudio"] ? [params[@"includeAudio"] boolValue] : YES;
    BOOL targetCurrentTimeline = params[@"targetCurrentTimeline"] ? [params[@"targetCurrentTimeline"] boolValue] : NO;
    BOOL dryRun = [params[@"dryRun"] boolValue];
    NSDictionary *rawStepWeights = [params[@"stepWeights"] isKindOfClass:[NSDictionary class]]
        ? params[@"stepWeights"] : nil;

    if ([grid isEqualToString:@"random"]) {
        grid = @"beat";
    } else if ([grid isEqualToString:@"random_half"] || [grid isEqualToString:@"random_half_beat"]) {
        grid = @"half_beat";
    } else if ([grid isEqualToString:@"random_quarter"] || [grid isEqualToString:@"random_quarter_beat"]) {
        grid = @"quarter_beat";
    }

    if (![@[@"beat", @"half", @"half_beat", @"quarter", @"quarter_beat", @"bar", @"section"] containsObject:grid]) {
        return @{@"error": @"grid must be one of: beat, half_beat, quarter_beat, bar, section"};
    }
    if ([buildMode isEqualToString:@"xml"]) buildMode = @"fcpxml";
    if (![@[@"native", @"fcpxml"] containsObject:buildMode]) {
        return @{@"error": @"buildMode must be one of: native, fcpxml"};
    }
    if (targetCurrentTimeline && ![buildMode isEqualToString:@"native"]) {
        return @{@"error": @"targetCurrentTimeline is only supported for native builds"};
    }
    if (segmentMinStep < 1) segmentMinStep = 1;
    if (segmentMaxStep < segmentMinStep) segmentMaxStep = segmentMinStep;

    NSMutableDictionary<NSNumber *, NSNumber *> *stepWeights = [NSMutableDictionary dictionary];
    for (id rawKey in rawStepWeights) {
        NSInteger step = [rawKey integerValue];
        NSInteger weight = [rawStepWeights[rawKey] integerValue];
        if (step < segmentMinStep || step > segmentMaxStep || weight <= 0) continue;
        stepWeights[@(step)] = @(weight);
    }

    options->sourceHandle = sourceHandle;
    options->sourceProjectName = sourceProjectName;
    options->clipSourceProjectName = clipSourceProjectName;
    options->clipHandles = clipHandles;
    options->eventName = eventName;
    options->grid = grid;
    options->buildMode = buildMode;
    options->projectName = projectName;
    options->segmentMinStep = segmentMinStep;
    options->segmentMaxStep = segmentMaxStep;
    options->maxSegments = maxSegments;
    options->randomSeed = randomSeed;
    options->allowClipReuse = allowClipReuse;
    options->includeAudio = includeAudio;
    options->targetCurrentTimeline = targetCurrentTimeline;
    options->dryRun = dryRun;
    options->stepWeights = stepWeights;
    return nil;
}

NSDictionary *SpliceKit_handleAssembleRandomClipsToBeats(NSDictionary *params) {
    SpliceKit_AssemblyOptions options = {0};
    NSDictionary *error = SpliceKit_parseAssemblyOptions(params, &options);
    if (error) return error;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            SpliceKit_AssemblyCandidates candidates = {0};
            result = SpliceKit_collectAssemblyCandidates(&options, &candidates);
            if (result) return;

            SpliceKit_AssemblyPlan plan = {0};
            result = SpliceKit_planAssemblySegments(&options, &candidates, &plan);
            if (result) return;

            result = SpliceKit_buildAssembly(&options, &candidates, &plan);
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result ?: @{@"error": @"Failed to assemble random clips to song beats"};
}
