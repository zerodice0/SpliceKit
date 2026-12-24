//
//  SpliceKitLiveCamSettings.m
//  Stores LiveCam preferences and resolves current selections for the preview and recording paths.
//

#import "SpliceKitLiveCamInternal.h"

NSString * const kLiveCamVideoDeviceKey = @"SpliceKitLiveCam.VideoDevice";
NSString * const kLiveCamAudioDeviceKey = @"SpliceKitLiveCam.AudioDevice";

NSString * const kLiveCamResolutionKey = @"SpliceKitLiveCam.Resolution";
static NSString * const kLiveCamFrameRateKey = @"SpliceKitLiveCam.FrameRate";
static NSString * const kLiveCamQualityKey = @"SpliceKitLiveCam.Quality";
static NSString * const kLiveCamPresetKey = @"SpliceKitLiveCam.Preset";
static NSString * const kLiveCamMirrorKey = @"SpliceKitLiveCam.Mirror";
static NSString * const kLiveCamMuteKey = @"SpliceKitLiveCam.Mute";
static NSString * const kLiveCamDestinationKey = @"SpliceKitLiveCam.Destination";
static NSString * const kLiveCamPlacementKey = @"SpliceKitLiveCam.Placement";
static NSString * const kLiveCamClipNameKey = @"SpliceKitLiveCam.ClipName";
static NSString * const kLiveCamEventNameKey = @"SpliceKitLiveCam.EventName";
static NSString * const kLiveCamIntensityKey = @"SpliceKitLiveCam.Intensity";
static NSString * const kLiveCamExposureKey = @"SpliceKitLiveCam.Exposure";
static NSString * const kLiveCamContrastKey = @"SpliceKitLiveCam.Contrast";
static NSString * const kLiveCamSaturationKey = @"SpliceKitLiveCam.Saturation";
static NSString * const kLiveCamTemperatureKey = @"SpliceKitLiveCam.Temperature";
static NSString * const kLiveCamSharpnessKey = @"SpliceKitLiveCam.Sharpness";
static NSString * const kLiveCamGlowKey = @"SpliceKitLiveCam.Glow";
static NSString * const kLiveCamTimestampOverlayKey = @"SpliceKitLiveCam.TimestampOverlay";
static NSString * const kLiveCamBackgroundModeKey = @"SpliceKitLiveCam.BackgroundMode";
static NSString * const kLiveCamBackgroundColorKey = @"SpliceKitLiveCam.BackgroundColor";
static NSString * const kLiveCamBackgroundEdgeSoftnessKey = @"SpliceKitLiveCam.BackgroundEdgeSoftness";
static NSString * const kLiveCamBackgroundRefinementKey = @"SpliceKitLiveCam.BackgroundRefinement";
static NSString * const kLiveCamBackgroundChokeKey = @"SpliceKitLiveCam.BackgroundChoke";
static NSString * const kLiveCamBackgroundSpillKey = @"SpliceKitLiveCam.BackgroundSpill";
static NSString * const kLiveCamBackgroundWrapKey = @"SpliceKitLiveCam.BackgroundWrap";
static NSString * const kLiveCamBackgroundQualityKey = @"SpliceKitLiveCam.BackgroundQuality";
static NSString * const kLiveCamAdvancedVisibleKey = @"SpliceKitLiveCam.AdvancedVisible";

NSString *SpliceKitLiveCamString(id value) {
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

NSString *SpliceKitLiveCamTrimmedString(id value) {
    return [SpliceKitLiveCamString(value)
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

@interface SpliceKitLiveCamCaptureSettings ()
- (instancetype)initWithPanel:(SpliceKitLiveCamPanel *)panel
                     previous:(SpliceKitLiveCamCaptureSettings *)previous;
@end

@implementation SpliceKitLiveCamCaptureSettings

- (instancetype)initWithPanel:(SpliceKitLiveCamPanel *)panel
                     previous:(SpliceKitLiveCamCaptureSettings *)previous {
    self = [super init];
    if (!self) return nil;

    _preset = [panel selectedPreset];
    _adjustments = [panel.adjustments copy];
    _backgroundMode = [panel selectedBackgroundMode];
    if (_backgroundMode == SpliceKitLiveCamBackgroundModeGreenScreen) {
        NSString *colorKey = [panel selectedBackgroundColorKey];
        _transparentBackground = [colorKey isEqualToString:@"transparent"];
        if (!_transparentBackground) _backgroundColor = SpliceKitLiveCamBackgroundCIColor(colorKey);
    }
    NSString *qualityKey = SpliceKitLiveCamString(panel.backgroundQualityPopup.selectedItem.representedObject);
    _segmentationQuality = SpliceKitLiveCamSegmentationQualityBalanced;
    if ([qualityKey isEqualToString:@"fast"]) _segmentationQuality = SpliceKitLiveCamSegmentationQualityFast;
    else if ([qualityKey isEqualToString:@"accurate"]) _segmentationQuality = SpliceKitLiveCamSegmentationQualityAccurate;
    _maskRevision = previous.maskRevision + (!previous || _backgroundMode != previous.backgroundMode ||
                                              _segmentationQuality != previous.segmentationQuality);
    _edgeSoftness = panel.backgroundEdgeSlider.doubleValue;
    _refinement = panel.backgroundRefinementSlider.doubleValue;
    _choke = panel.backgroundChokeSlider.doubleValue;
    _spill = panel.backgroundSpillSlider.doubleValue;
    _wrap = panel.backgroundWrapSlider.doubleValue;
    _mirrored = panel.mirrorCheckbox.state == NSControlStateValueOn;
    _muted = panel.muteCheckbox.state == NSControlStateValueOn;
    _timestampOverlay = panel.timestampOverlayCheckbox.state == NSControlStateValueOn;
    return self;
}

@end

@implementation SpliceKitLiveCamPanel (Settings)

- (void)publishCaptureSettings {
    // Only main publishes; both capture queues take a retained snapshot under the lock.
    SpliceKitLiveCamCaptureSettings *settings = [[SpliceKitLiveCamCaptureSettings alloc]
        initWithPanel:self previous:self.captureSettings];
    @synchronized (self) {
        self.captureSettings = settings;
    }
}

- (void)loadDefaults {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    self.adjustments.intensity = [defaults objectForKey:kLiveCamIntensityKey] ? [defaults doubleForKey:kLiveCamIntensityKey] : 0.8;
    self.adjustments.exposure = [defaults objectForKey:kLiveCamExposureKey] ? [defaults doubleForKey:kLiveCamExposureKey] : 0.0;
    self.adjustments.contrast = [defaults objectForKey:kLiveCamContrastKey] ? [defaults doubleForKey:kLiveCamContrastKey] : 1.0;
    self.adjustments.saturation = [defaults objectForKey:kLiveCamSaturationKey] ? [defaults doubleForKey:kLiveCamSaturationKey] : 1.0;
    self.adjustments.temperature = [defaults objectForKey:kLiveCamTemperatureKey] ? [defaults doubleForKey:kLiveCamTemperatureKey] : 0.0;
    self.adjustments.sharpness = [defaults objectForKey:kLiveCamSharpnessKey] ? [defaults doubleForKey:kLiveCamSharpnessKey] : 0.0;
    self.adjustments.glow = [defaults objectForKey:kLiveCamGlowKey] ? [defaults doubleForKey:kLiveCamGlowKey] : 0.0;
    self.advancedVisible = [defaults boolForKey:kLiveCamAdvancedVisibleKey];
}

- (NSString *)selectedPresetIdentifier {
    NSString *preset = [[NSUserDefaults standardUserDefaults] stringForKey:kLiveCamPresetKey];
    return preset.length > 0 ? preset : @"clean";
}

- (void)storeSelectedPresetIdentifier:(NSString *)identifier {
    NSString *resolved = identifier.length > 0 ? identifier : @"clean";
    [[NSUserDefaults standardUserDefaults] setObject:resolved forKey:kLiveCamPresetKey];
}

- (SpliceKitLiveCamPreset *)selectedPreset {
    NSString *identifier = [self selectedPresetIdentifier];
    for (SpliceKitLiveCamPreset *preset in self.presets) {
        if ([preset.identifier isEqualToString:identifier]) return preset;
    }
    return self.presets.firstObject;
}

- (BOOL)selectedTimestampOverlayEnabled {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id stored = [defaults objectForKey:kLiveCamTimestampOverlayKey];
    if (!stored) return YES;
    return [defaults boolForKey:kLiveCamTimestampOverlayKey];
}

- (BOOL)currentTimestampOverlayEnabled {
    if (self.timestampOverlayCheckbox) {
        return self.timestampOverlayCheckbox.state == NSControlStateValueOn;
    }
    return [self selectedTimestampOverlayEnabled];
}

- (SpliceKitLiveCamDestination)selectedDestination {
    return self.destinationControl.selectedSegment == 1
        ? SpliceKitLiveCamDestinationTimeline
        : SpliceKitLiveCamDestinationLibrary;
}

- (SpliceKitLiveCamTimelinePlacement)selectedTimelinePlacement {
    switch (self.timelinePlacementPopup.indexOfSelectedItem) {
        case 1: return SpliceKitLiveCamTimelinePlacementInsertAtPlayhead;
        case 2: return SpliceKitLiveCamTimelinePlacementConnectedAbove;
        default: return SpliceKitLiveCamTimelinePlacementAppend;
    }
}

- (SpliceKitLiveCamBackgroundMode)selectedBackgroundMode {
    switch (self.backgroundModePopup.indexOfSelectedItem) {
        case 1: return SpliceKitLiveCamBackgroundModeSystemBlur;
        case 2: return SpliceKitLiveCamBackgroundModeGreenScreen;
        default: return SpliceKitLiveCamBackgroundModeNone;
    }
}

- (NSString *)selectedBackgroundModeName {
    switch ([self selectedBackgroundMode]) {
        case SpliceKitLiveCamBackgroundModeSystemBlur: return @"Blur";
        case SpliceKitLiveCamBackgroundModeGreenScreen: return @"Green Screen";
        default: return @"None";
    }
}

- (void)persistDefaults {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (self.cameraPopup.selectedItem.representedObject) {
        [defaults setObject:self.cameraPopup.selectedItem.representedObject forKey:kLiveCamVideoDeviceKey];
    }
    if (self.microphonePopup.selectedItem.representedObject) {
        [defaults setObject:self.microphonePopup.selectedItem.representedObject forKey:kLiveCamAudioDeviceKey];
    }
    [defaults setObject:self.resolutionPopup.selectedItem.representedObject ?: @"1280x720" forKey:kLiveCamResolutionKey];
    [defaults setObject:self.frameRatePopup.selectedItem.representedObject ?: @30 forKey:kLiveCamFrameRateKey];
    [defaults setObject:self.qualityPopup.selectedItem.representedObject ?: @"balanced" forKey:kLiveCamQualityKey];
    [defaults setObject:[self selectedPresetIdentifier] forKey:kLiveCamPresetKey];
    [defaults setInteger:self.backgroundModePopup.indexOfSelectedItem forKey:kLiveCamBackgroundModeKey];
    [defaults setObject:self.backgroundColorPopup.selectedItem.representedObject ?: @"green" forKey:kLiveCamBackgroundColorKey];
    [defaults setDouble:self.backgroundEdgeSlider.doubleValue forKey:kLiveCamBackgroundEdgeSoftnessKey];
    [defaults setDouble:self.backgroundRefinementSlider.doubleValue forKey:kLiveCamBackgroundRefinementKey];
    [defaults setDouble:self.backgroundChokeSlider.doubleValue forKey:kLiveCamBackgroundChokeKey];
    [defaults setDouble:self.backgroundSpillSlider.doubleValue forKey:kLiveCamBackgroundSpillKey];
    [defaults setDouble:self.backgroundWrapSlider.doubleValue forKey:kLiveCamBackgroundWrapKey];
    [defaults setObject:self.backgroundQualityPopup.selectedItem.representedObject ?: @"balanced" forKey:kLiveCamBackgroundQualityKey];
    [defaults setBool:(self.mirrorCheckbox.state == NSControlStateValueOn) forKey:kLiveCamMirrorKey];
    [defaults setBool:(self.muteCheckbox.state == NSControlStateValueOn) forKey:kLiveCamMuteKey];
    [defaults setInteger:self.destinationControl.selectedSegment forKey:kLiveCamDestinationKey];
    [defaults setInteger:self.timelinePlacementPopup.indexOfSelectedItem forKey:kLiveCamPlacementKey];
    [defaults setObject:self.eventNameField.stringValue ?: @"" forKey:kLiveCamEventNameKey];
    [defaults setBool:self.advancedVisible forKey:kLiveCamAdvancedVisibleKey];
    [defaults setDouble:self.intensitySlider.doubleValue forKey:kLiveCamIntensityKey];
    [defaults setDouble:self.exposureSlider.doubleValue forKey:kLiveCamExposureKey];
    [defaults setDouble:self.contrastSlider.doubleValue forKey:kLiveCamContrastKey];
    [defaults setDouble:self.saturationSlider.doubleValue forKey:kLiveCamSaturationKey];
    [defaults setDouble:self.temperatureSlider.doubleValue forKey:kLiveCamTemperatureKey];
    [defaults setDouble:self.sharpnessSlider.doubleValue forKey:kLiveCamSharpnessKey];
    [defaults setDouble:self.glowSlider.doubleValue forKey:kLiveCamGlowKey];
    [defaults setBool:[self currentTimestampOverlayEnabled] forKey:kLiveCamTimestampOverlayKey];
}

- (void)restoreSavedControlSelections {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    NSString *savedResolution = [defaults stringForKey:kLiveCamResolutionKey] ?: @"1280x720";
    NSInteger resolutionIndex = [self.resolutionPopup indexOfItemWithRepresentedObject:savedResolution];
    [self.resolutionPopup selectItemAtIndex:(resolutionIndex >= 0 ? resolutionIndex : 0)];

    NSNumber *savedFPS = @([defaults integerForKey:kLiveCamFrameRateKey] ?: 30);
    NSInteger fpsIndex = [self.frameRatePopup indexOfItemWithRepresentedObject:savedFPS];
    [self.frameRatePopup selectItemAtIndex:(fpsIndex >= 0 ? fpsIndex : 1)];

    NSString *savedQuality = [defaults stringForKey:kLiveCamQualityKey] ?: @"balanced";
    NSInteger qualityIndex = [self.qualityPopup indexOfItemWithRepresentedObject:savedQuality];
    [self.qualityPopup selectItemAtIndex:(qualityIndex >= 0 ? qualityIndex : 1)];

    NSInteger savedDestination = [defaults integerForKey:kLiveCamDestinationKey];
    self.destinationControl.selectedSegment = (savedDestination == 1) ? 1 : 0;

    NSInteger savedPlacement = [defaults integerForKey:kLiveCamPlacementKey];
    if (savedPlacement < 0 || savedPlacement > 2) savedPlacement = 0;
    [self.timelinePlacementPopup selectItemAtIndex:savedPlacement];

    NSInteger savedBackgroundMode = [defaults integerForKey:kLiveCamBackgroundModeKey];
    if (savedBackgroundMode < 0 || savedBackgroundMode > 2) savedBackgroundMode = 0;
    [self.backgroundModePopup selectItemAtIndex:savedBackgroundMode];

    NSString *savedBackgroundColor = [defaults stringForKey:kLiveCamBackgroundColorKey] ?: @"green";
    NSInteger backgroundColorIndex = [self.backgroundColorPopup indexOfItemWithRepresentedObject:savedBackgroundColor];
    [self.backgroundColorPopup selectItemAtIndex:(backgroundColorIndex >= 0 ? backgroundColorIndex : 0)];
    self.backgroundEdgeSlider.doubleValue = [defaults objectForKey:kLiveCamBackgroundEdgeSoftnessKey]
        ? [defaults doubleForKey:kLiveCamBackgroundEdgeSoftnessKey]
        : 0.25;
    self.backgroundRefinementSlider.doubleValue = [defaults objectForKey:kLiveCamBackgroundRefinementKey]
        ? [defaults doubleForKey:kLiveCamBackgroundRefinementKey]
        : 0.55;
    self.backgroundChokeSlider.doubleValue = [defaults objectForKey:kLiveCamBackgroundChokeKey]
        ? [defaults doubleForKey:kLiveCamBackgroundChokeKey]
        : 0.20;
    self.backgroundSpillSlider.doubleValue = [defaults objectForKey:kLiveCamBackgroundSpillKey]
        ? [defaults doubleForKey:kLiveCamBackgroundSpillKey]
        : 0.55;
    self.backgroundWrapSlider.doubleValue = [defaults objectForKey:kLiveCamBackgroundWrapKey]
        ? [defaults doubleForKey:kLiveCamBackgroundWrapKey]
        : 0.0;
    NSString *savedBgQuality = [defaults stringForKey:kLiveCamBackgroundQualityKey] ?: @"balanced";
    NSInteger qIdx = [self.backgroundQualityPopup indexOfItemWithRepresentedObject:savedBgQuality];
    [self.backgroundQualityPopup selectItemAtIndex:(qIdx >= 0 ? qIdx : 1)];

    self.mirrorCheckbox.state = [defaults objectForKey:kLiveCamMirrorKey]
        ? ([defaults boolForKey:kLiveCamMirrorKey] ? NSControlStateValueOn : NSControlStateValueOff)
        : NSControlStateValueOn;
    self.muteCheckbox.state = [defaults boolForKey:kLiveCamMuteKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.timestampOverlayCheckbox.state = [defaults objectForKey:kLiveCamTimestampOverlayKey]
        ? ([defaults boolForKey:kLiveCamTimestampOverlayKey] ? NSControlStateValueOn : NSControlStateValueOff)
        : NSControlStateValueOn;

    self.clipNameField.stringValue = @"";
    self.eventNameField.stringValue = [defaults stringForKey:kLiveCamEventNameKey] ?: @"";

    self.intensitySlider.doubleValue = self.adjustments.intensity;
    self.exposureSlider.doubleValue = self.adjustments.exposure;
    self.contrastSlider.doubleValue = self.adjustments.contrast;
    self.saturationSlider.doubleValue = self.adjustments.saturation;
    self.temperatureSlider.doubleValue = self.adjustments.temperature;
    self.sharpnessSlider.doubleValue = self.adjustments.sharpness;
    self.glowSlider.doubleValue = self.adjustments.glow;
    if ([self.clipNameField.stringValue hasPrefix:@"CrashRecovery"]) {
        self.clipNameField.stringValue = @"";
    }
    [self buildPresetButtons];
}

- (NSString *)selectedBackgroundColorKey {
    NSString *key = SpliceKitLiveCamString(self.backgroundColorPopup.selectedItem.representedObject);
    return key.length > 0 ? key : @"green";
}

@end
