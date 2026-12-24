//
//  SpliceKitLiveCamInternal.h
//  Private LiveCam types, panel state, and interfaces used across the capture, rendering, and panel files.
//

#ifndef SpliceKitLiveCamInternal_h
#define SpliceKitLiveCamInternal_h

#import "SpliceKitLiveCam.h"
#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Vision/Vision.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach/mach.h>
#import <mach/mach_time.h>

typedef NS_ENUM(NSInteger, SpliceKitLiveCamDestination) {
    SpliceKitLiveCamDestinationLibrary = 0,
    SpliceKitLiveCamDestinationTimeline = 1,
};

// Flipped NSView used as the documentView for the Advanced controls scroll
// view so the clip view shows the top of the stack first (NSStackView is
// unflipped by default, which makes NSScrollView's initial bounds origin
// sit at the bottom-left of the content).
@interface SpliceKitLiveCamFlippedView : NSView
@end

// Compact broadcast-style input meter for the LiveCam audio card. The old
// NSLevelIndicator was only 12 points tall and mapped linear RMS to an
// arbitrary 0-100 range, so it was easy to miss and gave no useful headroom
// information. This view uses the standard dBFS scale, keeps a short peak hold,
// and makes clipping visible without taking over the compact four-card layout.
@interface SpliceKitLiveCamAudioMeterView : NSView
@property (nonatomic, assign) double rmsDB;
@property (nonatomic, assign) double peakDB;
@property (nonatomic, assign) double heldPeakDB;
@property (nonatomic, assign) NSTimeInterval peakHoldUntil;
@property (nonatomic, assign) NSTimeInterval clipHoldUntil;
- (void)updateWithRMSDB:(double)rmsDB peakDB:(double)peakDB;
- (void)reset;
@end

typedef NS_ENUM(NSInteger, SpliceKitLiveCamTimelinePlacement) {
    SpliceKitLiveCamTimelinePlacementAppend = 0,
    SpliceKitLiveCamTimelinePlacementInsertAtPlayhead = 1,
    SpliceKitLiveCamTimelinePlacementConnectedAbove = 2,
};

typedef NS_ENUM(NSInteger, SpliceKitLiveCamBackgroundMode) {
    SpliceKitLiveCamBackgroundModeNone = 0,
    SpliceKitLiveCamBackgroundModeSystemBlur = 1,
    SpliceKitLiveCamBackgroundModeGreenScreen = 2,
};

@interface SpliceKitLiveCamPreset : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *category;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, assign) BOOL premium;
+ (instancetype)presetWithIdentifier:(NSString *)identifier
                                name:(NSString *)name
                            category:(NSString *)category
                             summary:(NSString *)summary
                             premium:(BOOL)premium;
@end

@interface SpliceKitLiveCamAdjustmentState : NSObject <NSCopying>
@property (nonatomic, assign) CGFloat intensity;
@property (nonatomic, assign) CGFloat exposure;
@property (nonatomic, assign) CGFloat contrast;
@property (nonatomic, assign) CGFloat saturation;
@property (nonatomic, assign) CGFloat temperature;
@property (nonatomic, assign) CGFloat sharpness;
@property (nonatomic, assign) CGFloat glow;
@end

typedef NS_ENUM(NSInteger, SpliceKitLiveCamSegmentationQuality) {
    SpliceKitLiveCamSegmentationQualityFast = 0,
    SpliceKitLiveCamSegmentationQualityBalanced = 1,
    SpliceKitLiveCamSegmentationQualityAccurate = 2,
};

@interface SpliceKitLiveCamCaptureSettings : NSObject
@property (nonatomic, strong, readonly) SpliceKitLiveCamPreset *preset;
@property (nonatomic, strong, readonly) SpliceKitLiveCamAdjustmentState *adjustments;
@property (nonatomic, assign, readonly) SpliceKitLiveCamBackgroundMode backgroundMode;
@property (nonatomic, strong, readonly) CIColor *backgroundColor;
@property (nonatomic, assign, readonly) BOOL transparentBackground;
@property (nonatomic, assign, readonly) SpliceKitLiveCamSegmentationQuality segmentationQuality;
@property (nonatomic, assign, readonly) NSUInteger maskRevision;
@property (nonatomic, assign, readonly) CGFloat edgeSoftness;
@property (nonatomic, assign, readonly) CGFloat refinement;
@property (nonatomic, assign, readonly) CGFloat choke;
@property (nonatomic, assign, readonly) CGFloat spill;
@property (nonatomic, assign, readonly) CGFloat wrap;
@property (nonatomic, assign, readonly) BOOL mirrored;
@property (nonatomic, assign, readonly) BOOL muted;
@property (nonatomic, assign, readonly) BOOL timestampOverlay;
@end

@interface SpliceKitLiveCamSegmentationEngine : NSObject
@property (nonatomic, assign, readonly) BOOL supported;
@property (nonatomic, assign, readonly) BOOL usingSubjectLift;
@property (nonatomic, assign, readonly) NSUInteger maskGeneration;
@property (nonatomic, assign) SpliceKitLiveCamSegmentationQuality quality;
- (CIImage *)maskImageForSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (void)reset;
@end

@interface SpliceKitLiveCamMaskParams : NSObject
@property (nonatomic, assign) CGFloat edgeSoftness;  // 0..1, gaussian feather radius scale
@property (nonatomic, assign) CGFloat refinement;    // 0..1, joint-bilateral edge refinement
@property (nonatomic, assign) CGFloat choke;         // -1..1, negative dilates / positive erodes
@property (nonatomic, assign) CGFloat spill;         // 0..1, edge desaturation strength
@property (nonatomic, assign) CGFloat wrap;          // 0..1, background light bleed into edge
@property (nonatomic, assign) CGFloat temporalSmoothing; // 0..1, EMA factor against previous mask
@property (nonatomic, assign) BOOL transparentBackground; // when YES, output premultiplied alpha
@property (nonatomic, assign) NSUInteger sourceGeneration;
@end

@interface SpliceKitLiveCamRenderer : NSObject
@property (nonatomic, strong, readonly) CIContext *ciContext;
@property (nonatomic, strong, readonly) id<MTLCommandQueue> commandQueue;
@property (nonatomic, assign, readonly) CGColorSpaceRef colorSpace;
- (CIImage *)imageByCompositingOverPreviewCheckerboard:(CIImage *)alphaImage;
@property (nonatomic, strong, readonly) CIImage *previousMaskForBlend;
@end

@interface SpliceKitLiveCamRenderer (Looks)
- (CIImage *)renderedImageFromImage:(CIImage *)image
                             preset:(SpliceKitLiveCamPreset *)preset
                               time:(NSTimeInterval)time
                        adjustments:(SpliceKitLiveCamAdjustmentState *)adjustments
                          maskImage:(CIImage *)maskImage
                         maskParams:(SpliceKitLiveCamMaskParams *)maskParams
                    backgroundColor:(CIColor *)backgroundColor
                           mirrored:(BOOL)mirrored
                   timestampOverlay:(BOOL)timestampOverlay
                          recording:(BOOL)recording
                         canvasSize:(CGSize)canvasSize;
- (CIImage *)imageFittedForCanvas:(CIImage *)image
                       canvasSize:(CGSize)canvasSize
                             fill:(BOOL)fill;
- (CIImage *)imageFittedForCanvas:(CIImage *)image
                       canvasSize:(CGSize)canvasSize
                             fill:(BOOL)fill
                    preserveAlpha:(BOOL)preserveAlpha;
@end

@interface SpliceKitLiveCamRenderer (Mask)
- (void)resetMaskHistory;
- (CIImage *)refinedMaskFor:(CIImage *)rawMask
                      guide:(CIImage *)guideImage
                 background:(CIImage *)backgroundImage
                     params:(SpliceKitLiveCamMaskParams *)params
                     extent:(CGRect)extent;
@end

@interface SpliceKitLiveCamOverlayCacheEntry : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, strong) CIImage *image;
@end

@interface SpliceKitLiveCamRenderer () {
    CVPixelBufferPoolRef _maskHistoryPool;
}
@property (nonatomic, strong) CIContext *ciContext;
@property (nonatomic, strong) id<MTLDevice> metalDevice;
@property (nonatomic, strong) id<MTLCommandQueue> commandQueue;
@property (nonatomic, assign) CGColorSpaceRef colorSpace;
@property (nonatomic, strong) NSMutableDictionary<NSString *, CIKernel *> *kernels;
// Only the serial capture video queue accesses these entries after init.
@property (nonatomic, strong) NSMutableDictionary<NSString *, SpliceKitLiveCamOverlayCacheEntry *> *overlayCache;
@property (nonatomic, strong) NSMutableArray<CIImage *> *trailFrames;
@property (nonatomic, strong) CIImage *previousMaskForBlend;
@property (nonatomic, assign) CVPixelBufferPoolRef maskHistoryPool;
@property (nonatomic, assign) size_t maskHistoryWidth;
@property (nonatomic, assign) size_t maskHistoryHeight;
@property (nonatomic, assign) NSUInteger maskHistoryFrames;
@property (nonatomic, assign) NSUInteger previousMaskSourceGeneration;
@property (nonatomic, assign) CGFloat previousMaskEdgeSoftness;
@property (nonatomic, assign) CGFloat previousMaskRefinement;
@property (nonatomic, assign) CGFloat previousMaskChoke;
@property (nonatomic, assign) CGFloat previousMaskTemporalSmoothing;
@property (nonatomic, assign) BOOL previousMaskConfigurationValid;
- (CIImage *)applyWarpKernelNamed:(NSString *)name toImage:(CIImage *)image arguments:(NSArray<id> *)arguments;
- (CIImage *)applyColorKernelNamed:(NSString *)name toImage:(CIImage *)image arguments:(NSArray<id> *)arguments;
- (CIImage *)noiseImageForExtent:(CGRect)extent alpha:(CGFloat)alpha monochrome:(BOOL)monochrome;
- (CIImage *)timestampOverlayForExtent:(CGRect)extent timestamp:(NSString *)timestamp tint:(NSColor *)tint prefix:(NSString *)prefix;
- (CIImage *)recordingOverlayForExtent:(CGRect)extent timestamp:(NSString *)timestamp;
- (CIImage *)applyColorKernelNamed:(NSString *)name toExtent:(CGRect)extent arguments:(NSArray<id> *)arguments;
@end

@interface SpliceKitLiveCamPanel () <AVCaptureVideoDataOutputSampleBufferDelegate,
                                     AVCaptureAudioDataOutputSampleBufferDelegate,
                                     MTKViewDelegate,
                                     NSWindowDelegate,
                                     NSTextFieldDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) MTKView *previewView;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTextField *presetLabel;
@property (nonatomic, strong) NSTextField *elapsedLabel;
@property (nonatomic, strong) NSTextField *sessionLabel;
@property (nonatomic, strong) NSButton *permissionButton;
@property (nonatomic, strong) NSTextField *lookDescriptionLabel;
@property (nonatomic, strong) NSTextField *destinationHintLabel;
@property (nonatomic, strong) NSTextField *backgroundInfoLabel;
@property (nonatomic, strong) NSTextField *backgroundStatusLabel;
@property (nonatomic, strong) NSTextField *nameHintLabel;
@property (nonatomic, strong) SpliceKitLiveCamAudioMeterView *audioMeter;
@property (nonatomic, strong) NSPopUpButton *lookCategoryPopup;
@property (nonatomic, strong) NSPopUpButton *lookPresetPopup;
@property (nonatomic, strong) NSPopUpButton *backgroundModePopup;
@property (nonatomic, strong) NSPopUpButton *backgroundColorPopup;
@property (nonatomic, strong) NSPopUpButton *cameraPopup;
@property (nonatomic, strong) NSPopUpButton *microphonePopup;
@property (nonatomic, strong) NSPopUpButton *resolutionPopup;
@property (nonatomic, strong) NSPopUpButton *frameRatePopup;
@property (nonatomic, strong) NSPopUpButton *qualityPopup;
@property (nonatomic, strong) NSPopUpButton *timelinePlacementPopup;
@property (nonatomic, strong) NSSegmentedControl *destinationControl;
@property (nonatomic, strong) NSTextField *clipNameField;
@property (nonatomic, strong) NSTextField *eventNameField;
@property (nonatomic, strong) NSSlider *backgroundEdgeSlider;
@property (nonatomic, strong) NSSlider *backgroundRefinementSlider;
@property (nonatomic, strong) NSSlider *backgroundChokeSlider;
@property (nonatomic, strong) NSSlider *backgroundSpillSlider;
@property (nonatomic, strong) NSSlider *backgroundWrapSlider;
@property (nonatomic, strong) NSPopUpButton *backgroundQualityPopup;
@property (nonatomic, strong) NSSlider *intensitySlider;
@property (nonatomic, strong) NSSlider *exposureSlider;
@property (nonatomic, strong) NSSlider *contrastSlider;
@property (nonatomic, strong) NSSlider *saturationSlider;
@property (nonatomic, strong) NSSlider *temperatureSlider;
@property (nonatomic, strong) NSSlider *sharpnessSlider;
@property (nonatomic, strong) NSSlider *glowSlider;
@property (nonatomic, strong) NSButton *mirrorCheckbox;
@property (nonatomic, strong) NSButton *muteCheckbox;
@property (nonatomic, strong) NSButton *timestampOverlayCheckbox;
@property (nonatomic, strong) NSButton *openVideoEffectsButton;
@property (nonatomic, strong) NSButton *advancedToggleButton;
@property (nonatomic, strong) NSButton *recordButton;
@property (nonatomic, strong) NSButton *stopButton;
@property (nonatomic, strong) NSView *advancedContainer;
@property (nonatomic, strong) NSView *advancedSectionCard;
@property (nonatomic, strong) NSView *advancedKeyingGroup;
@property (nonatomic, strong) NSView *mainColumn;
@property (nonatomic, strong) NSView *timelinePlacementRow;
@property (nonatomic, strong) NSView *backgroundColorRow;
@property (nonatomic, strong) NSView *backgroundEdgeRow;
@property (nonatomic, strong) NSArray<AVCaptureDevice *> *videoDevices;
@property (nonatomic, strong) NSArray<AVCaptureDevice *> *audioDevices;
@property (nonatomic, strong) NSArray<SpliceKitLiveCamPreset *> *presets;
@property (nonatomic, strong) NSArray<NSString *> *presetCategories;
@property (nonatomic, strong) SpliceKitLiveCamRenderer *renderer;
@property (nonatomic, strong) SpliceKitLiveCamSegmentationEngine *segmentationEngine;
@property (nonatomic, strong) SpliceKitLiveCamAdjustmentState *adjustments;
@property (nonatomic, strong) dispatch_queue_t sessionQueue;
@property (nonatomic, strong) dispatch_queue_t videoQueue;
@property (nonatomic, strong) dispatch_queue_t audioQueue;
@property (atomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureDeviceInput *audioInput;
@property (atomic, strong) AVCaptureVideoDataOutput *videoOutput;
@property (atomic, strong) AVCaptureAudioDataOutput *audioOutput;
@property (nonatomic, assign) BOOL previewReady;
@property (atomic, assign) NSUInteger previewConfigurationGeneration;
@property (nonatomic, assign) BOOL previewReconfigurePending;
@property (nonatomic, strong) SpliceKitLiveCamCaptureSettings *captureSettings;
@property (nonatomic, assign) NSUInteger appliedMaskRevision;
@property (nonatomic, strong) CIImage *latestPreviewImage;
@property (nonatomic, assign) BOOL previewDrawPending;
@property (nonatomic, assign) BOOL cameraAuthorized;
@property (nonatomic, assign) BOOL microphoneAuthorized;
@property (atomic, assign) BOOL recordingActive;
@property (nonatomic, assign) BOOL finalizingRecording;
// The video queue owns the writer. Audio may use it only between handoff and drain.
@property (atomic, copy) NSString *writerFailure;
@property (nonatomic, strong) AVAssetWriter *assetWriter;
@property (nonatomic, strong) AVAssetWriterInput *videoWriterInput;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *pixelBufferAdaptor;
@property (nonatomic, strong) AVAssetWriterInput *audioWriterInput;
@property (nonatomic, assign) CMTime audioWriterStartTime;
@property (nonatomic, assign) CGSize recordingCanvasSize;
@property (nonatomic, assign) BOOL recordingIsTransparent;
@property (nonatomic, strong) NSURL *temporaryRecordingURL;
@property (nonatomic, strong) NSURL *finalRecordingURL;
@property (nonatomic, strong) NSDictionary *recordingSequenceIdentity;
@property (nonatomic, assign) SpliceKitLiveCamDestination recordingDestination;
@property (nonatomic, assign) SpliceKitLiveCamTimelinePlacement recordingPlacement;
@property (nonatomic, copy) NSString *recordingClipName;
@property (nonatomic, copy) NSString *recordingEventName;
@property (nonatomic, strong) NSTimer *elapsedTimer;
@property (nonatomic, strong) NSDate *recordingStartDate;
@property (atomic, assign) NSUInteger droppedVideoFrames;
@property (atomic, assign) NSUInteger droppedAudioFrames;
@property (atomic, assign) NSUInteger sourceAudioDiscontinuities;
@property (atomic, assign) NSUInteger sourceAudioGapFrames;
@property (atomic, assign) double capturedAudioSampleRate;
@property (atomic, assign) NSUInteger capturedAudioChannels;
@property (nonatomic, assign) CMTime expectedNextAudioPTS;
@property (nonatomic, assign) BOOL audioFormatLogged;
@property (nonatomic, assign) NSTimeInterval lastAudioMeterDispatchTime;
@property (atomic, assign) NSUInteger audioMeterBuffersReceived;
@property (atomic, assign) NSUInteger audioMeterDecodedSamples;
@property (atomic, assign) OSStatus audioMeterLastError;
@property (nonatomic, assign) NSUInteger perfFrameCount;
@property (nonatomic, assign) double perfFrameMsSum;
@property (nonatomic, assign) double perfFrameMsMax;
@property (nonatomic, assign) NSTimeInterval perfLastLogTime;
@property (nonatomic, assign) double smoothedAudioLevel;
@property (nonatomic, assign) BOOL systemBlurSupported;
@property (nonatomic, assign) BOOL systemBlurActive;
@property (nonatomic, assign) BOOL centerStageSupported;
@property (nonatomic, assign) BOOL centerStageActive;
@property (nonatomic, assign) BOOL studioLightActive;
@property (nonatomic, assign) BOOL advancedVisible;
@property (nonatomic, copy) NSArray<NSString *> *availableResolutionKeys;
@property (nonatomic, copy) NSDictionary<NSString *, NSArray<NSNumber *> *> *availableFrameRatesByResolution;
@end

@interface SpliceKitLiveCamPanel ()
- (instancetype)init;
- (void)dealloc;
@end

@interface SpliceKitLiveCamPanel (Settings)
- (void)loadDefaults;
- (NSString *)selectedPresetIdentifier;
- (void)storeSelectedPresetIdentifier:(NSString *)identifier;
- (SpliceKitLiveCamPreset *)selectedPreset;
- (BOOL)selectedTimestampOverlayEnabled;
- (SpliceKitLiveCamDestination)selectedDestination;
- (SpliceKitLiveCamTimelinePlacement)selectedTimelinePlacement;
- (SpliceKitLiveCamBackgroundMode)selectedBackgroundMode;
- (NSString *)selectedBackgroundModeName;
- (void)persistDefaults;
- (void)publishCaptureSettings;
- (void)restoreSavedControlSelections;
- (NSString *)selectedBackgroundColorKey;
@end

@interface SpliceKitLiveCamPanel (PanelUI)
- (void)setupPanelIfNeeded;
@end

@interface SpliceKitLiveCamPanel (PanelUIControls)
- (void)configurePanelLookControls;
- (void)configurePanelBackgroundControls;
- (void)configurePanelCaptureControls;
- (void)configurePanelAdvancedOptionsControls;
- (void)configurePanelAudioMeterControls;
- (void)configurePanelDestinationControls;
- (void)configurePanelMetadataControls;
- (void)configurePanelImageAdjustmentsControls;
@end

typedef struct {
    NSView *videoSection;
    NSView *audioSection;
    NSView *lookSection;
    NSView *extrasSection;
} SpliceKitLiveCamPanelCards;

@interface SpliceKitLiveCamPanel (PanelUICards)
- (void)buildPanelCards:(SpliceKitLiveCamPanelCards *)cards;
@end

@interface SpliceKitLiveCamPanel (Controls)
- (void)buildPresetButtons;
- (void)refreshPresetButtons;
- (void)refreshDestinationUI;
- (void)refreshBackgroundUI;
- (void)refreshAdvancedUI;
- (void)refreshNameHint;
- (void)updateStatus:(NSString *)status;
- (void)updateSessionLabel:(NSString *)text;
- (void)updateControlsForState;
- (void)adjustmentSliderChanged:(id)sender;
- (void)destinationChanged:(id)sender;
- (void)lookCategoryChanged:(id)sender;
- (void)lookPresetChanged:(id)sender;
- (void)backgroundQualityChanged:(id)sender;
- (void)backgroundModeChanged:(id)sender;
- (void)openVideoEffects:(id)sender;
- (void)timestampOverlayChanged:(id)sender;
- (void)toggleAdvancedControls:(id)sender;
@end

@interface SpliceKitLiveCamPanel (Capture)
- (void)refreshBackgroundEffectState;
- (void)stopPreviewSession;
- (void)deviceSelectionChanged:(id)sender;
- (void)configurationChanged:(id)sender;
- (void)reconfigurePreviewSessionKeepingStatus:(BOOL)keepStatus;
@end

@interface SpliceKitLiveCamPanel (CaptureDevices)
- (void)reloadDevices;
- (void)deviceAvailabilityChanged:(NSNotification *)note;
- (void)requestPermissionsAndStartPreviewIfPossible;
- (void)permissionButtonClicked:(id)sender;
- (AVCaptureDevice *)selectedVideoDevice;
- (AVCaptureDevice *)selectedAudioDevice;
- (void)refreshFrameRateOptionsPreservingSelection:(NSNumber *)preferredFPS;
- (void)refreshResolutionOptionsPreservingSelection:(NSString *)preferredResolution frameRate:(NSNumber *)preferredFPS;
@end

@interface SpliceKitLiveCamPanel (Audio)
- (NSDictionary<NSString *, id> *)audioWriterSettingsForCurrentSession;
- (void)trackAudioFormatAndContinuityFromSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (void)handleAudioMeterFromSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (void)appendAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer;
@end

@interface SpliceKitLiveCamPanel (Recording)
- (void)recordClicked:(id)sender;
- (void)stopClicked:(id)sender;
- (void)reportRecordingFailure:(NSString *)failure;
- (void)appendVideoFrame:(CIImage *)image atTime:(CMTime)presentationTime;
@end

@interface SpliceKitLiveCamPanel (Import)
- (NSDictionary *)ingestFinalizedRecordingAtURL:(NSURL *)url;
@end

#pragma GCC visibility push(hidden)

// SpliceKitLiveCamViews.m
BOOL SpliceKitLiveCamPresetSupportsTimestampOverlay(NSString *identifier);

// SpliceKitLiveCamRenderer.m
CIColor *SpliceKitLiveCamBackgroundCIColor(NSString *key);

// SpliceKitLiveCamSettings.m
extern NSString * const kLiveCamVideoDeviceKey;
extern NSString * const kLiveCamAudioDeviceKey;
extern NSString * const kLiveCamResolutionKey;
NSString *SpliceKitLiveCamString(id value);
NSString *SpliceKitLiveCamTrimmedString(id value);

// SpliceKitLiveCamCapture.m
CGSize SpliceKitLiveCamResolutionForKey(NSString *key);

// SpliceKitLiveCamRecording.m
NSString *SpliceKitLiveCamSanitizeFilename(NSString *input);

// SpliceKitLiveCamImport.m
NSDictionary *SpliceKitLiveCamCurrentTimelineIdentity(void);

#pragma GCC visibility pop

#pragma GCC visibility push(hidden)

// SpliceKitLiveCamRendererLooks.m
CIImage *SpliceKitLiveCamApplyFilter(CIImage *image,
    NSString *filterName,
    NSDictionary<NSString *, id> *parameters);

#pragma GCC visibility pop

@interface SpliceKitLiveCamPanel (PanelUIWidgets)
- (NSView *)labeledRowWithLabel:(NSString *)label control:(NSView *)control;
- (NSView *)sliderRowWithLabel:(NSString *)label slider:(NSSlider *)slider;
- (NSView *)centeredViewRow:(NSView *)view;
- (NSSlider *)configuredSliderWithValue:(double)value minValue:(double)minValue maxValue:(double)maxValue;
- (NSView *)sectionCardWithTitle:(NSString *)title rows:(NSArray<NSView *> *)rows titleColor:(NSColor *)titleColor;
- (NSTextField *)wrappingInfoLabelWithText:(NSString *)text;
@end

#endif
