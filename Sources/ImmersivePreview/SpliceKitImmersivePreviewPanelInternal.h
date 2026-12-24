//
//  SpliceKitImmersivePreviewPanelInternal.h
//  Declares the private interfaces and helpers shared by the immersive preview panel, viewer overlay, and renderers.
//

#ifndef SpliceKitImmersivePreviewPanelInternal_h
#define SpliceKitImmersivePreviewPanelInternal_h

#import "SpliceKitImmersivePreviewPanel.h"
#import "SpliceKitBRAWExports.h"
#import "SpliceKitVisionPro.h"
extern "C" {
#import "SpliceKit.h"
}

#import <objc/message.h>
#import <objc/runtime.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>

#include <atomic>

typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } SKIP_CMTime;

static inline double SKIPClamp(double value, double lower, double upper) {
    return value < lower ? lower : (value > upper ? upper : value);
}

static inline NSString *SKIPStringOrEmpty(id value) {
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

static inline CFTimeInterval SKIPNow(void) {
    return CACurrentMediaTime();
}

static inline double SKIPSecondsFromCMTime(SKIP_CMTime time) {
    return time.timescale > 0 ? ((double)time.value / (double)time.timescale) : 0.0;
}

@interface SKIPInteractiveImageView : MTKView <MTKViewDelegate>
@property (nonatomic, copy) void (^dragHandler)(NSPoint delta, BOOL ended);
@property (nonatomic, copy) void (^scrollHandler)(CGFloat deltaY);
@property (nonatomic) NSPoint lastDragPoint;
@property (nonatomic) BOOL dragging;
@property (nonatomic, strong) NSImage *image;
@property (nonatomic, readonly) BOOL rendererReady;
- (void)syncFromBackend;
- (void)clearRenderer;
- (void)waitForInFlightRendering;
- (NSDictionary *)rendererPerformanceSnapshot;
- (void)resetRendererPerformanceCounters;
@end

@interface SpliceKitImmersivePreviewPanel (ImmersiveViewerBridgePrivate)
@property (nonatomic, readonly, copy) NSString *selectedPath;
@property (nonatomic, readonly, strong) NSImage *lastRenderedImage;
@property (nonatomic, readonly, strong) NSDictionary *lastRenderedSnapshot;
- (NSDictionary *)metalRenderStateSnapshot;
- (NSDictionary *)performanceSnapshot;
- (void)logPerformanceIfNeeded;
- (void)previewDraggedByDelta:(NSPoint)delta ended:(BOOL)ended;
- (void)previewScrolledByDeltaY:(CGFloat)deltaY;
@end

@interface SKIPImmersiveViewerOverlayHost : NSObject
@property (nonatomic, weak) NSView *attachedPlayerView;
@property (nonatomic, strong) NSView *overlayView;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *overlayConstraints;
@property (nonatomic, strong) SKIPInteractiveImageView *previewView;
@property (nonatomic, strong) NSTextField *badgeLabel;
@property (nonatomic, strong) NSButton *closeButton;
+ (instancetype)sharedHost;
- (BOOL)isVisible;
- (void)hide;
- (BOOL)showForCurrentSelection:(NSError **)error;
- (BOOL)showLoadedClip:(NSError **)error;
- (void)syncImageFromBackend;
- (NSDictionary *)rendererPerformanceSnapshot;
@end

@interface SpliceKitImmersivePreviewPanel () <NSWindowDelegate, NSTextFieldDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) SKIPInteractiveImageView *imageView;
@property (nonatomic, strong) NSTextField *pathField;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTextField *infoLabel;
@property (nonatomic, strong) NSTextField *messageLabel;
@property (nonatomic, strong) NSPopUpButton *eyePopup;
@property (nonatomic, strong) NSPopUpButton *viewPopup;
@property (nonatomic, strong) NSPopUpButton *scalePopup;
@property (nonatomic, strong) NSSlider *frameSlider;
@property (nonatomic, strong) NSTextField *frameField;
@property (nonatomic, strong) NSSlider *yawSlider;
@property (nonatomic, strong) NSSlider *pitchSlider;
@property (nonatomic, strong) NSSlider *fovSlider;
@property (nonatomic, strong) NSTextField *yawValueLabel;
@property (nonatomic, strong) NSTextField *pitchValueLabel;
@property (nonatomic, strong) NSTextField *fovValueLabel;

@property (nonatomic, copy) NSString *selectedPath;
@property (nonatomic, strong) NSDictionary *clipSummary;
@property (nonatomic, strong) NSData *leftDecodedData;
@property (nonatomic, strong) NSData *rightDecodedData;
@property (nonatomic) size_t decodedWidth;
@property (nonatomic) size_t decodedHeight;
@property (nonatomic) uint32_t cachedFrameIndex;
@property (nonatomic) uint32_t cachedScaleHint;
@property (nonatomic, copy) NSString *cachedPath;
@property (nonatomic) BOOL suppressViewportRefresh;
@property (nonatomic, strong) dispatch_queue_t renderQueue;
@property (nonatomic, strong) dispatch_queue_t metadataQueue;
@property (nonatomic) uint64_t renderGeneration;
@property (nonatomic) BOOL renderWorkerRunning;
@property (nonatomic, strong) NSDictionary *pendingRenderRequest;
@property (nonatomic, strong) NSImage *lastRenderedImage;
@property (nonatomic, strong) NSDictionary *lastRenderedSnapshot;
@property (nonatomic, strong) NSTimer *timelineSyncTimer;
@property (nonatomic, strong) NSDictionary *lastTimelineSyncSnapshot;
@property (nonatomic, strong) NSDictionary *lastNativeViewerStatus;
@property (nonatomic, strong) NSDictionary *nativeViewerRestoreState;
@property (nonatomic, weak) id nativeViewerSequence;
@property (nonatomic, weak) id nativeViewerLibrary;
@property (nonatomic, weak) id observedNativeViewer;
@property (nonatomic) BOOL nativeViewerCloseQueued;
@property (nonatomic) NSUInteger nativeViewerGeneration;
@property (nonatomic, weak) id timelinePathItem;
@property (nonatomic, copy) NSString *timelinePathSource;
@property (nonatomic, copy) NSString *resolvedTimelinePath;
@property (nonatomic) uint64_t previewRequestCount;
@property (nonatomic) uint64_t interactivePreviewRequestCount;
@property (nonatomic) CFTimeInterval lastPreviewRequestTimestamp;
@property (nonatomic) double lastPreviewRequestIntervalMs;
@property (nonatomic) double totalPreviewRequestIntervalMs;
@property (nonatomic) double maxPreviewRequestIntervalMs;
@property (nonatomic) uint64_t previewRequestIntervalSamples;
@property (nonatomic) double rollingRequestFPS;
@property (nonatomic) CFTimeInterval rollingRequestWindowStart;
@property (nonatomic) uint64_t rollingRequestWindowCount;
@property (nonatomic) uint64_t decodeCount;
@property (nonatomic) uint64_t decodeCacheHitCount;
@property (nonatomic) double lastDecodeMs;
@property (nonatomic) double totalDecodeMs;
@property (nonatomic) double maxDecodeMs;
@property (nonatomic) double lastLeftEyeDecodeMs;
@property (nonatomic) double lastRightEyeDecodeMs;
@property (nonatomic) double totalLeftEyeDecodeMs;
@property (nonatomic) double totalRightEyeDecodeMs;
@property (nonatomic) uint64_t cpuRenderCount;
@property (nonatomic) double lastCpuRenderMs;
@property (nonatomic) double totalCpuRenderMs;
@property (nonatomic) double maxCpuRenderMs;
@property (nonatomic) CFTimeInterval lastCpuRenderTimestamp;
@property (nonatomic) double lastCpuRenderIntervalMs;
@property (nonatomic) double totalCpuRenderIntervalMs;
@property (nonatomic) double maxCpuRenderIntervalMs;
@property (nonatomic) uint64_t cpuRenderIntervalSamples;
@property (nonatomic) double rollingCpuRenderFPS;
@property (nonatomic) CFTimeInterval rollingCpuRenderWindowStart;
@property (nonatomic) uint64_t rollingCpuRenderWindowCount;
@property (nonatomic) double lastCpuRequestLatencyMs;
@property (nonatomic) double totalCpuRequestLatencyMs;
@property (nonatomic) double maxCpuRequestLatencyMs;
@property (nonatomic) uint64_t cpuRequestLatencySamples;
@property (nonatomic) uint64_t perfRenderRequestToken;
@property (nonatomic) CFTimeInterval perfRenderRequestedAt;
@property (nonatomic) CFTimeInterval lastPerfLogTimestamp;

- (uint32_t)currentFrameIndex;
- (NSString *)currentEyeMode;
- (NSString *)currentViewMode;
- (uint32_t)currentScaleHint;
- (NSInteger)currentHeroEyeIndex;
- (NSDictionary *)restoreNativeViewerWithReason:(NSString *)reason;
- (void)observeNativeViewer:(id)viewer;
- (void)restoreIfNativeViewerClosed;
- (void)describeClipAtPath:(NSString *)path
               completion:(void (^)(NSString *resolved, NSDictionary *clip, NSError *error))completion;
- (BOOL)applyLoadedClipSummary:(NSDictionary *)clipSummary
                       forPath:(NSString *)path
                         error:(NSError **)error;
@end

@interface SpliceKitImmersivePreviewPanel (ImmersivePreviewControls)
- (void)setupPanelIfNeeded;
- (void)refreshUIState;
- (void)setMessage:(NSString *)message;
@end

@interface SpliceKitImmersivePreviewPanel (TimelineSync)
- (NSDictionary *)timelineSyncSnapshot;
- (BOOL)syncFrameIndexToTimelinePlayheadAndReturnChange:(BOOL *)outChanged error:(NSError **)error;
- (void)timelineSyncTimerFired:(NSTimer *)timer;
- (void)updateTimelineSyncTimer;
@end

@interface SpliceKitImmersivePreviewPanel (RenderingPrivate)
- (void)noteCPURenderDurationMs:(double)renderMs requestLatencyMs:(double)requestLatencyMs;
- (void)noteDecodeDurationMs:(double)decodeMs leftEyeMs:(double)leftEyeMs rightEyeMs:(double)rightEyeMs;
- (void)noteDecodeCacheHit;
- (void)notePreviewRequestInteractive:(BOOL)interactive;
@end

@interface SpliceKitImmersivePreviewPanel (RenderQueue)
- (void)invalidateDecodeCache;
- (void)scheduleSettledFullQualityRenderFromGeneration:(uint64_t)generation;
- (void)drainScheduledPreviewRenders;
- (void)scheduleAsyncPreviewRenderInteractive:(BOOL)interactive;
- (BOOL)isRenderGenerationCurrent:(uint64_t)generation;
- (uint64_t)bumpRenderGeneration;
@end

#pragma GCC visibility push(hidden)

// SpliceKitImmersivePreviewPanelMedia.mm
NSDictionary *SKIPDescribeImmersiveClipAtPath(NSString *path, NSError **error);
NSURL *SKIPDirectMediaURLForClipObject(id clip);
NSString *SKIPNormalizeImmersiveMediaPath(NSString *path);

// SpliceKitImmersivePreviewPanelMediaTimeline.mm
id SKIPActiveEditorContainerForPreview(void);
id SKIPActiveTimelineModuleForPreview(void);
BOOL SKIPCurrentTimelineTimeAndContext(SKIP_CMTime *outPlayhead, id *outContext, id *outSequence);
BOOL SKIPClipSourceSecondsAtPlayhead(id item,
    id context,
    SKIP_CMTime playhead,
    double maxSourceSeconds,
    double *outPlayheadSeconds,
    double *outClipStartSeconds,
    double *outClipEndSeconds,
    double *outSourceSeconds);
id SKIPTimelineClipNearPlayhead(void);

// SpliceKitImmersivePreviewPanelFrames.mm
NSError *SKIPImmersivePreviewError(NSInteger code, NSString *message);
NSData *SKIPDecodeEyeBytes(NSString *path,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    NSDictionary *clipSummary,
    uint32_t *outWidth,
    uint32_t *outHeight,
    NSError **error);
NSDictionary *SKIPBuildPreviewImageData(NSData *leftDecodedData,
    NSData *rightDecodedData,
    size_t decodedWidth,
    size_t decodedHeight,
    NSString *eyeMode,
    NSString *viewMode,
    NSInteger heroEyeIndex,
    double yawDegrees,
    double pitchDegrees,
    double fovDegrees,
    NSSize displaySize,
    CGFloat backingScale,
    BOOL interactive);
NSImage *SKIPImageFromBGRAData(NSData *data, size_t width, size_t height);

// SpliceKitImmersivePreviewPanelNativeViewer.mm
BOOL SKIPNativeFCP360ViewerIsVisible(void);
id SKIPActivePlayerContainerModuleForPreview(void);
BOOL SKIPOpenNativeFCP360Viewer(BOOL forceRebuild, NSError **error);
void SKIPCloseNativeFCP360Viewer(void);
NSDictionary *SKIPNormalizeNativeFCP360PlayerModules(NSDictionary *clipSummary);

// SpliceKitImmersivePreviewPanelNativeViewerProjection.mm
BOOL SKIPNativeFCP360ProjectionPatchIsInstalled(void);
void SKIPSetNativeFCP360ProjectionPatchEnabled(BOOL enabled);
NSDictionary *SKIPNativeFCP360ProjectionPatchStats(void);
void SKIPInstallNativeFCP360ProjectionPatch(void);
NSDictionary *SKIPPrepareNativeFCP360ForImmersiveBRAW(id expectedSequence, id expectedItem,
    NSString *timelinePath, NSString *resolvedPath, NSDictionary *clipSummary,
    NSDictionary **outRestoreState, NSError **error);
BOOL SKIPBoolFromSelector(id target, SEL selector, BOOL fallback);

// SpliceKitImmersivePreviewPanelNativeViewerConform.mm
NSInteger SKIPCameraModeForVideoProps(id videoProps);
NSDictionary *SKIPForceNativeFCP360FisheyeConformEffect(id target, NSInteger sphericalMode);
NSDictionary *SKIPNativeFCP360EffectSnapshot(id target, BOOL forRestore);
void SKIPRestoreNativeFCP360Effects(id target, NSDictionary *snapshot);
NSInteger SKIPNativeFCP360SphericalModeForImmersiveBRAW(NSDictionary *clipSummary);
NSInteger SKIPNativeFCP360HeroEyeForImmersiveBRAW(NSDictionary *clipSummary);
void SKIPForceSequenceFormatRefresh(id sequence);
BOOL SKIPApplySequenceCameraProjectionMode(id sequence,
    NSInteger targetCameraMode,
    BOOL *outChanged,
    NSError **error);

// SpliceKitImmersivePreviewPanelNativeViewerRestore.mm
NSDictionary *SKIPCaptureNativeFCP360RestoreState(id sequence, id timelineItem);
NSDictionary *SKIPRestoreNativeFCP360State(NSDictionary *state, NSString *reason);
id SKIPObjectIfSupported(id target, NSString *selectorName);
NSNumber *SKIPIntegerIfSupported(id target, NSString *selectorName);
BOOL SKIPSetIntegerIfSupported(id target, NSString *selectorName, NSInteger value);

// SpliceKitImmersivePreviewPanelImageViewMetal.mm
NSString *SKIPImmersivePreviewMetalPipelineError(void);
id<MTLDevice> SKIPImmersivePreviewMetalDevice(void);
id<MTLRenderPipelineState> SKIPImmersivePreviewPipelineState(id<MTLDevice> device);
id<MTLSamplerState> SKIPImmersivePreviewSamplerState(id<MTLDevice> device);

#pragma GCC visibility pop

#if defined(__x86_64__)
#define SKIP_STRET_MSG objc_msgSend_stret
#else
#define SKIP_STRET_MSG objc_msgSend
#endif

#endif
