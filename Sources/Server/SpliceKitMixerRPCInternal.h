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

extern const NSTimeInterval SpliceKit_mixerLiveVolumeInterval;

// SpliceKitMixerClipsPlayback.m
BOOL SpliceKit_mixerTransportIsPlaying(id timeline);
id SpliceKit_mixerVolumeChannelForDragStack(id stack);
id SpliceKit_mixerVolumeClipForChannel(id channel, id sequence);
BOOL SpliceKit_mixerAppendAutomationSample(id channel, double linear, NSMutableData *samples);
BOOL SpliceKit_mixerWriteAutomationSamples(id channel, NSData *samples);

#pragma GCC visibility pop

#endif
