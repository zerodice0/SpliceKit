//
//  SpliceKitBRAWSettingsHudEdits.mm
//  Synchronizes controls with the clip settings and persists edits.
//

#import "SpliceKitBRAWSettingsHudInternal.h"
#import "SpliceKitTimelineEdit.h"

static const NSUInteger kSpliceKitBRAWMaxPersistRetries = 4;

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
    self.adjustmentInfo = [SpliceKitBRAWAdjustmentInfo infoWithSettings:nil];
    [self writeSettingsToAssetAndCache];
    [self refreshControlValues];
}

- (void)closePressed:(id)sender {
    [self closeHUD];
}

- (void)commitValue:(id)value forKey:(NSString *)key {
    SpliceKitBRAWControlDescriptor *descriptor = nil;
    for (SpliceKitBRAWControlDescriptor *d in SpliceKitBRAWBuildDescriptors()) {
        if ([d.key isEqualToString:key]) { descriptor = d; break; }
    }

    self.adjustmentInfo = [self.adjustmentInfo infoBySetting:key value:value];
    [self writeSettingsToAssetAndCache];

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
    if (!self.currentAsset || _currentPath.length == 0) return;

    // The decoder cache is safe to update during a drag; the asset is not.
    [self updateDecoderSettingsCache];
    self.persistRetriesRemaining = kSpliceKitBRAWMaxPersistRetries;
    [self schedulePersistAssetWrite];
}

- (void)updateDecoderSettingsCache {
    if (_currentPath.length == 0) return;
    NSDictionary *settings = _adjustmentInfo.settings;
    SpliceKitBRAW_SetRAWSettingsForPath((__bridge CFStringRef)_currentPath,
        settings.count > 0 ? (__bridge CFDictionaryRef)settings : NULL);
}

- (void)schedulePersistAssetWrite {
    self.persistPending = YES;
    NSUInteger generation = ++self.persistGeneration;
    __weak SpliceKitBRAWSettingsHud *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SpliceKitBRAWSettingsHud *hud = weakSelf;
        if (hud.persistPending && hud.persistGeneration == generation) [hud persistAssetSettingsNow];
    });
}

- (void)persistAssetSettingsNow {
    id asset = self.currentAsset;
    id library = self.currentLibrary;
    NSString *failure;
    if (!library || ![asset respondsToSelector:@selector(setRawProcessorSettings:)]) {
        failure = @"The BRAW asset is no longer available";
    } else if ((failure = SpliceKit_openEditError(asset))) {
        if (self.persistRetriesRemaining > 0) {
            self.persistRetriesRemaining--;
            [self schedulePersistAssetWrite];
            return;
        }
    } else {
        failure = SpliceKit_performLibraryEdit(asset, @"Modify BRAW Settings", ^NSString *{
            id base = [asset respondsToSelector:@selector(rawProcessorSettings)]
                ? ((id (*)(id, SEL))objc_msgSend)(asset, @selector(rawProcessorSettings)) : nil;
            NSDictionary *baseDict = [base isKindOfClass:[NSDictionary class]] ? base : nil;
            NSDictionary *settings = [self.adjustmentInfo mergedIntoRawProcessorSettings:baseDict];
            ((void (*)(id, SEL, id))objc_msgSend)(asset, @selector(setRawProcessorSettings:), settings);
            return nil;
        });
    }

    self.persistPending = NO;
    if (failure) {
        SpliceKit_log(@"[BRAW] Cannot save settings: %@", failure);
        [self reloadAdjustmentInfoFromAsset];
        [self updateDecoderSettingsCache];
        [self refreshControlValues];
        return;
    }

    // The setter does not invalidate rendered frames. Wait until the edit is closed.
    __weak id savedAsset = asset;
    __weak id savedLibrary = library;
    SpliceKit_executeOnMainThreadAsync(^{
        id asset = savedAsset;
        id library = savedLibrary;
        SEL invalidate = @selector(invalidateSourceRange:);
        if (library && ![self.closingLibraries containsObject:library] && [asset respondsToSelector:invalidate]) {
            CMTimeRange range = CMTimeRangeMake(kCMTimeZero, kCMTimePositiveInfinity);
            ((void (*)(id, SEL, CMTimeRange))objc_msgSend)(asset, invalidate, range);
        }
    });
}

@end
