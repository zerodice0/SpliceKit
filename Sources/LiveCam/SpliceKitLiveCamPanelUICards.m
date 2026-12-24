//
//  SpliceKitLiveCamPanelUICards.m
//  Builds the LiveCam settings cards and Advanced section.
//

#import "SpliceKitLiveCamInternal.h"

typedef struct {
    NSView *backgroundRefinementRow;
    NSView *backgroundChokeRow;
    NSView *backgroundSpillRow;
    NSView *backgroundWrapRow;
    NSView *backgroundQualityRow;
} SpliceKitLiveCamPanelKeyingRows;

@implementation SpliceKitLiveCamPanel (PanelUICards)

- (void)buildPanelCards:(SpliceKitLiveCamPanelCards *)cards {
    // Four-card layout matching the reference design:
    //   Video | Audio | Look | Extras
    // Each card sizes to its own content height (no more equal-height
    // constraint), so sparse cards don't inherit the Extras card's green-
    // screen slider stack.

    NSArray<NSView *> *videoRows = [self buildPanelVideoRows];
    NSArray<NSView *> *audioRows = [self buildPanelAudioRows];
    NSArray<NSView *> *lookRows = [self buildPanelLookRows];
    SpliceKitLiveCamPanelKeyingRows keyingRows = {0};
    [self buildPanelKeyingRows:&keyingRows];
    NSArray<NSView *> *extrasRows = [self buildPanelExtrasRows];
    [self buildPanelAdvancedControlsWithKeyingRows:&keyingRows];

    NSView *videoSection = [self sectionCardWithTitle:@"Video"
                                                 rows:videoRows
                                           titleColor:nil];
    NSView *audioSection = [self sectionCardWithTitle:@"Audio"
                                                 rows:audioRows
                                           titleColor:nil];
    NSView *lookSection = [self sectionCardWithTitle:@"Look"
                                                rows:lookRows
                                          titleColor:nil];
    NSView *extrasSection = [self sectionCardWithTitle:@"Extras"
                                                  rows:extrasRows
                                            titleColor:nil];
    self.advancedSectionCard = [self sectionCardWithTitle:@"Advanced"
                                                     rows:@[self.advancedContainer]
                                                titleColor:[NSColor secondaryLabelColor]];
    self.advancedSectionCard.hidden = !self.advancedVisible;
    [self.advancedContainer.widthAnchor constraintEqualToAnchor:self.advancedSectionCard.widthAnchor constant:-32.0].active = YES;

    cards->videoSection = videoSection;
    cards->audioSection = audioSection;
    cards->lookSection = lookSection;
    cards->extrasSection = extrasSection;
}

- (NSArray<NSView *> *)buildPanelVideoRows {
    NSArray<NSView *> *videoRows = @[
        [self labeledRowWithLabel:@"Camera" control:self.cameraPopup],
        [self labeledRowWithLabel:@"Resolution" control:self.resolutionPopup],
        [self labeledRowWithLabel:@"Frame Rate" control:self.frameRatePopup],
        [self labeledRowWithLabel:@"Quality" control:self.qualityPopup],
    ];
    return videoRows;
}

- (NSArray<NSView *> *)buildPanelAudioRows {
    NSArray<NSView *> *audioRows = @[
        [self labeledRowWithLabel:@"Microphone" control:self.microphonePopup],
        [self centeredViewRow:self.audioMeter],
    ];
    return audioRows;
}

- (NSArray<NSView *> *)buildPanelLookRows {
    NSArray<NSView *> *lookRows = @[
        [self labeledRowWithLabel:@"Category" control:self.lookCategoryPopup],
        [self labeledRowWithLabel:@"Preset" control:self.lookPresetPopup],
        [self centeredViewRow:self.lookDescriptionLabel],
        [self centeredViewRow:self.timestampOverlayCheckbox],
    ];
    return lookRows;
}

- (NSArray<NSView *> *)buildPanelExtrasRows {
    self.timelinePlacementRow = [self labeledRowWithLabel:@"Placement" control:self.timelinePlacementPopup];

    // Thin divider separating Background-group controls from Destination-
    // group controls inside the Extras card.
    NSBox *extrasDivider = [[NSBox alloc] initWithFrame:NSZeroRect];
    extrasDivider.boxType = NSBoxCustom;
    extrasDivider.borderWidth = 0;
    extrasDivider.fillColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.08];
    extrasDivider.translatesAutoresizingMaskIntoConstraints = NO;
    [extrasDivider.heightAnchor constraintEqualToConstant:1.0].active = YES;

    NSArray<NSView *> *extrasRows = @[
        [self labeledRowWithLabel:@"Background" control:self.backgroundModePopup],
        [self centeredViewRow:self.backgroundStatusLabel],
        [self centeredViewRow:self.openVideoEffectsButton],
        extrasDivider,
        [self labeledRowWithLabel:@"Record To" control:self.destinationControl],
        self.timelinePlacementRow,
        [self centeredViewRow:self.destinationHintLabel],
    ];
    return extrasRows;
}

- (void)buildPanelKeyingRows:(SpliceKitLiveCamPanelKeyingRows *)rows {
    // Green-screen-specific keying rows. These used to live inside the Extras
    // card, but that made Extras balloon to ~15 rows in green-screen mode
    // while Video/Audio/Look had 2–4 rows each, breaking the 4-card row's
    // uniform-grid look. Now they live at the bottom of the Advanced section
    // and their visibility is toggled by refreshBackgroundUI.
    self.backgroundColorRow = [self labeledRowWithLabel:@"Color" control:self.backgroundColorPopup];
    self.backgroundEdgeRow = [self sliderRowWithLabel:@"Edge Softness" slider:self.backgroundEdgeSlider];
    NSView *backgroundRefinementRow = [self sliderRowWithLabel:@"Refinement" slider:self.backgroundRefinementSlider];
    NSView *backgroundChokeRow = [self sliderRowWithLabel:@"Choke" slider:self.backgroundChokeSlider];
    NSView *backgroundSpillRow = [self sliderRowWithLabel:@"Spill" slider:self.backgroundSpillSlider];
    NSView *backgroundWrapRow = [self sliderRowWithLabel:@"Light Wrap" slider:self.backgroundWrapSlider];
    NSView *backgroundQualityRow = [self labeledRowWithLabel:@"Quality" control:self.backgroundQualityPopup];
    rows->backgroundRefinementRow = backgroundRefinementRow;
    rows->backgroundChokeRow = backgroundChokeRow;
    rows->backgroundSpillRow = backgroundSpillRow;
    rows->backgroundWrapRow = backgroundWrapRow;
    rows->backgroundQualityRow = backgroundQualityRow;
}

- (void)buildPanelAdvancedControlsWithKeyingRows:(const SpliceKitLiveCamPanelKeyingRows *)rows {
    NSView *backgroundRefinementRow = rows->backgroundRefinementRow;
    NSView *backgroundChokeRow = rows->backgroundChokeRow;
    NSView *backgroundSpillRow = rows->backgroundSpillRow;
    NSView *backgroundWrapRow = rows->backgroundWrapRow;
    NSView *backgroundQualityRow = rows->backgroundQualityRow;

    // --- Advanced section: sub-sections with uniform-width horizontal grids
    //
    // Instead of one tall vertical stack, Advanced is broken into logical
    // sub-sections (Metadata, Options, Image Adjustments, Keying), and the
    // sliders inside each sub-section are laid out in a 3-column horizontal
    // row where every column gets the same width via distribution=FillEqually.
    // That gives every slider the same on-screen width regardless of which
    // row it lives in.

    NSView *(^blankCell)(void) = ^NSView * {
        NSView *v = [[NSView alloc] initWithFrame:NSZeroRect];
        v.translatesAutoresizingMaskIntoConstraints = NO;
        return v;
    };

    NSStackView *(^rowOf)(NSArray<NSView *> *) = ^NSStackView *(NSArray<NSView *> *views) {
        NSStackView *row = [NSStackView stackViewWithViews:views];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.alignment = NSLayoutAttributeTop;
        row.spacing = 14.0;
        row.distribution = NSStackViewDistributionFillEqually;
        row.detachesHiddenViews = YES;
        return row;
    };

    NSTextField *(^subsectionHeader)(NSString *) = ^NSTextField *(NSString *text) {
        NSTextField *label = [NSTextField labelWithString:@""];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        NSString *upper = [(text ?: @"") uppercaseString];
        NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:upper];
        [attr addAttributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
            NSKernAttributeName: @(1.2),
        } range:NSMakeRange(0, attr.length)];
        label.attributedStringValue = attr;
        return label;
    };

    // Metadata: Clip Name | Event
    NSStackView *metadataRow = rowOf(@[
        [self labeledRowWithLabel:@"Clip Name" control:self.clipNameField],
        [self labeledRowWithLabel:@"Event" control:self.eventNameField],
    ]);

    // Options: Mirror preview | Mute audio
    NSStackView *optionsRow = rowOf(@[self.mirrorCheckbox, self.muteCheckbox]);

    // Image Adjustments — 3 columns × 3 rows (7 sliders + 2 blank cells).
    NSStackView *adjustRow1 = rowOf(@[
        [self sliderRowWithLabel:@"Intensity" slider:self.intensitySlider],
        [self sliderRowWithLabel:@"Exposure" slider:self.exposureSlider],
        [self sliderRowWithLabel:@"Contrast" slider:self.contrastSlider],
    ]);
    NSStackView *adjustRow2 = rowOf(@[
        [self sliderRowWithLabel:@"Saturation" slider:self.saturationSlider],
        [self sliderRowWithLabel:@"Warmth" slider:self.temperatureSlider],
        [self sliderRowWithLabel:@"Sharpness" slider:self.sharpnessSlider],
    ]);
    NSStackView *adjustRow3 = rowOf(@[
        [self sliderRowWithLabel:@"Glow" slider:self.glowSlider],
        blankCell(),
        blankCell(),
    ]);

    // Green Screen Keying sub-section. Whole group toggled by refreshBackgroundUI
    // via the enclosing NSStackView's hidden state.
    NSStackView *keyingRow1 = rowOf(@[
        self.backgroundColorRow,
        backgroundQualityRow,
        blankCell(),
    ]);
    NSStackView *keyingRow2 = rowOf(@[
        self.backgroundEdgeRow,
        backgroundRefinementRow,
        backgroundChokeRow,
    ]);
    NSStackView *keyingRow3 = rowOf(@[
        backgroundSpillRow,
        backgroundWrapRow,
        blankCell(),
    ]);

    NSStackView *keyingGroup = [NSStackView stackViewWithViews:@[
        subsectionHeader(@"Green Screen Keying"),
        keyingRow1, keyingRow2, keyingRow3,
    ]];
    keyingGroup.translatesAutoresizingMaskIntoConstraints = NO;
    keyingGroup.orientation = NSUserInterfaceLayoutOrientationVertical;
    keyingGroup.alignment = NSLayoutAttributeLeading;
    keyingGroup.spacing = 8.0;
    keyingGroup.detachesHiddenViews = YES;
    self.advancedKeyingGroup = keyingGroup;

    NSStackView *advancedLeftColumn = [NSStackView stackViewWithViews:@[
        subsectionHeader(@"Clip"),
        metadataRow,
        optionsRow,
        subsectionHeader(@"Image Adjustments"),
        adjustRow1,
        adjustRow2,
        adjustRow3,
    ]];
    advancedLeftColumn.translatesAutoresizingMaskIntoConstraints = NO;
    advancedLeftColumn.orientation = NSUserInterfaceLayoutOrientationVertical;
    advancedLeftColumn.spacing = 8.0;
    advancedLeftColumn.alignment = NSLayoutAttributeLeading;
    advancedLeftColumn.detachesHiddenViews = YES;

    NSStackView *advancedColumns = [NSStackView stackViewWithViews:@[
        advancedLeftColumn,
        keyingGroup,
    ]];
    advancedColumns.translatesAutoresizingMaskIntoConstraints = NO;
    advancedColumns.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    advancedColumns.spacing = 20.0;
    advancedColumns.alignment = NSLayoutAttributeTop;
    advancedColumns.distribution = NSStackViewDistributionFillEqually;
    advancedColumns.detachesHiddenViews = YES;
    self.advancedContainer = advancedColumns;

    self.advancedToggleButton = [NSButton buttonWithTitle:@"Show Advanced Controls"
                                                   target:self
                                                   action:@selector(toggleAdvancedControls:)];
    self.advancedToggleButton.bezelStyle = NSBezelStyleRounded;
    self.advancedToggleButton.controlSize = NSControlSizeSmall;
}

@end
