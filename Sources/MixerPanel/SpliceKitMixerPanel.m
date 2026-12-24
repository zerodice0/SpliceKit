//
//  SpliceKitMixerPanel.m
//  Hosts the per-clip volume faders inside FCP and polls the mixer state.
//

#import "SpliceKitMixerPanelInternal.h"

extern id SpliceKit_storeHandle(id obj);

extern double SpliceKit_channelValue(id channel);
extern BOOL SpliceKit_setChannelValue(id channel, double value);

// CMTime struct (matches FCP's internal layout)
typedef struct { long long value; int timescale; unsigned int flags; long long epoch; } SKMixer_CMTime;
typedef struct { SKMixer_CMTime start; SKMixer_CMTime duration; } SKMixer_CMTimeRange;

#if defined(__arm64__) || defined(__aarch64__)
  #define SK_STRET_MSG objc_msgSend
#else
  #define SK_STRET_MSG objc_msgSend_stret
#endif

static const CGFloat kSpliceKitMixerFaderWidth = 92.0;

static double SKMixerDisplayedPeakForUpdate(double currentPeak,
                                            double livePeak,
                                            BOOL transportPlaying,
                                            CFTimeInterval deltaTime) {
    if (!isfinite(livePeak)) livePeak = 0.0;
    if (livePeak < 0.0) livePeak = 0.0;
    if (livePeak > 1.0) livePeak = 1.0;

    if (transportPlaying) {
        return livePeak;
    }

    if (!isfinite(currentPeak) || currentPeak <= 0.0) {
        return 0.0;
    }

    if (!isfinite(deltaTime) || deltaTime <= 0.0 || deltaTime > 0.25) {
        deltaTime = 0.05;
    }

    double decayedPeak = currentPeak - (1.4 * deltaTime);
    if (decayedPeak < livePeak) decayedPeak = livePeak;
    if (decayedPeak < 0.001) return 0.0;
    return decayedPeak;
}

@implementation SpliceKitMixerPanel

+ (instancetype)sharedPanel {
    static SpliceKitMixerPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[SpliceKitMixerPanel alloc] init]; });
    return instance;
}

- (void)showPanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self showPanel]; });
        return;
    }
    [self setupPanelIfNeeded];
    [self.panel makeKeyAndOrderFront:nil];
    [self startPolling];
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self hidePanel]; });
        return;
    }
    [self stopPolling];
    [self.panel orderOut:nil];
}

- (BOOL)isVisible {
    return self.panel && self.panel.isVisible;
}

- (void)windowWillClose:(NSNotification *)notification {
    [self stopPolling];
}

#pragma mark - Panel Setup
- (void)setupPanelIfNeeded {
    if (self.panel) return;

    NSRect frame = NSMakeRect(160, 140, 1360, 760);
    NSUInteger styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                           NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;

    self.panel = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:styleMask
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"Audio Mixer";
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = YES;
    self.panel.hidesOnDeactivate = NO;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.minSize = NSMakeSize(1080, 700);
    self.panel.delegate = self;
    self.panel.releasedWhenClosed = NO;
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.panel.defaultButtonCell = nil;

    NSView *content = self.panel.contentView;
    content.wantsLayer = YES;
    content.layer.backgroundColor = [SKMixerColor(0.12, 0.12, 0.15) CGColor];
    CAGradientLayer *background = [CAGradientLayer layer];
    background.frame = content.bounds;
    background.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    background.colors = @[
        (__bridge id)SKMixerColor(0.22, 0.22, 0.24).CGColor,
        (__bridge id)SKMixerColor(0.16, 0.16, 0.18).CGColor
    ];
    background.startPoint = CGPointMake(0.5, 1.0);
    background.endPoint = CGPointMake(0.5, 0.0);
    [content.layer addSublayer:background];

    [self buildUI:content];
}

- (void)buildUI:(NSView *)content {
    NSStackView *mainStack = [[NSStackView alloc] init];
    mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    mainStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    mainStack.distribution = NSStackViewDistributionFill;
    mainStack.alignment = NSLayoutAttributeTop;
    mainStack.spacing = 6;
    [content addSubview:mainStack];

    self.masterFaderView = [[SpliceKitFaderView alloc] initWithFrame:NSMakeRect(0, 0, kSpliceKitMixerFaderWidth, 640) index:-1];
    __weak SpliceKitMixerPanel *weakSelf = self;
    self.masterFaderView.onDragStart = ^{
        [weakSelf beginMasterVolumeChange];
    };
    self.masterFaderView.onDragChange = ^(double db) {
        [weakSelf setMasterVolumeDB:db];
    };
    self.masterFaderView.onDragEnd = ^{
        [weakSelf endMasterVolumeChange];
    };
    [mainStack addArrangedSubview:self.masterFaderView];
    [[self.masterFaderView.widthAnchor constraintEqualToConstant:kSpliceKitMixerFaderWidth] setActive:YES];

    NSView *separator = [[NSView alloc] initWithFrame:NSZeroRect];
    separator.translatesAutoresizingMaskIntoConstraints = NO;
    separator.wantsLayer = YES;
    separator.layer.backgroundColor = [[NSColor whiteColor] colorWithAlphaComponent:0.08].CGColor;
    [mainStack addArrangedSubview:separator];
    [[separator.widthAnchor constraintEqualToConstant:1] setActive:YES];

    NSStackView *faderStack = [[NSStackView alloc] init];
    faderStack.translatesAutoresizingMaskIntoConstraints = NO;
    faderStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    faderStack.distribution = NSStackViewDistributionFillEqually;
    faderStack.spacing = 1;
    [mainStack addArrangedSubview:faderStack];

    // Create enough faders for stress fixtures with many independent audio roles.
    self.faderViews = [NSMutableArray array];
    for (NSInteger i = 0; i < kSpliceKitMixerMaxFaders; i++) {
        SpliceKitFaderView *fv = [[SpliceKitFaderView alloc]
            initWithFrame:NSMakeRect(0, 0, kSpliceKitMixerFaderWidth, 640) index:i];

        NSInteger idx = i;
        fv.onDragStart = ^{
            [weakSelf beginVolumeChange:idx];
        };
        fv.onDragChange = ^(double db) {
            [weakSelf setVolume:idx db:db];
        };
        fv.onDragEnd = ^{
            [weakSelf endVolumeChange:idx];
        };
        fv.onToggleArm = ^{
            [weakSelf toggleAutomationArmForFaderIndex:idx];
        };
        fv.onToggleSolo = ^{
            [weakSelf toggleSoloForFaderIndex:idx];
        };
        fv.onToggleMute = ^{
            [weakSelf toggleMuteForFaderIndex:idx];
        };
        fv.onShowEffects = ^{
            [weakSelf showAudioEffectsForFaderIndex:idx];
        };

        [faderStack addArrangedSubview:fv];
        [self.faderViews addObject:fv];
        [[fv.widthAnchor constraintEqualToConstant:kSpliceKitMixerFaderWidth] setActive:YES];
    }

    // Layout — faders fill the whole window
    [NSLayoutConstraint activateConstraints:@[
        [mainStack.topAnchor constraintEqualToAnchor:content.topAnchor constant:12],
        [mainStack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [mainStack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [mainStack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-12],
    ]];
}

#pragma mark - Polling
- (void)startPolling {
    [self stopPolling];
    self.isPolling = NO; // Reset re-entrancy guard
    self.pollTimer = [NSTimer timerWithTimeInterval:0.05
                                             target:self
                                           selector:@selector(pollTimerFired:)
                                           userInfo:nil
                                            repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.pollTimer forMode:NSRunLoopCommonModes];
}

- (void)stopPolling {
    self.isPolling = NO;
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)pollTimerFired:(NSTimer *)timer {
    if (!self.panel || !self.panel.isVisible) return;
    if (self.isPolling) return; // Guard against re-entrant calls
    self.isPolling = YES;
    @try {
        [self updateMixerState];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Mixer] Poll exception: %@ - %@", e.name, e.reason);
        [self clearAllFaders];
        self.isPolling = NO;
    }
}

- (void)updateMixerState {
    extern NSDictionary *SpliceKit_handleMixerGetState(NSDictionary *params);
    NSDictionary *result = SpliceKit_handleMixerGetState(@{});
    [self applyMixerState:result];
}

- (void)applyMixerState:(NSDictionary *)result {
    self.isPolling = NO; // Allow next poll
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();

    if (result[@"error"]) {
        self.transportPlaying = NO;
        self.meteringLive = NO;
        self.lastServerDebug = @{};
        [self clearAllFaders];
        return;
    }

    self.lastServerDebug = [result[@"debug"] isKindOfClass:[NSDictionary class]] ? result[@"debug"] : @{};
    self.transportPlaying = [result[@"isPlaying"] boolValue];
    self.meteringLive = [result[@"isMeteringLive"] boolValue];
    self.playheadSeconds = [result[@"playheadSeconds"] doubleValue];
    self.frameRate = [result[@"frameRate"] doubleValue];

    NSDictionary *masterInfo = [result[@"masterFader"] isKindOfClass:[NSDictionary class]] ? result[@"masterFader"] : nil;
    NSArray *faderData = result[@"faders"];

    BOOL masterDragging = self.masterFaderView.state.isDragging;
    if (masterInfo) {
        BOOL meterFlowing = self.transportPlaying || self.meteringLive;
        CFTimeInterval deltaTime = self.masterFaderView.state.lastMeterSampleTime > 0
            ? now - self.masterFaderView.state.lastMeterSampleTime
            : 0.05;
        double livePeak = [masterInfo[@"meterPeak"] doubleValue];
        self.masterFaderView.state.isActive = YES;
        self.masterFaderView.state.isAutomationArmed = NO;
        self.masterFaderView.state.isSoloed = NO;
        self.masterFaderView.state.isSoloMuted = NO;
        self.masterFaderView.state.isMuted = NO;
        self.masterFaderView.state.isMuteMixed = NO;
        self.masterFaderView.state.isPlaying = [masterInfo[@"playing"] boolValue];
        self.masterFaderView.state.clipName = masterInfo[@"name"] ?: @"Playback";
        self.masterFaderView.state.role = masterInfo[@"role"] ?: @"Master";
        self.masterFaderView.state.meterPeak =
            SKMixerDisplayedPeakForUpdate(self.masterFaderView.state.meterPeak, livePeak, meterFlowing, deltaTime);
        self.masterFaderView.state.meterLinear = [masterInfo[@"meterLinear"] doubleValue];
        self.masterFaderView.state.meterDB = [masterInfo[@"meterDB"] doubleValue];
        self.masterFaderView.state.lastMeterSampleTime = now;
        if (!meterFlowing) {
            self.masterFaderView.state.meterClipping = NO;
            self.masterFaderView.state.clipLatchedUntil = 0;
        } else if ([masterInfo[@"meterClipping"] boolValue]) {
            self.masterFaderView.state.meterClipping = YES;
            self.masterFaderView.state.clipLatchedUntil = now + 0.8;
        } else if (now >= self.masterFaderView.state.clipLatchedUntil) {
            self.masterFaderView.state.meterClipping = NO;
        }
        self.masterFaderView.state.minDB = [masterInfo[@"minDB"] doubleValue];
        self.masterFaderView.state.maxDB = [masterInfo[@"maxDB"] doubleValue];
        if (!masterDragging) {
            self.masterFaderView.state.volumeDB = [masterInfo[@"volumeDB"] doubleValue];
            self.masterFaderView.state.volumeLinear = [masterInfo[@"volumeLinear"] doubleValue];
        }
    } else {
        self.masterFaderView.state.isActive = NO;
        self.masterFaderView.state.isAutomationArmed = NO;
        self.masterFaderView.state.isSoloed = NO;
        self.masterFaderView.state.isSoloMuted = NO;
        self.masterFaderView.state.isMuted = NO;
        self.masterFaderView.state.isMuteMixed = NO;
        self.masterFaderView.state.isPlaying = NO;
        self.masterFaderView.state.clipName = nil;
        self.masterFaderView.state.role = @"Master";
        self.masterFaderView.state.meterPeak = 0;
        self.masterFaderView.state.meterLinear = 0;
        self.masterFaderView.state.meterDB = -INFINITY;
        self.masterFaderView.state.meterClipping = NO;
        self.masterFaderView.state.clipLatchedUntil = 0;
        self.masterFaderView.state.lastMeterSampleTime = 0;
        self.masterFaderView.state.minDB = -96.0;
        self.masterFaderView.state.maxDB = 0.0;
    }
    [self.masterFaderView updateFromState];

    for (NSInteger i = 0; i < (NSInteger)self.faderViews.count; i++) {
        SpliceKitFaderView *fv = self.faderViews[i];
        BOOL dragging = fv.state.isDragging;

        if (i < (NSInteger)faderData.count) {
            NSDictionary *info = faderData[i];
            BOOL meterFlowing = self.transportPlaying || self.meteringLive;
            CFTimeInterval deltaTime = fv.state.lastMeterSampleTime > 0 ? now - fv.state.lastMeterSampleTime : 0.05;
            double livePeak = [info[@"meterPeak"] doubleValue];
            fv.state.isActive = YES; // All role faders are always active
            fv.state.isSoloed = [info[@"soloed"] boolValue];
            fv.state.isSoloMuted = [info[@"soloMuted"] boolValue];
            fv.state.isMuted = [info[@"muted"] boolValue];
            fv.state.isMuteMixed = [info[@"muteMixed"] boolValue];
            fv.state.isPlaying = [info[@"playing"] boolValue]; // Playing = clip at playhead
            fv.state.clipName = info[@"name"] ?: @"";
            fv.state.lane = [info[@"lane"] integerValue];
            fv.state.clipHandle = info[@"clipHandle"];
            fv.state.volumeChannelHandle = info[@"volumeChannelHandle"];
            fv.state.audioEffectStackHandle = info[@"audioEffectStackHandle"];
            fv.state.effectStackHandle = info[@"effectStackHandle"];
            fv.state.busKind = info[@"busKind"];
            fv.state.busEffectStackHandle = info[@"busEffectStackHandle"];
            fv.state.busObjectCount = [info[@"busObjectCount"] integerValue];
            fv.state.busEffectCount = [info[@"busEffectCount"] integerValue];
            fv.state.busEffectNames = [info[@"busEffectNames"] isKindOfClass:[NSArray class]]
                ? info[@"busEffectNames"]
                : @[];
            fv.state.busEffects = [info[@"busEffects"] isKindOfClass:[NSArray class]]
                ? info[@"busEffects"]
                : @[];
            fv.state.role = info[@"role"];
            fv.state.roleColorHex = info[@"roleColor"];
            fv.state.meterDB = [info[@"meterDB"] doubleValue];
            fv.state.meterLinear = [info[@"meterLinear"] doubleValue];
            fv.state.meterPeak = SKMixerDisplayedPeakForUpdate(fv.state.meterPeak, livePeak, meterFlowing, deltaTime);
            fv.state.lastMeterSampleTime = now;
            if (!meterFlowing) {
                fv.state.meterClipping = NO;
                fv.state.clipLatchedUntil = 0;
            } else if ([info[@"meterClipping"] boolValue]) {
                fv.state.meterClipping = YES;
                fv.state.clipLatchedUntil = now + 0.8;
            } else if (now >= fv.state.clipLatchedUntil) {
                fv.state.meterClipping = NO;
            }
            if (!dragging) {
                fv.state.volumeDB = [info[@"volumeDB"] doubleValue];
                fv.state.volumeLinear = [info[@"volumeLinear"] doubleValue];
            }
        } else {
            fv.state.isActive = NO;
            fv.state.isAutomationArmed = NO;
            fv.state.isSoloed = NO;
            fv.state.isSoloMuted = NO;
            fv.state.isMuted = NO;
            fv.state.isMuteMixed = NO;
            fv.state.isPlaying = NO;
            fv.state.isRecordingAutomation = NO;
            fv.state.clipName = nil;
            fv.state.clipHandle = nil;
            fv.state.volumeChannelHandle = nil;
            fv.state.audioEffectStackHandle = nil;
            fv.state.effectStackHandle = nil;
            fv.state.busKind = nil;
            fv.state.busEffectStackHandle = nil;
            fv.state.busEffectNames = @[];
            fv.state.busEffects = @[];
            fv.state.busObjectCount = 0;
            fv.state.busEffectCount = 0;
            fv.state.role = nil;
            fv.state.meterDB = -INFINITY;
            fv.state.meterLinear = 0;
            fv.state.meterPeak = 0;
            fv.state.meterClipping = NO;
            fv.state.clipLatchedUntil = 0;
            fv.state.lastMeterSampleTime = 0;
        }
        [fv updateFromState];
    }

    [self recordAutomationSamplesIfNeeded];
}

- (void)clearAllFaders {
    self.masterFaderView.state.isActive = NO;
    self.masterFaderView.state.isAutomationArmed = NO;
    self.masterFaderView.state.isSoloed = NO;
    self.masterFaderView.state.isSoloMuted = NO;
    self.masterFaderView.state.isMuted = NO;
    self.masterFaderView.state.isMuteMixed = NO;
    self.masterFaderView.state.isPlaying = NO;
    self.masterFaderView.state.isDragging = NO;
    self.masterFaderView.state.clipName = nil;
    self.masterFaderView.state.role = @"Master";
    self.masterFaderView.state.meterPeak = 0;
    self.masterFaderView.state.meterLinear = 0;
    self.masterFaderView.state.meterDB = -INFINITY;
    self.masterFaderView.state.meterClipping = NO;
    self.masterFaderView.state.clipLatchedUntil = 0;
    self.masterFaderView.state.lastMeterSampleTime = 0;
    self.masterFaderView.state.minDB = -96.0;
    self.masterFaderView.state.maxDB = 0.0;
    [self.masterFaderView updateFromState];

    for (SpliceKitFaderView *fv in self.faderViews) {
        [self finishUndoTransactionsForFader:fv];
        fv.state.isActive = NO;
        fv.state.isAutomationArmed = NO;
        fv.state.isSoloed = NO;
        fv.state.isSoloMuted = NO;
        fv.state.isMuted = NO;
        fv.state.isMuteMixed = NO;
        fv.state.isPlaying = NO;
        fv.state.isRecordingAutomation = NO;
        fv.state.clipName = nil;
        fv.state.clipHandle = nil;
        fv.state.volumeChannelHandle = nil;
        fv.state.audioEffectStackHandle = nil;
        fv.state.effectStackHandle = nil;
        fv.state.busKind = nil;
        fv.state.busEffectStackHandle = nil;
        fv.state.busEffectNames = @[];
        fv.state.busEffects = @[];
        fv.state.busObjectCount = 0;
        fv.state.busEffectCount = 0;
        fv.state.meterDB = -INFINITY;
        fv.state.meterLinear = 0;
        fv.state.meterPeak = 0;
        fv.state.meterClipping = NO;
        fv.state.clipLatchedUntil = 0;
        fv.state.lastMeterSampleTime = 0;
        [fv updateFromState];
    }
}

#pragma mark - Debug
- (NSDictionary *)debugState {
    NSMutableArray *faderStates = [NSMutableArray array];
    for (SpliceKitFaderView *fv in self.faderViews) {
        [faderStates addObject:@{
            @"index": @(fv.state.index),
            @"active": @(fv.state.isActive),
            @"armed": @(fv.state.isAutomationArmed),
            @"soloed": @(fv.state.isSoloed),
            @"soloMuted": @(fv.state.isSoloMuted),
            @"muted": @(fv.state.isMuted),
            @"muteMixed": @(fv.state.isMuteMixed),
            @"playing": @(fv.state.isPlaying),
            @"dragging": @(fv.state.isDragging),
            @"recordingAutomation": @(fv.state.isRecordingAutomation),
            @"name": fv.state.clipName ?: @"",
            @"role": fv.state.role ?: @"",
            @"lane": @(fv.state.lane),
            @"volumeDB": @(fv.state.volumeDB),
            @"clipHandle": fv.state.clipHandle ?: @"",
            @"volHandle": fv.state.volumeChannelHandle ?: @"",
            @"sliderValue": @(fv.slider.doubleValue),
        }];
    }
    NSDictionary *masterState = self.masterFaderView ? @{
        @"active": @(self.masterFaderView.state.isActive),
        @"playing": @(self.masterFaderView.state.isPlaying),
        @"dragging": @(self.masterFaderView.state.isDragging),
        @"name": self.masterFaderView.state.clipName ?: @"",
        @"volumeDB": @(self.masterFaderView.state.volumeDB),
        @"sliderValue": @(self.masterFaderView.slider.doubleValue),
    } : @{};
    return @{
        @"panelVisible": @(self.panel.isVisible),
        @"isPolling": @(self.isPolling),
        @"timerValid": @(self.pollTimer.isValid),
        @"panelBuildStamp": [NSString stringWithFormat:@"%s %s", __DATE__, __TIME__],
        @"transportPlaying": @(self.transportPlaying),
        @"meteringLive": @(self.meteringLive),
        @"playheadSeconds": @(self.playheadSeconds),
        @"serverDebug": self.lastServerDebug ?: @{},
        @"master": masterState,
        @"faders": faderStates,
    };
}

@end
