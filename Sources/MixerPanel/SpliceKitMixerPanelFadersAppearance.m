//
//  SpliceKitMixerPanelFadersAppearance.m
//  Updates the fader strips, status badges, and meters from mixer state.
//

#import "SpliceKitMixerPanelInternal.h"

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

static BOOL SKMixerSameObject(id a, id b) {
    return a == b || [a isEqual:b];
}

@implementation SpliceKitFaderView (Appearance)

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
