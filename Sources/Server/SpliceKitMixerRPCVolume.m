//
//  SpliceKitMixerRPCVolume.m
//  Sets mixer levels and manages fader undo transactions.
//

#import "SpliceKitServerInternal.h"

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
