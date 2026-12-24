//
//  SpliceKitMixerRPC.m
//  mixer.* handlers for levels, volume, solo and mute.
//

#import "SpliceKitServerInternal.h"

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

// mixer.getState — enumerate clips at playhead with volumes, lanes, roles
NSDictionary *SpliceKit_handleMixerGetState(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module. Is a project open?"};
                return;
            }

            id sequence = nil;
            if ([timeline respondsToSelector:@selector(sequence)]) {
                sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            }
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline."};
                return;
            }

            // Get playhead time
            SpliceKit_CMTime playhead = {0, 1, 0, 0};
            if ([timeline respondsToSelector:@selector(playheadTime)]) {
                playhead = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(playheadTime));
            }
            double playheadSec = (playhead.timescale > 0) ? (double)playhead.value / playhead.timescale : 0;
            BOOL transportPlaying = NO;
            double transportRate = 0.0;
            double frameRate = 0.0;

            // Set global playhead time for volume reads (picks up keyframed values)
            sMixerPlayheadTime = playhead;

            // Get primaryObject (spine container) — also used for time conversion
            id primaryObj = nil;
            if ([sequence respondsToSelector:@selector(primaryObject)]) {
                primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
            }
            if (!primaryObj) {
                result = @{@"error": @"No primary object on sequence"};
                return;
            }
            sMixerContainer = primaryObj; // For clip-local time conversion in readVolume

            SEL isPlayingSel = NSSelectorFromString(@"isPlaying");
            if ([timeline respondsToSelector:isPlayingSel]) {
                transportPlaying = ((BOOL (*)(id, SEL))objc_msgSend)(timeline, isPlayingSel);
            }

            SEL frameDurationSel = NSSelectorFromString(@"frameDuration");
            if ([sequence respondsToSelector:frameDurationSel]) {
                SpliceKit_CMTime frameDuration = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, frameDurationSel);
                if (frameDuration.timescale > 0 && frameDuration.value > 0) {
                    frameRate = (double)frameDuration.timescale / frameDuration.value;
                }
            }

            id timelinePlayer = nil;
            SEL playerSel = NSSelectorFromString(@"player");
            if ([timeline respondsToSelector:playerSel]) {
                timelinePlayer = ((id (*)(id, SEL))objc_msgSend)(timeline, playerSel);
            }
            SEL rateSel = NSSelectorFromString(@"rate");
            if (timelinePlayer && [timelinePlayer respondsToSelector:rateSel]) {
                transportRate = ((double (*)(id, SEL))objc_msgSend)(timelinePlayer, rateSel);
            }

            BOOL toolSkimming = NO;
            BOOL rawToolSkimming = NO;
            id skimmedItem = nil;
            NSString *skimmedRole = nil;
            NSString *skimmedName = nil;
            double activeTimeSec = playheadSec;
            if (!transportPlaying) {
                CFTimeInterval now = CFAbsoluteTimeGetCurrent();
                SEL isToolSkimmingSel = NSSelectorFromString(@"isToolSkimming");
                if ([timeline respondsToSelector:isToolSkimmingSel]) {
                    rawToolSkimming = ((BOOL (*)(id, SEL))objc_msgSend)(timeline, isToolSkimmingSel);
                }
                BOOL recentlyUpdatedSkimming = (sMixerLastSkimUpdateTime > 0) && ((now - sMixerLastSkimUpdateTime) < 0.35);
                toolSkimming = rawToolSkimming || sMixerSkimmingLatched || recentlyUpdatedSkimming;
                if (toolSkimming) {
                    SEL skimmingTimeSel = NSSelectorFromString(@"skimmingTime");
                    if ([timeline respondsToSelector:skimmingTimeSel]) {
                        SpliceKit_CMTime skimTime = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(timeline, skimmingTimeSel);
                        if (skimTime.timescale > 0) {
                            activeTimeSec = (double)skimTime.value / skimTime.timescale;
                        }
                    }
                    SEL skimmingItemSel = NSSelectorFromString(@"skimmingItem");
                    if ([timeline respondsToSelector:skimmingItemSel]) {
                        skimmedItem = ((id (*)(id, SEL))objc_msgSend)(timeline, skimmingItemSel);
                    }
                    if (!skimmedItem) {
                        SEL skimmingItemComponentSel = NSSelectorFromString(@"skimmingItemComponent");
                        if ([timeline respondsToSelector:skimmingItemComponentSel]) {
                            skimmedItem = ((id (*)(id, SEL))objc_msgSend)(timeline, skimmingItemComponentSel);
                        }
                    }
                    if (skimmedItem) {
                        skimmedRole = SpliceKit_readClipRole(skimmedItem);
                        if ([skimmedItem respondsToSelector:@selector(displayName)]) {
                            id skimNameObj = ((id (*)(id, SEL))objc_msgSend)(skimmedItem, @selector(displayName));
                            if ([skimNameObj isKindOfClass:[NSString class]]) {
                                skimmedName = skimNameObj;
                            }
                        }
                    }
                }
            }
            else if (sMixerSkimmingLatched) {
                sMixerSkimmingLatched = NO;
                sMixerLastSkimEndTime = CFAbsoluteTimeGetCurrent();
            }

            // Get spine items
            id spineItems = nil;
            if ([primaryObj respondsToSelector:@selector(containedItems)]) {
                spineItems = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
            }
            if (!spineItems || ![spineItems isKindOfClass:[NSArray class]]) {
                result = @{@"error": @"No spine items found"};
                return;
            }

            SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
            BOOL canGetRange = [primaryObj respondsToSelector:erSel];

            // Role-based mixer: one fader per audio role used in the timeline.
            // For each role, find the clip at the playhead with that role and show its volume.
            // This gives a mixing-console view where roles are persistent faders.

            // Step 1: Collect ALL audio-bearing clips (including nested collection contents)
            // with their roles and time ranges.
            NSMutableArray *allClips = [NSMutableArray array]; // {item, role, startSec, endSec, lane}
            NSMutableSet<NSString *> *visited = [NSMutableSet set];

            for (id item in (NSArray *)spineItems) {
                SpliceKit_mixerCollectClipEntries(item, primaryObj, erSel, canGetRange,
                                                  0, 0.0, 0.0, allClips, visited);
            }

            // Step 2: Collect unique roles (ordered: Dialogue first, then Music, Effects, others)
            NSMutableOrderedSet *roleOrder = SpliceKit_mixerRoleOrderFromClips(allClips);
            NSSet *soloedObjects = SpliceKit_mixerSoloedObjects(sequence);
            BOOL soloActive = (soloedObjects.count > 0);
            NSSet *disabledAudioRoleUIDs = SpliceKit_mixerDisabledAudioRoleUIDsForRootObject(primaryObj, sequence);

            NSNumber *maxFadersParam = [params[@"maxFaders"] isKindOfClass:[NSNumber class]] ? params[@"maxFaders"] : nil;
            NSUInteger maxFaders = maxFadersParam ? [maxFadersParam unsignedIntegerValue] : 12;
            if (maxFaders < 1) maxFaders = 1;
            if (maxFaders > 64) maxFaders = 64;

            // Step 3: For each role, find the clip at the playhead and build fader data
            NSMutableArray *faders = [NSMutableArray array];
            NSMutableArray *indexed = [NSMutableArray array];
            NSInteger faderIdx = 0;
            NSString *scopeKey = SpliceKit_mixerManagedBusScopeKey(sequence, primaryObj);
            if (SpliceKit_mixerManagedBusNeedsReconcile(allClips, scopeKey)) {
                SpliceKit_mixerReconcileManagedBusEffects(allClips, scopeKey);
            }
            SpliceKit_mixerAddManagedBusRolesToRoleOrder(roleOrder, scopeKey);

            for (NSString *role in roleOrder) {
                if ((NSUInteger)faderIdx >= maxFaders) break;

                // Get the role color from the first clip with this role
                NSString *roleColor = @"";
                for (NSDictionary *clip in allClips) {
                    if ([clip[@"role"] isEqualToString:role] && [clip[@"roleColor"] length] > 0) {
                        roleColor = clip[@"roleColor"];
                        break;
                    }
                }

                // Find clip with this role at the playhead
                id bestClip = nil;
                double bestStart = 0, bestEnd = 0;
                NSInteger bestLane = 0;
                for (NSDictionary *clip in allClips) {
                    if (![clip[@"role"] isEqualToString:role]) continue;
                    double s = [clip[@"start"] doubleValue];
                    double e = [clip[@"end"] doubleValue];
                    if (activeTimeSec >= s - 0.001 && activeTimeSec <= e + 0.001) {
                        bestClip = clip[@"item"];
                        bestStart = s;
                        bestEnd = e;
                        bestLane = [clip[@"lane"] integerValue];
                        break;
                    }
                }

                NSMutableDictionary *fader = [NSMutableDictionary dictionary];
                fader[@"index"] = @(faderIdx);
                fader[@"role"] = role;
                if (roleColor.length > 0) fader[@"roleColor"] = roleColor;

                NSArray *roleObjects = SpliceKit_mixerObjectsForRole(allClips, role);
                BOOL roleSoloed = SpliceKit_mixerSetIntersectsObjects(soloedObjects, roleObjects);
                fader[@"soloed"] = @(roleSoloed);
                fader[@"soloActive"] = @(soloActive);
                fader[@"soloMuted"] = @(soloActive && !roleSoloed);
                fader[@"soloObjectCount"] = @(roleObjects.count);

                NSArray<NSDictionary *> *busTargets = SpliceKit_mixerBusTargetsForRoleObjects(roleObjects, NO);
                fader[@"busKind"] = busTargets.count > 0 ? @"collection" : @"none";
                fader[@"busObjectCount"] = @(busTargets.count);
                NSArray<NSDictionary *> *managedBusEffects = SpliceKit_mixerManagedBusEffectSummariesForRole(role, scopeKey);
                if (managedBusEffects.count > 0) {
                    NSMutableArray *managedNames = [NSMutableArray arrayWithCapacity:managedBusEffects.count];
                    for (NSDictionary *effect in managedBusEffects) {
                        NSString *effectName = [effect[@"name"] isKindOfClass:[NSString class]] ? effect[@"name"] : @"";
                        if (effectName.length > 0) [managedNames addObject:effectName];
                    }
                    NSDictionary *firstBusSummary = busTargets.count > 0
                        ? SpliceKit_mixerBusTargetSummary(busTargets.firstObject[@"object"], busTargets.firstObject[@"effectStack"])
                        : @{};
                    fader[@"busKind"] = @"managedRole";
                    fader[@"busHandle"] = firstBusSummary[@"objectHandle"] ?: @"";
                    fader[@"busClass"] = @"SpliceKitRoleBus";
                    fader[@"busEffectStackHandle"] = firstBusSummary[@"effectStackHandle"] ?: @"";
                    fader[@"busEffectCount"] = @(managedBusEffects.count);
                    fader[@"busEffectNames"] = managedNames;
                    fader[@"busEffects"] = managedBusEffects;
                } else if (busTargets.count > 0) {
                    NSMutableArray *allEffectNames = [NSMutableArray array];
                    NSMutableArray *allEffects = [NSMutableArray array];
                    NSDictionary *firstBusSummary = nil;

                    for (NSUInteger targetIdx = 0; targetIdx < busTargets.count; targetIdx++) {
                        NSDictionary *busTarget = busTargets[targetIdx];
                        NSDictionary *busSummary = SpliceKit_mixerBusTargetSummary(busTarget[@"object"],
                                                                                   busTarget[@"effectStack"]);
                        if (!firstBusSummary) firstBusSummary = busSummary;

                        NSArray *effects = [busSummary[@"effects"] isKindOfClass:[NSArray class]]
                            ? busSummary[@"effects"]
                            : @[];
                        for (NSDictionary *effect in effects) {
                            NSMutableDictionary *effectWithTarget = [effect mutableCopy];
                            effectWithTarget[@"targetIndex"] = @(targetIdx);
                            effectWithTarget[@"targetHandle"] = busSummary[@"objectHandle"] ?: @"";
                            effectWithTarget[@"targetName"] = busSummary[@"name"] ?: @"";
                            effectWithTarget[@"effectStackHandle"] = busSummary[@"effectStackHandle"] ?: @"";
                            [allEffects addObject:effectWithTarget];

                            NSString *effectName = effectWithTarget[@"name"];
                            if (effectName.length > 0) [allEffectNames addObject:effectName];
                        }
                    }

                    fader[@"busHandle"] = firstBusSummary[@"objectHandle"] ?: @"";
                    fader[@"busClass"] = firstBusSummary[@"objectClass"] ?: @"";
                    fader[@"busEffectStackHandle"] = firstBusSummary[@"effectStackHandle"] ?: @"";
                    fader[@"busEffectCount"] = @(allEffects.count);
                    fader[@"busEffectNames"] = allEffectNames;
                    fader[@"busEffects"] = allEffects;
                } else {
                    fader[@"busEffectCount"] = @0;
                    fader[@"busEffectNames"] = @[];
                    fader[@"busEffects"] = @[];
                }

                NSArray<NSString *> *roleUIDs = SpliceKit_mixerRoleUIDsForRole(allClips, role);
                NSUInteger mutedUIDCount = SpliceKit_mixerCountDisabledRoleUIDs(roleUIDs, disabledAudioRoleUIDs);
                fader[@"muted"] = @(roleUIDs.count > 0 && mutedUIDCount == roleUIDs.count);
                fader[@"muteMixed"] = @(mutedUIDCount > 0 && mutedUIDCount < roleUIDs.count);
                fader[@"mutedRoleUIDCount"] = @(mutedUIDCount);
                fader[@"roleUIDCount"] = @(roleUIDs.count);

                if (bestClip) {
                    // Active: clip with this role is at the playhead
                    fader[@"clipHandle"] = SpliceKit_storeHandle(bestClip);
                    fader[@"lane"] = @(bestLane);
                    fader[@"startSeconds"] = @(bestStart);
                    fader[@"endSeconds"] = @(bestEnd);
                    fader[@"class"] = NSStringFromClass([bestClip class]);
                    fader[@"playing"] = @YES;

                    if ([bestClip respondsToSelector:@selector(displayName)]) {
                        id name = ((id (*)(id, SEL))objc_msgSend)(bestClip, @selector(displayName));
                        fader[@"name"] = name ?: @"";
                    }

                    id es = SpliceKit_getClipEffectStack(bestClip);
                    if (es) fader[@"effectStackHandle"] = SpliceKit_storeHandle(es);
                    SpliceKit_readVolume(bestClip, es, fader);
                } else {
                    // Not playing: no clip at playhead, but show first clip with this role for info
                    fader[@"playing"] = @NO;
                    id firstClip = nil;
                    for (NSDictionary *clip in allClips) {
                        if ([clip[@"role"] isEqualToString:role]) {
                            firstClip = clip[@"item"];
                            fader[@"lane"] = clip[@"lane"];
                            break;
                        }
                    }
                    if (firstClip) {
                        fader[@"clipHandle"] = SpliceKit_storeHandle(firstClip);
                        if ([firstClip respondsToSelector:@selector(displayName)]) {
                            id name = ((id (*)(id, SEL))objc_msgSend)(firstClip, @selector(displayName));
                            fader[@"name"] = name ?: @"";
                        }
                        id es = SpliceKit_getClipEffectStack(firstClip);
                        if (es) fader[@"effectStackHandle"] = SpliceKit_storeHandle(es);
                        SpliceKit_readVolume(firstClip, es, fader);
                    } else {
                        fader[@"name"] = @"";
                        fader[@"lane"] = @(0);
                        fader[@"volumeDB"] = @(0);
                        fader[@"volumeLinear"] = @(1);
                    }
                }

                [indexed addObject:fader];
                faderIdx++;
            }

            if (toolSkimming && skimmedItem && skimmedRole.length == 0) {
                for (NSDictionary *clip in allClips) {
                    if (clip[@"item"] == skimmedItem) {
                        skimmedRole = clip[@"role"];
                        if (skimmedName.length == 0 && [clip[@"item"] respondsToSelector:@selector(displayName)]) {
                            id skimNameObj = ((id (*)(id, SEL))objc_msgSend)(clip[@"item"], @selector(displayName));
                            if ([skimNameObj isKindOfClass:[NSString class]]) {
                                skimmedName = skimNameObj;
                            }
                        }
                        break;
                    }
                }
            }

            if (!transportPlaying && toolSkimming && skimmedRole.length > 0) {
                for (NSMutableDictionary *fader in indexed) {
                    BOOL roleMatches = [fader[@"role"] isEqualToString:skimmedRole];
                    fader[@"playing"] = @(roleMatches);
                    if (roleMatches && skimmedName.length > 0) {
                        fader[@"name"] = skimmedName;
                    }
                }
            }

            BOOL meteringLive = NO;
            BOOL usedPlayerMetering = NO;
            BOOL usedLayerFallback = NO;
            double layerFallbackPeak = 0.0;
            BOOL playerMeteringEnabled = NO;

            // Audio metering: call FFPlayer.meterAudioLevelsForRole: directly.
            // The C++ FFAudioPlayer has a metering enable byte at offset 291 that gates
            // all level reporting. We flip it to 1 so metering works without the Audio
            // Meters panel being visible. Peak values are returned as linear amplitudes.
            @try {
                id player = nil;
                if ([timeline respondsToSelector:@selector(player)])
                    player = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(player));

                if (player && (transportPlaying || toolSkimming)) {
                    playerMeteringEnabled = YES;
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
                                meteringLive = YES;
                                usedPlayerMetering = YES;
                            }
                        }
                    }
                }
            } @catch (NSException *e) {}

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
                            usedLayerFallback = YES;
                            layerFallbackPeak = maxPeak;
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
                            meteringLive = YES;
                        }
                    }
                }
            } @catch (NSException *e) {}

            if (!meteringLive) {
                for (NSMutableDictionary *fader in indexed) {
                    fader[@"meterLinear"] = @(0.0);
                    fader[@"meterDB"] = @(-96.0);
                    fader[@"meterPeak"] = @(0.0);
                    fader[@"meterClipping"] = @NO;
                }
            }

            NSMutableDictionary *masterFader = nil;
            @try {
                id audioDest = SpliceKit_getMasterAudioDest();
                SEL outputVolumeSel = NSSelectorFromString(@"outputVolume");
                if (audioDest && [audioDest respondsToSelector:outputVolumeSel]) {
                    double masterLinear = ((float (*)(id, SEL))objc_msgSend)(audioDest, outputVolumeSel);
                    if (!isfinite(masterLinear) || masterLinear < 0.0) masterLinear = 0.0;
                    if (masterLinear > 1.0) masterLinear = 1.0;

                    double masterDB = (masterLinear > 0.000001) ? 20.0 * log10(masterLinear) : -96.0;
                    if (!isfinite(masterDB) || masterDB < -96.0) masterDB = -96.0;

                    double masterPeak = 0.0;
                    BOOL masterClipping = NO;
                    for (NSDictionary *fader in indexed) {
                        double peak = [fader[@"meterPeak"] doubleValue];
                        if (peak > masterPeak) masterPeak = peak;
                        if ([fader[@"meterClipping"] boolValue]) masterClipping = YES;
                    }

                    double masterMeterDB = masterPeak * 102.0 - 96.0;

                    masterFader = [@{
                        @"handle": SpliceKit_storeHandle(audioDest) ?: @"",
                        @"name": @"Playback",
                        @"role": @"Master",
                        @"volumeLinear": @(masterLinear),
                        @"volumeDB": @(masterDB),
                        @"minDB": @(-96.0),
                        @"maxDB": @(0.0),
                        @"meterLinear": @(masterPeak),
                        @"meterDB": @(masterMeterDB),
                        @"meterPeak": @(masterPeak),
                        @"meterClipping": @(masterClipping),
                        @"playing": @(transportPlaying || meteringLive)
                    } mutableCopy];
                }
            } @catch (NSException *e) {}

            NSMutableDictionary *payload = [@{
                @"playheadSeconds": @(playheadSec),
                @"playheadTime": SpliceKit_serializeCMTime(playhead),
                @"isPlaying": @(transportPlaying),
                @"isMeteringLive": @(meteringLive),
                @"playbackRate": @(transportRate),
                @"frameRate": @(frameRate),
                @"faders": indexed,
                @"count": @(indexed.count),
                @"maxFaders": @(maxFaders),
                @"totalRoles": @(roleOrder.count),
                @"roles": [roleOrder array],
                @"soloActive": @(soloActive),
                @"soloObjectCount": @(soloedObjects.count),
                @"mutedRoleUIDCount": @(disabledAudioRoleUIDs.count)
            } mutableCopy];
            NSMutableArray *resolvedClipPreview = [NSMutableArray array];
            NSUInteger previewCount = MIN((NSUInteger)20, allClips.count);
            for (NSUInteger i = 0; i < previewCount; i++) {
                NSDictionary *clipInfo = allClips[i];
                id clip = clipInfo[@"item"];
                NSString *name = @"";
                @try {
                    if ([clip respondsToSelector:@selector(displayName)]) {
                        id nameObj = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
                        if ([nameObj isKindOfClass:[NSString class]]) name = nameObj;
                    }
                } @catch (NSException *e) {}
                [resolvedClipPreview addObject:@{
                    @"class": NSStringFromClass([clip class]) ?: @"",
                    @"name": name ?: @"",
                    @"role": clipInfo[@"role"] ?: @"",
                    @"rawRoleUID": SpliceKit_rawClipRoleUID(clip) ?: @"",
                    @"lane": clipInfo[@"lane"] ?: @(0),
                    @"start": clipInfo[@"start"] ?: @(0),
                    @"end": clipInfo[@"end"] ?: @(0),
                }];
            }

            NSMutableDictionary *debugPayload = [@{
                @"buildStamp": [NSString stringWithFormat:@"%s %s", __DATE__, __TIME__],
                @"maxFaders": @(maxFaders),
                @"handleCount": @(SpliceKit_handleCount()),
                @"resolvedClipCount": @(allClips.count),
                @"resolvedClipPreview": resolvedClipPreview,
                @"toolSkimming": @(toolSkimming),
                @"rawToolSkimming": @(rawToolSkimming),
                @"latchedSkimming": @(sMixerSkimmingLatched),
                @"skimmedRole": skimmedRole ?: @"",
                @"skimmedName": skimmedName ?: @"",
                @"skimmedItemClass": skimmedItem ? NSStringFromClass([skimmedItem class]) : @"",
                @"activeTimeSeconds": @(activeTimeSec),
                @"transportPlaying": @(transportPlaying),
                @"playbackRate": @(transportRate),
                @"meteringLive": @(meteringLive),
                @"playerMeteringEnabled": @(playerMeteringEnabled),
                @"usedPlayerMetering": @(usedPlayerMetering),
                @"usedLayerFallback": @(usedLayerFallback),
                @"layerFallbackPeak": @(layerFallbackPeak),
                @"secondsSinceSkimBegin": @(sMixerLastSkimBeginTime > 0 ? CFAbsoluteTimeGetCurrent() - sMixerLastSkimBeginTime : -1),
                @"secondsSinceSkimEnd": @(sMixerLastSkimEndTime > 0 ? CFAbsoluteTimeGetCurrent() - sMixerLastSkimEndTime : -1),
                @"secondsSinceSkimUpdate": @(sMixerLastSkimUpdateTime > 0 ? CFAbsoluteTimeGetCurrent() - sMixerLastSkimUpdateTime : -1),
            } mutableCopy];
            debugPayload[@"recentStates"] = SpliceKit_mixerRecordDebugState(debugPayload);
            payload[@"debug"] = debugPayload;
            if (masterFader) payload[@"masterFader"] = masterFader;
            result = payload;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// mixer.setVolume — set volume on a specific channel handle
NSDictionary *SpliceKit_handleMixerSetVolume(NSDictionary *params) {
    NSString *handle = params[@"handle"];
    if (!handle) return @{@"error": @"handle parameter required (volumeChannelHandle from mixer.getState)"};

    // Accept either dB or linear
    NSNumber *dbVal = params[@"volumeDB"];
    NSNumber *linearVal = params[@"volumeLinear"];
    if (!dbVal && !linearVal) return @{@"error": @"volumeDB or volumeLinear parameter required"};

    double linear;
    if (linearVal) {
        linear = [linearVal doubleValue];
    } else {
        double db = [dbVal doubleValue];
        linear = (db <= -144.0) ? 0.0 : pow(10.0, db / 20.0);
    }

    // Clamp to FCP's valid range (0.0 to ~12 dB = ~3.98)
    if (linear < 0.0) linear = 0.0;
    if (linear > 3.98) linear = 3.98;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id channel = SpliceKit_resolveHandle(handle);
            if (!channel) {
                result = @{@"error": @"Handle not found — clip may have changed. Call mixer.getState to refresh."};
                return;
            }

            SpliceKit_removeChannelKeyframes(channel);

            BOOL ok = SpliceKit_mixerSetStaticChannelValue(channel, linear);
            if (ok) {
                double readback = SpliceKit_channelValue(channel);
                result = @{
                    @"ok": @YES,
                    @"volumeLinear": @(readback),
                    @"volumeDB": SpliceKit_mixerJSONDBNumberFromLinear(readback, -96.0)
                };
            } else {
                result = @{@"error": @"Failed to set channel value"};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// mixer.setSolo — solo role faders by writing FCP's native sequence solo set
NSDictionary *SpliceKit_handleMixerSetSolo(NSDictionary *params) {
    NSString *mode = [params[@"mode"] isKindOfClass:[NSString class]] ? params[@"mode"] : @"toggle";

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = nil;
            id rootObject = nil;
            NSMutableArray *allClips = nil;
            NSMutableOrderedSet *roleOrder = nil;
            NSString *snapshotError = nil;
            if (!SpliceKit_mixerBuildRoleSnapshot(timeline, &sequence, &rootObject, &allClips, &roleOrder, &snapshotError)) {
                result = @{@"error": snapshotError ?: @"Unable to inspect mixer roles"};
                return;
            }

            SEL setSoloedSel = NSSelectorFromString(@"setSoloedObjects:");
            if (![sequence respondsToSelector:setSoloedSel]) {
                result = @{@"error": @"FCP sequence does not expose solo controls"};
                return;
            }

            if ([mode isEqualToString:@"clear"]) {
                ((void (*)(id, SEL, id))objc_msgSend)(sequence, setSoloedSel, nil);
                result = @{
                    @"ok": @YES,
                    @"mode": mode,
                    @"soloed": @NO,
                    @"soloActive": @NO,
                    @"soloObjectCount": @(0)
                };
                return;
            }

            NSInteger index = NSNotFound;
            NSString *role = SpliceKit_mixerRoleFromParams(params, roleOrder, &index);
            if (role.length == 0) {
                result = @{@"error": @"role or index parameter required"};
                return;
            }

            NSArray *roleObjects = SpliceKit_mixerObjectsForRole(allClips, role);
            if (roleObjects.count == 0) {
                result = @{@"error": @"No timeline objects found for this mixer role"};
                return;
            }

            NSSet *currentSoloed = SpliceKit_mixerSoloedObjects(sequence) ?: [NSSet set];
            NSMutableSet *nextSoloed = [NSMutableSet setWithSet:currentSoloed];
            BOOL currentlySoloed = SpliceKit_mixerSetIntersectsObjects(currentSoloed, roleObjects);

            BOOL hasExplicitSolo = (params[@"solo"] != nil);
            BOOL targetSoloed = hasExplicitSolo ? [params[@"solo"] boolValue] : !currentlySoloed;
            if ([mode isEqualToString:@"add"]) {
                targetSoloed = YES;
            } else if ([mode isEqualToString:@"remove"]) {
                targetSoloed = NO;
            } else if ([mode isEqualToString:@"exclusive"]) {
                if (!hasExplicitSolo) targetSoloed = YES;
                [nextSoloed removeAllObjects];
            } else if (![mode isEqualToString:@"toggle"]) {
                result = @{@"error": @"mode must be toggle, exclusive, add, remove, or clear"};
                return;
            }

            if (targetSoloed) {
                [nextSoloed addObjectsFromArray:roleObjects];
            } else {
                [nextSoloed minusSet:[NSSet setWithArray:roleObjects]];
            }

            NSSet *nextSet = nextSoloed.count > 0 ? [NSSet setWithSet:nextSoloed] : nil;
            ((void (*)(id, SEL, id))objc_msgSend)(sequence, setSoloedSel, nextSet);

            BOOL roleSoloed = SpliceKit_mixerSetIntersectsObjects(nextSet, roleObjects);
            result = @{
                @"ok": @YES,
                @"mode": mode,
                @"role": role,
                @"index": @(index),
                @"soloed": @(roleSoloed),
                @"soloActive": @(nextSet.count > 0),
                @"roleObjectCount": @(roleObjects.count),
                @"soloObjectCount": @(nextSet.count)
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// mixer.setMute — mute role faders through FCP's disabled audio-role playback map
NSDictionary *SpliceKit_handleMixerSetMute(NSDictionary *params) {
    NSString *mode = [params[@"mode"] isKindOfClass:[NSString class]] ? params[@"mode"] : @"toggle";

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = nil;
            id rootObject = nil;
            NSMutableArray *allClips = nil;
            NSMutableOrderedSet *roleOrder = nil;
            NSString *snapshotError = nil;
            if (!SpliceKit_mixerBuildRoleSnapshot(timeline, &sequence, &rootObject, &allClips, &roleOrder, &snapshotError)) {
                result = @{@"error": snapshotError ?: @"Unable to inspect mixer roles"};
                return;
            }

            id playbackRoot = rootObject ? rootObject : sequence;

            if ([mode isEqualToString:@"clear"]) {
                NSMutableOrderedSet *allRoleUIDs = [NSMutableOrderedSet orderedSet];
                for (NSString *role in roleOrder) {
                    [allRoleUIDs addObjectsFromArray:SpliceKit_mixerRoleUIDsForRole(allClips, role)];
                }
                if (allRoleUIDs.count > 0) {
                    NSString *setError = nil;
                    BOOL ok = SpliceKit_mixerSetAudioRolesEnabled(
                        playbackRoot, sequence, [NSSet setWithArray:[allRoleUIDs array]], YES, &setError);
                    if (!ok) {
                        result = @{@"error": setError ?: @"Failed to clear mixer role mutes"};
                        return;
                    }
                }
                result = @{
                    @"ok": @YES,
                    @"mode": mode,
                    @"muted": @NO,
                    @"roleUIDCount": @(allRoleUIDs.count)
                };
                return;
            }

            NSInteger index = NSNotFound;
            NSString *role = SpliceKit_mixerRoleFromParams(params, roleOrder, &index);
            if (role.length == 0) {
                result = @{@"error": @"role or index parameter required"};
                return;
            }

            NSArray<NSString *> *roleUIDs = SpliceKit_mixerRoleUIDsForRole(allClips, role);
            if (roleUIDs.count == 0) {
                result = @{@"error": @"No audio role UIDs found for this mixer fader"};
                return;
            }

            NSSet *disabledAudioRoleUIDs = SpliceKit_mixerDisabledAudioRoleUIDsForRootObject(rootObject, sequence);
            NSUInteger mutedUIDCount = SpliceKit_mixerCountDisabledRoleUIDs(roleUIDs, disabledAudioRoleUIDs);
            BOOL currentlyMuted = (roleUIDs.count > 0 && mutedUIDCount == roleUIDs.count);

            BOOL hasExplicitMuted = (params[@"muted"] != nil);
            BOOL targetMuted = hasExplicitMuted ? [params[@"muted"] boolValue] : !currentlyMuted;
            if ([mode isEqualToString:@"mute"]) {
                targetMuted = YES;
            } else if ([mode isEqualToString:@"unmute"]) {
                targetMuted = NO;
            } else if (![mode isEqualToString:@"toggle"]) {
                result = @{@"error": @"mode must be toggle, mute, unmute, or clear"};
                return;
            }

            NSString *setError = nil;
            BOOL ok = SpliceKit_mixerSetAudioRolesEnabled(
                playbackRoot, sequence, [NSSet setWithArray:roleUIDs], !targetMuted, &setError);
            if (!ok) {
                result = @{@"error": setError ?: @"Failed to update mixer role mute"};
                return;
            }

            result = @{
                @"ok": @YES,
                @"mode": mode,
                @"role": role,
                @"index": @(index),
                @"muted": @(targetMuted),
                @"roleUIDCount": @(roleUIDs.count)
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
	    return result;
}

// mixer.setMasterVolume — set the playback/output master level
NSDictionary *SpliceKit_handleMixerSetMasterVolume(NSDictionary *params) {
    NSNumber *dbVal = params[@"volumeDB"];
    NSNumber *linearVal = params[@"volumeLinear"];
    if (!dbVal && !linearVal) return @{@"error": @"volumeDB or volumeLinear parameter required"};

    double linear;
    if (linearVal) {
        linear = [linearVal doubleValue];
    } else {
        double db = [dbVal doubleValue];
        linear = (db <= -96.0) ? 0.0 : pow(10.0, db / 20.0);
    }

    if (!isfinite(linear)) linear = 0.0;
    if (linear < 0.0) linear = 0.0;
    if (linear > 1.0) linear = 1.0;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id audioDest = SpliceKit_getMasterAudioDest();
            if (!audioDest) {
                result = @{@"error": @"No master audio output found"};
                return;
            }

            SEL setVolumeSel = NSSelectorFromString(@"setOutputVolume:");
            SEL outputVolumeSel = NSSelectorFromString(@"outputVolume");
            if (![audioDest respondsToSelector:setVolumeSel] || ![audioDest respondsToSelector:outputVolumeSel]) {
                result = @{@"error": @"Master audio destination does not expose volume controls"};
                return;
            }

            ((BOOL (*)(id, SEL, float))objc_msgSend)(audioDest, setVolumeSel, (float)linear);

            double readback = ((float (*)(id, SEL))objc_msgSend)(audioDest, outputVolumeSel);
            if (!isfinite(readback) || readback < 0.0) readback = 0.0;
            if (readback > 1.0) readback = 1.0;

            double readbackDB = (readback > 0.000001) ? 20.0 * log10(readback) : -96.0;
            if (!isfinite(readbackDB) || readbackDB < -96.0) readbackDB = -96.0;

            result = @{
                @"ok": @YES,
                @"handle": SpliceKit_storeHandle(audioDest) ?: @"",
                @"volumeLinear": @(readback),
                @"volumeDB": @(readbackDB),
                @"minDB": @(-96.0),
                @"maxDB": @(0.0)
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// Active undo transactions for mixer fader drags
static NSMutableDictionary *sMixerUndoTransactions = nil;

// mixer.volumeBegin — open undo transaction for a fader drag
NSDictionary *SpliceKit_handleMixerVolumeBegin(NSDictionary *params) {
    NSString *effectStackHandle = params[@"effectStackHandle"];
    // Also accept audioEffectStackHandle (preferred for mixer)
    if (!effectStackHandle) effectStackHandle = params[@"audioEffectStackHandle"];
    if (!effectStackHandle) return @{@"error": @"effectStackHandle or audioEffectStackHandle parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id effectStack = SpliceKit_resolveHandle(effectStackHandle);
            if (!effectStack) {
                result = @{@"error": @"effectStackHandle not found"};
                return;
            }

            // Open undo transaction
            SEL beginSel = NSSelectorFromString(@"actionBegin:animationHint:deferUpdates:");
            if ([effectStack respondsToSelector:beginSel]) {
                ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
                    effectStack, beginSel, @"Adjust Volume", nil, YES);
            }

            // Track this transaction
            if (!sMixerUndoTransactions) sMixerUndoTransactions = [NSMutableDictionary dictionary];
            sMixerUndoTransactions[effectStackHandle] = @YES;

            result = @{@"ok": @YES, @"effectStackHandle": effectStackHandle};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// mixer.volumeEnd — close undo transaction for a fader drag
NSDictionary *SpliceKit_handleMixerVolumeEnd(NSDictionary *params) {
    NSString *effectStackHandle = params[@"effectStackHandle"];
    if (!effectStackHandle) effectStackHandle = params[@"audioEffectStackHandle"];
    if (!effectStackHandle) return @{@"error": @"effectStackHandle or audioEffectStackHandle parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id effectStack = SpliceKit_resolveHandle(effectStackHandle);
            if (!effectStack) {
                result = @{@"error": @"effectStackHandle not found"};
                return;
            }

            // Close undo transaction
            SEL endSel = NSSelectorFromString(@"actionEnd:save:error:");
            if ([effectStack respondsToSelector:endSel]) {
                ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
                    effectStack, endSel, @"Adjust Volume", YES, nil);
            }

            // Remove from tracking
            [sMixerUndoTransactions removeObjectForKey:effectStackHandle];

            result = @{@"ok": @YES};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// mixer.setAllVolumes — batch set multiple fader volumes in one undo transaction
NSDictionary *SpliceKit_handleMixerSetAllVolumes(NSDictionary *params) {
    NSArray *volumes = params[@"volumes"]; // [{handle, volumeDB or volumeLinear}, ...]
    if (!volumes || ![volumes isKindOfClass:[NSArray class]] || volumes.count == 0) {
        return @{@"error": @"volumes array required: [{handle, volumeDB or volumeLinear}, ...]"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSMutableArray *results = [NSMutableArray array];
            for (NSDictionary *entry in volumes) {
                NSString *handle = entry[@"handle"];
                if (!handle) { [results addObject:@{@"error": @"missing handle"}]; continue; }

                id channel = SpliceKit_resolveHandle(handle);
                if (!channel) { [results addObject:@{@"error": @"handle not found"}]; continue; }

                NSNumber *dbVal = entry[@"volumeDB"];
                NSNumber *linearVal = entry[@"volumeLinear"];
                double linear;
                if (linearVal) {
                    linear = [linearVal doubleValue];
                } else if (dbVal) {
                    double db = [dbVal doubleValue];
                    linear = (db <= -144.0) ? 0.0 : pow(10.0, db / 20.0);
                } else {
                    [results addObject:@{@"error": @"volumeDB or volumeLinear required"}];
                    continue;
                }

                if (linear < 0.0) linear = 0.0;
                if (linear > 3.98) linear = 3.98;

                SpliceKit_removeChannelKeyframes(channel);
                BOOL ok = SpliceKit_mixerSetStaticChannelValue(channel, linear);
                double readback = ok ? SpliceKit_channelValue(channel) : 0;
                [results addObject:@{
                    @"handle": handle,
                    @"ok": @(ok),
                    @"volumeLinear": @(readback),
                    @"volumeDB": SpliceKit_mixerJSONDBNumberFromLinear(readback, -96.0)
                }];
            }
            result = @{@"ok": @YES, @"results": results};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}
