//
//  SpliceKitMixerBusRPCInternal.h
//  Private declarations for resolving bus effect targets in RPC handlers.
//

#ifndef SpliceKitMixerBusRPCInternal_h
#define SpliceKitMixerBusRPCInternal_h

#import "SpliceKitMixerBusEffectsInternal.h"

#pragma GCC visibility push(hidden)

// SpliceKitMixerBusRPC.m
id SpliceKit_mixerEffectAtIndex(id effectStack, NSInteger effectIndex);
BOOL SpliceKit_mixerResolveEffectHandleParams(NSDictionary *params,
    id *outEffect,
    id *outStack,
    NSInteger *outIndex,
    NSString **outError);
BOOL SpliceKit_mixerBusTargetsFromParams(NSDictionary *params,
    BOOL allowObjectFallback,
    NSString **outRole,
    NSInteger *outIndex,
    NSArray<NSDictionary *> **outBusTargets,
    NSString **outError);
NSArray<NSDictionary *> *SpliceKit_mixerCurrentBusTargetsForManagedEntry(NSMutableDictionary *entry,
    NSString *role,
    BOOL allowObjectFallback,
    NSString **outError);

#pragma GCC visibility pop

#endif
