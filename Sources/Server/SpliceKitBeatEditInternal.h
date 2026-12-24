//
//  SpliceKitBeatEditInternal.h
//  Shares target selection and planning for beat trims.
//

#ifndef SpliceKitBeatEditInternal_h
#define SpliceKitBeatEditInternal_h

#import "SpliceKitServerInternal.h"

typedef struct {
    NSString *sourceHandle;
    NSArray *targetHandles;
    NSString *grid;
    NSString *targetMode;
    BOOL randomize;
    BOOL dryRun;
    NSInteger randomMinStep;
    NSInteger randomMaxStep;
    long long randomSeed;
} SpliceKit_BeatTrimOptions;

typedef struct {
    id timeline;
    id sequence;
    NSDictionary *sourceEntry;
    id sourceItem;
    double sourceStartSec;
    double sourceEndSec;
    double tempo;
    double alignmentTolerance;
    NSArray<NSNumber *> *timelineGrid;
    NSArray<NSDictionary *> *targetEntries;
} SpliceKit_BeatTrimTargets;

#pragma GCC visibility push(hidden)

NSDictionary *SpliceKit_collectBeatTrimTargets(const SpliceKit_BeatTrimOptions *options,
    double *effectiveMinTrimSeconds, double *effectiveMinResultDuration, SpliceKit_BeatTrimTargets *targets);
NSMutableArray<NSDictionary *> *SpliceKit_planBeatTrims(const SpliceKit_BeatTrimOptions *options,
    const SpliceKit_BeatTrimTargets *targets, const double *effectiveMinTrimSeconds,
    const double *effectiveMinResultDuration, NSUInteger *plannedOut);

#pragma GCC visibility pop

#endif
