//
//  SpliceKitMixerRPCVolume.m
//  Sets mixer levels and manages fader undo transactions.
//

#import "SpliceKitMixerRPCInternal.h"

@interface SpliceKitMixerVolumeDrag : NSObject
@property(nonatomic, copy) NSString *stackHandle;
@property(nonatomic, strong) id channel;
@property(nonatomic) double linear;
@property(nonatomic) double lastCommittedLinear;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic) NSTimeInterval timerDue;
@property(nonatomic) NSTimeInterval expiresAt;
@property(nonatomic) NSTimeInterval lastChange;
@property(nonatomic) NSTimeInterval lastCommit;
@end

@implementation SpliceKitMixerVolumeDrag
@end

// Main-thread state only. No native edit survives an RPC.
static NSMutableDictionary<NSString *, SpliceKitMixerVolumeDrag *> *sMixerVolumeDrags;
static const NSTimeInterval kMixerDragIdleSeconds = 3.0;
static const NSTimeInterval kMixerDragLifetime = 10.0 * 60.0;
const NSTimeInterval SpliceKit_mixerLiveVolumeInterval = 0.1;
static NSString * const kMixerInvalidVolume = @"volumeDB or volumeLinear must be a finite number";
static NSString * const kMixerStaleChannel = @"Volume channel is not on the active timeline. Call mixer.getState to refresh.";

static double SpliceKit_mixerRequestedVolume(id params, double floorDB, double maximum) {
    if (![params isKindOfClass:[NSDictionary class]]) return NAN;
    id rawLinear = params[@"volumeLinear"];
    NSNumber *number = SpliceKit_jsonNumber(rawLinear ?: params[@"volumeDB"]);
    if (!number) return NAN;
    double value = number.doubleValue;
    if (!rawLinear) value = value <= floorDB ? 0.0 : pow(10.0, value / 20.0);
    return fmin(maximum, fmax(0.0, value));
}

static NSDictionary *SpliceKit_mixerVolumeResult(double linear) {
    if (!isfinite(linear)) linear = 0;
    return @{@"ok": @YES, @"volumeLinear": @(linear),
             @"volumeDB": SpliceKit_mixerJSONDBNumberFromLinear(linear, -96.0)};
}

static NSString *SpliceKit_commitMixerVolume(id channel, double linear) {
    return SpliceKit_performTimelineEdit(@"Adjust Volume", ^NSString *(id timeline, id sequence, id root) {
        if (!SpliceKit_mixerVolumeClipForChannel(channel, sequence)) return kMixerStaleChannel;
        return SpliceKit_mixerSetStaticChannelValue(channel, linear) ? nil : @"Failed to set channel value";
    });
}

static NSString *SpliceKit_commitPendingMixerVolumeDrag(SpliceKitMixerVolumeDrag *drag) {
    double linear = drag.linear;
    if (isnan(linear) || linear == drag.lastCommittedLinear) return nil;
    NSString *error = SpliceKit_commitMixerVolume(drag.channel, linear);
    if (!error) {
        drag.lastCommittedLinear = linear;
        drag.lastCommit = NSProcessInfo.processInfo.systemUptime;
    }
    return error;
}

static NSString *SpliceKit_finishMixerVolumeDrag(SpliceKitMixerVolumeDrag *drag) {
    [drag.timer invalidate];
    [sMixerVolumeDrags removeObjectForKey:drag.stackHandle];
    return SpliceKit_commitPendingMixerVolumeDrag(drag);
}

static void SpliceKit_armMixerVolumeDragTimer(SpliceKitMixerVolumeDrag *drag, NSTimeInterval deadline) {
    if (drag.timer && drag.timerDue <= deadline) return;
    [drag.timer invalidate];
    drag.timerDue = deadline;
    NSTimeInterval delay = MAX(0.001, deadline - NSProcessInfo.processInfo.systemUptime);
    __weak SpliceKitMixerVolumeDrag *weakDrag = drag;
    drag.timer = [NSTimer timerWithTimeInterval:delay repeats:NO block:^(NSTimer *timer) {
        SpliceKitMixerVolumeDrag *active = weakDrag;
        if (!active || active.timer != timer) return;
        active.timer = nil;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        NSTimeInterval idleDeadline = active.lastChange + kMixerDragIdleSeconds;
        @try {
            if (now >= active.expiresAt) {
                NSString *error = SpliceKit_finishMixerVolumeDrag(active);
                if (error) SpliceKit_log(@"[Mixer] Could not commit expired fader drag: %@", error);
                return;
            }
            BOOL pending = !isnan(active.linear) && active.linear != active.lastCommittedLinear;
            if (pending && now >= idleDeadline) {
                NSString *error = SpliceKit_commitPendingMixerVolumeDrag(active);
                if (error) SpliceKit_log(@"[Mixer] Could not commit idle fader drag: %@", error);
            }
            SpliceKit_armMixerVolumeDragTimer(active, pending && now < idleDeadline
                ? MIN(active.expiresAt, idleDeadline) : active.expiresAt);
        } @catch (NSException *e) {
            SpliceKit_log(@"[Mixer] Could not commit timed-out fader drag: %@", e.reason);
            if (now < active.expiresAt) SpliceKit_armMixerVolumeDragTimer(active, active.expiresAt);
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:drag.timer forMode:NSRunLoopCommonModes];
}

static id SpliceKit_mixerSequenceForTimeline(id timeline) {
    return [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
}

static SpliceKitMixerVolumeDrag *SpliceKit_mixerDragForChannel(id channel) {
    if (!channel) return nil;
    for (SpliceKitMixerVolumeDrag *drag in sMixerVolumeDrags.objectEnumerator) {
        if (drag.channel == channel) return drag;
    }
    return nil;
}

NSDictionary *SpliceKit_handleMixerSetVolume(NSDictionary *params) {
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    if (handle.length == 0) return @{@"error": @"handle parameter required (volumeChannelHandle from mixer.getState)"};
    double linear = SpliceKit_mixerRequestedVolume(params, -144, 3.98);
    if (isnan(linear)) return @{@"error": kMixerInvalidVolume};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        id channel = SpliceKit_resolveHandle(handle);
        if (!channel) { result = @{@"error": kMixerStaleChannel}; return; }
        SpliceKitMixerVolumeDrag *drag = SpliceKit_mixerDragForChannel(channel);
        if (drag) {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!SpliceKit_mixerVolumeClipForChannel(channel, SpliceKit_mixerSequenceForTimeline(timeline))) {
                result = @{@"error": kMixerStaleChannel};
                return;
            }
            drag.linear = linear;
            drag.lastChange = NSProcessInfo.processInfo.systemUptime;
            NSString *error = nil;
            if (drag.lastChange - drag.lastCommit >= SpliceKit_mixerLiveVolumeInterval &&
                SpliceKit_mixerTransportIsPlaying(timeline)) {
                error = SpliceKit_commitPendingMixerVolumeDrag(drag);
            }
            if (linear != drag.lastCommittedLinear) {
                SpliceKit_armMixerVolumeDragTimer(drag, MIN(drag.expiresAt, drag.lastChange + kMixerDragIdleSeconds));
            }
            result = error ? @{@"error": error} : SpliceKit_mixerVolumeResult(linear);
            return;
        }
        NSString *error = SpliceKit_commitMixerVolume(channel, linear);
        result = error ? @{@"error": error} : SpliceKit_mixerVolumeResult(SpliceKit_channelValue(channel));
    });
    return result ?: @{@"error": @"Final Cut Pro did not set the volume"};
}

// mixer.setMasterVolume — set the playback/output master level
NSDictionary *SpliceKit_handleMixerSetMasterVolume(NSDictionary *params) {
    double linear = SpliceKit_mixerRequestedVolume(params, -96, 1.0);
    if (isnan(linear)) return @{@"error": kMixerInvalidVolume};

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

static NSString *SpliceKit_mixerVolumeStackHandle(NSDictionary *params) {
    return SpliceKit_jsonString(params[@"effectStackHandle"] ?: params[@"audioEffectStackHandle"]);
}

NSDictionary *SpliceKit_handleMixerVolumeBegin(NSDictionary *params) {
    NSString *handle = SpliceKit_mixerVolumeStackHandle(params);
    if (handle.length == 0) return @{@"error": @"effectStackHandle or audioEffectStackHandle parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        id channel = SpliceKit_mixerVolumeChannelForDragStack(SpliceKit_resolveHandle(handle));
        if (!SpliceKit_mixerVolumeClipForChannel(channel, SpliceKit_mixerSequenceForTimeline(SpliceKit_getActiveTimelineModule()))) {
            result = @{@"error": kMixerStaleChannel};
            return;
        }
        SpliceKitMixerVolumeDrag *prior = sMixerVolumeDrags[handle] ?: SpliceKit_mixerDragForChannel(channel);
        if (prior) {
            NSString *error = SpliceKit_finishMixerVolumeDrag(prior);
            if (error) { result = @{@"error": error}; return; }
        }
        SpliceKitMixerVolumeDrag *drag = [SpliceKitMixerVolumeDrag new];
        drag.stackHandle = handle;
        drag.channel = channel;
        drag.linear = NAN;
        drag.lastCommittedLinear = NAN;
        drag.lastCommit = -INFINITY;
        drag.lastChange = NSProcessInfo.processInfo.systemUptime;
        drag.expiresAt = drag.lastChange + kMixerDragLifetime;
        if (!sMixerVolumeDrags) sMixerVolumeDrags = [NSMutableDictionary dictionary];
        sMixerVolumeDrags[handle] = drag;
        SpliceKit_armMixerVolumeDragTimer(drag, drag.expiresAt);
        result = @{@"ok": @YES, @"effectStackHandle": handle};
    });
    return result ?: @{@"error": @"Final Cut Pro did not start the fader drag"};
}

NSDictionary *SpliceKit_handleMixerVolumeEnd(NSDictionary *params) {
    NSString *handle = SpliceKit_mixerVolumeStackHandle(params);
    if (handle.length == 0) return @{@"error": @"effectStackHandle or audioEffectStackHandle parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        SpliceKitMixerVolumeDrag *drag = sMixerVolumeDrags[handle] ?:
            SpliceKit_mixerDragForChannel(SpliceKit_mixerVolumeChannelForDragStack(SpliceKit_resolveHandle(handle)));
        if (!drag) { result = @{@"error": @"No active fader drag for this effect stack"}; return; }
        NSString *error = SpliceKit_finishMixerVolumeDrag(drag);
        result = error ? @{@"error": error} : @{@"ok": @YES};
    });
    return result ?: @{@"error": @"Final Cut Pro did not finish the fader drag"};
}

NSDictionary *SpliceKit_handleMixerSetAllVolumes(NSDictionary *params) {
    NSArray *volumes = params[@"volumes"];
    if (![volumes isKindOfClass:[NSArray class]] || volumes.count == 0) {
        return @{@"error": @"volumes array required: [{handle, volumeDB or volumeLinear}, ...]"};
    }

    NSMutableArray *results = [NSMutableArray arrayWithCapacity:volumes.count];
    NSString *error = SpliceKit_performTimelineEdit(@"Adjust Volumes", ^NSString *(id timeline, id sequence, id root) {
        for (id entry in volumes) {
            NSString *handle = [entry isKindOfClass:[NSDictionary class]] ? SpliceKit_jsonString(entry[@"handle"]) : nil;
            double linear = SpliceKit_mixerRequestedVolume(entry, -144, 3.98);
            if (handle.length == 0 || isnan(linear)) {
                [results addObject:@{@"error": handle.length == 0 ? @"missing handle" : kMixerInvalidVolume}];
                continue;
            }
            id channel = SpliceKit_resolveHandle(handle);
            if (!SpliceKit_mixerVolumeClipForChannel(channel, sequence)) {
                [results addObject:@{@"error": kMixerStaleChannel}];
                continue;
            }
            if (SpliceKit_mixerDragForChannel(channel)) {
                [results addObject:@{@"error": @"Volume channel already has an active fader drag"}];
                continue;
            }
            if (!SpliceKit_mixerSetStaticChannelValue(channel, linear)) return @"Failed to set channel value";
            NSMutableDictionary *entryResult = [SpliceKit_mixerVolumeResult(SpliceKit_channelValue(channel)) mutableCopy];
            entryResult[@"handle"] = handle;
            [results addObject:entryResult];
        }
        return nil;
    });
    return error ? @{@"error": error} : @{@"ok": @YES, @"results": results};
}
