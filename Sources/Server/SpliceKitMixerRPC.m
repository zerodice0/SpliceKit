//
//  SpliceKitMixerRPC.m
//  Builds mixer snapshots for the active timeline.
//

#import "SpliceKitMixerRPCInternal.h"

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

            SpliceKitMixerMetering metering = SpliceKit_mixerReadMetering(
                timeline, indexed, transportPlaying, toolSkimming, skimmedRole, skimmedName);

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
                        @"playing": @(transportPlaying || metering.meteringLive)
                    } mutableCopy];
                }
            } @catch (NSException *e) {}

            NSMutableDictionary *payload = [@{
                @"playheadSeconds": @(playheadSec),
                @"playheadTime": SpliceKit_serializeCMTime(playhead),
                @"isPlaying": @(transportPlaying),
                @"isMeteringLive": @(metering.meteringLive),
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
                @"meteringLive": @(metering.meteringLive),
                @"playerMeteringEnabled": @(metering.playerMeteringEnabled),
                @"usedPlayerMetering": @(metering.usedPlayerMetering),
                @"usedLayerFallback": @(metering.usedLayerFallback),
                @"layerFallbackPeak": @(metering.layerFallbackPeak),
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
