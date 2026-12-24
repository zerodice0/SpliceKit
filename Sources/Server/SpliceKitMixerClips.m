//
//  SpliceKitMixerClips.m
//  Roles, levels and audio clips the mixer works on.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Mixer Handlers

// Helper: get effectStack from a clip, handling compound clips
id SpliceKit_getClipEffectStack(id clip) {
    if (!clip) return nil;

    // Role-bearing collections have their own audio effect stack. Prefer that over
    // the first contained media component so connected stems keep separate gain.
    if ([clip isKindOfClass:objc_getClass("FFAnchoredCollection")]) {
        @try {
            SEL audioEffectsSel = NSSelectorFromString(@"audioEffects");
            if ([clip respondsToSelector:audioEffectsSel]) {
                id audioES = ((id (*)(id, SEL))objc_msgSend)(clip, audioEffectsSel);
                if (audioES) return audioES;
            }

            id items = [clip valueForKey:@"containedItems"];
            if ([items isKindOfClass:[NSArray class]] && [(NSArray *)items count] > 0) {
                id firstItem = [(NSArray *)items firstObject];
                if ([firstItem respondsToSelector:@selector(effectStack)]) {
                    id es = ((id (*)(id, SEL))objc_msgSend)(firstItem, @selector(effectStack));
                    if (es) return es;
                }
            }
        } @catch (NSException *e) {}
    }

    // Direct effectStack access
    if ([clip respondsToSelector:@selector(effectStack)]) {
        return ((id (*)(id, SEL))objc_msgSend)(clip, @selector(effectStack));
    }
    return nil;
}

// Helper: read volume (dB and linear) from a clip.
// FCP stores audio effects in a separate effectStack accessed via audioEffectsForIdentifier:
// (not the main effectStack which is for video effects).
// Mixer state for volume reads — set before calling readVolume
SpliceKit_CMTime sMixerPlayheadTime = {0, 0, 17, 0}; // default: kCMTimeIndefinite
id sMixerContainer = nil; // primaryObject for containerToLocalTime conversion

static BOOL SpliceKit_refreshMixerTimelineState(void) {
    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) return NO;

    id sequence = nil;
    @try {
        SEL seqSel = @selector(sequence);
        if ([timeline respondsToSelector:seqSel]) {
            sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
        }
    } @catch (NSException *e) {}
    if (!sequence) return NO;

    SpliceKit_CMTime playhead = {0, 1, 0, 0};
    @try {
        SEL playheadSel = @selector(playheadTime);
        if ([timeline respondsToSelector:playheadSel]) {
            playhead = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(timeline, playheadSel);
        }
    } @catch (NSException *e) {}

    id primaryObj = nil;
    @try {
        SEL primarySel = @selector(primaryObject);
        if ([sequence respondsToSelector:primarySel]) {
            primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, primarySel);
        }
    } @catch (NSException *e) {}

    if (!primaryObj || playhead.timescale <= 0) return NO;

    sMixerPlayheadTime = playhead;
    sMixerContainer = primaryObj;
    return YES;
}

// Convert absolute timeline time to clip-local time for keyframe reads
static SpliceKit_CMTime SpliceKit_clipLocalTime(id clip, SpliceKit_CMTime absTime, id container) {
    if (!clip || !container) return absTime;
    @try {
        SEL sel = NSSelectorFromString(@"containerToLocalTime:container:");
        if ([clip respondsToSelector:sel]) {
            return ((SpliceKit_CMTime (*)(id, SEL, SpliceKit_CMTime, id))STRET_MSG)(
                clip, sel, absTime, container);
        }
    } @catch (NSException *e) {}
    return absTime;
}

// Write one automation point to the mixer's volume channel at the live playhead.
// The current timeline state is refreshed here so drag writes do not depend on UI poll cadence.
BOOL SpliceKit_mixerWriteAutomationPoint(id clip, id channel, double value) {
    if (!clip || !channel) return NO;
    if (!SpliceKit_refreshMixerTimelineState()) return NO;

    SpliceKit_CMTime localTime = SpliceKit_clipLocalTime(clip, sMixerPlayheadTime, sMixerContainer);
    BOOL beganOperation = NO;

    @try {
        SEL beginSel = NSSelectorFromString(@"operationBegin");
        if ([channel respondsToSelector:beginSel]) {
            ((void (*)(id, SEL))objc_msgSend)(channel, beginSel);
            beganOperation = YES;
        }
    } @catch (NSException *e) {}

    // Match FCP's inspector/slider behavior: read current value first, then write
    // a timed curve value with the auto-keyframe option enabled.
    (void)SpliceKit_channelValueAtTime(channel, localTime);
    BOOL ok = SpliceKit_setChannelValueAtTimeWithOptions(channel, value, localTime, 1);

    @try {
        SEL endSel = NSSelectorFromString(@"operationEnd");
        if (beganOperation && [channel respondsToSelector:endSel]) {
            ((void (*)(id, SEL))objc_msgSend)(channel, endSel);
        }
    } @catch (NSException *e) {}

    return ok;
}

static NSNumber *SpliceKit_mixerJSONDBNumber(double db, double floorDB);

void SpliceKit_installMixerSkimHooks(void);

BOOL sMixerSkimmingLatched = NO;
CFAbsoluteTime sMixerLastSkimBeginTime = 0;
CFAbsoluteTime sMixerLastSkimEndTime = 0;
CFAbsoluteTime sMixerLastSkimUpdateTime = 0;
static IMP sOrigFFPlayerBeginSkimming = NULL;
static IMP sOrigFFPlayerEndSkimming = NULL;
static IMP sOrigTimelineHandlerDidUpdateSkimming = NULL;

void SpliceKit_readVolume(id clip, id effectStack, NSMutableDictionary *out) {
    if (!clip && !effectStack) return;

    // Strategy 1: Use audioEffectsForIdentifier: on the clip (correct FCP pattern)
    if (clip) {
        @try {
            SEL aeSel = NSSelectorFromString(@"audioEffectsForIdentifier:");
            if ([clip respondsToSelector:aeSel]) {
                id audioES = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(clip, aeSel, 0ULL);
                if (audioES) {
                    out[@"audioEffectStackHandle"] = SpliceKit_storeHandle(audioES);
                    SEL volSel = NSSelectorFromString(@"audioLevelChannel");
                    if ([audioES respondsToSelector:volSel]) {
                        id volChan = ((id (*)(id, SEL))objc_msgSend)(audioES, volSel);
                        if (volChan) {
                            out[@"volumeChannelHandle"] = SpliceKit_storeHandle(volChan);
                            // Convert playhead time to clip-local time for keyframe reads
                            SpliceKit_CMTime localTime = SpliceKit_clipLocalTime(clip, sMixerPlayheadTime, sMixerContainer);
                            double linear = SpliceKit_channelValueAtTime(volChan, localTime);
                            out[@"volumeLinear"] = @(linear);
                            out[@"volumeDB"] = SpliceKit_mixerJSONDBNumberFromLinear(linear, -96.0);
                            return;
                        }
                    }
                }
            }
        } @catch (NSException *e) {}
    }

    // Strategy 2: Fallback to effectStack.audioLevelChannel (for clips where the above doesn't work)
    if (effectStack) {
        @try {
            SEL volSel = NSSelectorFromString(@"audioLevelChannel");
            if ([effectStack respondsToSelector:volSel]) {
                id volChan = ((id (*)(id, SEL))objc_msgSend)(effectStack, volSel);
                if (volChan) {
                    SpliceKit_CMTime localTime = SpliceKit_clipLocalTime(clip, sMixerPlayheadTime, sMixerContainer);
                    double linear = SpliceKit_channelValueAtTime(volChan, localTime);
                    out[@"volumeLinear"] = @(linear);
                    out[@"volumeDB"] = SpliceKit_mixerJSONDBNumberFromLinear(linear, -96.0);
                    out[@"volumeChannelHandle"] = SpliceKit_storeHandle(volChan);
                    return;
                }
            }
        } @catch (NSException *e) {}
    }
}

static NSNumber *SpliceKit_mixerJSONDBNumber(double db, double floorDB) {
    if (!isfinite(db) || db < floorDB) db = floorDB;
    return @(db);
}

NSNumber *SpliceKit_mixerJSONDBNumberFromLinear(double linear, double floorDB) {
    if (!isfinite(linear) || linear <= 0.000001) return @(floorDB);
    double db = 20.0 * log10(linear);
    if (!isfinite(db) || db < floorDB) db = floorDB;
    return @(db);
}

static void SpliceKit_swizzled_FFPlayer_beginSkimming(id self, SEL _cmd) {
    sMixerSkimmingLatched = YES;
    sMixerLastSkimBeginTime = CFAbsoluteTimeGetCurrent();
    sMixerLastSkimUpdateTime = sMixerLastSkimBeginTime;
    SpliceKit_log(@"[MixerSkim] beginSkimming");
    if (sOrigFFPlayerBeginSkimming) {
        ((void (*)(id, SEL))sOrigFFPlayerBeginSkimming)(self, _cmd);
    }
}

static void SpliceKit_swizzled_FFPlayer_endSkimming(id self, SEL _cmd) {
    sMixerSkimmingLatched = NO;
    sMixerLastSkimEndTime = CFAbsoluteTimeGetCurrent();
    SpliceKit_log(@"[MixerSkim] endSkimming");
    if (sOrigFFPlayerEndSkimming) {
        ((void (*)(id, SEL))sOrigFFPlayerEndSkimming)(self, _cmd);
    }
}

static void SpliceKit_swizzled_Timeline_handlerDidUpdateSkimming(id self, SEL _cmd, id info) {
    sMixerLastSkimUpdateTime = CFAbsoluteTimeGetCurrent();
    if (sOrigTimelineHandlerDidUpdateSkimming) {
        ((void (*)(id, SEL, id))sOrigTimelineHandlerDidUpdateSkimming)(self, _cmd, info);
    }
}

void SpliceKit_installMixerSkimHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class playerCls = NSClassFromString(@"FFPlayer");
        if (playerCls) {
            Method beginMethod = class_getInstanceMethod(playerCls, @selector(beginSkimming));
            if (beginMethod && !sOrigFFPlayerBeginSkimming) {
                sOrigFFPlayerBeginSkimming = SpliceKit_swizzleMethod(
                    playerCls, @selector(beginSkimming), (IMP)SpliceKit_swizzled_FFPlayer_beginSkimming);
            }
            Method endMethod = class_getInstanceMethod(playerCls, @selector(endSkimming));
            if (endMethod && !sOrigFFPlayerEndSkimming) {
                sOrigFFPlayerEndSkimming = SpliceKit_swizzleMethod(
                    playerCls, @selector(endSkimming), (IMP)SpliceKit_swizzled_FFPlayer_endSkimming);
            }
        }

        Class timelineCls = NSClassFromString(@"FFAnchoredTimelineModule");
        SEL updateSel = NSSelectorFromString(@"handlerDidUpdateSkimming:");
        if (timelineCls && class_getInstanceMethod(timelineCls, updateSel) && !sOrigTimelineHandlerDidUpdateSkimming) {
            sOrigTimelineHandlerDidUpdateSkimming = SpliceKit_swizzleMethod(
                timelineCls, updateSel, (IMP)SpliceKit_swizzled_Timeline_handlerDidUpdateSkimming);
        }

        SpliceKit_log(@"[MixerSkim] Hooks installed: begin=%@ end=%@ update=%@",
                      sOrigFFPlayerBeginSkimming ? @"yes" : @"no",
                      sOrigFFPlayerEndSkimming ? @"yes" : @"no",
                      sOrigTimelineHandlerDidUpdateSkimming ? @"yes" : @"no");
    });
}

NSArray<NSDictionary *> *SpliceKit_mixerRecordDebugState(NSDictionary *state) {
    static NSMutableArray<NSDictionary *> *history = nil;
    static NSString *lastSignature = nil;

    if (!history) history = [NSMutableArray array];
    if (![state isKindOfClass:[NSDictionary class]]) return [history copy];

    double roundedTime = floor([state[@"activeTimeSeconds"] doubleValue] * 4.0) / 4.0;
    NSString *signature = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@|%@|%.2f",
                           state[@"toolSkimming"] ?: @NO,
                           state[@"transportPlaying"] ?: @NO,
                           state[@"meteringLive"] ?: @NO,
                           state[@"usedPlayerMetering"] ?: @NO,
                           state[@"usedLayerFallback"] ?: @NO,
                           state[@"skimmedRole"] ?: @"",
                           state[@"skimmedName"] ?: @"",
                           roundedTime];
    if ([lastSignature isEqualToString:signature]) {
        return [history copy];
    }

    lastSignature = [signature copy];
    NSMutableDictionary *entry = [state mutableCopy];
    entry[@"wallTime"] = @([[NSDate date] timeIntervalSince1970]);
    entry[@"roundedActiveTimeSeconds"] = @(roundedTime);
    [history addObject:entry];
    while (history.count > 20) {
        [history removeObjectAtIndex:0];
    }
    return [history copy];
}

// Helper: read audio role info from a clip — returns name and color.
// Uses audioRoleIdentifier → library lookup → displayName, and
// FFColorForRole colorSchemeForRolesOfObject: → baseColor for the actual FCP role color.
NSString *SpliceKit_readClipRole(id clip) {
    if (!clip) return nil;

    @try {
        SEL ariSel = NSSelectorFromString(@"audioRoleIdentifier");
        if (![clip respondsToSelector:ariSel]) return nil;

        id roleUID = ((id (*)(id, SEL))objc_msgSend)(clip, ariSel);
        if (!roleUID || ![roleUID isKindOfClass:[NSString class]]) return nil;

        id libs = SpliceKit_activeLibraries();
        if (!libs || ![libs isKindOfClass:[NSArray class]] || [(NSArray *)libs count] == 0) return nil;

        for (id library in (NSArray *)libs) {
            SEL findSel = NSSelectorFromString(@"findRoleWithUID:");
            if (![library respondsToSelector:findSel]) continue;

            id role = ((id (*)(id, SEL, id))objc_msgSend)(library, findSel, roleUID);
            if (!role) continue;

            if ([role respondsToSelector:@selector(displayName)]) {
                id name = ((id (*)(id, SEL))objc_msgSend)(role, @selector(displayName));
                if ([name isKindOfClass:[NSString class]] && [(NSString *)name length] > 0)
                    return (NSString *)name;
            }
        }
    } @catch (NSException *e) {}

    // Fallback: known built-in UUIDs
    @try {
        SEL guessSel = NSSelectorFromString(@"guessAudioBuiltInMainRoleUID");
        if ([clip respondsToSelector:guessSel]) {
            id uid = ((id (*)(id, SEL))objc_msgSend)(clip, guessSel);
            if ([uid isKindOfClass:[NSString class]]) {
                if ([uid isEqualToString:@"AzxbPvadwQbKPP4kwdFxLVg"]) return @"Dialogue";
                if ([uid isEqualToString:@"A4bkI8U6kRJmBTQDqKJcJrg"]) return @"Music";
                if ([uid isEqualToString:@"ASw2gOhIuSd2wQ8jgLyN3Ew"]) return @"Effects";
            }
        }
    } @catch (NSException *e) {}

    return nil;
}

NSString *SpliceKit_rawClipRoleUID(id clip) {
    if (!clip) return nil;
    @try {
        SEL ariSel = NSSelectorFromString(@"audioRoleIdentifier");
        if ([clip respondsToSelector:ariSel]) {
            id roleUID = ((id (*)(id, SEL))objc_msgSend)(clip, ariSel);
            if ([roleUID isKindOfClass:[NSString class]] && [roleUID length] > 0) {
                return roleUID;
            }
        }

        SEL guessSel = NSSelectorFromString(@"guessAudioBuiltInMainRoleUID");
        if ([clip respondsToSelector:guessSel]) {
            id roleUID = ((id (*)(id, SEL))objc_msgSend)(clip, guessSel);
            if ([roleUID isKindOfClass:[NSString class]] && [roleUID length] > 0) {
                return roleUID;
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

// Helper: read the FCP role color for a clip as RGB hex string (e.g. "#3A7D44")
static NSString *SpliceKit_readClipRoleColor(id clip) {
    if (!clip) return nil;
    @try {
        Class colorForRole = objc_getClass("FFColorForRole");
        if (!colorForRole) return nil;
        SEL csSel = NSSelectorFromString(@"colorSchemeForRolesOfObject:");
        if (![colorForRole respondsToSelector:csSel]) return nil;

        id scheme = ((id (*)(Class, SEL, id))objc_msgSend)(colorForRole, csSel, clip);
        if (!scheme) return nil;

        // Use itemForegroundColor for bright text, fall back to baseColor
        SEL fgSel = NSSelectorFromString(@"itemForegroundColor");
        SEL baseSel = NSSelectorFromString(@"baseColor");
        NSColor *color = nil;
        if ([scheme respondsToSelector:fgSel])
            color = ((id (*)(id, SEL))objc_msgSend)(scheme, fgSel);
        if (!color && [scheme respondsToSelector:baseSel])
            color = ((id (*)(id, SEL))objc_msgSend)(scheme, baseSel);
        if (!color) return nil;

        // Convert to sRGB and extract components
        NSColor *rgb = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (!rgb) return nil;
        CGFloat r, g, b, a;
        [rgb getRed:&r green:&g blue:&b alpha:&a];
        return [NSString stringWithFormat:@"#%02X%02X%02X",
            (int)(r * 255), (int)(g * 255), (int)(b * 255)];
    } @catch (NSException *e) {}
    return nil;
}

NSArray *SpliceKit_mixerArrayFromContainer(id value) {
    if (!value) return nil;
    if ([value isKindOfClass:[NSArray class]]) return value;
    if ([value isKindOfClass:[NSSet class]]) return [(NSSet *)value allObjects];
    SEL allObjectsSel = NSSelectorFromString(@"allObjects");
    if ([value respondsToSelector:allObjectsSel]) {
        @try {
            id arr = ((id (*)(id, SEL))objc_msgSend)(value, allObjectsSel);
            if ([arr isKindOfClass:[NSArray class]]) return arr;
        } @catch (NSException *e) {}
    }
    return nil;
}

BOOL SpliceKit_mixerIsCollectionLike(id item) {
    if (!item) return NO;
    NSString *cls = NSStringFromClass([item class]) ?: @"";
    return [cls containsString:@"Collection"] ||
           [cls containsString:@"Storyline"] ||
           [cls containsString:@"Sequence"] ||
           [cls containsString:@"Container"];
}

BOOL SpliceKit_mixerIsSkippableItem(id item) {
    NSString *cls = NSStringFromClass([item class]) ?: @"";
    return [cls containsString:@"Gap"] || [cls containsString:@"Transition"];
}

static BOOL SpliceKit_mixerHasExplicitAudioRole(id item) {
    NSString *roleUID = SpliceKit_rawClipRoleUID(item);
    return roleUID.length > 0;
}

static BOOL SpliceKit_mixerHasAudio(id item) {
    if (!item) return NO;
    @try {
        SEL hasAudioSel = NSSelectorFromString(@"hasAudio");
        if ([item respondsToSelector:hasAudioSel]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(item, hasAudioSel);
        }
    } @catch (NSException *e) {}
    return NO;
}

static BOOL SpliceKit_mixerIsAudioCarrier(id item) {
    if (!item || SpliceKit_mixerIsSkippableItem(item)) return NO;

    NSString *cls = NSStringFromClass([item class]) ?: @"";
    if (SpliceKit_mixerIsCollectionLike(item)) {
        return NO;
    }

    SEL aeSel = NSSelectorFromString(@"audioEffectsForIdentifier:");
    SEL ariSel = NSSelectorFromString(@"audioRoleIdentifier");
    SEL volSel = NSSelectorFromString(@"audioLevelChannel");
    return [item respondsToSelector:aeSel] ||
           [item respondsToSelector:ariSel] ||
           [item respondsToSelector:volSel] ||
           [cls containsString:@"MediaComponent"];
}

static BOOL SpliceKit_mixerTryReadEffectiveRange(id primaryObj, SEL erSel, id item,
                                                 double *outStartSec, double *outEndSec) {
    if (!primaryObj || !item || !erSel || !outStartSec || !outEndSec) return NO;
    @try {
        SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
            primaryObj, erSel, item);
        if (range.start.timescale <= 0 || range.duration.timescale <= 0) return NO;
        double startSec = (double)range.start.value / range.start.timescale;
        double durSec = (double)range.duration.value / range.duration.timescale;
        if (!isfinite(startSec) || !isfinite(durSec) || durSec <= 0.0) return NO;
        *outStartSec = startSec;
        *outEndSec = startSec + durSec;
        return YES;
    } @catch (NSException *e) {}
    return NO;
}

void SpliceKit_mixerCollectClipEntries(id item,
                                              id primaryObj,
                                              SEL erSel,
                                              BOOL canGetRange,
                                              NSInteger inheritedLane,
                                              double inheritedStartSec,
                                              double inheritedEndSec,
                                              NSMutableArray *out,
                                              NSMutableSet<NSString *> *visited) {
    if (!item || !out || !visited) return;

    NSString *visitKey = SpliceKit_handlePointerKey(item);
    if (visitKey.length == 0 || [visited containsObject:visitKey]) return;
    [visited addObject:visitKey];

    if (SpliceKit_mixerIsSkippableItem(item)) return;

    NSInteger lane = inheritedLane;
    @try {
        SEL laneSel = NSSelectorFromString(@"anchoredLane");
        if ([item respondsToSelector:laneSel]) {
            lane = (NSInteger)((long long (*)(id, SEL))objc_msgSend)(item, laneSel);
        }
    } @catch (NSException *e) {}

    double startSec = inheritedStartSec;
    double endSec = inheritedEndSec;
    if (canGetRange) {
        double rangeStart = 0.0;
        double rangeEnd = 0.0;
        if (SpliceKit_mixerTryReadEffectiveRange(primaryObj, erSel, item, &rangeStart, &rangeEnd)) {
            startSec = rangeStart;
            endSec = rangeEnd;
        }
    }

    SEL containedSel = NSSelectorFromString(@"containedItems");
    NSArray *contained = [item respondsToSelector:containedSel]
        ? SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(item, containedSel))
        : nil;

    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    NSArray *anchored = [item respondsToSelector:anchoredSel]
        ? SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(item, anchoredSel))
        : nil;

    BOOL collectionRoleCarrier = SpliceKit_mixerIsCollectionLike(item) &&
                                 SpliceKit_mixerHasExplicitAudioRole(item) &&
                                 SpliceKit_mixerHasAudio(item);
    if ((collectionRoleCarrier || SpliceKit_mixerIsAudioCarrier(item)) &&
        endSec > startSec + 0.0001) {
        NSString *role = SpliceKit_readClipRole(item) ?: @"Dialogue";
        NSString *roleUID = SpliceKit_rawClipRoleUID(item) ?: @"";
        NSString *roleColor = SpliceKit_readClipRoleColor(item) ?: @"";
        [out addObject:@{
            @"item": item,
            @"role": role,
            @"roleUID": roleUID,
            @"roleColor": roleColor,
            @"start": @(startSec),
            @"end": @(endSec),
            @"lane": @(lane),
        }];
    }

    if (!collectionRoleCarrier) {
        for (id child in contained) {
            SpliceKit_mixerCollectClipEntries(child, primaryObj, erSel, canGetRange,
                                              lane, startSec, endSec, out, visited);
        }
    }
    for (id child in anchored) {
        SpliceKit_mixerCollectClipEntries(child, primaryObj, erSel, canGetRange,
                                          lane, startSec, endSec, out, visited);
    }
}

NSMutableOrderedSet *SpliceKit_mixerRoleOrderFromClips(NSArray<NSDictionary *> *allClips) {
    NSMutableOrderedSet *roleOrder = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *clip in allClips) {
        NSString *r = clip[@"role"];
        if ([r containsString:@"Dialogue"]) [roleOrder addObject:r];
    }
    for (NSDictionary *clip in allClips) {
        NSString *r = clip[@"role"];
        if ([r containsString:@"Music"]) [roleOrder addObject:r];
    }
    for (NSDictionary *clip in allClips) {
        NSString *r = clip[@"role"];
        if ([r containsString:@"Effects"]) [roleOrder addObject:r];
    }
    for (NSDictionary *clip in allClips) {
        NSString *r = clip[@"role"];
        if (r.length > 0) [roleOrder addObject:r];
    }
    return roleOrder;
}

NSArray *SpliceKit_mixerObjectsForRole(NSArray<NSDictionary *> *allClips, NSString *role) {
    if (role.length == 0) return @[];
    NSMutableArray *objects = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    for (NSDictionary *clip in allClips) {
        if (![clip[@"role"] isEqualToString:role]) continue;
        id item = clip[@"item"];
        if (!item) continue;
        NSString *key = SpliceKit_handlePointerKey(item);
        if (key.length > 0 && [visited containsObject:key]) continue;
        if (key.length > 0) [visited addObject:key];
        [objects addObject:item];
    }
    return objects;
}

id SpliceKit_mixerBusEffectStackForObject(id object) {
    if (!object) return nil;

    @try {
        SEL localSel = NSSelectorFromString(@"localAudioEffects");
        if ([object respondsToSelector:localSel]) {
            id stack = ((id (*)(id, SEL))objc_msgSend)(object, localSel);
            if (stack) return stack;
        }
    } @catch (NSException *e) {}

    @try {
        SEL aeSel = NSSelectorFromString(@"audioEffectsForIdentifier:");
        if ([object respondsToSelector:aeSel]) {
            id stack = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(object, aeSel, 0ULL);
            if (stack) return stack;
        }
    } @catch (NSException *e) {}

    @try {
        SEL audioEffectsSel = NSSelectorFromString(@"audioEffects");
        if ([object respondsToSelector:audioEffectsSel]) {
            id stack = ((id (*)(id, SEL))objc_msgSend)(object, audioEffectsSel);
            if (stack) return stack;
        }
    } @catch (NSException *e) {}

    return nil;
}

NSArray *SpliceKit_mixerEffectsInStack(id effectStack) {
    if (!effectStack) return @[];
    for (NSString *selectorName in @[@"visibleEffects", @"effects"]) {
        @try {
            SEL sel = NSSelectorFromString(selectorName);
            if (![effectStack respondsToSelector:sel]) continue;
            id effects = ((id (*)(id, SEL))objc_msgSend)(effectStack, sel);
            NSArray *array = SpliceKit_mixerArrayFromContainer(effects);
            if (array) return array;
        } @catch (NSException *e) {}
    }
    return @[];
}

NSArray<NSString *> *SpliceKit_mixerRoleUIDsForRole(NSArray<NSDictionary *> *allClips, NSString *role) {
    if (role.length == 0) return @[];
    NSMutableOrderedSet<NSString *> *roleUIDs = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *clip in allClips) {
        if (![clip[@"role"] isEqualToString:role]) continue;
        NSString *roleUID = clip[@"roleUID"];
        if (roleUID.length > 0) [roleUIDs addObject:roleUID];
    }
    return [roleUIDs array];
}

BOOL SpliceKit_mixerSetIntersectsObjects(NSSet *set, NSArray *objects) {
    if (set.count == 0 || objects.count == 0) return NO;
    for (id object in objects) {
        if ([set containsObject:object]) return YES;
    }
    return NO;
}

BOOL SpliceKit_mixerBuildRoleSnapshot(id timeline,
                                             id *outSequence,
                                             id *outRootObject,
                                             NSMutableArray **outAllClips,
                                             NSMutableOrderedSet **outRoleOrder,
                                             NSString **outError) {
    if (!timeline) {
        if (outError) *outError = @"No active timeline module. Is a project open?";
        return NO;
    }

    id sequence = nil;
    @try {
        if ([timeline respondsToSelector:@selector(sequence)]) {
            sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
        }
    } @catch (NSException *e) {}
    if (!sequence) {
        if (outError) *outError = @"No sequence in timeline.";
        return NO;
    }

    id primaryObj = nil;
    @try {
        if ([sequence respondsToSelector:@selector(primaryObject)]) {
            primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        }
    } @catch (NSException *e) {}
    if (!primaryObj) {
        if (outError) *outError = @"No primary object on sequence";
        return NO;
    }

    id spineItems = nil;
    @try {
        if ([primaryObj respondsToSelector:@selector(containedItems)]) {
            spineItems = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
        }
    } @catch (NSException *e) {}
    if (!spineItems || ![spineItems isKindOfClass:[NSArray class]]) {
        if (outError) *outError = @"No spine items found";
        return NO;
    }

    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    BOOL canGetRange = [primaryObj respondsToSelector:erSel];
    NSMutableArray *allClips = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    for (id item in (NSArray *)spineItems) {
        SpliceKit_mixerCollectClipEntries(item, primaryObj, erSel, canGetRange,
                                          0, 0.0, 0.0, allClips, visited);
    }

    if (outSequence) *outSequence = sequence;
    if (outRootObject) *outRootObject = primaryObj;
    if (outAllClips) *outAllClips = allClips;
    if (outRoleOrder) *outRoleOrder = SpliceKit_mixerRoleOrderFromClips(allClips);
    return YES;
}

NSString *SpliceKit_mixerRoleFromParams(NSDictionary *params,
                                               NSMutableOrderedSet *roleOrder,
                                               NSInteger *outIndex) {
    NSString *role = [params[@"role"] isKindOfClass:[NSString class]] ? params[@"role"] : nil;
    NSInteger index = NSNotFound;
    if (role.length == 0 && params[@"index"]) {
        index = [params[@"index"] integerValue];
        if (index >= 0 && (NSUInteger)index < roleOrder.count) {
            role = [roleOrder objectAtIndex:(NSUInteger)index];
        }
    } else if (role.length > 0) {
        NSUInteger found = [roleOrder indexOfObject:role];
        if (found != NSNotFound) index = (NSInteger)found;
    }
    if (outIndex) *outIndex = index;
    return role;
}

NSSet *SpliceKit_mixerSoloedObjects(id sequence) {
    @try {
        SEL soloedObjectsSel = NSSelectorFromString(@"soloedObjects");
        if ([sequence respondsToSelector:soloedObjectsSel]) {
            id rawSoloed = ((id (*)(id, SEL))objc_msgSend)(sequence, soloedObjectsSel);
            if ([rawSoloed isKindOfClass:[NSSet class]]) return rawSoloed;
        }
    } @catch (NSException *e) {}
    return nil;
}

static NSSet *SpliceKit_mixerDisabledAudioRoleUIDs(id sequence) {
    @try {
        SEL disabledSel = NSSelectorFromString(@"roleUIDsForDisabledAVRolesOfType:");
        if ([sequence respondsToSelector:disabledSel]) {
            id disabled = ((id (*)(id, SEL, int))objc_msgSend)(sequence, disabledSel, 0);
            if ([disabled isKindOfClass:[NSSet class]]) return disabled;
        }
    } @catch (NSException *e) {}
    return nil;
}

NSSet *SpliceKit_mixerDisabledAudioRoleUIDsForRootObject(id rootObject, id sequence) {
    @try {
        Class playbackRolesClass = objc_getClass("FFTimelinePlaybackRoles");
        SEL disabledMapSel = NSSelectorFromString(@"disabledRoleUIDsMapForRootItem:");
        if (playbackRolesClass && rootObject && [playbackRolesClass respondsToSelector:disabledMapSel]) {
            id map = ((id (*)(Class, SEL, id))objc_msgSend)(playbackRolesClass, disabledMapSel, rootObject);
            if ([map respondsToSelector:@selector(objectForKey:)]) {
                id disabledAudio = ((id (*)(id, SEL, id))objc_msgSend)(map, @selector(objectForKey:), @0);
                if ([disabledAudio isKindOfClass:[NSSet class]]) return disabledAudio;
            }
        }
    } @catch (NSException *e) {}
    return SpliceKit_mixerDisabledAudioRoleUIDs(sequence);
}

NSUInteger SpliceKit_mixerCountDisabledRoleUIDs(NSArray<NSString *> *roleUIDs, NSSet *disabledRoleUIDs) {
    if (roleUIDs.count == 0 || disabledRoleUIDs.count == 0) return 0;
    NSUInteger count = 0;
    for (NSString *roleUID in roleUIDs) {
        if ([disabledRoleUIDs containsObject:roleUID]) count++;
    }
    return count;
}

BOOL SpliceKit_mixerSetAudioRolesEnabled(id rootObject,
                                                id sequence,
                                                NSSet<NSString *> *roleUIDs,
                                                BOOL enabled,
                                                NSString **outError) {
    if (roleUIDs.count == 0) {
        if (outError) *outError = @"No audio role UIDs found for this mixer fader";
        return NO;
    }

    Class playbackRolesClass = objc_getClass("FFTimelinePlaybackRoles");
    SEL setRolesSel = NSSelectorFromString(@"setAudioVideoEnabledState:forAudioRoles:forVideoRoles:inRootItem:");
    if (playbackRolesClass && [playbackRolesClass respondsToSelector:setRolesSel] && rootObject) {
        ((void (*)(Class, SEL, BOOL, id, id, id))objc_msgSend)(
            playbackRolesClass, setRolesSel, enabled, roleUIDs, [NSSet set], rootObject);
        return YES;
    }

    SEL setDisabledSel = NSSelectorFromString(@"setRoleUIDsForDisabledAudio:video:");
    if (![sequence respondsToSelector:setDisabledSel]) {
        if (outError) *outError = @"FCP sequence does not expose disabled audio role controls";
        return NO;
    }

    NSMutableSet *nextDisabled = [NSMutableSet setWithSet:(SpliceKit_mixerDisabledAudioRoleUIDs(sequence) ?: [NSSet set])];
    if (enabled) {
        [nextDisabled minusSet:roleUIDs];
    } else {
        [nextDisabled unionSet:roleUIDs];
    }

    NSSet *disabledVideo = nil;
    @try {
        SEL disabledSel = NSSelectorFromString(@"roleUIDsForDisabledAVRolesOfType:");
        if ([sequence respondsToSelector:disabledSel]) {
            id rawDisabledVideo = ((id (*)(id, SEL, int))objc_msgSend)(sequence, disabledSel, 1);
            if ([rawDisabledVideo isKindOfClass:[NSSet class]]) disabledVideo = rawDisabledVideo;
        }
    } @catch (NSException *e) {}

    ((void (*)(id, SEL, id, id))objc_msgSend)(
        sequence, setDisabledSel, nextDisabled, disabledVideo ?: [NSSet set]);
    return YES;
}
