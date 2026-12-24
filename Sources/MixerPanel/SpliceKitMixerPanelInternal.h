//
//  SpliceKitMixerPanelInternal.h
//  Private interfaces and shared state for the mixer panel and its faders.
//

#ifndef SpliceKitMixerPanelInternal_h
#define SpliceKitMixerPanelInternal_h

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <float.h>
#import <math.h>
#import "SpliceKit.h"
#import "SpliceKitTimelineEdit.h"

// Forward declarations from Sources/Server
extern id SpliceKit_getActiveTimelineModule(void);

extern id SpliceKit_getMasterAudioDest(void);

extern id SpliceKit_resolveHandle(NSString *handle);

extern BOOL SpliceKit_mixerSetStaticChannelValue(id channel, double value);

extern BOOL SpliceKit_mixerAppendAutomationSample(id channel, double linear, NSMutableData *samples);

extern BOOL SpliceKit_mixerWriteAutomationSamples(id channel, NSData *samples);

extern id SpliceKit_mixerVolumeClipForChannel(id channel, id sequence);

extern BOOL SpliceKit_mixerTransportIsPlaying(id timeline);
extern const NSTimeInterval SpliceKit_mixerLiveVolumeInterval;

extern NSDictionary *SpliceKit_handleEffectsListAvailable(NSDictionary *params);

extern NSDictionary *SpliceKit_handleMixerApplyBusEffect(NSDictionary *params);

extern NSDictionary *SpliceKit_handleMixerOpenBusEffect(NSDictionary *params);

extern NSDictionary *SpliceKit_handleMixerSetBusEffectEnabled(NSDictionary *params);

extern NSDictionary *SpliceKit_handleMixerRemoveBusEffect(NSDictionary *params);

static const NSInteger kSpliceKitMixerMaxFaders = 12;

#pragma mark - Fader State
@interface SpliceKitFaderState : NSObject
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, strong) NSString *clipHandle;
@property (nonatomic, strong) NSString *volumeChannelHandle;
@property (nonatomic, strong) NSString *busKind;
@property (nonatomic, strong) NSString *busEffectStackHandle;
@property (nonatomic, strong) NSArray<NSString *> *busEffectNames;
@property (nonatomic, strong) NSArray<NSDictionary *> *busEffects;
@property (nonatomic, assign) NSInteger busObjectCount;
@property (nonatomic, assign) NSInteger busEffectCount;
@property (nonatomic, strong) NSString *clipName;
@property (nonatomic, assign) NSInteger lane;
@property (nonatomic, assign) double volumeDB;
@property (nonatomic, assign) double volumeLinear;
@property (nonatomic, strong) NSString *role;
@property (nonatomic, strong) NSString *roleColorHex; // "#RRGGBB" from FCP
@property (nonatomic, assign) double meterDB; // real-time audio level (dB)
@property (nonatomic, assign) double meterLinear; // real-time audio level (0..1)
@property (nonatomic, assign) double meterPeak; // displayed peak ratio from FCP meters (0..1)
@property (nonatomic, assign) BOOL meterClipping; // true when the live meter hits clip/peak
@property (nonatomic, assign) CFTimeInterval clipLatchedUntil; // keep clip state visible briefly
@property (nonatomic, assign) CFTimeInterval lastMeterSampleTime;
@property (nonatomic, assign) BOOL isAutomationArmed;
@property (nonatomic, assign) BOOL isSoloed;
@property (nonatomic, assign) BOOL isSoloMuted;
@property (nonatomic, assign) BOOL isMuted;
@property (nonatomic, assign) BOOL isMuteMixed;
@property (nonatomic, assign) BOOL isActive;
@property (nonatomic, assign) BOOL isPlaying; // clip with this role is at playhead
@property (nonatomic, assign) BOOL isMaster;
@property (nonatomic, assign) BOOL isDragging;
@property (nonatomic, assign) BOOL isRecordingAutomation;
@property (nonatomic, assign) BOOL didRecordAutomationInDrag;
@property (nonatomic, strong) NSMapTable<id, NSMutableData *> *automationSamples;
@property (nonatomic, weak) id lastAutomationChannel;
@property (nonatomic, assign) double lastAutomationPlayheadSeconds;
@property (nonatomic, strong) id pendingVolumeChannel;
@property (nonatomic, assign) double pendingVolumeLinear;
@property (nonatomic, weak) id lastCommittedVolumeChannel;
@property (nonatomic, assign) double lastCommittedVolumeLinear;
@property (nonatomic, assign) NSTimeInterval lastVolumeCommit;
@property (nonatomic, assign) double minDB;
@property (nonatomic, assign) double maxDB;
@end

#pragma mark - Fader View
@class SpliceKitMouseOnlyButton;

@interface SpliceKitFaderView : NSView
@property (nonatomic, strong) SpliceKitFaderState *state;
@property (nonatomic, strong) NSSlider *slider;
@property (nonatomic, strong) NSView *displayCard;
@property (nonatomic, strong) NSTextField *dbLabel;
@property (nonatomic, strong) NSTextField *nameLabel;
@property (nonatomic, strong) NSTextField *roleLabel;
@property (nonatomic, strong) NSTextField *indexLabel;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSView *clipTagView;
@property (nonatomic, strong) NSMutableArray<NSView *> *statusBadges;
@property (nonatomic, strong) NSMutableArray<NSTextField *> *statusBadgeLabels;
@property (nonatomic, strong) SpliceKitMouseOnlyButton *muteBadgeButton;
@property (nonatomic, strong) SpliceKitMouseOnlyButton *soloBadgeButton;
@property (nonatomic, strong) SpliceKitMouseOnlyButton *armBadgeButton;
@property (nonatomic, strong) SpliceKitMouseOnlyButton *effectButton;
@property (nonatomic, strong) NSView *trackView;
@property (nonatomic, strong) NSView *fillView;
@property (nonatomic, strong) NSView *knobView;
@property (nonatomic, strong) CAGradientLayer *knobGradientLayer;
@property (nonatomic, strong) NSView *knobAccentView;
@property (nonatomic, strong) NSView *meterContainer;
@property (nonatomic, strong) NSMutableArray<NSView *> *meterSegments;
@property (nonatomic, strong) CAGradientLayer *stripGradientLayer;
@property (nonatomic, strong) CAGradientLayer *displayGradientLayer;
@property (nonatomic, copy) void (^onDragStart)(void);
@property (nonatomic, copy) void (^onDragChange)(double db);
@property (nonatomic, copy) void (^onDragEnd)(void);
@property (nonatomic, copy) void (^onToggleArm)(void);
@property (nonatomic, copy) void (^onToggleSolo)(void);
@property (nonatomic, copy) void (^onToggleMute)(void);
@property (nonatomic, copy) void (^onShowEffects)(void);
- (instancetype)initWithFrame:(NSRect)frame index:(NSInteger)idx;
- (void)finishTracking;
@end

@interface SpliceKitFaderView (Appearance)
- (void)updateFromState;
- (void)updateDBLabel;
@end

@interface SpliceKitMouseOnlyButton : NSButton
@end

#pragma mark - Mixer Panel
@interface SpliceKitMixerPanel : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) SpliceKitFaderView *masterFaderView;
@property (nonatomic, strong) NSMutableArray<SpliceKitFaderView *> *faderViews;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) BOOL isPolling;
@property (nonatomic, assign) BOOL transportPlaying;
@property (nonatomic, assign) BOOL meteringLive;
@property (nonatomic, assign) double playheadSeconds;
@property (nonatomic, assign) double frameRate;
@property (nonatomic, strong) NSDictionary *lastServerDebug;
@property (nonatomic, strong) NSArray<NSDictionary *> *audioEffectCache;
+ (instancetype)sharedPanel;
- (void)showPanel;
- (void)hidePanel;
- (BOOL)isVisible;
@end

@interface SpliceKitMixerPanel (State)
- (void)startPolling;
- (void)stopPolling;
- (void)updateMixerState;
@end

@interface SpliceKitMixerPanel (Volume)
- (void)toggleAutomationArmForFaderIndex:(NSInteger)faderIndex;
- (void)toggleSoloForFaderIndex:(NSInteger)faderIndex;
- (void)toggleMuteForFaderIndex:(NSInteger)faderIndex;
- (void)recordAutomationSamplesIfNeeded;
- (void)beginMasterVolumeChange;
- (void)setMasterVolumeDB:(double)db;
- (void)endMasterVolumeChange;
- (void)beginVolumeChange:(NSInteger)faderIndex;
- (void)setVolume:(NSInteger)faderIndex db:(double)db;
- (void)endVolumeChange:(NSInteger)faderIndex;
@end

@interface SpliceKitMixerPanel (Effects)
- (void)showAudioEffectsForFaderIndex:(NSInteger)faderIndex;
- (void)removeAudioBusEffectFromMenu:(NSMenuItem *)sender;
- (void)toggleAudioBusEffectFromMenu:(NSMenuItem *)sender;
- (void)openAudioBusEffectFromMenu:(NSMenuItem *)sender;
- (void)applyAudioEffectFromMenu:(NSMenuItem *)sender;
- (void)addCurrentBusEffectItemsForFader:(SpliceKitFaderView *)target toMenu:(NSMenu *)menu;
- (void)addAudioEffectItems:(NSArray<NSDictionary *> *)effects
                     toMenu:(NSMenu *)menu
                 faderIndex:(NSInteger)faderIndex
                       role:(NSString *)role;
- (NSArray<NSDictionary *> *)availableAudioEffects;
@end

@interface SpliceKitFaderView () {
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
    // Backing storage of properties that the categories read directly.
    NSSlider *_slider;
    SpliceKitFaderState *_state;
    NSMutableArray<NSTextField *> *_statusBadgeLabels;
    NSMutableArray<NSView *> *_statusBadges;
    NSView *_clipTagView;
    NSImageView *_iconView;
    NSTextField *_nameLabel;
    NSTextField *_roleLabel;
    NSView *_knobView;
    NSView *_meterContainer;
    NSMutableArray<NSView *> *_meterSegments;
    NSTextField *_dbLabel;
}
@end

#pragma GCC visibility push(hidden)

// SpliceKitMixerPanelFaders.m
double dbToSliderPos(double db, double minDB, double maxDB);

// SpliceKitMixerPanelFadersAppearance.m
NSColor *SKMixerColor(CGFloat r, CGFloat g, CGFloat b);

#pragma GCC visibility pop

#endif
