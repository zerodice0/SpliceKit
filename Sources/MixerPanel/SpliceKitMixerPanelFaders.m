//
//  SpliceKitMixerPanelFaders.m
//  Builds and lays out the fader controls and handles their gestures.
//

#import "SpliceKitMixerPanelInternal.h"

@implementation SpliceKitFaderState



@end

// dB <-> slider position (0..100) with perceptual curve.
// Clip faders reserve the top quarter for positive gain; the master spans -96..0 dB.
double dbToSliderPos(double db, double minDB, double maxDB) {
    if (db <= minDB) return 0;
    if (db >= maxDB) return 100;

    double positiveHeadroom = fmax(0.0, maxDB);
    if (positiveHeadroom > 0.0 && db >= 0.0) {
        return 75.0 + (db / positiveHeadroom) * 25.0;
    }

    double upperBound = (positiveHeadroom > 0.0) ? 0.0 : maxDB;
    double span = upperBound - minDB;
    if (span <= 0.0) return 0.0;

    double norm = (db - minDB) / span;
    double sliderTop = (positiveHeadroom > 0.0) ? 75.0 : 100.0;
    return sqrt(fmax(0.0, norm)) * sliderTop;
}

static double sliderPosToDB(double pos, double minDB, double maxDB) {
    if (pos <= 0) return minDB;
    if (pos >= 100) return maxDB;

    double positiveHeadroom = fmax(0.0, maxDB);
    if (positiveHeadroom > 0.0 && pos >= 75.0) {
        return ((pos - 75.0) / 25.0) * positiveHeadroom;
    }

    double sliderTop = (positiveHeadroom > 0.0) ? 75.0 : 100.0;
    double upperBound = (positiveHeadroom > 0.0) ? 0.0 : maxDB;
    double span = upperBound - minDB;
    if (span <= 0.0) return minDB;

    double norm = pos / sliderTop;
    return (norm * norm) * span + minDB;
}

@interface SpliceKitTransparentSliderCell : NSSliderCell
@end

@implementation SpliceKitTransparentSliderCell

- (void)drawBarInside:(NSRect)aRect flipped:(BOOL)flipped {
}

- (void)drawKnob:(NSRect)knobRect {
}

@end

@interface SpliceKitInputSlider : NSSlider
@property(nonatomic, readonly) BOOL trackingMouse;
@end

@implementation SpliceKitInputSlider

- (void)mouseDown:(NSEvent *)event {
    _trackingMouse = YES;
    @try {
        [super mouseDown:event];
    } @finally {
        _trackingMouse = NO;
        [(SpliceKitFaderView *)self.target finishTracking];
    }
}

- (BOOL)acceptsFirstResponder {
    return NO;
}

- (BOOL)becomeFirstResponder {
    return NO;
}

- (NSRect)focusRingMaskBounds {
    return NSZeroRect;
}

- (void)drawFocusRingMask {
}

@end

@implementation SpliceKitMouseOnlyButton

- (BOOL)acceptsFirstResponder {
    return NO;
}

- (BOOL)canBecomeKeyView {
    return NO;
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    return NO;
}

@end

@implementation SpliceKitFaderView

- (instancetype)initWithFrame:(NSRect)frame index:(NSInteger)idx {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 14.0;
        self.layer.borderWidth = 1.0;
        self.layer.masksToBounds = NO;
        if (@available(macOS 10.15, *)) {
            self.layer.cornerCurve = kCACornerCurveContinuous;
        }

        _stripGradientLayer = [CAGradientLayer layer];
        _stripGradientLayer.startPoint = CGPointMake(0.5, 1.0);
        _stripGradientLayer.endPoint = CGPointMake(0.5, 0.0);
        _stripGradientLayer.cornerRadius = 14.0;
        [self.layer insertSublayer:_stripGradientLayer atIndex:0];

        _state = [[SpliceKitFaderState alloc] init];
        _state.index = idx;
        _state.isMaster = (idx < 0);
        _state.minDB = -96.0;
        _state.maxDB = _state.isMaster ? 0.0 : 12.0;

        _displayCard = [[NSView alloc] initWithFrame:NSZeroRect];
        _displayCard.wantsLayer = YES;
        _displayCard.layer.cornerRadius = 8.0;
        _displayCard.layer.borderWidth = 1.0;
        if (@available(macOS 10.15, *)) {
            _displayCard.layer.cornerCurve = kCACornerCurveContinuous;
        }
        _displayGradientLayer = [CAGradientLayer layer];
        _displayGradientLayer.startPoint = CGPointMake(0.0, 1.0);
        _displayGradientLayer.endPoint = CGPointMake(1.0, 0.0);
        _displayGradientLayer.cornerRadius = 8.0;
        [_displayCard.layer insertSublayer:_displayGradientLayer atIndex:0];

        NSString *indexTitle = _state.isMaster ? @"M" : [NSString stringWithFormat:@"%ld", (long)idx + 1];
        _indexLabel = [self makeLabel:indexTitle size:28 bold:NO];
        _indexLabel.font = [NSFont systemFontOfSize:28 weight:NSFontWeightRegular];

        _dbLabel = [self makeLabel:@"--" size:10 bold:YES];
        _dbLabel.font = [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold];

        _slider = [[SpliceKitInputSlider alloc] initWithFrame:NSZeroRect];
        _slider.vertical = YES;
        _slider.cell = [[SpliceKitTransparentSliderCell alloc] init];
        _slider.minValue = 0;
        _slider.maxValue = 100;
        _slider.doubleValue = dbToSliderPos(0, _state.minDB, _state.maxDB);
        _slider.target = self;
        _slider.action = @selector(sliderChanged:);
        _slider.continuous = YES;
        _slider.focusRingType = NSFocusRingTypeNone;

        _trackView = [[NSView alloc] initWithFrame:NSZeroRect];
        _trackView.wantsLayer = YES;
        _trackView.layer.cornerRadius = 4.0;
        _trackView.layer.backgroundColor = [SKMixerColor(0.10, 0.10, 0.12) colorWithAlphaComponent:0.75].CGColor;

        _fillView = [[NSView alloc] initWithFrame:NSZeroRect];
        _fillView.wantsLayer = YES;
        _fillView.layer.cornerRadius = 2.0;

        _knobView = [[NSView alloc] initWithFrame:NSZeroRect];
        _knobView.wantsLayer = YES;
        _knobView.layer.cornerRadius = 10.0;
        _knobView.layer.shadowOpacity = 0.45;
        _knobView.layer.shadowRadius = 8.0;
        _knobView.layer.shadowOffset = CGSizeMake(0, 6);
        _knobGradientLayer = [CAGradientLayer layer];
        _knobGradientLayer.startPoint = CGPointMake(0.5, 1.0);
        _knobGradientLayer.endPoint = CGPointMake(0.5, 0.0);
        _knobGradientLayer.cornerRadius = 10.0;
        [_knobView.layer insertSublayer:_knobGradientLayer atIndex:0];

        _knobAccentView = [[NSView alloc] initWithFrame:NSZeroRect];
        _knobAccentView.wantsLayer = YES;
        _knobAccentView.layer.cornerRadius = 2.0;
        [_knobView addSubview:_knobAccentView];

        _meterContainer = [[NSView alloc] initWithFrame:NSZeroRect];
        _meterContainer.wantsLayer = YES;
        _meterContainer.layer.cornerRadius = 8.0;
        _meterContainer.layer.backgroundColor = [[NSColor blackColor] colorWithAlphaComponent:0.32].CGColor;
        _meterContainer.layer.borderWidth = 1.0;
        _meterContainer.layer.borderColor = [[NSColor whiteColor] colorWithAlphaComponent:0.08].CGColor;

        _meterSegments = [NSMutableArray array];
        for (NSInteger i = 0; i < 34; i++) {
            NSView *segment = [[NSView alloc] initWithFrame:NSZeroRect];
            segment.wantsLayer = YES;
            segment.layer.cornerRadius = 1.0;
            [_meterContainer addSubview:segment];
            [_meterSegments addObject:segment];
        }

        _statusBadges = [NSMutableArray array];
        _statusBadgeLabels = [NSMutableArray array];
        for (NSInteger i = 0; i < 3; i++) {
            NSView *badge = [[NSView alloc] initWithFrame:NSZeroRect];
            badge.wantsLayer = YES;
            badge.layer.cornerRadius = 8.0;
            badge.layer.borderWidth = 1.0;
            if (@available(macOS 10.15, *)) {
                badge.layer.cornerCurve = kCACornerCurveContinuous;
            }

            NSTextField *label = [self makeLabel:@"" size:10 bold:YES];
            label.font = [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold];
            [badge addSubview:label];
            [_statusBadges addObject:badge];
            [_statusBadgeLabels addObject:label];
            [self addSubview:badge];
        }

        _muteBadgeButton = [self makeBadgeButtonWithAction:@selector(toggleMuteBadge:)];
        _soloBadgeButton = [self makeBadgeButtonWithAction:@selector(toggleSoloBadge:)];
        _armBadgeButton = [self makeBadgeButtonWithAction:@selector(toggleArmBadge:)];
        _effectButton = [self makeBadgeButtonWithAction:@selector(showEffectsMenu:)];
        [self addSubview:_muteBadgeButton];
        [self addSubview:_soloBadgeButton];
        [self addSubview:_armBadgeButton];
        [self addSubview:_effectButton];

        _iconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _iconView.imageScaling = NSImageScaleProportionallyUpOrDown;

        _roleLabel = [self makeLabel:@"" size:11 bold:YES];
        _roleLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
        _roleLabel.maximumNumberOfLines = 2;
        _roleLabel.cell.wraps = YES;
        _roleLabel.cell.lineBreakMode = NSLineBreakByWordWrapping;

        _clipTagView = [[NSView alloc] initWithFrame:NSZeroRect];
        _clipTagView.wantsLayer = YES;
        _clipTagView.layer.cornerRadius = 7.0;
        _clipTagView.layer.backgroundColor = [[NSColor blackColor] colorWithAlphaComponent:0.38].CGColor;

        _nameLabel = [self makeLabel:@"--" size:8.5 bold:YES];
        _nameLabel.font = [NSFont systemFontOfSize:8.5 weight:NSFontWeightMedium];
        _nameLabel.maximumNumberOfLines = 2;
        _nameLabel.cell.wraps = YES;
        _nameLabel.cell.lineBreakMode = NSLineBreakByWordWrapping;

        [_displayCard addSubview:_indexLabel];
        [_displayCard addSubview:_dbLabel];
        [_clipTagView addSubview:_nameLabel];

        // Keep the transparent slider above the decorative layers so it owns hit-testing.
        for (NSView *view in @[_displayCard, _trackView, _fillView, _meterContainer, _knobView, _iconView, _roleLabel, _clipTagView, _slider]) {
            [self addSubview:view];
        }
    }
    return self;
}

- (NSTextField *)makeLabel:(NSString *)text size:(CGFloat)size bold:(BOOL)bold {
    NSTextField *label = [NSTextField labelWithString:text];
    label.font = bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
    label.alignment = NSTextAlignmentCenter;
    label.textColor = [NSColor labelColor];
    return label;
}

- (SpliceKitMouseOnlyButton *)makeBadgeButtonWithAction:(SEL)action {
    SpliceKitMouseOnlyButton *button = [[SpliceKitMouseOnlyButton alloc] initWithFrame:NSZeroRect];
    button.bordered = NO;
    button.focusRingType = NSFocusRingTypeNone;
    button.keyEquivalent = @"";
    button.wantsLayer = YES;
    button.layer.cornerRadius = 8.0;
    button.layer.borderWidth = 1.0;
    button.layer.masksToBounds = YES;
    if (@available(macOS 10.15, *)) {
        button.layer.cornerCurve = kCACornerCurveContinuous;
    }
    button.target = self;
    button.action = action;
    return button;
}

- (void)toggleMuteBadge:(id)sender {
    if (self.onToggleMute) self.onToggleMute();
}

- (void)toggleSoloBadge:(id)sender {
    if (self.onToggleSolo) self.onToggleSolo();
}

- (void)toggleArmBadge:(id)sender {
    if (self.onToggleArm) self.onToggleArm();
}

- (void)showEffectsMenu:(id)sender {
    if (self.onShowEffects) self.onShowEffects();
}

- (void)layout {
    [super layout];

    self.stripGradientLayer.frame = self.bounds;

    CGFloat width = NSWidth(self.bounds);
    CGFloat height = NSHeight(self.bounds);
    CGFloat horizontalInset = 4.0;
    CGFloat displayWidth = width - horizontalInset * 2.0;
    CGFloat displayHeight = 88.0;
    CGFloat badgeWidth = 34.0;
    CGFloat badgeHeight = 28.0;
    CGFloat badgeSpacing = 8.0;
    CGFloat bottomInset = 8.0;
    CGFloat bottomSectionHeight = 96.0;

    CGFloat displayX = floor((width - displayWidth) / 2.0);
    self.displayCard.frame = NSMakeRect(displayX, height - 4.0 - displayHeight, displayWidth, displayHeight);
    self.displayGradientLayer.frame = self.displayCard.bounds;

    self.indexLabel.frame = NSMakeRect(0, 38, NSWidth(self.displayCard.bounds), 28);
    self.dbLabel.frame = NSMakeRect(0, 15, NSWidth(self.displayCard.bounds), 15);

    CGFloat badgesTotalWidth = badgeWidth * 2.0 + badgeSpacing;
    CGFloat badgeOriginX = floor(NSMinX(self.displayCard.frame) + (NSWidth(self.displayCard.frame) - badgesTotalWidth) / 2.0);
    CGFloat firstBadgeRowY = NSMinY(self.displayCard.frame) - 14.0 - badgeHeight;
    CGFloat secondBadgeRowY = firstBadgeRowY - badgeSpacing - badgeHeight;
    CGFloat thirdBadgeRowY = secondBadgeRowY - badgeSpacing - badgeHeight;
    CGFloat effectButtonY = thirdBadgeRowY - badgeSpacing - badgeHeight;
    for (NSInteger idx = 0; idx < self.statusBadges.count; idx++) {
        NSInteger row = idx / 2;
        NSInteger col = idx % 2;
        NSView *badge = self.statusBadges[idx];
        badge.frame = NSMakeRect(badgeOriginX + col * (badgeWidth + badgeSpacing),
                                 (row == 0 ? firstBadgeRowY : secondBadgeRowY),
                                 badgeWidth,
                                 badgeHeight);
        NSTextField *badgeLabel = self.statusBadgeLabels[idx];
        [badgeLabel sizeToFit];
        NSRect labelFrame = badgeLabel.frame;
        labelFrame.origin.x = floor((badgeWidth - NSWidth(labelFrame)) / 2.0);
        labelFrame.origin.y = floor((badgeHeight - NSHeight(labelFrame)) / 2.0) - 1.0;
        badgeLabel.frame = labelFrame;
    }
    self.muteBadgeButton.frame = NSMakeRect(badgeOriginX + (badgeWidth + badgeSpacing),
                                            secondBadgeRowY,
                                            badgeWidth,
                                            badgeHeight);
    self.soloBadgeButton.frame = NSMakeRect(badgeOriginX,
                                            thirdBadgeRowY,
                                            badgeWidth,
                                            badgeHeight);
    self.armBadgeButton.frame = NSMakeRect(badgeOriginX + (badgeWidth + badgeSpacing),
                                           thirdBadgeRowY,
                                           badgeWidth,
                                           badgeHeight);
    self.effectButton.frame = NSMakeRect(NSMinX(self.displayCard.frame) + 8.0,
                                         effectButtonY,
                                         NSWidth(self.displayCard.frame) - 16.0,
                                         badgeHeight);

    CGFloat bottomSectionTop = bottomInset + bottomSectionHeight;
    CGFloat faderSectionY = bottomSectionTop + 12.0;
    CGFloat faderSectionHeight = MAX(200.0, effectButtonY - 18.0 - faderSectionY);
    CGFloat controlHeight = MIN(270.0, faderSectionHeight - 12.0);
    CGFloat controlY = faderSectionY + floor((faderSectionHeight - controlHeight) / 2.0);
    CGFloat meterWidth = 22.0;
    CGFloat faderWidth = 34.0;
    CGFloat faderGap = 10.0;
    CGFloat controlTotalWidth = faderWidth + faderGap + meterWidth;
    CGFloat controlX = floor((width - controlTotalWidth) / 2.0);

    self.slider.frame = NSMakeRect(controlX, controlY, faderWidth, controlHeight);
    self.trackView.frame = NSMakeRect(controlX + floor((faderWidth - 8.0) / 2.0), controlY + 10.0, 8.0, controlHeight - 20.0);
    self.meterContainer.frame = NSMakeRect(NSMaxX(self.slider.frame) + faderGap, controlY + 5.0, meterWidth, controlHeight - 10.0);

    CGFloat sliderPos = self.slider.doubleValue;
    CGFloat knobHeight = 44.0;
    CGFloat knobWidth = 34.0;
    CGFloat usableHeight = MAX(1.0, NSHeight(self.slider.frame) - knobHeight);
    CGFloat knobY = NSMinY(self.slider.frame) + (sliderPos / 100.0) * usableHeight;
    self.knobView.frame = NSMakeRect(controlX, knobY, knobWidth, knobHeight);
    self.knobGradientLayer.frame = self.knobView.bounds;
    self.knobAccentView.frame = NSMakeRect(floor((knobWidth - 24.0) / 2.0),
                                           floor((knobHeight - 4.0) / 2.0),
                                           24.0,
                                           4.0);

    CGFloat fillHeight = MAX(18.0, NSHeight(self.trackView.frame) * (sliderPos / 100.0));
    self.fillView.frame = NSMakeRect(NSMidX(self.trackView.frame) - 2.0,
                                     NSMinY(self.trackView.frame),
                                     4.0,
                                     fillHeight);

    CGFloat segmentHeight = 5.0;
    CGFloat segmentGap = 2.0;
    CGFloat segmentInsetX = 4.0;
    CGFloat segmentInsetY = 4.0;
    for (NSInteger idx = 0; idx < self.meterSegments.count; idx++) {
        NSView *segment = self.meterSegments[idx];
        CGFloat y = segmentInsetY + idx * (segmentHeight + segmentGap);
        segment.frame = NSMakeRect(segmentInsetX,
                                   y,
                                   NSWidth(self.meterContainer.bounds) - segmentInsetX * 2.0,
                                   segmentHeight);
    }

    self.iconView.frame = NSMakeRect(floor((width - 18.0) / 2.0), bottomInset + 62.0, 18.0, 18.0);
    self.roleLabel.frame = NSMakeRect(8.0, bottomInset + 28.0, width - 16.0, 30.0);
    self.clipTagView.frame = NSMakeRect(8.0, bottomInset, width - 16.0, 24.0);
    self.nameLabel.frame = NSInsetRect(self.clipTagView.bounds, 4.0, 3.0);
}

- (void)sliderChanged:(SpliceKitInputSlider *)sender {
    if (!_state.isActive || !self.window.isVisible) return;
    BOOL starting = !_tracking;
    _tracking = YES;

    double db = sliderPosToDB(sender.doubleValue, _state.minDB, _state.maxDB);
    _state.volumeDB = db;
    _state.isDragging = YES;
    [self updateDBLabel];
    [self setNeedsLayout:YES];

    @try {
        if (starting && self.onDragStart) self.onDragStart();
        if (self.onDragChange) self.onDragChange(db);
    } @catch (NSException *e) {
        SpliceKit_log(@"[Mixer] Fader change failed: %@", e.reason);
        [self finishTracking];
    } @finally {
        if (!sender.trackingMouse) [self finishTracking];
    }
}

- (void)finishTracking {
    if (!_tracking) return;
    _tracking = NO;
    @try {
        if (self.onDragEnd) self.onDragEnd();
    } @catch (NSException *e) {
        SpliceKit_log(@"[Mixer] Ending fader tracking failed: %@", e.reason);
    } @finally {
        _state.isDragging = NO;
    }
}

@end
