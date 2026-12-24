//
//  SpliceKitMixerRPCInternal.h
//  Private metering declarations for the mixer snapshot.
//

#ifndef SpliceKitMixerRPCInternal_h
#define SpliceKitMixerRPCInternal_h

#import "SpliceKitServerInternal.h"

typedef struct {
    BOOL meteringLive;
    BOOL usedPlayerMetering;
    BOOL usedLayerFallback;
    double layerFallbackPeak;
    BOOL playerMeteringEnabled;
} SpliceKitMixerMetering;

#pragma GCC visibility push(hidden)

SpliceKitMixerMetering SpliceKit_mixerReadMetering(id timeline, NSMutableArray *indexed,
    BOOL transportPlaying, BOOL toolSkimming, NSString *skimmedRole, NSString *skimmedName);

#pragma GCC visibility pop

#endif
