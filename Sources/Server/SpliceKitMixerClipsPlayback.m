//
//  SpliceKitMixerClipsPlayback.m
//  Reads timeline playback and skimming state and handles clip volume automation.
//

#import "SpliceKitServerInternal.h"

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
