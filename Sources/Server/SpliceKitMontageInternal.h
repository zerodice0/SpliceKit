//
//  SpliceKitMontageInternal.h
//  Shares clip selection and output helpers for montage handlers.
//

#ifndef SpliceKitMontageInternal_h
#define SpliceKitMontageInternal_h

#import "SpliceKitServerInternal.h"

typedef struct {
    NSString *style;
    NSString *projectName;
    id rendition;
    double montageDuration;
    NSArray *cutPoints;
    NSArray *sortedCuts;
    NSMutableArray *editPlan;
} SpliceKit_AutoMontage;

#pragma GCC visibility push(hidden)

// SpliceKitMontage.m
NSDictionary *SpliceKit_nextMontageClip(NSArray *sortedClips, NSMutableSet *usedHandles,
    NSUInteger *nextClipIndex, NSUInteger *reuseIndex);

void SpliceKit_writeAutomaticMontage(const SpliceKit_AutoMontage *montage, NSDictionary *__strong *result);

#pragma GCC visibility pop

#endif
