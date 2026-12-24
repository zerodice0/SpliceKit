//
//  SpliceKitLiveCamPanelUIControls.m
//  Configures the controls for each LiveCam panel section.
//

#import "SpliceKitLiveCamInternal.h"

@implementation SpliceKitLiveCamPanel (PanelUIControls)

- (void)configurePanelLookControls {
    self.lookCategoryPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.lookCategoryPopup.target = self;
    self.lookCategoryPopup.action = @selector(lookCategoryChanged:);

    self.lookPresetPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.lookPresetPopup.target = self;
    self.lookPresetPopup.action = @selector(lookPresetChanged:);

    self.lookDescriptionLabel = [self wrappingInfoLabelWithText:@"Natural camera image with no stylized treatment."];
    self.lookDescriptionLabel.textColor = [NSColor secondaryLabelColor];
    self.lookDescriptionLabel.alignment = NSTextAlignmentCenter;

    self.timestampOverlayCheckbox = [NSButton checkboxWithTitle:@"Date/Time Stamp"
                                                           target:self
                                                           action:@selector(timestampOverlayChanged:)];
    self.timestampOverlayCheckbox.controlSize = NSControlSizeSmall;
}

- (void)configurePanelBackgroundControls {
    self.backgroundModePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.backgroundModePopup addItemWithTitle:@"None"];
    self.backgroundModePopup.lastItem.representedObject = @"none";
    [self.backgroundModePopup addItemWithTitle:@"Blur"];
    self.backgroundModePopup.lastItem.representedObject = @"blur";
    [self.backgroundModePopup addItemWithTitle:@"Green Screen"];
    self.backgroundModePopup.lastItem.representedObject = @"greenScreen";
    self.backgroundModePopup.target = self;
    self.backgroundModePopup.action = @selector(backgroundModeChanged:);

    self.backgroundColorPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.backgroundColorPopup addItemWithTitle:@"Green"];
    self.backgroundColorPopup.lastItem.representedObject = @"green";
    [self.backgroundColorPopup addItemWithTitle:@"Blue"];
    self.backgroundColorPopup.lastItem.representedObject = @"blue";
    [self.backgroundColorPopup addItemWithTitle:@"Transparent"];
    self.backgroundColorPopup.lastItem.representedObject = @"transparent";
    self.backgroundColorPopup.target = self;
    self.backgroundColorPopup.action = @selector(configurationChanged:);

    self.backgroundEdgeSlider = [self configuredSliderWithValue:0.25 minValue:0.0 maxValue:1.0];
    // Defaults are tuned to clean up the typical Vision overcut without manual tweaking.
    self.backgroundRefinementSlider = [self configuredSliderWithValue:0.0 minValue:-1.0 maxValue:1.0];
    self.backgroundChokeSlider = [self configuredSliderWithValue:0.20 minValue:-1.0 maxValue:1.0];
    self.backgroundSpillSlider = [self configuredSliderWithValue:0.55 minValue:0.0 maxValue:1.0];
    self.backgroundWrapSlider = [self configuredSliderWithValue:0.0 minValue:0.0 maxValue:1.0];

    self.backgroundQualityPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.backgroundQualityPopup addItemWithTitle:@"Fast"];
    self.backgroundQualityPopup.lastItem.representedObject = @"fast";
    [self.backgroundQualityPopup addItemWithTitle:@"Balanced"];
    self.backgroundQualityPopup.lastItem.representedObject = @"balanced";
    [self.backgroundQualityPopup addItemWithTitle:@"Accurate"];
    self.backgroundQualityPopup.lastItem.representedObject = @"accurate";
    self.backgroundQualityPopup.target = self;
    self.backgroundQualityPopup.action = @selector(backgroundQualityChanged:);
    self.backgroundInfoLabel = [self wrappingInfoLabelWithText:@"Choose a background treatment for the live camera feed."];
    self.backgroundStatusLabel = [self wrappingInfoLabelWithText:@""];
    self.backgroundStatusLabel.textColor = [NSColor tertiaryLabelColor];
    self.backgroundStatusLabel.maximumNumberOfLines = 2;
    self.backgroundStatusLabel.alignment = NSTextAlignmentCenter;
    self.openVideoEffectsButton = [NSButton buttonWithTitle:@"Open Video Effects"
                                                     target:self
                                                     action:@selector(openVideoEffects:)];
    self.openVideoEffectsButton.bezelStyle = NSBezelStyleRounded;
    self.openVideoEffectsButton.toolTip = @"Opens the macOS Video Effects menu for Portrait blur, Center Stage, and Studio Light.";
}

- (void)configurePanelCaptureControls {
    self.cameraPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.cameraPopup.target = self;
    self.cameraPopup.action = @selector(deviceSelectionChanged:);

    self.microphonePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.microphonePopup.target = self;
    self.microphonePopup.action = @selector(deviceSelectionChanged:);

    self.resolutionPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.resolutionPopup addItemWithTitle:@"1280x720"];
    self.resolutionPopup.lastItem.representedObject = @"1280x720";
    [self.resolutionPopup addItemWithTitle:@"1920x1080"];
    self.resolutionPopup.lastItem.representedObject = @"1920x1080";
    [self.resolutionPopup addItemWithTitle:@"640x480"];
    self.resolutionPopup.lastItem.representedObject = @"640x480";
    self.resolutionPopup.target = self;
    self.resolutionPopup.action = @selector(configurationChanged:);

    self.frameRatePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    for (NSNumber *fps in @[@24, @30, @60]) {
        [self.frameRatePopup addItemWithTitle:[NSString stringWithFormat:@"%@ fps", fps]];
        self.frameRatePopup.lastItem.representedObject = fps;
    }
    self.frameRatePopup.target = self;
    self.frameRatePopup.action = @selector(configurationChanged:);

    self.qualityPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.qualityPopup addItemWithTitle:@"Fast H.264"];
    self.qualityPopup.lastItem.representedObject = @"fast";
    [self.qualityPopup addItemWithTitle:@"Balanced H.264"];
    self.qualityPopup.lastItem.representedObject = @"balanced";
    [self.qualityPopup addItemWithTitle:@"High H.264"];
    self.qualityPopup.lastItem.representedObject = @"high";
    self.qualityPopup.target = self;
    self.qualityPopup.action = @selector(configurationChanged:);
}

- (void)configurePanelAdvancedOptionsControls {
    self.mirrorCheckbox = [NSButton checkboxWithTitle:@"Mirror preview"
                                               target:self
                                               action:@selector(configurationChanged:)];
    self.muteCheckbox = [NSButton checkboxWithTitle:@"Mute audio"
                                             target:self
                                             action:@selector(configurationChanged:)];
}

- (void)configurePanelAudioMeterControls {
    self.audioMeter = [[SpliceKitLiveCamAudioMeterView alloc] initWithFrame:NSZeroRect];
    [self.audioMeter.heightAnchor constraintEqualToConstant:46.0].active = YES;
}

- (void)configurePanelDestinationControls {
    self.destinationControl = [[NSSegmentedControl alloc] initWithFrame:NSZeroRect];
    self.destinationControl.segmentCount = 2;
    [self.destinationControl setLabel:@"Library" forSegment:0];
    [self.destinationControl setLabel:@"Timeline" forSegment:1];
    self.destinationControl.trackingMode = NSSegmentSwitchTrackingSelectOne;
    self.destinationControl.target = self;
    self.destinationControl.action = @selector(destinationChanged:);
    self.destinationControl.selectedSegment = 0;

    self.timelinePlacementPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.timelinePlacementPopup addItemWithTitle:@"Append"];
    [self.timelinePlacementPopup addItemWithTitle:@"At Playhead"];
    [self.timelinePlacementPopup addItemWithTitle:@"Connected Above"];
    self.timelinePlacementPopup.target = self;
    self.timelinePlacementPopup.action = @selector(configurationChanged:);
    self.destinationHintLabel = [self wrappingInfoLabelWithText:@"Fallback: Library if placement fails."];
    self.destinationHintLabel.textColor = [NSColor tertiaryLabelColor];
    self.destinationHintLabel.alignment = NSTextAlignmentCenter;
}

- (void)configurePanelMetadataControls {
    self.clipNameField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.clipNameField.placeholderString = @"Optional clip name";
    self.clipNameField.delegate = self;

    self.eventNameField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.eventNameField.placeholderString = @"Current Event";
    self.eventNameField.delegate = self;
    self.nameHintLabel = [self wrappingInfoLabelWithText:@"Auto name: LiveCam_YYYYMMDD_HHMMSS"];
    self.nameHintLabel.textColor = [NSColor tertiaryLabelColor];

}

- (void)configurePanelImageAdjustmentsControls {
    self.intensitySlider = [self configuredSliderWithValue:self.adjustments.intensity minValue:0.0 maxValue:1.5];
    self.exposureSlider = [self configuredSliderWithValue:self.adjustments.exposure minValue:-1.0 maxValue:1.0];
    self.contrastSlider = [self configuredSliderWithValue:self.adjustments.contrast minValue:0.5 maxValue:1.8];
    self.saturationSlider = [self configuredSliderWithValue:self.adjustments.saturation minValue:0.0 maxValue:2.0];
    self.temperatureSlider = [self configuredSliderWithValue:self.adjustments.temperature minValue:-1.0 maxValue:1.0];
    self.sharpnessSlider = [self configuredSliderWithValue:self.adjustments.sharpness minValue:0.0 maxValue:1.5];
    self.glowSlider = [self configuredSliderWithValue:self.adjustments.glow minValue:0.0 maxValue:1.5];

}

@end
