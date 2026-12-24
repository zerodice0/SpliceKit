//
//  SpliceKitMixerPanelVolume.m
//  Handles volume, mute, solo, and automation gestures and their undo transactions.
//

#import "SpliceKitMixerPanelInternal.h"

@implementation SpliceKitMixerPanel (Volume)

- (BOOL)isTransportPlayingNow {
    BOOL playing = self.transportPlaying;
    @try {
        id timeline = SpliceKit_getActiveTimelineModule();
        if (timeline) playing = SpliceKit_mixerTransportIsPlaying(timeline);
    } @catch (NSException *e) {}
    self.transportPlaying = playing;
    return playing;
}

- (void)toggleAutomationArmForFaderIndex:(NSInteger)faderIndex {
    if (faderIndex < 0 || faderIndex >= (NSInteger)self.faderViews.count) return;

    SpliceKitFaderView *target = self.faderViews[faderIndex];
    if (!target.state.isActive) return;

    BOOL shouldArm = !target.state.isAutomationArmed;
    for (SpliceKitFaderView *fv in self.faderViews) {
        BOOL armed = shouldArm && fv == target;
        if (fv.state.isAutomationArmed != armed) {
            fv.state.isAutomationArmed = armed;
            [fv updateFromState];
        }
    }
}

- (void)toggleSoloForFaderIndex:(NSInteger)faderIndex {
    if (faderIndex < 0 || faderIndex >= (NSInteger)self.faderViews.count) return;
    SpliceKitFaderView *target = self.faderViews[faderIndex];
    if (!target.state.isActive) return;

    extern NSDictionary *SpliceKit_handleMixerSetSolo(NSDictionary *params);
    NSDictionary *result = SpliceKit_handleMixerSetSolo(@{
        @"index": @(faderIndex),
        @"mode": @"toggle"
    });
    if (result[@"error"]) {
        SpliceKit_log(@"[Mixer] Solo failed: %@", result[@"error"]);
        return;
    }
    [self updateMixerState];
}

- (void)toggleMuteForFaderIndex:(NSInteger)faderIndex {
    if (faderIndex < 0 || faderIndex >= (NSInteger)self.faderViews.count) return;
    SpliceKitFaderView *target = self.faderViews[faderIndex];
    if (!target.state.isActive) return;

    extern NSDictionary *SpliceKit_handleMixerSetMute(NSDictionary *params);
    NSDictionary *result = SpliceKit_handleMixerSetMute(@{
        @"index": @(faderIndex),
        @"mode": @"toggle"
    });
    if (result[@"error"]) {
        SpliceKit_log(@"[Mixer] Mute failed: %@", result[@"error"]);
        return;
    }
    [self updateMixerState];
}

- (void)resetDragSessionForFader:(SpliceKitFaderView *)fv {
    fv.state.isRecordingAutomation = NO;
    fv.state.didRecordAutomationInDrag = NO;
    fv.state.automationSamples = nil;
    fv.state.lastAutomationChannel = nil;
    fv.state.lastAutomationPlayheadSeconds = -DBL_MAX;
    fv.state.pendingVolumeChannel = nil;
    fv.state.lastCommittedVolumeChannel = nil;
    fv.state.lastVolumeCommit = -INFINITY;
}

- (void)commitPendingVolumeForFader:(SpliceKitFaderView *)fv {
    SpliceKitFaderState *state = fv.state;
    id channel = state.pendingVolumeChannel;
    if (!channel) return;
    double linear = state.pendingVolumeLinear;
    if (channel == state.lastCommittedVolumeChannel && linear == state.lastCommittedVolumeLinear) {
        state.pendingVolumeChannel = nil;
        return;
    }
    __block id clip = nil;
    NSString *error = SpliceKit_performTimelineEdit(@"Adjust Volume", ^NSString *(id timeline, id sequence, id root) {
        clip = SpliceKit_mixerVolumeClipForChannel(channel, sequence);
        if (!clip) return @"Volume channel is no longer on the active timeline";
        return SpliceKit_mixerSetStaticChannelValue(channel, linear) ? nil : @"Failed to set channel value";
    });
    if (error) {
        SpliceKit_log(@"[Mixer] %@", error);
        return;
    }

    state.pendingVolumeChannel = nil;
    state.lastCommittedVolumeChannel = channel;
    state.lastCommittedVolumeLinear = linear;
    state.lastVolumeCommit = NSProcessInfo.processInfo.systemUptime;

    @try {
        id stack = [clip respondsToSelector:@selector(effectStack)]
            ? ((id (*)(id, SEL))objc_msgSend)(clip, @selector(effectStack)) : nil;
        if ([stack respondsToSelector:@selector(postEffectsChangedNotification)]) {
            ((void (*)(id, SEL))objc_msgSend)(stack, @selector(postEffectsChangedNotification));
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Mixer] Could not notify volume change: %@", e.reason);
    }
}

- (void)recordAutomationSampleForFader:(SpliceKitFaderView *)fv final:(BOOL)final {
    SpliceKitFaderState *state = fv.state;
    if (!state.isAutomationArmed || !state.isDragging || !self.transportPlaying || !state.isPlaying ||
        !state.volumeChannelHandle || (state.didRecordAutomationInDrag && !state.automationSamples)) return;

    id channel = SpliceKit_resolveHandle(state.volumeChannelHandle);
    if (!channel || (!final && channel == state.lastAutomationChannel &&
        fabs(self.playheadSeconds - state.lastAutomationPlayheadSeconds) < 0.0005)) return;

    NSMutableData *existing = [state.automationSamples objectForKey:channel];
    NSMutableData *samples = existing ?: [NSMutableData data];
    if (!SpliceKit_mixerAppendAutomationSample(channel, state.volumeLinear, samples)) return;
    if (!existing) {
        if (!state.automationSamples) {
            state.automationSamples = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality
                                                            valueOptions:NSPointerFunctionsStrongMemory];
        }
        [state.automationSamples setObject:samples forKey:channel];
    }
    state.lastAutomationChannel = channel;
    state.lastAutomationPlayheadSeconds = self.playheadSeconds;
    if (!state.isRecordingAutomation) {
        state.isRecordingAutomation = YES;
        state.didRecordAutomationInDrag = YES;
        [fv updateFromState];
    }
}

- (void)commitAutomationForFader:(SpliceKitFaderView *)fv {
    SpliceKitFaderState *state = fv.state;
    NSMapTable *tracks = state.automationSamples;
    if (tracks.count == 0) return;

    state.isRecordingAutomation = NO;
    NSString *error = SpliceKit_performTimelineEdit(@"Record Volume Automation", ^NSString *(id timeline, id sequence, id root) {
        for (id channel in tracks.keyEnumerator) {
            if (!SpliceKit_mixerVolumeClipForChannel(channel, sequence)) return @"Automation target changed";
            if (!SpliceKit_mixerWriteAutomationSamples(channel, [tracks objectForKey:channel])) {
                return @"Failed to record volume automation";
            }
        }
        return nil;
    });
    if (error) {
        SpliceKit_log(@"[Mixer] %@", error);
    } else {
        state.automationSamples = nil;
    }
    [fv updateFromState];
}

- (void)recordAutomationSamplesIfNeeded {
    for (SpliceKitFaderView *fv in self.faderViews) {
        if (!fv.state.isDragging) continue;
        if (self.transportPlaying && fv.state.isAutomationArmed) {
            [self commitPendingVolumeForFader:fv];
            [self recordAutomationSampleForFader:fv final:NO];
        } else if (fv.state.isRecordingAutomation) {
            [self commitAutomationForFader:fv];
        }
    }
}

#pragma mark - Volume Control
- (void)beginMasterVolumeChange {
    self.masterFaderView.state.isDragging = YES;
}

- (void)setMasterVolumeDB:(double)db {
    double linear = (db <= -96.0) ? 0.0 : pow(10.0, db / 20.0);
    if (linear < 0.0) linear = 0.0;
    if (linear > 1.0) linear = 1.0;

    self.masterFaderView.state.volumeDB = db;
    self.masterFaderView.state.volumeLinear = linear;

    id audioDest = SpliceKit_getMasterAudioDest();
    if (!audioDest) return;

    SEL setVolumeSel = NSSelectorFromString(@"setOutputVolume:");
    if ([audioDest respondsToSelector:setVolumeSel]) {
        ((BOOL (*)(id, SEL, float))objc_msgSend)(audioDest, setVolumeSel, (float)linear);
    }
}

- (void)endMasterVolumeChange {
    self.masterFaderView.state.isDragging = NO;
    [self.masterFaderView updateFromState];
}

- (void)beginVolumeChange:(NSInteger)faderIndex {
    SpliceKitFaderView *fv = self.faderViews[faderIndex];
    [self resetDragSessionForFader:fv];
    [fv updateFromState];
}

- (void)setVolume:(NSInteger)faderIndex db:(double)db {
    SpliceKitFaderView *fv = self.faderViews[faderIndex];
    double linear = (db <= -96.0) ? 0.0 : pow(10.0, db / 20.0);
    if (linear < 0.0) linear = 0.0;
    if (linear > 3.98) linear = 3.98;
    fv.state.volumeDB = db;
    fv.state.volumeLinear = linear;

    BOOL transportPlaying = [self isTransportPlayingNow];
    if (transportPlaying && fv.state.isAutomationArmed) {
        [self commitPendingVolumeForFader:fv];
        [self recordAutomationSampleForFader:fv final:NO];
        return;
    }

    if (fv.state.isRecordingAutomation) [self commitAutomationForFader:fv];
    if (fv.state.didRecordAutomationInDrag) return;

    NSString *handle = fv.state.volumeChannelHandle;
    id channel = transportPlaying ? nil : fv.state.pendingVolumeChannel;
    if (!channel && handle) channel = SpliceKit_resolveHandle(handle);
    if (!channel) return;

    fv.state.pendingVolumeChannel = channel;
    fv.state.pendingVolumeLinear = linear;
    if (transportPlaying &&
        NSProcessInfo.processInfo.systemUptime - fv.state.lastVolumeCommit >= SpliceKit_mixerLiveVolumeInterval) {
        [self commitPendingVolumeForFader:fv];
    }
}

- (void)endVolumeChange:(NSInteger)faderIndex {
    SpliceKitFaderView *fv = self.faderViews[faderIndex];
    @try {
        [self commitPendingVolumeForFader:fv];
        if ([self isTransportPlayingNow] && fv.state.isAutomationArmed) {
            [self recordAutomationSampleForFader:fv final:YES];
        }
        [self commitAutomationForFader:fv];
    } @finally {
        [self resetDragSessionForFader:fv];
        fv.state.isDragging = NO;
        [fv updateFromState];
    }
}

@end
