//
//  SpliceKitMixerPanelFaders.m
//  Draws the faders and meters, handles fader gestures, and receives meter updates.
//

#import "SpliceKitMixerPanelInternal.h"

#pragma mark - Meter Observer

// Stores live audio levels per role UID, updated by FCP's metering timer
// Non-static so it can be accessed from the mixer RPC handlers via extern
NSMutableDictionary *sMeterLevels = nil; // roleUID -> @(peakLinear)

static const char kMeterRoleUIDKey = 0; // associated object key

@interface SpliceKitMeterObserver : NSObject
@property (nonatomic, strong) NSString *roleUID;
@end

@implementation SpliceKitMeterObserver

// Called by FCP's FFContext _updateMeters: timer for each registered role.
// Signature: contextMeterUpdate:(uint)channels peakValues:(float*)peaks loudnessValues:(struct*)loudness
// We use NSMethodSignature override to ensure the runtime finds this method.
- (void)contextMeterUpdate:(NSUInteger)channels peakValues:(void *)peaks loudnessValues:(void *)loudness {
    if (!peaks) return;
    if (channels == 0) return;
    float *peakArray = (float *)peaks;
    float maxPeak = 0;
    for (NSUInteger i = 0; i < channels && i < 32; i++) {
        if (peakArray[i] > maxPeak) maxPeak = peakArray[i];
    }
    if (!sMeterLevels) sMeterLevels = [NSMutableDictionary dictionary];
    if (self.roleUID) {
        sMeterLevels[self.roleUID] = @(maxPeak);
    }
}

// Handle any unrecognized selectors gracefully to prevent crashes
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = [super methodSignatureForSelector:sel];
    if (!sig) {
        // Return a void signature for any unknown selector
        sig = [NSMethodSignature signatureWithObjCTypes:"v@:"];
    }
    return sig;
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    // Log the selector FCP is trying to call
    SpliceKit_log(@"[Mixer] MeterObserver forwarded: %@", NSStringFromSelector(invocation.selector));
}

@end

@implementation SpliceKitFaderState



@end

// dB <-> slider position (0..100) with perceptual curve.
// Clip faders reserve the top quarter for positive gain; the master spans -96..0 dB.
static double dbToSliderPos(double db, double minDB, double maxDB) {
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

NSColor *SKMixerColor(CGFloat r, CGFloat g, CGFloat b) {
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:1.0];
}

static NSColor *SKMixerColorFromHex(NSString *hex, NSColor *fallback) {
    if (![hex isKindOfClass:[NSString class]] || hex.length != 7 || ![hex hasPrefix:@"#"]) {
        return fallback;
    }

    unsigned int r = 0, g = 0, b = 0;
    if (sscanf(hex.UTF8String, "#%02x%02x%02x", &r, &g, &b) != 3) {
        return fallback;
    }

    return [NSColor colorWithSRGBRed:r / 255.0
                               green:g / 255.0
                                blue:b / 255.0
                               alpha:1.0];
}

typedef NS_ENUM(NSInteger, SKMixerRoleCategory) {
    SKMixerRoleCategoryInactive,
    SKMixerRoleCategoryMaster,
    SKMixerRoleCategoryDialogue,
    SKMixerRoleCategoryMusic,
    SKMixerRoleCategoryEffects,
    SKMixerRoleCategoryGeneric,
};

static SKMixerRoleCategory SKMixerRoleCategoryForState(SpliceKitFaderState *state) {
    if (!state.isActive) return SKMixerRoleCategoryInactive;
    if (state.isMaster) return SKMixerRoleCategoryMaster;

    NSString *lower = state.role.lowercaseString ?: @"";
    if ([lower containsString:@"dialogue"]) return SKMixerRoleCategoryDialogue;
    if ([lower containsString:@"music"]) return SKMixerRoleCategoryMusic;
    if ([lower containsString:@"effect"]) return SKMixerRoleCategoryEffects;
    return SKMixerRoleCategoryGeneric;
}

static NSColor *SKMixerAccentForState(SpliceKitFaderState *state) {
    if (state.isMaster) return SKMixerColor(0.98, 0.56, 0.26);

    SKMixerRoleCategory category = SKMixerRoleCategoryForState(state);
    NSColor *fallback = nil;
    switch (category) {
        case SKMixerRoleCategoryDialogue: fallback = SKMixerColor(0.94, 0.78, 0.38); break;
        case SKMixerRoleCategoryMusic: fallback = SKMixerColor(0.34, 0.86, 0.56); break;
        case SKMixerRoleCategoryEffects: fallback = SKMixerColor(0.77, 0.46, 0.96); break;
        case SKMixerRoleCategoryGeneric: fallback = SKMixerColor(0.42, 0.76, 0.98); break;
        default: fallback = [[NSColor whiteColor] colorWithAlphaComponent:0.30]; break;
    }
    return SKMixerColorFromHex(state.roleColorHex, fallback);
}

static NSArray<NSColor *> *SKMixerStripGradientColors(SpliceKitFaderState *state) {
    switch (SKMixerRoleCategoryForState(state)) {
        case SKMixerRoleCategoryDialogue:
            return @[
                SKMixerColor(0.34, 0.31, 0.18),
                SKMixerColor(0.22, 0.20, 0.13),
                SKMixerColor(0.14, 0.14, 0.15)
            ];
        case SKMixerRoleCategoryMusic:
            return @[
                SKMixerColor(0.10, 0.24, 0.18),
                SKMixerColor(0.11, 0.16, 0.16),
                SKMixerColor(0.12, 0.14, 0.15)
            ];
        case SKMixerRoleCategoryEffects:
            return @[
                SKMixerColor(0.23, 0.16, 0.28),
                SKMixerColor(0.16, 0.14, 0.20),
                SKMixerColor(0.12, 0.12, 0.15)
            ];
        case SKMixerRoleCategoryMaster:
            return @[
                SKMixerColor(0.33, 0.20, 0.11),
                SKMixerColor(0.22, 0.14, 0.09),
                SKMixerColor(0.14, 0.12, 0.12)
            ];
        case SKMixerRoleCategoryGeneric:
            return @[
                SKMixerColor(0.18, 0.20, 0.27),
                SKMixerColor(0.14, 0.15, 0.20),
                SKMixerColor(0.12, 0.12, 0.16)
            ];
        case SKMixerRoleCategoryInactive:
        default:
            return @[
                SKMixerColor(0.22, 0.22, 0.24),
                SKMixerColor(0.18, 0.18, 0.20),
                SKMixerColor(0.15, 0.15, 0.17)
            ];
    }
}

static NSArray<NSColor *> *SKMixerDisplayGradientColors(SpliceKitFaderState *state, NSColor *accent) {
    switch (SKMixerRoleCategoryForState(state)) {
        case SKMixerRoleCategoryDialogue:
            return @[SKMixerColor(0.35, 0.29, 0.12), SKMixerColor(0.17, 0.15, 0.10)];
        case SKMixerRoleCategoryMusic:
            return @[SKMixerColor(0.11, 0.38, 0.24), SKMixerColor(0.07, 0.18, 0.15)];
        case SKMixerRoleCategoryEffects:
            return @[SKMixerColor(0.31, 0.18, 0.39), SKMixerColor(0.16, 0.12, 0.25)];
        case SKMixerRoleCategoryMaster:
            return @[SKMixerColor(0.42, 0.24, 0.10), SKMixerColor(0.22, 0.13, 0.08)];
        case SKMixerRoleCategoryGeneric:
            return @[
                [accent colorWithAlphaComponent:0.36],
                [accent colorWithAlphaComponent:0.16]
            ];
        case SKMixerRoleCategoryInactive:
        default:
            return @[
                [[NSColor whiteColor] colorWithAlphaComponent:0.08],
                [[NSColor whiteColor] colorWithAlphaComponent:0.02]
            ];
    }
}

static NSString *SKMixerSymbolNameForState(SpliceKitFaderState *state) {
    switch (SKMixerRoleCategoryForState(state)) {
        case SKMixerRoleCategoryDialogue: return @"speaker.wave.2.fill";
        case SKMixerRoleCategoryMusic: return @"music.note";
        case SKMixerRoleCategoryEffects: return @"waveform";
        case SKMixerRoleCategoryMaster: return @"speaker.wave.3.fill";
        case SKMixerRoleCategoryGeneric: return @"slider.horizontal.3";
        case SKMixerRoleCategoryInactive:
        default: return @"slider.horizontal.3";
    }
}

static BOOL SKMixerShowsClipping(SpliceKitFaderState *state) {
    if (!state) return NO;
    return state.meterClipping || CFAbsoluteTimeGetCurrent() < state.clipLatchedUntil;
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
@end

@implementation SpliceKitInputSlider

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

static BOOL SKMixerSameObject(id a, id b) {
    return a == b || [a isEqual:b];
}

@implementation SpliceKitFaderView

{
    BOOL _tracking;

    NSAppearance *_renderedAppearance;
    NSString *_renderedRole;
    NSString *_renderedRoleColor;
    NSString *_renderedClipName;
    NSArray<NSString *> *_renderedEffectNames;
    NSInteger _renderedEffectCount;
    NSUInteger _renderedStyleFlags;
    NSColor *_renderedAccent;
    double _renderedVolumeDB;
    double _renderedMinDB;
    double _renderedMaxDB;
    BOOL _renderedDragging;
    BOOL _renderedClipping;
    BOOL _renderedSignal;
    NSUInteger _renderedLitSegments;
}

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

- (void)sliderChanged:(NSSlider *)sender {
    NSEvent *event = [NSApp currentEvent];
    BOOL starting = !_tracking;
    _tracking = YES;

    double db = sliderPosToDB(sender.doubleValue, _state.minDB, _state.maxDB);
    _state.volumeDB = db;
    _state.isDragging = YES;
    [self updateDBLabel];
    [self setNeedsLayout:YES];

    if (starting && self.onDragStart) self.onDragStart();
    if (self.onDragChange) self.onDragChange(db);

    // Detect mouse-up (end of drag)
    if (event.type == NSEventTypeLeftMouseUp) {
        _tracking = NO;
        _state.isDragging = NO;
        if (self.onDragEnd) self.onDragEnd();
    }
}

- (void)updateFromState {
    BOOL active = _state.isActive;
    BOOL hasSharedBus = ![_state.busKind isEqualToString:@"none"] && _state.busObjectCount > 0;
    NSUInteger styleFlags = active | (_state.isPlaying << 1) | (_state.isSoloed << 2)
        | (_state.isMuted << 3) | (_state.isMuteMixed << 4) | (_state.isSoloMuted << 5)
        | (_state.isAutomationArmed << 6) | (_state.isRecordingAutomation << 7) | (hasSharedBus << 8);
    NSAppearance *appearance = self.effectiveAppearance;
    BOOL styleChanged = !_renderedAccent || _renderedAppearance != appearance ||
        _renderedStyleFlags != styleFlags || _renderedEffectCount != _state.busEffectCount ||
        !SKMixerSameObject(_renderedRole, _state.role) ||
        !SKMixerSameObject(_renderedRoleColor, _state.roleColorHex) ||
        !SKMixerSameObject(_renderedClipName, _state.clipName) ||
        !SKMixerSameObject(_renderedEffectNames, _state.busEffectNames);
    if (styleChanged) {
        NSColor *accent = SKMixerAccentForState(_state);
        [self updateStripWithAccent:accent hasSharedBus:hasSharedBus];
        _renderedAccent = accent;
        _renderedAppearance = appearance;
        _renderedStyleFlags = styleFlags;
        _renderedRole = _state.role;
        _renderedRoleColor = _state.roleColorHex;
        _renderedClipName = _state.clipName;
        _renderedEffectNames = _state.busEffectNames;
        _renderedEffectCount = _state.busEffectCount;
    }

    BOOL needsLayout = styleChanged;
    BOOL dragging = _state.isDragging;
    double volumeDB = _state.volumeDB;
    double minDB = _state.minDB;
    double maxDB = _state.maxDB;
    if (styleChanged || _renderedDragging != dragging || _renderedVolumeDB != volumeDB ||
        _renderedMinDB != minDB || _renderedMaxDB != maxDB) {
        if (active && !dragging) {
            double position = dbToSliderPos(volumeDB, minDB, maxDB);
            if (_slider.doubleValue != position) {
                _slider.doubleValue = position;
                needsLayout = YES;
            }
        }
        [self updateDBLabel];
        _renderedDragging = dragging;
        _renderedVolumeDB = volumeDB;
        _renderedMinDB = minDB;
        _renderedMaxDB = maxDB;
    }

    BOOL clipping = SKMixerShowsClipping(_state);
    BOOL signal = clipping || _state.meterPeak > 0.04;
    if (styleChanged || _renderedClipping != clipping || _renderedSignal != signal) {
        [self updateStatusBadge:2 title:clipping ? @"CLIP" : @"SIG" on:signal
                          color:clipping ? [NSColor systemRedColor] : [NSColor systemTealColor]];
        needsLayout |= _renderedClipping != clipping;
    }
    [self updateMeterWithClipping:clipping styleChanged:styleChanged];
    _renderedClipping = clipping;
    _renderedSignal = signal;
    if (needsLayout) [self setNeedsLayout:YES];
}

- (void)updateStatusBadge:(NSUInteger)index title:(NSString *)title on:(BOOL)on color:(NSColor *)color {
    NSView *badge = _statusBadges[index];
    NSTextField *label = _statusBadgeLabels[index];
    label.stringValue = title;
    label.textColor = on ? [color colorWithAlphaComponent:0.98]
                         : [[NSColor whiteColor] colorWithAlphaComponent:(_state.isActive ? 0.58 : 0.24)];
    badge.layer.backgroundColor = [[NSColor whiteColor] colorWithAlphaComponent:(on ? 0.18 : 0.10)].CGColor;
    badge.layer.borderColor = [on ? [color colorWithAlphaComponent:0.90]
                                  : [[NSColor whiteColor] colorWithAlphaComponent:0.12] CGColor];
}

- (void)updateStripWithAccent:(NSColor *)accentColor hasSharedBus:(BOOL)hasSharedBus {
    BOOL active = _state.isActive;
    BOOL playing = _state.isPlaying;
    BOOL outputMuted = !_state.isMaster && (_state.isMuted || _state.isSoloMuted);
    BOOL signalEnabled = active && !outputMuted;
    _slider.enabled = active;
    NSColor *displayTextColor = active ? accentColor : [[NSColor whiteColor] colorWithAlphaComponent:0.24];
    NSColor *secondaryColor = active ? [accentColor colorWithAlphaComponent:0.88]
                                     : [[NSColor whiteColor] colorWithAlphaComponent:0.18];

    self.layer.borderColor = (_state.isRecordingAutomation
                              ? [[NSColor systemRedColor] colorWithAlphaComponent:0.95].CGColor
                              : [accentColor colorWithAlphaComponent:(signalEnabled ? (playing ? 0.28 : 0.14) : 0.10)].CGColor);
    self.layer.borderWidth = _state.isRecordingAutomation ? 1.2 : 1.0;
    self.stripGradientLayer.colors = ({
        NSMutableArray *colors = [NSMutableArray array];
        for (NSColor *color in SKMixerStripGradientColors(_state)) {
            [colors addObject:(__bridge id)color.CGColor];
        }
        colors;
    });

    self.displayGradientLayer.colors = ({
        NSMutableArray *colors = [NSMutableArray array];
        for (NSColor *color in SKMixerDisplayGradientColors(_state, accentColor)) {
            [colors addObject:(__bridge id)color.CGColor];
        }
        colors;
    });
    self.displayCard.layer.borderColor = [accentColor colorWithAlphaComponent:(active ? 0.32 : 0.12)].CGColor;
    self.displayCard.layer.borderWidth = 1.0;

    self.indexLabel.textColor = displayTextColor;

    NSString *title = nil;
    if (_state.isMaster) title = active ? @"Master" : @"Output";
    else if (active && _state.role.length > 0) title = _state.role;
    else title = @"Unused";
    _roleLabel.stringValue = title;
    _roleLabel.textColor = active ? secondaryColor : [[NSColor whiteColor] colorWithAlphaComponent:0.24];

    NSString *clipName = active ? (_state.clipName.length > 0 ? _state.clipName : (_state.isMaster ? @"Playback" : @"")) : @"";
    _nameLabel.stringValue = clipName;
    _nameLabel.textColor = [[NSColor whiteColor] colorWithAlphaComponent:0.72];
    _clipTagView.hidden = (clipName.length == 0);

    NSString *symbolName = SKMixerSymbolNameForState(_state);
    if (@available(macOS 11.0, *)) {
        _iconView.image = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:nil];
        _iconView.contentTintColor = [accentColor colorWithAlphaComponent:(active ? 0.92 : 0.28)];
    }

    [self updateStatusBadge:0 title:@"ON" on:active color:accentColor];
    [self updateStatusBadge:1 title:@"LIVE" on:playing color:[NSColor systemGreenColor]];

    void (^configureBadgeButton)(SpliceKitMouseOnlyButton *, NSString *, BOOL, BOOL, NSColor *) =
        ^(SpliceKitMouseOnlyButton *button, NSString *title, BOOL highlighted, BOOL enabled, NSColor *color) {
            NSDictionary *attrs = @{
                NSFontAttributeName: [NSFont systemFontOfSize:(title.length > 3 ? 8.5 : 10.0) weight:NSFontWeightSemibold],
                NSForegroundColorAttributeName: highlighted
                    ? [color colorWithAlphaComponent:0.98]
                    : [[NSColor whiteColor] colorWithAlphaComponent:(enabled ? 0.58 : 0.24)]
            };
            button.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:attrs];
            button.enabled = enabled;
            button.layer.backgroundColor = [[NSColor whiteColor] colorWithAlphaComponent:(highlighted ? 0.18 : 0.10)].CGColor;
            button.layer.borderColor = [highlighted
                ? [color colorWithAlphaComponent:0.90]
                : [[NSColor whiteColor] colorWithAlphaComponent:0.12] CGColor];
            button.alphaValue = (_state.isMaster || active) ? 1.0 : 0.72;
        };

    BOOL roleControlEnabled = !_state.isMaster && active;
    configureBadgeButton(self.muteBadgeButton,
                         _state.isMuteMixed ? @"MIX" : @"MUTE",
                         (_state.isMuted || _state.isMuteMixed),
                         roleControlEnabled,
                         [NSColor systemOrangeColor]);
    configureBadgeButton(self.soloBadgeButton,
                         @"SOLO",
                         _state.isSoloed,
                         roleControlEnabled,
                         [NSColor systemYellowColor]);
    configureBadgeButton(self.armBadgeButton,
                         _state.isMaster ? @"OUT" : @"ARM",
                         _state.isMaster ? active : (_state.isAutomationArmed || _state.isRecordingAutomation),
                         roleControlEnabled,
                         _state.isMaster ? [NSColor systemOrangeColor] : [NSColor systemRedColor]);

    NSString *effectTitle = nil;
    if (_state.busEffectCount <= 0) {
        effectTitle = @"FX";
    } else if (_state.busEffectNames.count == 1) {
        effectTitle = _state.busEffectNames.firstObject;
    } else {
        NSString *firstName = _state.busEffectNames.firstObject ?: @"FX";
        if (firstName.length > 6) firstName = [[firstName substringToIndex:6] stringByAppendingString:@"..."];
        effectTitle = [NSString stringWithFormat:@"%@ +%ld", firstName, (long)MAX(0, _state.busEffectCount - 1)];
    }
    configureBadgeButton(self.effectButton,
                         effectTitle,
                         _state.busEffectCount > 0,
                         roleControlEnabled && hasSharedBus,
                         [NSColor systemBlueColor]);
    if (hasSharedBus && _state.busEffectNames.count > 0) {
        self.effectButton.toolTip = [_state.busEffectNames componentsJoinedByString:@", "];
    } else {
        self.effectButton.toolTip = hasSharedBus
            ? @"Add an audio effect to this shared mixer bus"
            : @"This fader has no shared audio bus";
    }

    self.trackView.layer.backgroundColor = [SKMixerColor(0.10, 0.10, 0.12) colorWithAlphaComponent:(active ? 0.85 : 0.40)].CGColor;
    self.fillView.layer.backgroundColor = [accentColor colorWithAlphaComponent:(signalEnabled ? (playing ? 0.88 : 0.46) : (active ? 0.22 : 0.18))].CGColor;
    self.knobGradientLayer.colors = active
        ? @[
            (__bridge id)[NSColor colorWithSRGBRed:0.86 green:0.86 blue:0.90 alpha:1.0].CGColor,
            (__bridge id)[NSColor colorWithSRGBRed:0.72 green:0.72 blue:0.76 alpha:1.0].CGColor,
            (__bridge id)[NSColor colorWithSRGBRed:0.42 green:0.42 blue:0.46 alpha:1.0].CGColor
        ]
        : @[
            (__bridge id)[NSColor colorWithSRGBRed:0.54 green:0.54 blue:0.58 alpha:0.42].CGColor,
            (__bridge id)[NSColor colorWithSRGBRed:0.40 green:0.40 blue:0.44 alpha:0.36].CGColor,
            (__bridge id)[NSColor colorWithSRGBRed:0.25 green:0.25 blue:0.29 alpha:0.30].CGColor
        ];
    self.knobView.layer.borderWidth = 1.0;
    self.knobView.layer.borderColor = [[NSColor whiteColor] colorWithAlphaComponent:(active ? 0.4 : 0.12)].CGColor;
    self.knobAccentView.layer.backgroundColor = [accentColor colorWithAlphaComponent:(signalEnabled ? (playing ? 0.92 : 0.80) : 0.30)].CGColor;
    self.knobView.alphaValue = signalEnabled ? 1.0 : (active ? 0.68 : 0.55);
}

- (void)updateMeterWithClipping:(BOOL)clipping styleChanged:(BOOL)styleChanged {
    BOOL active = _state.isActive;
    BOOL muted = !_state.isMaster && (_state.isMuted || _state.isSoloMuted);
    BOOL clipped = active && clipping;
    double peak = active && !muted ? _state.meterPeak : 0.0;
    NSUInteger count = _meterSegments.count;
    NSUInteger lit = 0, high = count;
    while (lit < high) {
        NSUInteger mid = lit + (high - lit) / 2;
        if (peak >= (mid + 1) / 34.0) lit = mid + 1;
        else high = mid;
    }

    BOOL recolor = styleChanged || _renderedClipping != clipping;
    NSUInteger start = recolor ? 0 : MIN(lit, _renderedLitSegments);
    NSUInteger end = recolor ? count : MAX(lit, _renderedLitSegments);
    NSColor *offColor = nil, *clipColor = nil, *highColor = nil, *midColor = nil, *lowColor = nil;
    for (NSUInteger i = start; i < end; i++) {
        NSColor *color;
        double threshold = (i + 1) / 34.0;
        if (i >= lit) {
            color = offColor ?: (offColor = [[NSColor whiteColor] colorWithAlphaComponent:(active ? 0.08 : 0.04)]);
        } else if (clipped) {
            color = clipColor ?: (clipColor = SKMixerColor(0.96, 0.33, 0.29));
        } else if (threshold > 0.82) {
            color = highColor ?: (highColor = SKMixerColor(0.96, 0.45, 0.35));
        } else if (threshold > 0.58) {
            color = midColor ?: (midColor = SKMixerColor(0.98, 0.83, 0.38));
        } else {
            color = lowColor ?: (lowColor = [_renderedAccent colorWithAlphaComponent:(_state.isPlaying ? 0.88 : 0.42)]);
        }
        _meterSegments[i].layer.backgroundColor = color.CGColor;
    }
    _renderedLitSegments = lit;

    if (recolor) {
        _meterContainer.layer.borderColor = clipped
            ? [[NSColor systemRedColor] colorWithAlphaComponent:0.92].CGColor
            : [[NSColor whiteColor] colorWithAlphaComponent:0.08].CGColor;
        _knobView.layer.shadowColor = clipped
            ? [NSColor systemRedColor].CGColor
            : [[NSColor blackColor] colorWithAlphaComponent:0.55].CGColor;
    }
}

- (void)updateDBLabel {
    if (!_state.isActive) {
        _dbLabel.stringValue = @"--";
        _dbLabel.textColor = [[NSColor whiteColor] colorWithAlphaComponent:0.18];
        return;
    }
    if (_state.volumeDB <= _state.minDB) {
        _dbLabel.stringValue = @"-inf dB";
    } else {
        _dbLabel.stringValue = [NSString stringWithFormat:@"%.1f dB", _state.volumeDB];
    }
    NSColor *accent = SKMixerAccentForState(_state);
    BOOL outputMuted = !_state.isMaster && (_state.isMuted || _state.isSoloMuted);
    _dbLabel.textColor = _state.isActive
        ? [accent colorWithAlphaComponent:(outputMuted ? 0.44 : 0.88)]
        : [[NSColor whiteColor] colorWithAlphaComponent:0.18];
}

@end
