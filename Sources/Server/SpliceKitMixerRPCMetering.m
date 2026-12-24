//
//  SpliceKitMixerRPCMetering.m
//  Reads mixer levels from the player and meter layers.
//

#import "SpliceKitMixerRPCInternal.h"

static void SpliceKit_searchLayerTreeForMeterPeak(CALayer *layer,
                                                  Class meterLayerClass,
                                                  ptrdiff_t maskRatioOffset,
                                                  double *maxPeak) {
    if (!layer || !meterLayerClass || !maxPeak) return;

    if ([layer isKindOfClass:meterLayerClass]) {
        double ratio = *(double *)((char *)(__bridge void *)layer + maskRatioOffset);
        if (ratio > *maxPeak) *maxPeak = ratio;
    }

    for (CALayer *subLayer in layer.sublayers) {
        SpliceKit_searchLayerTreeForMeterPeak(subLayer, meterLayerClass, maskRatioOffset, maxPeak);
    }
}

static void SpliceKit_updateMixerPlayerMetering(id timeline, NSMutableArray *indexed,
                                               BOOL transportPlaying, BOOL toolSkimming,
                                               SpliceKitMixerMetering *metering) {
    // Audio metering: call FFPlayer.meterAudioLevelsForRole: directly.
    // The C++ FFAudioPlayer has a metering enable byte at offset 291 that gates
    // all level reporting. We flip it to 1 so metering works without the Audio
    // Meters panel being visible. Peak values are returned as linear amplitudes.
    @try {
        id player = nil;
        if ([timeline respondsToSelector:@selector(player)])
            player = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(player));

        if (player && (transportPlaying || toolSkimming)) {
            metering->playerMeteringEnabled = YES;
            // Enable metering on the C++ FFAudioPlayer (byte at offset 291)
            Ivar apIvar = class_getInstanceVariable([player class], "_audioPlayer");
            void *audioPlayer = NULL;
            if (apIvar) {
                audioPlayer = *(void **)((char *)(__bridge void *)player + ivar_getOffset(apIvar));
                if (audioPlayer) {
                    *(uint8_t *)((char *)audioPlayer + 291) = 1;
                }
            }

            SEL meterSel = NSSelectorFromString(@"meterAudioLevelsForRole:channels:peakValues:loudnessValues:");
            typedef struct { float a, b, c, d; } LoudnessValues;

            if ([player respondsToSelector:meterSel]) {
                for (NSMutableDictionary *fader in indexed) {
                    id clipHandle = fader[@"clipHandle"];
                    id clip = clipHandle ? SpliceKit_resolveHandle(clipHandle) : nil;
                    if (!clip) continue;

                    NSMutableArray *candidates = [NSMutableArray array];
                    @try {
                        SEL ariSel = NSSelectorFromString(@"audioRoleIdentifier");
                        if ([clip respondsToSelector:ariSel]) {
                            id ari = ((id (*)(id, SEL))objc_msgSend)(clip, ariSel);
                            if (ari) [candidates addObject:ari];
                        }
                    } @catch (NSException *e) {}

                    NSString *roleName = fader[@"role"];
                    if (roleName) [candidates addObject:roleName];

                    float maxPeak = 0;
                    for (id roleUID in candidates) {
                        if (maxPeak > 0) break;
                        float peakValues[32] = {0};
                        LoudnessValues loudness = {0, 0, 0, 0};
                        @try {
                            unsigned int filled = ((unsigned int (*)(id, SEL, id, unsigned int, float *, LoudnessValues *))objc_msgSend)(
                                player, meterSel, roleUID, 32, peakValues, &loudness);
                            for (unsigned int ch = 0; ch < filled && ch < 32; ch++) {
                                if (peakValues[ch] > maxPeak) maxPeak = peakValues[ch];
                            }
                        } @catch (NSException *e) {}
                    }

                    if (maxPeak > 0.0001) {
                        double dB = 20.0 * log10((double)maxPeak);
                        double ratio = (dB + 96.0) / 102.0;
                        if (ratio < 0) ratio = 0;
                        if (ratio > 1) ratio = 1;
                        fader[@"meterLinear"] = @(maxPeak);
                        fader[@"meterDB"] = @(dB);
                        fader[@"meterPeak"] = @(ratio);
                        fader[@"meterClipping"] = @((maxPeak >= 0.995f) || (dB >= -0.1));
                        metering->meteringLive = YES;
                        metering->usedPlayerMetering = YES;
                    }
                }
            }
        }
    } @catch (NSException *e) {}
}

static void SpliceKit_updateMixerLayerMetering(NSMutableArray *indexed,
                                              BOOL transportPlaying, BOOL toolSkimming,
                                              NSString *skimmedRole, NSString *skimmedName,
                                              SpliceKitMixerMetering *metering) {
    // Fallback: find PEMeterLayer instances anywhere in the CALayer tree.
    // This finds the mini audio meters in the transport bar (always visible)
    // as well as the full Audio Meters panel if open.
    @try {
        BOOL anyMeter = NO;
        for (NSDictionary *f in indexed) {
            if ([f[@"meterPeak"] doubleValue] > 0.0001) {
                anyMeter = YES;
                break;
            }
        }
        BOOL shouldUseLayerFallback = transportPlaying || toolSkimming;
        if (!anyMeter && shouldUseLayerFallback) {
            Class mlc = NSClassFromString(@"PEMeterLayer");
            Ivar mrIvar = mlc ? class_getInstanceVariable(mlc, "_maskRatio") : NULL;
            if (mlc && mrIvar) {
                ptrdiff_t off = ivar_getOffset(mrIvar);
                double maxPeak = 0;

                for (NSWindow *win in [NSApp windows]) {
                    if (!win.contentView) continue;
                    CALayer *rootLayer = win.contentView.layer;
                    if (rootLayer) {
                        SpliceKit_searchLayerTreeForMeterPeak(rootLayer, mlc, off, &maxPeak);
                    }
                    if (maxPeak > 0.001) break;
                }

                if (maxPeak > 0.001) {
                    metering->usedLayerFallback = YES;
                    metering->layerFallbackPeak = maxPeak;
                    if (!transportPlaying && toolSkimming) {
                        BOOL matchedSpecificSkimTarget = NO;
                        for (NSMutableDictionary *f in indexed) {
                            BOOL roleMatches = NO;
                            if (skimmedRole.length > 0) {
                                roleMatches = [f[@"role"] isEqualToString:skimmedRole];
                            } else if (skimmedName.length > 0) {
                                roleMatches = [f[@"name"] isEqualToString:skimmedName];
                            }
                            if (roleMatches) matchedSpecificSkimTarget = YES;
                            if (roleMatches) {
                                f[@"meterPeak"] = @(maxPeak);
                                f[@"meterLinear"] = @(maxPeak);
                                f[@"meterDB"] = @((20.0 * log10(fmax(maxPeak, 0.000001))));
                                f[@"meterClipping"] = @(maxPeak >= 0.98);
                            } else {
                                f[@"meterPeak"] = @(0.0);
                                f[@"meterLinear"] = @(0.0);
                                f[@"meterDB"] = @(-96.0);
                                f[@"meterClipping"] = @NO;
                            }
                        }
                        if (!matchedSpecificSkimTarget) {
                            double totalVol = 0;
                            for (NSMutableDictionary *f in indexed) {
                                if ([f[@"playing"] boolValue]) totalVol += [f[@"volumeLinear"] doubleValue];
                            }
                            for (NSMutableDictionary *f in indexed) {
                                if ([f[@"playing"] boolValue]) {
                                    double share = (totalVol > 0) ? [f[@"volumeLinear"] doubleValue] / totalVol : 1.0;
                                    double ratio = maxPeak * fmin(share * 1.5, 1.0);
                                    f[@"meterPeak"] = @(ratio);
                                    f[@"meterLinear"] = @(maxPeak);
                                    f[@"meterDB"] = @(ratio * 102.0 - 96.0);
                                    f[@"meterClipping"] = @(maxPeak >= 0.98);
                                }
                            }
                        }
                    } else {
                        double totalVol = 0;
                        for (NSMutableDictionary *f in indexed)
                            if ([f[@"playing"] boolValue]) totalVol += [f[@"volumeLinear"] doubleValue];
                        for (NSMutableDictionary *f in indexed) {
                            if ([f[@"playing"] boolValue]) {
                                double share = (totalVol > 0) ? [f[@"volumeLinear"] doubleValue] / totalVol : 1.0;
                                double ratio = maxPeak * fmin(share * 1.5, 1.0);
                                f[@"meterPeak"] = @(ratio);
                                f[@"meterLinear"] = @(maxPeak);
                                f[@"meterDB"] = @(ratio * 102.0 - 96.0);
                                f[@"meterClipping"] = @(maxPeak >= 0.98);
                            }
                        }
                    }
                    metering->meteringLive = YES;
                }
            }
        }
    } @catch (NSException *e) {}
}

SpliceKitMixerMetering SpliceKit_mixerReadMetering(id timeline, NSMutableArray *indexed,
    BOOL transportPlaying, BOOL toolSkimming, NSString *skimmedRole, NSString *skimmedName) {
    SpliceKitMixerMetering metering = {0};
    SpliceKit_updateMixerPlayerMetering(timeline, indexed, transportPlaying, toolSkimming, &metering);
    SpliceKit_updateMixerLayerMetering(indexed, transportPlaying, toolSkimming, skimmedRole, skimmedName, &metering);

    if (!metering.meteringLive) {
        for (NSMutableDictionary *fader in indexed) {
            fader[@"meterLinear"] = @(0.0);
            fader[@"meterDB"] = @(-96.0);
            fader[@"meterPeak"] = @(0.0);
            fader[@"meterClipping"] = @NO;
        }
    }
    return metering;
}
