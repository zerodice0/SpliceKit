//
//  SpliceKitMixerClipsPlayback.m
//  Reads timeline playback and skimming state and handles clip volume automation.
//

#import "SpliceKitMixerRPCInternal.h"

BOOL SpliceKit_mixerTransportIsPlaying(id timeline) {
    SEL sel = @selector(isPlaying);
    return [timeline respondsToSelector:sel] && ((BOOL (*)(id, SEL))objc_msgSend)(timeline, sel);
}

static NSMapTable *sMixerVolumeClips;
static NSMapTable *sMixerVolumeChannelsByStack;

static id SpliceKit_mixerVolumeChannelForStack(id stack) {
    return [stack respondsToSelector:@selector(audioLevelChannel)]
        ? ((id (*)(id, SEL))objc_msgSend)(stack, @selector(audioLevelChannel)) : nil;
}

static id SpliceKit_mixerClipAudioStack(id clip) {
    @try {
        if ([clip respondsToSelector:@selector(audioEffectsForIdentifier:)]) {
            return ((id (*)(id, SEL, unsigned long long))objc_msgSend)(clip, @selector(audioEffectsForIdentifier:), 0ULL);
        }
    } @catch (NSException *e) {}
    return nil;
}

id SpliceKit_mixerVolumeChannelForDragStack(id stack) {
    return stack ? [sMixerVolumeChannelsByStack objectForKey:stack] : nil;
}

static NSMapTable *SpliceKit_mixerWeakIdentityMap(void) {
    return [[NSMapTable alloc]
        initWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
        valueOptions:NSPointerFunctionsWeakMemory capacity:0];
}

static NSString *SpliceKit_mixerStoreVolumeHandle(id channel, id clip, id stack, id audioStack) {
    if (clip) {
        if (!sMixerVolumeClips) sMixerVolumeClips = SpliceKit_mixerWeakIdentityMap();
        [sMixerVolumeClips setObject:clip forKey:channel];
        if (!sMixerVolumeChannelsByStack) sMixerVolumeChannelsByStack = SpliceKit_mixerWeakIdentityMap();
        if (stack) [sMixerVolumeChannelsByStack setObject:channel forKey:stack];
        if (audioStack) [sMixerVolumeChannelsByStack setObject:channel forKey:audioStack];
    }
    return SpliceKit_storeHandle(channel);
}

id SpliceKit_mixerVolumeClipForChannel(id channel, id sequence) {
    if (!channel || !sequence) return nil;
    id clip = [sMixerVolumeClips objectForKey:channel];
    if (![clip respondsToSelector:@selector(sequence)] ||
        ((id (*)(id, SEL))objc_msgSend)(clip, @selector(sequence)) != sequence) return nil;
    id audioStack = SpliceKit_mixerClipAudioStack(clip);
    if (SpliceKit_mixerVolumeChannelForStack(audioStack) == channel) return clip;
    return SpliceKit_mixerVolumeChannelForStack(SpliceKit_getClipEffectStack(clip)) == channel ? clip : nil;
}

// Helper: read volume (dB and linear) from a clip.
// FCP stores audio effects in a separate effectStack accessed via audioEffectsForIdentifier:
// (not the main effectStack which is for video effects).
// Mixer state for volume reads — set before calling readVolume
SpliceKit_CMTime sMixerPlayheadTime = {0, 0, 17, 0}; // default: kCMTimeIndefinite
id sMixerContainer = nil; // primaryObject for containerToLocalTime conversion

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

typedef struct {
    SpliceKit_CMTime time;
    double linear;
} SpliceKitMixerAutomationSample;

BOOL SpliceKit_mixerAppendAutomationSample(id channel, double linear, NSMutableData *samples) {
    id timeline = SpliceKit_getActiveTimelineModule();
    if (![timeline respondsToSelector:@selector(sequence)] ||
        ![timeline respondsToSelector:@selector(playheadTime)] || !isfinite(linear)) return NO;
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id clip = SpliceKit_mixerVolumeClipForChannel(channel, sequence);
    if (!clip || ![sequence respondsToSelector:@selector(primaryObject)]) return NO;
    id container = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
    if (!container) return NO;

    SpliceKit_CMTime playhead = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(playheadTime));
    SpliceKit_CMTime time = SpliceKit_clipLocalTime(clip, playhead, container);
    CMTime local = {time.value, time.timescale, time.flags, time.epoch};
    if (!CMTIME_IS_NUMERIC(local) || local.timescale <= 0) return NO;

    NSUInteger count = samples.length / sizeof(SpliceKitMixerAutomationSample);
    if (count) {
        SpliceKitMixerAutomationSample *points = samples.mutableBytes;
        SpliceKitMixerAutomationSample *last = &points[count - 1];
        CMTime previous = {last->time.value, last->time.timescale, last->time.flags, last->time.epoch};
        if (CMTimeCompare(local, previous) == 0) {
            last->linear = linear;
            return YES;
        }
    }
    SpliceKitMixerAutomationSample point = {time, linear};
    [samples appendBytes:&point length:sizeof(point)];
    return YES;
}

BOOL SpliceKit_mixerWriteAutomationSamples(id channel, NSData *samples) {
    SEL beginSel = @selector(operationBegin), endSel = @selector(operationEnd);
    BOOL bracket = [channel respondsToSelector:beginSel] && [channel respondsToSelector:endSel];
    if (bracket) ((void (*)(id, SEL))objc_msgSend)(channel, beginSel);
    @try {
        if (!SpliceKit_removeChannelKeyframes(channel)) return NO;
        const SpliceKitMixerAutomationSample *points = samples.bytes;
        NSUInteger count = samples.length / sizeof(*points);
        for (NSUInteger i = 0; i < count; i++) {
            SpliceKitMixerAutomationSample point = points[i];
            // Match FCP's inspector: read the current value before writing an auto-keyframe.
            (void)SpliceKit_channelValueAtTime(channel, point.time);
            if (!SpliceKit_setChannelValueAtTimeWithOptions(channel, point.linear, point.time, 1)) return NO;
        }
        return YES;
    } @finally {
        if (bracket) ((void (*)(id, SEL))objc_msgSend)(channel, endSel);
    }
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

    @try {
        id audioStack = SpliceKit_mixerClipAudioStack(clip);
        if (audioStack) out[@"audioEffectStackHandle"] = SpliceKit_storeHandle(audioStack);
        id channel = SpliceKit_mixerVolumeChannelForStack(audioStack) ?: SpliceKit_mixerVolumeChannelForStack(effectStack);
        if (channel) {
            SpliceKit_CMTime localTime = SpliceKit_clipLocalTime(clip, sMixerPlayheadTime, sMixerContainer);
            double linear = SpliceKit_channelValueAtTime(channel, localTime);
            out[@"volumeLinear"] = @(linear);
            out[@"volumeDB"] = SpliceKit_mixerJSONDBNumberFromLinear(linear, -96.0);
            out[@"volumeChannelHandle"] = SpliceKit_mixerStoreVolumeHandle(channel, clip, effectStack, audioStack);
        }
    } @catch (NSException *e) {}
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
