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
        SEL isPlayingSel = NSSelectorFromString(@"isPlaying");
        if (timeline && [timeline respondsToSelector:isPlayingSel]) {
            playing = ((BOOL (*)(id, SEL))objc_msgSend)(timeline, isPlayingSel);
        }
    } @catch (NSException *e) {}
    self.transportPlaying = playing;
    return playing;
}

- (BOOL)anyFaderRecordingAutomation {
    for (SpliceKitFaderView *fv in self.faderViews) {
        if (fv.state.isRecordingAutomation) return YES;
    }
    return NO;
}

- (BOOL)anyFaderArmedForAutomation {
    for (SpliceKitFaderView *fv in self.faderViews) {
        if (fv.state.isAutomationArmed) return YES;
    }
    return NO;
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

- (NSString *)currentUndoEffectStackHandleForFader:(SpliceKitFaderView *)fv {
    return fv.state.effectStackHandle ?: fv.state.audioEffectStackHandle;
}

- (void)resetDragSessionForFader:(SpliceKitFaderView *)fv {
    fv.state.isRecordingAutomation = NO;
    fv.state.didRecordAutomationInDrag = NO;
    fv.state.didPrepareAutomationInDrag = NO;
    fv.state.lastAutomationPlayheadSeconds = -DBL_MAX;
    fv.state.lastAutomationLinear = NAN;
    if (!fv.state.openEffectStackHandlesByPointer) {
        fv.state.openEffectStackHandlesByPointer = [NSMutableDictionary dictionary];
    } else {
        [fv.state.openEffectStackHandlesByPointer removeAllObjects];
    }
}

- (void)ensureUndoTransactionForFader:(SpliceKitFaderView *)fv effectStackHandle:(NSString *)effectStackHandle {
    if (!effectStackHandle) return;

    id effectStack = SpliceKit_resolveHandle(effectStackHandle);
    if (!effectStack) return;

    if (!fv.state.openEffectStackHandlesByPointer) {
        fv.state.openEffectStackHandlesByPointer = [NSMutableDictionary dictionary];
    }

    NSString *pointerKey = [NSString stringWithFormat:@"%p", (__bridge void *)effectStack];
    if (fv.state.openEffectStackHandlesByPointer[pointerKey]) return;

    @try {
        SEL beginSel = NSSelectorFromString(@"actionBegin:animationHint:deferUpdates:");
        if ([effectStack respondsToSelector:beginSel]) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
                effectStack, beginSel, @"Adjust Volume", nil, NO);
        }
    } @catch (NSException *e) {}

    fv.state.openEffectStackHandlesByPointer[pointerKey] = effectStackHandle;
}

- (void)finishUndoTransactionsForFader:(SpliceKitFaderView *)fv {
    NSArray<NSString *> *handles = [fv.state.openEffectStackHandlesByPointer allValues];
    for (NSString *effectStackHandle in handles) {
        id effectStack = SpliceKit_resolveHandle(effectStackHandle);
        if (!effectStack) continue;

        @try {
            SEL endSel = NSSelectorFromString(@"actionEnd:save:error:");
            if ([effectStack respondsToSelector:endSel]) {
                ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
                    effectStack, endSel, @"Adjust Volume", YES, nil);
            }
        } @catch (NSException *e) {}
    }
    [fv.state.openEffectStackHandlesByPointer removeAllObjects];
}

- (BOOL)recordAutomationSampleForFader:(SpliceKitFaderView *)fv force:(BOOL)force {
    if (!fv.state.isAutomationArmed) return NO;
    if (!fv.state.isDragging || !self.transportPlaying || !fv.state.isPlaying) return NO;
    if (!fv.state.clipHandle || !fv.state.volumeChannelHandle) return NO;

    double linear = fv.state.volumeLinear;
    if (linear < 0.0) linear = 0.0;
    if (linear > 3.98) linear = 3.98;

    if (!force && fabs(self.playheadSeconds - fv.state.lastAutomationPlayheadSeconds) < 0.0005) {
        return NO;
    }

    id clip = SpliceKit_resolveHandle(fv.state.clipHandle);
    id channel = SpliceKit_resolveHandle(fv.state.volumeChannelHandle);
    if (!clip || !channel) return NO;

    if (!fv.state.didPrepareAutomationInDrag) {
        // Treat a fresh drag as a replacement pass for this fader's automation.
        SpliceKit_removeChannelKeyframes(channel);
        fv.state.didPrepareAutomationInDrag = YES;
    }

    BOOL ok = SpliceKit_mixerWriteAutomationPoint(clip, channel, linear);
    if (ok) {
        fv.state.isRecordingAutomation = YES;
        fv.state.didRecordAutomationInDrag = YES;
        fv.state.lastAutomationPlayheadSeconds = self.playheadSeconds;
        fv.state.lastAutomationLinear = linear;
        [fv updateFromState];
    }
    return ok;
}

- (void)recordAutomationSamplesIfNeeded {
    for (SpliceKitFaderView *fv in self.faderViews) {
        if (!fv.state.isDragging) continue;
        if (self.transportPlaying && fv.state.isAutomationArmed) {
            [self recordAutomationSampleForFader:fv force:NO];
        } else if (fv.state.isRecordingAutomation) {
            fv.state.isRecordingAutomation = NO;
            [fv updateFromState];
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

    if (![self isTransportPlayingNow]) {
        [self ensureUndoTransactionForFader:fv effectStackHandle:[self currentUndoEffectStackHandleForFader:fv]];
    }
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
        [self recordAutomationSampleForFader:fv force:NO];
        return;
    }

    if (fv.state.didRecordAutomationInDrag) return;

    NSString *handle = fv.state.volumeChannelHandle;
    if (!handle) return;

    id channel = SpliceKit_resolveHandle(handle);
    if (!channel) return;

    SpliceKit_removeChannelKeyframes(channel);
    SpliceKit_mixerSetStaticChannelValue(channel, linear);
    [self notifyEffectsChangedForFader:fv];
}

- (void)endVolumeChange:(NSInteger)faderIndex {
    SpliceKitFaderView *fv = self.faderViews[faderIndex];
    if ([self isTransportPlayingNow] && fv.state.isAutomationArmed) {
        [self recordAutomationSampleForFader:fv force:NO];
    }

    [self finishUndoTransactionsForFader:fv];
    fv.state.isRecordingAutomation = NO;
    fv.state.didRecordAutomationInDrag = NO;
    fv.state.didPrepareAutomationInDrag = NO;
    fv.state.lastAutomationPlayheadSeconds = -DBL_MAX;
    fv.state.lastAutomationLinear = NAN;

    fv.state.isDragging = NO;
    [fv updateFromState];
}

@end
