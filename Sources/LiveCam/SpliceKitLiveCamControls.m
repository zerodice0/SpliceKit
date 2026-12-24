//
//  SpliceKitLiveCamControls.m
//  Handles panel control actions and updates labels, look options, and control availability.
//

#import "SpliceKitLiveCamInternal.h"

@implementation SpliceKitLiveCamPanel (Controls)

- (void)buildPresetButtons {
    NSString *selectedCategory = self.lookCategoryPopup.selectedItem.representedObject ?: self.lookCategoryPopup.titleOfSelectedItem;
    if (selectedCategory.length == 0) {
        selectedCategory = [self selectedPreset].category ?: self.presetCategories.firstObject;
    }

    [self.lookCategoryPopup removeAllItems];
    for (NSString *category in self.presetCategories) {
        [self.lookCategoryPopup addItemWithTitle:category];
        self.lookCategoryPopup.lastItem.representedObject = category;
    }
    NSInteger categoryIndex = [self.lookCategoryPopup indexOfItemWithRepresentedObject:selectedCategory];
    [self.lookCategoryPopup selectItemAtIndex:(categoryIndex >= 0 ? categoryIndex : 0)];

    [self.lookPresetPopup removeAllItems];
    for (SpliceKitLiveCamPreset *preset in [self presetsForSelectedCategory]) {
        [self.lookPresetPopup addItemWithTitle:preset.name];
        self.lookPresetPopup.lastItem.representedObject = preset.identifier;
    }
    [self refreshPresetButtons];
}

- (void)refreshPresetButtons {
    NSString *selectedIdentifier = [self selectedPresetIdentifier];
    NSArray<SpliceKitLiveCamPreset *> *visiblePresets = [self presetsForSelectedCategory];
    NSInteger presetIndex = NSNotFound;
    for (NSUInteger idx = 0; idx < visiblePresets.count; idx++) {
        if ([visiblePresets[idx].identifier isEqualToString:selectedIdentifier]) {
            presetIndex = (NSInteger)idx;
            break;
        }
    }
    if (presetIndex == NSNotFound) {
        SpliceKitLiveCamPreset *selectedPreset = [self selectedPreset];
        NSInteger categoryIndex = [self.lookCategoryPopup indexOfItemWithRepresentedObject:selectedPreset.category];
        if (categoryIndex >= 0) {
            [self.lookCategoryPopup selectItemAtIndex:categoryIndex];
            visiblePresets = [self presetsForSelectedCategory];
        }
        [self.lookPresetPopup removeAllItems];
        for (SpliceKitLiveCamPreset *preset in visiblePresets) {
            [self.lookPresetPopup addItemWithTitle:preset.name];
            self.lookPresetPopup.lastItem.representedObject = preset.identifier;
        }
        for (NSUInteger idx = 0; idx < visiblePresets.count; idx++) {
            if ([visiblePresets[idx].identifier isEqualToString:selectedIdentifier]) {
                presetIndex = (NSInteger)idx;
                break;
            }
        }
    }
    [self.lookPresetPopup selectItemAtIndex:(presetIndex != NSNotFound ? presetIndex : 0)];

    SpliceKitLiveCamPreset *selectedPreset = [self selectedPreset];
    self.presetLabel.stringValue = selectedPreset.name ?: @"Clean";
    self.lookDescriptionLabel.stringValue = selectedPreset.summary.length > 0
        ? selectedPreset.summary
        : @"";
    BOOL timestampSupported = SpliceKitLiveCamPresetSupportsTimestampOverlay(selectedIdentifier);
    self.timestampOverlayCheckbox.hidden = !timestampSupported;
    self.timestampOverlayCheckbox.enabled = timestampSupported;
    self.timestampOverlayCheckbox.state = [self selectedTimestampOverlayEnabled]
        ? NSControlStateValueOn
        : NSControlStateValueOff;
}

- (void)refreshDestinationUI {
    BOOL timeline = (self.destinationControl.selectedSegment == 1);
    self.timelinePlacementRow.hidden = !timeline;
    self.destinationHintLabel.hidden = !timeline;
    self.destinationHintLabel.stringValue = timeline
        ? @"Fallback: Library if placement fails."
        : @"";
}

- (NSArray<SpliceKitLiveCamPreset *> *)presetsForSelectedCategory {
    NSString *category = self.lookCategoryPopup.selectedItem.representedObject ?: self.lookCategoryPopup.titleOfSelectedItem;
    if (category.length == 0) return self.presets;
    NSMutableArray<SpliceKitLiveCamPreset *> *matches = [NSMutableArray array];
    for (SpliceKitLiveCamPreset *preset in self.presets) {
        if ([preset.category isEqualToString:category]) {
            [matches addObject:preset];
        }
    }
    return matches.count > 0 ? matches : self.presets;
}

- (void)refreshBackgroundUI {
    if (!self.backgroundModePopup) return;

    [self refreshBackgroundEffectState];

    SpliceKitLiveCamBackgroundMode mode = [self selectedBackgroundMode];
    BOOL blurAvailable = self.systemBlurSupported || self.systemBlurActive;
    BOOL greenScreenAvailable = self.segmentationEngine.supported;
    [[self.backgroundModePopup itemAtIndex:1] setEnabled:blurAvailable];
    [[self.backgroundModePopup itemAtIndex:2] setEnabled:greenScreenAvailable];

    if (mode == SpliceKitLiveCamBackgroundModeSystemBlur && !blurAvailable) {
        [self.backgroundModePopup selectItemAtIndex:0];
        mode = SpliceKitLiveCamBackgroundModeNone;
    } else if (mode == SpliceKitLiveCamBackgroundModeGreenScreen && !greenScreenAvailable) {
        [self.backgroundModePopup selectItemAtIndex:0];
        mode = SpliceKitLiveCamBackgroundModeNone;
    }

    BOOL blur = (mode == SpliceKitLiveCamBackgroundModeSystemBlur);
    BOOL greenScreen = (mode == SpliceKitLiveCamBackgroundModeGreenScreen);
    BOOL showVideoEffectsButton = blur || (greenScreen && (self.systemBlurActive || self.centerStageActive || self.studioLightActive));

    self.backgroundStatusLabel.hidden = (mode == SpliceKitLiveCamBackgroundModeNone);
    self.openVideoEffectsButton.hidden = !showVideoEffectsButton;
    self.openVideoEffectsButton.enabled = blurAvailable;
    // Toggle the whole Keying sub-section inside Advanced — it lives as
    // its own NSStackView group now, so one hidden toggle collapses all
    // 7 rows rather than leaving the "empty" keying container visible.
    self.advancedKeyingGroup.hidden = !greenScreen;
    self.backgroundColorRow.hidden = !greenScreen;
    self.backgroundEdgeRow.hidden = !greenScreen;
    self.backgroundColorPopup.enabled = greenScreen;
    self.backgroundEdgeSlider.enabled = greenScreen;
    self.backgroundRefinementSlider.enabled = greenScreen;
    self.backgroundChokeSlider.enabled = greenScreen;
    self.backgroundSpillSlider.enabled = greenScreen;
    // Light wrap is a no-op in transparent mode (no background color to bleed).
    BOOL transparentKey = [[self selectedBackgroundColorKey] isEqualToString:@"transparent"];
    self.backgroundWrapSlider.enabled = greenScreen && !transparentKey;
    self.backgroundQualityPopup.enabled = greenScreen;

    if (blur) {
        self.backgroundStatusLabel.stringValue = self.systemBlurSupported
            ? @"System Portrait Effect available."
            : @"Background blur unavailable on this camera.";
    } else if (greenScreen) {
        if (self.segmentationEngine.supported) {
            NSString *colorName = [[self selectedBackgroundColorKey] isEqualToString:@"blue"] ? @"blue" : @"green";
            self.backgroundStatusLabel.stringValue = [NSString stringWithFormat:@"LiveCam subject isolation. %@ field.", colorName];
        } else {
            self.backgroundStatusLabel.stringValue = self.segmentationEngine.lastError.length > 0
                ? self.segmentationEngine.lastError
                : @"Green Screen is unavailable on this system.";
        }
    } else {
        self.backgroundStatusLabel.stringValue = @"";
    }
}

- (void)refreshAdvancedUI {
    self.advancedContainer.hidden = !self.advancedVisible;
    self.advancedSectionCard.hidden = !self.advancedVisible;
    [self.advancedToggleButton setTitle:(self.advancedVisible ? @"Hide Advanced Controls" : @"Show Advanced Controls")];
}

- (void)refreshNameHint {
    NSString *baseName = SpliceKitLiveCamTrimmedString(self.clipNameField.stringValue);
    if ([baseName hasPrefix:@"CrashRecovery"]) {
        baseName = @"";
    }
    NSString *previewBase = baseName.length > 0 ? SpliceKitLiveCamSanitizeFilename(baseName) : @"LiveCam";
    self.nameHintLabel.stringValue = [NSString stringWithFormat:@"Auto name: %@_%@", previewBase, @"YYYYMMDD_HHMMSS"];
}

- (void)updateStatus:(NSString *)status {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.stringValue = status ?: @"";
    });
}

- (void)updateSessionLabel:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.sessionLabel.stringValue = text ?: @"";
    });
}

- (void)updateControlsForState {
    BOOL locked = self.recordingActive || self.finalizingRecording;
    self.lookCategoryPopup.enabled = !locked;
    self.lookPresetPopup.enabled = !locked;
    self.backgroundModePopup.enabled = !locked;
    self.backgroundColorPopup.enabled = !locked && self.backgroundColorRow.hidden == NO;
    self.backgroundEdgeSlider.enabled = !locked && self.backgroundEdgeRow.hidden == NO;
    BOOL bgEnabled = !locked && self.backgroundEdgeRow.hidden == NO;
    self.backgroundRefinementSlider.enabled = bgEnabled;
    self.backgroundChokeSlider.enabled = bgEnabled;
    self.backgroundSpillSlider.enabled = bgEnabled;
    self.backgroundWrapSlider.enabled = bgEnabled;
    self.backgroundQualityPopup.enabled = bgEnabled;
    self.openVideoEffectsButton.enabled = !locked && !self.openVideoEffectsButton.isHidden;
    self.advancedToggleButton.enabled = !locked;
    self.cameraPopup.enabled = !locked;
    self.microphonePopup.enabled = !locked;
    self.resolutionPopup.enabled = !locked;
    self.frameRatePopup.enabled = !locked;
    self.qualityPopup.enabled = !locked;
    self.timelinePlacementPopup.enabled = !locked;
    self.destinationControl.enabled = !locked;
    self.clipNameField.enabled = !locked;
    self.eventNameField.enabled = !locked;
    self.mirrorCheckbox.enabled = !locked;
    self.muteCheckbox.enabled = !locked;
    self.timestampOverlayCheckbox.enabled = !locked && !self.timestampOverlayCheckbox.hidden;
    self.intensitySlider.enabled = !locked;
    self.exposureSlider.enabled = !locked;
    self.contrastSlider.enabled = !locked;
    self.saturationSlider.enabled = !locked;
    self.temperatureSlider.enabled = !locked;
    self.sharpnessSlider.enabled = !locked;
    self.glowSlider.enabled = !locked;
    self.recordButton.enabled = !locked && self.cameraAuthorized && self.session.isRunning;
    self.stopButton.enabled = self.recordingActive || self.finalizingRecording;
}

- (void)adjustmentSliderChanged:(id)sender {
    self.adjustments.intensity = self.intensitySlider.doubleValue;
    self.adjustments.exposure = self.exposureSlider.doubleValue;
    self.adjustments.contrast = self.contrastSlider.doubleValue;
    self.adjustments.saturation = self.saturationSlider.doubleValue;
    self.adjustments.temperature = self.temperatureSlider.doubleValue;
    self.adjustments.sharpness = self.sharpnessSlider.doubleValue;
    self.adjustments.glow = self.glowSlider.doubleValue;
    [self persistDefaults];
}

- (void)destinationChanged:(id)sender {
    [self refreshDestinationUI];
    [self persistDefaults];
}

- (void)lookCategoryChanged:(id)sender {
    NSString *category = self.lookCategoryPopup.selectedItem.representedObject ?: self.lookCategoryPopup.titleOfSelectedItem;
    SpliceKitLiveCamPreset *currentPreset = [self selectedPreset];
    NSArray<SpliceKitLiveCamPreset *> *visiblePresets = [self presetsForSelectedCategory];
    NSString *identifier = ([currentPreset.category isEqualToString:category] && currentPreset.identifier.length > 0)
        ? currentPreset.identifier
        : visiblePresets.firstObject.identifier;
    [self storeSelectedPresetIdentifier:identifier];
    [self buildPresetButtons];
    [self refreshPresetButtons];
    [self updateStatus:[NSString stringWithFormat:@"Previewing %@.", [self selectedPreset].name ?: @"Clean"]];
    [self persistDefaults];
}

- (void)lookPresetChanged:(id)sender {
    NSString *identifier = SpliceKitLiveCamString(self.lookPresetPopup.selectedItem.representedObject);
    [self storeSelectedPresetIdentifier:identifier];
    [self refreshPresetButtons];
    [self updateStatus:[NSString stringWithFormat:@"Previewing %@.", [self selectedPreset].name ?: @"Clean"]];
    [self persistDefaults];
}

- (void)backgroundQualityChanged:(id)sender {
    NSString *key = SpliceKitLiveCamString(self.backgroundQualityPopup.selectedItem.representedObject);
    SpliceKitLiveCamSegmentationQuality q = SpliceKitLiveCamSegmentationQualityBalanced;
    if ([key isEqualToString:@"fast"]) q = SpliceKitLiveCamSegmentationQualityFast;
    else if ([key isEqualToString:@"accurate"]) q = SpliceKitLiveCamSegmentationQualityAccurate;
    self.segmentationEngine.quality = q;
    [self.segmentationEngine reset];
    [self.renderer resetMaskHistory];
    [self persistDefaults];
}

- (void)backgroundModeChanged:(id)sender {
    if ([self selectedBackgroundMode] != SpliceKitLiveCamBackgroundModeGreenScreen) {
        [self.segmentationEngine reset];
        [self.renderer resetMaskHistory];
    }
    [self refreshBackgroundUI];

    switch ([self selectedBackgroundMode]) {
        case SpliceKitLiveCamBackgroundModeSystemBlur:
            [self updateStatus:@"Blur is controlled by macOS Video Effects. Open Video Effects to turn Portrait blur on or off."];
            break;
        case SpliceKitLiveCamBackgroundModeGreenScreen:
            [self updateStatus:@"Previewing with LiveCam Green Screen. Best results come from clear separation and stable lighting."];
            break;
        default:
            [self updateStatus:@"Previewing the natural camera feed. System Video Effects still pass through when enabled."];
            break;
    }

    [self persistDefaults];
}

- (void)openVideoEffects:(id)sender {
    if (!@available(macOS 12.0, *)) {
        [self updateStatus:@"System Video Effects are not available on this macOS version."];
        return;
    }

    [AVCaptureDevice showSystemUserInterface:AVCaptureSystemUserInterfaceVideoEffects];
    [self updateStatus:@"Open Video Effects to manage Portrait blur, Center Stage, and Studio Light for the current camera."];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshBackgroundUI];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshBackgroundUI];
    });
}

- (void)timestampOverlayChanged:(id)sender {
    [self persistDefaults];
}

- (void)toggleAdvancedControls:(id)sender {
    self.advancedVisible = !self.advancedVisible;
    [self refreshAdvancedUI];
    [self persistDefaults];
}

- (void)presetClicked:(NSButton *)sender {
    NSInteger index = sender.tag;
    if (index < 0 || index >= (NSInteger)self.presets.count) return;
    SpliceKitLiveCamPreset *preset = self.presets[(NSUInteger)index];
    [self storeSelectedPresetIdentifier:preset.identifier];
    [self refreshPresetButtons];
    [self persistDefaults];
}

@end
