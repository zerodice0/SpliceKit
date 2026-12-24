//
//  SpliceKitBRAWSettingsHudControls.mm
//  Defines the descriptors and lays out their controls in a programmatic grid
//  with one label, control, readout, and revert button per adjustment.
//

#import "SpliceKitBRAWSettingsHudInternal.h"

@implementation SpliceKitBRAWControlDescriptor
@end

NSArray<SpliceKitBRAWControlDescriptor *> *SpliceKitBRAWBuildDescriptors(void) {
    static NSArray<SpliceKitBRAWControlDescriptor *> *descriptors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *array = [NSMutableArray array];

        SpliceKitBRAWControlDescriptor *(^addSection)(NSString *) = ^(NSString *label) {
            SpliceKitBRAWControlDescriptor *d = [SpliceKitBRAWControlDescriptor new];
            d.kind = SpliceKitBRAWControlKindSection;
            d.label = label;
            [array addObject:d];
            return d;
        };

        SpliceKitBRAWControlDescriptor *(^addSlider)(NSString *, NSString *, double, double, double, NSString *) =
            ^(NSString *key, NSString *label, double minV, double maxV, double def, NSString *fmt) {
            SpliceKitBRAWControlDescriptor *d = [SpliceKitBRAWControlDescriptor new];
            d.key = key; d.label = label; d.kind = SpliceKitBRAWControlKindSlider;
            d.minValue = minV; d.maxValue = maxV; d.defaultValue = def;
            d.format = fmt;
            [array addObject:d];
            return d;
        };

        SpliceKitBRAWControlDescriptor *(^addPopupNumeric)(NSString *, NSString *, NSArray<NSNumber *> *, double) =
            ^(NSString *key, NSString *label, NSArray<NSNumber *> *values, double def) {
            SpliceKitBRAWControlDescriptor *d = [SpliceKitBRAWControlDescriptor new];
            d.key = key; d.label = label; d.kind = SpliceKitBRAWControlKindPopupNumeric;
            d.popupValues = values; d.defaultValue = def;
            [array addObject:d];
            return d;
        };

        SpliceKitBRAWControlDescriptor *(^addPopupString)(NSString *, NSString *, NSArray<NSString *> *, NSString *) =
            ^(NSString *key, NSString *label, NSArray<NSString *> *values, NSString *def) {
            SpliceKitBRAWControlDescriptor *d = [SpliceKitBRAWControlDescriptor new];
            d.key = key; d.label = label; d.kind = SpliceKitBRAWControlKindPopupString;
            d.popupStrings = values; d.defaultString = def;
            [array addObject:d];
            return d;
        };

        SpliceKitBRAWControlDescriptor *(^addCheckbox)(NSString *, NSString *, BOOL) =
            ^(NSString *key, NSString *label, BOOL def) {
            SpliceKitBRAWControlDescriptor *d = [SpliceKitBRAWControlDescriptor new];
            d.key = key; d.label = label; d.kind = SpliceKitBRAWControlKindCheckbox;
            d.defaultValue = def ? 1.0 : 0.0;
            [array addObject:d];
            return d;
        };

        // ─────────── Color Science ───────────
        addSection(@"Color Science");
        // Gamma options the BRAW SDK accepts (Generation 5 default for new
        // cameras; older clips may originate as Gen 4). Picking "…Custom"
        // unlocks the per-channel tone-curve sliders below.
        addPopupString(SpliceKitBRAWKeyGamma, @"Gamma",
            @[@"Blackmagic Design Film",
              @"Blackmagic Design Extended Video",
              @"Blackmagic Design Video",
              @"Blackmagic Design Custom"],
            @"Blackmagic Design Film");
        addPopupString(SpliceKitBRAWKeyGamut, @"Gamut",
            @[@"Blackmagic Design",
              @"Rec.709",
              @"Rec.2020"],
            @"Blackmagic Design");
        // Color Science Gen — most clips lock this to whatever the camera shot,
        // but exposing it lets users force-upgrade older clips to Gen 5 math.
        addPopupNumeric(SpliceKitBRAWKeyColorScienceGen, @"Color Science Gen",
            @[@1, @4, @5], 5);
        addCheckbox(SpliceKitBRAWKeyGamutCompression, @"Gamut Compression", NO);

        // ─────────── Frame ───────────
        addSection(@"Frame");
        addPopupNumeric(SpliceKitBRAWKeyISO, @"ISO",
            @[@100, @200, @400, @800, @1600, @3200, @6400, @12800], 800);
        addSlider(SpliceKitBRAWKeyKelvin,     @"Color Temperature", 2500, 10000, 5600, @"%.0f K");
        addSlider(SpliceKitBRAWKeyTint,       @"Tint",              -50,  50,    0,    @"%.0f");
        addSlider(SpliceKitBRAWKeyExposure,   @"Exposure",          -5.0, 5.0,   0.0,  @"%.2f stops");
        addSlider(SpliceKitBRAWKeyAnalogGain, @"Analog Gain",       -5.0, 5.0,   0.0,  @"%.2f");

        // ─────────── Tone Curve ───────────
        addSection(@"Tone Curve");
        addSlider(SpliceKitBRAWKeySaturation,      @"Saturation",        0.0,  2.0,   1.0,  @"%.2f");
        addSlider(SpliceKitBRAWKeyContrast,        @"Contrast",          0.0,  2.0,   1.0,  @"%.2f");
        addSlider(SpliceKitBRAWKeyMidpoint,        @"Midpoint",          0.0,  1.0,   0.38, @"%.2f");
        addSlider(SpliceKitBRAWKeyHighlights,      @"Highlights",       -1.0,  1.0,   0.0,  @"%.2f");
        addSlider(SpliceKitBRAWKeyShadows,         @"Shadows",          -1.0,  1.0,   0.0,  @"%.2f");
        addSlider(SpliceKitBRAWKeyBlackLevel,      @"Black Level",       0.0,  1.0,   0.0,  @"%.2f");
        addSlider(SpliceKitBRAWKeyWhiteLevel,      @"White Level",       0.0,  1.0,   1.0,  @"%.2f");
        addCheckbox(SpliceKitBRAWKeyVideoBlackLevel, @"Video Black Level", NO);

        // ─────────── Color Adjustments ───────────
        addSection(@"Color Adjustments");
        addCheckbox(SpliceKitBRAWKeyHighlightRecovery, @"Highlight Recovery", NO);
        addSlider(SpliceKitBRAWKeyAnalogGainClip,      @"Clip Gain",         -5.0, 5.0, 0.0, @"%.2f");

        // ─────────── Post 3D LUT ───────────
        addSection(@"Post 3D LUT");
        addPopupString(SpliceKitBRAWKeyPost3DLUTMode, @"3D LUT Mode",
            @[@"None",
              @"Embedded",
              @"Sidecar"],
            @"None");

        descriptors = [array copy];
    });
    return descriptors;
}

@implementation SpliceKitBRAWSettingsHud (Controls)

#pragma mark Panel construction
- (void)ensurePanel {
    if (_panel) return;

    // Match the ProRes RAW Settings panel: titled utility window (NOT HUD),
    // centered title bar with close button on the left, clip name + subtitle
    // centered below, then an inset rounded NSBox containing the controls.
    NSRect frame = NSMakeRect(0, 0, 540, 760);
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
                                                styleMask:(NSWindowStyleMaskTitled |
                                                           NSWindowStyleMaskClosable |
                                                           NSWindowStyleMaskUtilityWindow)
                                                  backing:NSBackingStoreBuffered
                                                    defer:YES];
    panel.title = @"BRAW Settings";
    panel.floatingPanel = YES;
    panel.becomesKeyOnlyIfNeeded = YES;
    panel.hidesOnDeactivate = NO;
    panel.delegate = self;
    // Lock to dark appearance — the panel uses dark grouped container colors
    // that don't re-tint correctly when the system is in light mode.
    panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.panel = panel;

    NSView *content = [[NSView alloc] initWithFrame:frame];
    content.wantsLayer = YES;
    panel.contentView = content;

    // Centered clip name (large, primary).
    NSTextField *itemLabel = [NSTextField labelWithString:@"No BRAW clip selected"];
    itemLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    itemLabel.textColor = [NSColor labelColor];
    itemLabel.alignment = NSTextAlignmentCenter;
    itemLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    itemLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:itemLabel];
    self.itemLabel = itemLabel;

    // Subtitle: matches "Modifications will affect all clips that reference this media."
    NSTextField *subtitle = [NSTextField labelWithString:
        @"Modifications will affect all clips that reference this media."];
    subtitle.font = [NSFont systemFontOfSize:11];
    subtitle.textColor = [NSColor secondaryLabelColor];
    subtitle.alignment = NSTextAlignmentCenter;
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:subtitle];
    self.subtitleLabel = subtitle;

    // Inset rounded form panel (the dark grouped container).
    NSBox *formBox = [[NSBox alloc] initWithFrame:NSZeroRect];
    formBox.boxType = NSBoxCustom;
    formBox.borderType = NSLineBorder;
    formBox.borderColor = [NSColor separatorColor];
    formBox.borderWidth = 0.5;
    formBox.cornerRadius = 6.0;
    formBox.fillColor = [NSColor.controlBackgroundColor colorWithAlphaComponent:0.5];
    formBox.titlePosition = NSNoTitle;
    formBox.contentViewMargins = NSMakeSize(0, 0);
    formBox.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:formBox];
    self.formBox = formBox;

    // Grid lives inside the form box.
    NSGridView *grid = [[NSGridView alloc] initWithFrame:NSZeroRect];
    grid.translatesAutoresizingMaskIntoConstraints = NO;
    grid.rowAlignment = NSGridRowAlignmentFirstBaseline;
    grid.columnSpacing = 10.0;
    grid.rowSpacing = 7.0;
    [formBox.contentView addSubview:grid];
    self.grid = grid;

    [NSLayoutConstraint activateConstraints:@[
        [itemLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [itemLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [itemLabel.topAnchor constraintEqualToAnchor:content.topAnchor constant:14],

        [subtitle.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [subtitle.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [subtitle.topAnchor constraintEqualToAnchor:itemLabel.bottomAnchor constant:6],

        [formBox.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14],
        [formBox.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-14],
        [formBox.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:14],
        [formBox.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-14],

        [grid.topAnchor constraintEqualToAnchor:formBox.contentView.topAnchor constant:14],
        [grid.leadingAnchor constraintEqualToAnchor:formBox.contentView.leadingAnchor constant:14],
        [grid.trailingAnchor constraintEqualToAnchor:formBox.contentView.trailingAnchor constant:14],
        [grid.bottomAnchor constraintLessThanOrEqualToAnchor:formBox.contentView.bottomAnchor constant:-14],
    ]];
}

- (void)rebuildControls {
    // ORDER MATTERS — remove the grid's rows FIRST, sweep stray subviews
    // SECOND. See crash 2026-04-17 16:20 — removeRowAtIndex: asserts if the
    // tracked views aren't in the grid's subviews list anymore. The
    // follow-up subview sweep is still required because removeRowAtIndex:
    // only detaches the row from the layout (causes the stacked-sliders
    // bug otherwise).
    while (_grid.numberOfRows > 0) {
        [_grid removeRowAtIndex:0];
    }
    for (NSView *sub in [_grid.subviews copy]) {
        [sub removeFromSuperview];
    }
    [_controlByKey removeAllObjects];
    [_readoutByKey removeAllObjects];
    [_revertButtonByKey removeAllObjects];

    self.itemLabel.stringValue = _currentPath.length > 0
        ? _currentPath.lastPathComponent
        : @"No BRAW clip selected";

    NSArray<SpliceKitBRAWControlDescriptor *> *descriptors = SpliceKitBRAWBuildDescriptors();
    for (SpliceKitBRAWControlDescriptor *d in descriptors) {
        // Section headers — small spacer rows with optional bold label.
        if (d.kind == SpliceKitBRAWControlKindSection) {
            NSTextField *spacer = [NSTextField labelWithString:@""];
            spacer.translatesAutoresizingMaskIntoConstraints = NO;
            [spacer.heightAnchor constraintEqualToConstant:4].active = YES;
            [_grid addRowWithViews:@[ spacer, [[NSView alloc] init], [[NSView alloc] init], [[NSView alloc] init] ]];
            continue;
        }

        // Right-aligned label with trailing colon — matches Inspector style.
        NSString *labelText = [NSString stringWithFormat:@"%@:", d.label];
        NSTextField *label = [NSTextField labelWithString:labelText];
        label.font = [NSFont systemFontOfSize:12];
        label.textColor = [NSColor labelColor];
        label.alignment = NSTextAlignmentRight;

        NSView *control = [self newControlForDescriptor:d];
        NSTextField *readout = [NSTextField labelWithString:@""];
        readout.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
        readout.textColor = [NSColor secondaryLabelColor];
        readout.alignment = NSTextAlignmentRight;

        // SF Symbol revert button — matches the curved-arrow icon ProRes RAW
        // shows at the right edge of every row.
        //
        // Critical: bordered=NO + buttonType=MomentaryChange + NO bezelStyle.
        // Setting bezelStyle (especially Inline) gives the button an accent-
        // tinted pill bezel instead of a flat icon — that was the source of
        // the purple double-chevron look in the 2026-04-17 16:37 screenshot.
        NSButton *revert = [[NSButton alloc] initWithFrame:NSZeroRect];
        revert.image = [self revertSymbolImage];
        revert.imagePosition = NSImageOnly;
        revert.bordered = NO;
        [revert setButtonType:NSButtonTypeMomentaryChange];
        revert.target = self;
        revert.action = @selector(revertFieldPressed:);
        revert.identifier = d.key;
        revert.toolTip = @"Reset to default";
        revert.contentTintColor = [NSColor tertiaryLabelColor];
        revert.translatesAutoresizingMaskIntoConstraints = NO;
        // 36×24 frame — the curve overshoot on the SF Symbol's right side
        // needs ~4-6pt of extra horizontal padding beyond the nominal glyph
        // box, otherwise it clips against the form-box border (screenshots
        // 2026-04-17 16:39 + 16:42 both showed the right tail clipped at
        // smaller widths).
        [revert.widthAnchor constraintEqualToConstant:36].active = YES;
        [revert.heightAnchor constraintEqualToConstant:24].active = YES;

        [_grid addRowWithViews:@[ label, control, readout, revert ]];
        if (d.key.length > 0) {
            _controlByKey[d.key] = control;
            _readoutByKey[d.key] = readout;
            _revertButtonByKey[d.key] = revert;
        }
    }
    // Column widths — matches ProRes RAW Settings: wide-enough labels,
    // generous slider column, monospaced readout, fixed icon button.
    [_grid columnAtIndex:0].width = 160.0;
    [_grid columnAtIndex:1].width = 220.0;
    [_grid columnAtIndex:2].width = 60.0;
    [_grid columnAtIndex:3].width = 44.0;
}

- (NSImage *)revertSymbolImage {
    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"arrow.uturn.backward"
                                accessibilityDescription:@"Reset"];
        if (img) {
            // 13pt regular medium-scale matches the visible size of ProRes
            // RAW's revert glyph. Smaller scales clip the curved tail in
            // a 22-pt frame; medium uses the full glyph extent.
            NSImageSymbolConfiguration *cfg =
                [NSImageSymbolConfiguration configurationWithPointSize:13
                                                                weight:NSFontWeightRegular
                                                                 scale:NSImageSymbolScaleMedium];
            img = [img imageWithSymbolConfiguration:cfg] ?: img;
            // -setTemplate: instead of `.template` because the latter collides
            // with the C++ `template` keyword in this .mm file.
            [img setTemplate:YES];
            return img;
        }
    }
    // Fallback for pre-Big Sur (unreachable in our deployment but kept for
    // completeness): an unstyled label-as-image. Not pretty.
    return [NSImage imageNamed:NSImageNameRefreshTemplate];
}

- (NSView *)newControlForDescriptor:(SpliceKitBRAWControlDescriptor *)d {
    switch (d.kind) {
        case SpliceKitBRAWControlKindSlider: {
            NSSlider *slider = [NSSlider sliderWithValue:d.defaultValue
                                               minValue:d.minValue
                                               maxValue:d.maxValue
                                                 target:self
                                                 action:@selector(sliderChanged:)];
            slider.continuous = YES;
            slider.identifier = d.key;
            // Tick marks below the bar match ProRes RAW Settings exactly.
            slider.numberOfTickMarks = 5;
            slider.tickMarkPosition = NSTickMarkPositionBelow;
            slider.allowsTickMarkValuesOnly = NO;
            [slider setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                             forOrientation:NSLayoutConstraintOrientationHorizontal];
            return slider;
        }
        case SpliceKitBRAWControlKindPopupNumeric: {
            NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            popup.target = self;
            popup.action = @selector(popupChanged:);
            popup.identifier = d.key;
            for (NSNumber *value in d.popupValues) {
                NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:value.stringValue
                                                              action:nil
                                                       keyEquivalent:@""];
                item.representedObject = value;
                [popup.menu addItem:item];
            }
            return popup;
        }
        case SpliceKitBRAWControlKindPopupString: {
            NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            popup.target = self;
            popup.action = @selector(popupChanged:);
            popup.identifier = d.key;
            for (NSString *value in d.popupStrings) {
                // Keep the pull-down title compact — strip the "Blackmagic Design"
                // prefix the SDK uses for its built-in gamma/gamut names.
                NSString *displayTitle = value;
                if ([value hasPrefix:@"Blackmagic Design "]) {
                    displayTitle = [value substringFromIndex:[@"Blackmagic Design " length]];
                    if (displayTitle.length == 0) displayTitle = @"Default";
                }
                NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:displayTitle
                                                              action:nil
                                                       keyEquivalent:@""];
                item.representedObject = value;
                [popup.menu addItem:item];
            }
            return popup;
        }
        case SpliceKitBRAWControlKindCheckbox: {
            NSButton *checkbox = [NSButton checkboxWithTitle:@""
                                                      target:self
                                                      action:@selector(checkboxChanged:)];
            checkbox.identifier = d.key;
            return checkbox;
        }
        case SpliceKitBRAWControlKindSection:
            return [[NSView alloc] init];
    }
    return [[NSView alloc] init];
}

@end
