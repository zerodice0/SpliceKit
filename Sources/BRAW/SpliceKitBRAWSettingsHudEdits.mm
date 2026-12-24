//
//  SpliceKitBRAWSettingsHudEdits.mm
//  Synchronizes controls with the clip settings and persists edits.
//

#import "SpliceKitBRAWSettingsHudInternal.h"

static void SpliceKitBRAWHudForceRefresh(id asset) {
    if (!asset) return;
    // Defer ALL invalidation calls. -[FFAsset invalidate] takes the
    // FFSharedLock write lock by way of -[FFAnchoredSequence _actionBeginEditing].
    // If we're called inline from a slider action that's already inside an
    // active edit-action context (FCP's own NSControl gesture handler holds
    // a sequence write lock while dispatching the action), invalidate will
    // try to begin a NESTED edit action, fail to re-acquire the same lock,
    // and deadlock waiting on a pthread condvar. We saw this in the
    // 2026-04-17 15:53 crash report (faulting thread 0, _writeLock at +368).
    //
    // dispatch_async(main) lets the current action context unwind first;
    // when our refresh fires the next runloop tick, the lock is free and
    // invalidate cleanly begins its own action.
    // Use ONLY the light-touch -invalidateSourceRange: refresh. The heavier
    // -[FFAsset invalidate] and -[FFAnchoredSequence forcePlayerContextChangeForSequence]
    // cascaded into FFSourceVideoEffect._invalidateCachedMD5: which then
    // crashed on FFSynchronizable::Lock() against a nil object — see crash
    // 2026-04-17 16:44:35 (EXC_BAD_ACCESS at 0x70 from
    // SpliceKitBRAWHudForceRefresh deferred block).
    //
    // FCP's own -[FFAsset setRawProcessorSettings:] (which we call right
    // before this) already invalidates internal state enough to trigger a
    // re-decode on the next frame request. invalidateSourceRange: is the
    // belt-and-suspenders nudge — safe and sufficient.
    id retainedAsset = asset;
    dispatch_async(dispatch_get_main_queue(), ^{
        SEL invalidateRange = NSSelectorFromString(@"invalidateSourceRange:");
        if ([retainedAsset respondsToSelector:invalidateRange]) {
            CMTimeRange fullRange = CMTimeRangeMake(kCMTimeZero, kCMTimePositiveInfinity);
            ((void (*)(id, SEL, CMTimeRange))objc_msgSend)(retainedAsset, invalidateRange, fullRange);
        }
    });
}

#pragma mark - Undo helper

// We deliberately do NOT wrap settings commits in FFEditActionMgr begin/end
// scopes. Two reasons:
//   1. Slider events from NSControl are already dispatched inside FCP's own
//      action context (NSGestureRecognizer holds a sequence write lock while
//      sending). Nesting a begin/end inside that context caused
//      -[FFAsset invalidate] to deadlock on FFSharedLock — see crash report
//      2026-04-17 15:53 at /Users/briantate/Library/Logs/DiagnosticReports.
//   2. -[FFAsset setRawProcessorSettings:] already triggers FCP's internal
//      undo coordination via the per-asset KVO + invalidation path. We don't
//      need to redundantly wrap it.
//
// If we ever need explicit "Modify BRAW Settings" undo grouping, it should be
// done via FFAsset's own undoRegisterRedoWithTarget pattern, not by opening
// a top-level edit action that conflicts with the in-flight gesture.
static inline void SpliceKitBRAWHudRunInUndoAction(NSString *label, void (^block)(void)) {
    (void)label;
    block();
}

@implementation SpliceKitBRAWSettingsHud (Edits)

#pragma mark Value <-> control sync
- (double)effectiveNumericValueForDescriptor:(SpliceKitBRAWControlDescriptor *)d {
    NSNumber *stored = [_adjustmentInfo valueForBRAWKey:d.key];
    if (stored) return stored.doubleValue;
    if ([d.key isEqualToString:SpliceKitBRAWKeyISO]    && _adjustmentInfo.asShotISO    > 0) return _adjustmentInfo.asShotISO;
    if ([d.key isEqualToString:SpliceKitBRAWKeyKelvin] && _adjustmentInfo.asShotKelvin > 0) return _adjustmentInfo.asShotKelvin;
    if ([d.key isEqualToString:SpliceKitBRAWKeyTint])                                     return _adjustmentInfo.asShotTint;
    return d.defaultValue;
}

- (NSString *)effectiveStringValueForDescriptor:(SpliceKitBRAWControlDescriptor *)d {
    id stored = _adjustmentInfo.settings[d.key];
    if ([stored isKindOfClass:[NSString class]]) return (NSString *)stored;
    return d.defaultString ?: @"";
}

- (void)refreshControlValues {
    self.suppressActions = YES;
    NSArray<SpliceKitBRAWControlDescriptor *> *descriptors = SpliceKitBRAWBuildDescriptors();
    for (SpliceKitBRAWControlDescriptor *d in descriptors) {
        if (d.kind == SpliceKitBRAWControlKindSection) continue;
        id control = _controlByKey[d.key];
        NSTextField *readout = _readoutByKey[d.key];

        if (d.kind == SpliceKitBRAWControlKindPopupString) {
            NSString *value = [self effectiveStringValueForDescriptor:d];
            NSPopUpButton *popup = (NSPopUpButton *)control;
            NSInteger pickIndex = 0;
            for (NSInteger i = 0; i < popup.numberOfItems; ++i) {
                if ([(NSString *)[popup itemAtIndex:i].representedObject isEqualToString:value]) {
                    pickIndex = i;
                    break;
                }
            }
            [popup selectItemAtIndex:pickIndex];
            readout.stringValue = @"";
            continue;
        }

        double value = [self effectiveNumericValueForDescriptor:d];
        if ([control isKindOfClass:[NSSlider class]]) {
            NSSlider *slider = (NSSlider *)control;
            slider.doubleValue = value;
        } else if ([control isKindOfClass:[NSPopUpButton class]]) {
            NSPopUpButton *popup = (NSPopUpButton *)control;
            NSInteger bestIndex = 0;
            double bestDelta = INFINITY;
            for (NSInteger i = 0; i < popup.numberOfItems; ++i) {
                NSNumber *v = (NSNumber *)[popup itemAtIndex:i].representedObject;
                double delta = fabs(v.doubleValue - value);
                if (delta < bestDelta) { bestDelta = delta; bestIndex = i; }
            }
            [popup selectItemAtIndex:bestIndex];
        } else if ([control isKindOfClass:[NSButton class]]) {
            ((NSButton *)control).state = value != 0 ? NSControlStateValueOn : NSControlStateValueOff;
        }
        readout.stringValue = [self formattedValue:value descriptor:d];
    }
    self.suppressActions = NO;
}

- (NSString *)formattedValue:(double)value descriptor:(SpliceKitBRAWControlDescriptor *)d {
    if (d.format.length == 0) return [NSString stringWithFormat:@"%.2f", value];
    return [NSString stringWithFormat:d.format, value];
}

#pragma mark Actions
- (void)sliderChanged:(NSSlider *)sender {
    if (_suppressActions) return;
    NSString *key = sender.identifier;
    if (key.length == 0) return;
    [self commitValue:@(sender.doubleValue) forKey:key];
}

- (void)popupChanged:(NSPopUpButton *)sender {
    if (_suppressActions) return;
    NSString *key = sender.identifier;
    if (key.length == 0) return;
    id value = sender.selectedItem.representedObject;
    if ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]]) {
        [self commitValue:value forKey:key];
    }
}

- (void)checkboxChanged:(NSButton *)sender {
    if (_suppressActions) return;
    NSString *key = sender.identifier;
    if (key.length == 0) return;
    [self commitValue:@(sender.state == NSControlStateValueOn) forKey:key];
}

// Per-row revert button — clears the override for that key, reverting to
// the BRAW SDK default (or the as-shot value when applicable).
- (void)revertFieldPressed:(NSButton *)sender {
    NSString *key = sender.identifier;
    if (key.length == 0) return;
    self.adjustmentInfo = [self.adjustmentInfo infoBySetting:key value:nil];
    [self writeSettingsToAssetAndCache];
    [self refreshControlValues];
}

- (void)resetAllPressed:(id)sender {
    SpliceKitBRAWHudRunInUndoAction(@"Reset BRAW Settings", ^{
        self.adjustmentInfo = [SpliceKitBRAWAdjustmentInfo infoWithSettings:nil];
        [self writeSettingsToAssetAndCache];
    });
    [self refreshControlValues];
}

- (void)closePressed:(id)sender {
    [self closeHUD];
}

- (void)commitValue:(id)value forKey:(NSString *)key {
    NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];

    SpliceKitBRAWControlDescriptor *descriptor = nil;
    for (SpliceKitBRAWControlDescriptor *d in SpliceKitBRAWBuildDescriptors()) {
        if ([d.key isEqualToString:key]) { descriptor = d; break; }
    }

    SpliceKitBRAWHudRunInUndoAction(@"Modify BRAW Settings", ^{
        self.adjustmentInfo = [self.adjustmentInfo infoBySetting:key value:value];
        [self writeSettingsToAssetAndCache];
    });

    NSTimeInterval t1 = [NSDate timeIntervalSinceReferenceDate];
    FILE *f = fopen("/tmp/splicekit-braw.log", "a");
    if (f) {
        fprintf(f, "%s [perf] commitValue %s=%s sliderChanged→cacheWritten=%.1fms\n",
            [NSDate date].description.UTF8String,
            key.UTF8String,
            [value description].UTF8String,
            (t1 - t0) * 1000);
        fclose(f);
    }

    // Live readout update without rebuilding the whole grid. String popups
    // don't show a numeric readout — leave the readout empty.
    NSTextField *readout = _readoutByKey[key];
    if (descriptor && [value isKindOfClass:[NSNumber class]]) {
        readout.stringValue = [self formattedValue:[(NSNumber *)value doubleValue] descriptor:descriptor];
    } else {
        readout.stringValue = @"";
    }
}

- (void)writeSettingsToAssetAndCache {
    // PART 1 — live cache write (every tick)
    //
    // The host-side BRAW decoder reads SpliceKitBRAWRAWSettingsMap per decode
    // job. Writing here is cheap, NSLock-protected, and never races with FCP's
    // own state. The viewer reflects the change on the next decoded frame.
    if (_currentPath.length > 0) {
        NSDictionary *settings = _adjustmentInfo.settings;
        if (settings.count > 0) {
            SpliceKitBRAW_SetRAWSettingsForPath((__bridge CFStringRef)_currentPath,
                                                (__bridge CFDictionaryRef)settings);
        } else {
            SpliceKitBRAW_SetRAWSettingsForPath((__bridge CFStringRef)_currentPath, NULL);
        }
    }

    // PART 2 — coalesced asset persistence (~150ms after last edit)
    //
    // Writing FFAsset.rawProcessorSettings on every slider tick caused a
    // crash (BG thumbnail thread reading FFAsset._copyVideoOverridesDict
    // raced our dict swap; objc_retain'd a freed value — see crash 2026-04-17
    // 15:31 + 15:58 at /Users/briantate/Library/Logs/DiagnosticReports/).
    // The race is a pre-existing FCP issue but we trigger it by mutating at
    // every continuous-slider tick. The OLD VT-RAW path didn't hit it because
    // FCP itself drove the writes inside its own action context.
    //
    // Fix: coalesce. Bump a generation counter, schedule a delayed dispatch;
    // when it fires, only run if generation hasn't moved. Slider drags cancel
    // pending writes and only the final value gets persisted.
    [self schedulePersistAssetWrite];
}

// Generation counter to coalesce asset writes during slider drags. Each
// schedulePersistAssetWrite bumps this; the deferred block only runs if
// no newer write came in. 350ms delay is long enough that the slider's
// continuous events all settle on the same generation, but short enough
// that the user perceives "instant" persistence after they release the
// mouse.
- (void)schedulePersistAssetWrite {
    static NSUInteger sGeneration = 0;
    NSUInteger myGen = ++sGeneration;
    __weak SpliceKitBRAWSettingsHud *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (myGen != sGeneration) return; // newer write coalesced this one
        [weakSelf persistAssetSettingsNow];
    });
}

- (void)persistAssetSettingsNow {
    if (!_currentAsset || ![_currentAsset respondsToSelector:@selector(setRawProcessorSettings:)]) return;
    NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
    id base = nil;
    if ([_currentAsset respondsToSelector:@selector(rawProcessorSettings)]) {
        base = ((id (*)(id, SEL))objc_msgSend)(_currentAsset, @selector(rawProcessorSettings));
    }
    NSDictionary *baseDict = [base isKindOfClass:[NSDictionary class]] ? base : nil;
    NSDictionary *merged = [_adjustmentInfo mergedIntoRawProcessorSettings:baseDict];
    ((void (*)(id, SEL, id))objc_msgSend)(_currentAsset,
                                          @selector(setRawProcessorSettings:),
                                          merged);
    NSTimeInterval t1 = [NSDate timeIntervalSinceReferenceDate];
    SpliceKitBRAWHudForceRefresh(_currentAsset);
    NSTimeInterval t2 = [NSDate timeIntervalSinceReferenceDate];
    FILE *f = fopen("/tmp/splicekit-braw.log", "a");
    if (f) {
        fprintf(f, "%s [perf] persistAsset setRPS=%.1fms forceRefresh-dispatch=%.1fms\n",
            [NSDate date].description.UTF8String,
            (t1 - t0) * 1000, (t2 - t1) * 1000);
        fclose(f);
    }
}

@end
