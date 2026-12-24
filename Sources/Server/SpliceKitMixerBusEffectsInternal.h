//
//  SpliceKitMixerBusEffectsInternal.h
//  Private declarations for tracking managed bus effect instances.
//

#ifndef SpliceKitMixerBusEffectsInternal_h
#define SpliceKitMixerBusEffectsInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)

// SpliceKitMixerBusEffectsInstances.m
NSDictionary *SpliceKit_mixerRememberManagedInstance(NSMutableDictionary *entry,
    id object,
    id effectStack,
    id effect);
id SpliceKit_mixerFindManagedEffectOnObject(NSMutableDictionary *entry,
    id object,
    id *outStack,
    NSInteger *outEffectIndex);
id SpliceKit_mixerFirstManagedEffectInstance(NSMutableDictionary *entry,
    id *outStack,
    NSInteger *outEffectIndex);

#pragma GCC visibility pop

#endif
