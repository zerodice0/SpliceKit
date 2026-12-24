//
//  SpliceKitMixerBusEffectsInternal.h
//  Private declarations for tracking managed bus effect instances.
//

#ifndef SpliceKitMixerBusEffectsInternal_h
#define SpliceKitMixerBusEffectsInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)

// SpliceKitMixerBusEffects.m
id SpliceKit_mixerBusStackOwner(id stack);
BOOL SpliceKit_mixerBusObjectIsOnSequence(id object, id sequence);
NSString *SpliceKit_mixerMutateBusEffects(NSArray<NSDictionary *> *changes, NSNumber *enabled);
NSString *SpliceKit_mixerRefreshBusMixdown(NSArray *objects);

// SpliceKitMixerBusEffectsInstances.m
BOOL SpliceKit_mixerCaptureManagedInstanceAfterApply(NSMutableDictionary *entry,
    id object, NSArray *priorEffects);
NSArray *SpliceKit_mixerTrackedBusObjects(NSDictionary *entry);
void SpliceKit_mixerForgetManagedInstance(NSMutableDictionary *entry, id object);
id SpliceKit_mixerFirstManagedEffectInstance(NSMutableDictionary *entry,
    id *outStack,
    NSInteger *outEffectIndex);

// SpliceKitMixerBusEffectsManaged.m
void SpliceKit_mixerReconcileManagedBusEffects(NSArray<NSDictionary *> *allClips, id sequence, id root);

#pragma GCC visibility pop

#endif
