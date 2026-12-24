//
//  SpliceKitMixerPanel.m
//  Hosts the per-clip volume faders inside Final Cut Pro.
//

#import "SpliceKitMixerPanelInternal.h"

static const CGFloat kSpliceKitMixerFaderWidth = 92.0;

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
    [self finishFaderTracking];
    [self.panel orderOut:nil];
}

- (BOOL)isVisible {
    return self.panel && self.panel.isVisible;
}

- (void)windowWillClose:(NSNotification *)notification {
    [self stopPolling];
    [self finishFaderTracking];
}

- (void)finishFaderTracking {
    [self.masterFaderView finishTracking];
    for (SpliceKitFaderView *fv in self.faderViews) [fv finishTracking];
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

@end
