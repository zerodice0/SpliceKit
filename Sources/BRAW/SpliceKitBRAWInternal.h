//
//  SpliceKitBRAWInternal.h
//  Declares helpers shared by Blackmagic RAW registration, probes, and host decoding.
//

#ifndef SpliceKitBRAWInternal_h
#define SpliceKitBRAWInternal_h

#import "SpliceKit.h"
#import "SpliceKitBRAWExports.h"
#import "SpliceKitBRAWToolboxCheck.h"
#include <dlfcn.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#import <MediaToolbox/MTProfessionalVideoWorkflow.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTProfessionalVideoWorkflow.h>
#import <VideoToolbox/VTUtilities.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <CoreServices/CoreServices.h>
#import <Metal/Metal.h>
#include <cmath>
#if __has_include("/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Include/BlackmagicRawAPI.h")
#include <atomic>
#include <vector>
#include <string>
#include "/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Include/BlackmagicRawAPI.h"
#define SPLICEKIT_HAS_BRAW_SDK 1
#else
#define SPLICEKIT_HAS_BRAW_SDK 0
#endif

#ifdef __cplusplus
#define SPLICEKIT_BRAW_EXTERN_C extern "C"
#else
#define SPLICEKIT_BRAW_EXTERN_C extern
#endif

#if SPLICEKIT_HAS_BRAW_SDK
// Apple GPU max texture dimension. BRAW files above this per-axis (URSA Cine
// Immersive @ 17520x8040, for example) can't be wrapped as a Metal texture
// directly — CVMetalTextureCacheCreateTextureFromImage returns
// kCVReturnPixelBufferNotMetalCompatible (-6684). To work around this we
// pick a smaller SDK resolution scale and write the downscaled dims into
// the shim's stsd so FCP allocates a Metal-compatible destination buffer.
static const uint32_t kSpliceKitBRAWMaxMetalTextureDim = 16384;

typedef struct {
    uint32_t sourceWidth;
    uint32_t sourceHeight;
    uint32_t destWidth;
    uint32_t destHeight;
    float halfFovRadians;
    float lensRadiusScale;
    float reserved1;
    float reserved2;
} SpliceKitBRAWFisheyeEquirectParams;

SPLICEKIT_BRAW_EXTERN_C CFDictionaryRef SpliceKitBRAW_CopyRAWSettingsForPath(CFStringRef pathRef);
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWUTITypeConformanceHook(void);
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWAVURLAssetMIMEHook(void);
#endif
#if !(SPLICEKIT_HAS_BRAW_SDK)
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWUTITypeConformanceHook(void);
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWAVURLAssetMIMEHook(void);
SPLICEKIT_BRAW_EXTERN_C CFDictionaryRef SpliceKitBRAW_CopyRAWSettingsForPath(CFStringRef pathRef);
#endif

#pragma GCC visibility push(hidden)

// SpliceKitBRAW.mm
void SpliceKitBRAWTrace(NSString *message);
NSArray *SpliceKitBRAWArrayFromContainer(id value);
BOOL SpliceKitBRAWBoolDefault(NSString *key, BOOL fallback);
void SpliceKitBRAWRegisterProfessionalWorkflowPlugins(NSMutableDictionary *details);
BOOL SpliceKitBRAWRegisterProviderShimPhase(NSString *phase, NSMutableDictionary *details);

// SpliceKitBRAWProbes.mm
NSDictionary *SpliceKitBRAWErrorResult(NSString *message);
#if SPLICEKIT_HAS_BRAW_SDK
NSString *SpliceKitBRAWNormalizeProbePath(id candidate);
BOOL SpliceKitBRAWIsClipPath(NSString *path);
NSArray<NSString *> *SpliceKitBRAWResolveProbePaths(NSDictionary *params,
    NSMutableArray<NSDictionary *> *skipped);
#endif

// SpliceKitBRAWFourCCShim.mm
#if SPLICEKIT_HAS_BRAW_SDK
BOOL SpliceKitBRAWLookupPathScale(NSString *path,
    BlackmagicRawResolutionScale *outScale,
    uint32_t *outW, uint32_t *outH);
NSString *SpliceKitBRAWEnsureFourCCShim(NSString *originalPath);
NSString *SpliceKitBRAWResolveOriginalPath(NSString *path);
#endif

// SpliceKitBRAWMetadata.mm
#if SPLICEKIT_HAS_BRAW_SDK
NSString *SpliceKitBRAWHRESULTString(HRESULT value);
id SpliceKitBRAWVariantPreview(const Variant *value, NSUInteger maxArrayItems);
IBlackmagicRawFactory *SpliceKitBRAWCreateFactory(NSString **frameworkBinaryOut,
    NSString **frameworkLoadPathOut,
    NSString **errorOut);
NSDictionary *SpliceKitBRAWProbeClip(IBlackmagicRawFactory *factory,
    NSString *path,
    NSInteger decodeFrameIndex,
    NSUInteger metadataLimit,
    BOOL includeMetadata,
    BOOL includeProcessing,
    BOOL includeAudio);
#endif

// SpliceKitBRAWFrameTransfer.mm
#if SPLICEKIT_HAS_BRAW_SDK
id<MTLDevice> SpliceKitBRAWMetalDevice();
id<MTLCommandQueue> SpliceKitBRAWMetalCommandQueue();
CVMetalTextureCacheRef SpliceKitBRAWMetalTextureCache();
id<MTLComputePipelineState> SpliceKitBRAWFisheyeEquirectPipeline(std::string &errorOut);
double SpliceKitBRAWHalfFOVRadiansForImmersiveClip(IBlackmagicRawClipImmersiveVideo *immersiveClip);
double SpliceKitBRAWLensRadiusScaleForImmersiveClip(IBlackmagicRawClipImmersiveVideo *immersiveClip);
bool SpliceKitBRAWCopyBGRABytesToPixelBuffer(const uint8_t *src,
    uint32_t sourceWidth,
    uint32_t sourceHeight,
    CVPixelBufferRef destPixelBuffer,
    std::string &errorOut);
bool SpliceKitBRAWRemapCPUFisheyeToEquirect(const uint8_t *src,
    uint32_t sourceWidth,
    uint32_t sourceHeight,
    CVPixelBufferRef destPixelBuffer,
    double halfFovRadians,
    double lensRadiusScale,
    std::string &errorOut);
#endif

// SpliceKitBRAWSettings.mm
#if SPLICEKIT_HAS_BRAW_SDK
IBlackmagicRawClipProcessingAttributes *SpliceKitBRAWCreateClipProcessingOverride(IBlackmagicRaw *codec,
    IBlackmagicRawClip *clip,
    CFDictionaryRef settingsRef,
    NSString *path);
IBlackmagicRawFrameProcessingAttributes *SpliceKitBRAWCreateFrameProcessingOverride(IBlackmagicRawFrame *frame,
    CFDictionaryRef settingsRef,
    NSString *path);
#endif

// SpliceKitBRAWHostDecoder.mm
#if SPLICEKIT_HAS_BRAW_SDK
// Forward decl — implementation lives after SpliceKitBRAWHostClipEntry and
// SpliceKitBRAWRunDecodeJob are defined further down. The shim path
// (SpliceKitBRAWEnsureFourCCShim, below) uses it to probe SDK dims at a
// given scale.
BOOL SpliceKitBRAWProbeScaledDimsForPath(NSString *path,
                                                BlackmagicRawResolutionScale scale,
                                                uint32_t *outW, uint32_t *outH);
#endif

#pragma GCC visibility pop

#if SPLICEKIT_HAS_BRAW_SDK
#include <condition_variable>
#include <memory>
#include <mutex>

#pragma GCC visibility push(hidden)

struct SpliceKitBRAWHostDecodeContext {
    std::mutex mutex;
    std::condition_variable cv;
    bool finished { false };
    HRESULT processResult { E_FAIL };
    std::string error;
    std::vector<uint8_t> bytes;
    uint32_t width { 0 };
    uint32_t height { 0 };
    BlackmagicRawResolutionScale scale { blackmagicRawResolutionScaleHalf };
    BlackmagicRawResourceFormat format { blackmagicRawResourceFormatRGBAU8 };
    bool remapImmersiveFisheyeToEquirect { false };
    double fisheyeHalfFovRadians { M_PI_2 };
    double fisheyeLensRadiusScale { 1.0 };

    // Only the waiting decoder uses the destination, after the SDK finishes.
    bool dimensionsOnly { false };
    IBlackmagicRawProcessedImage *image { nullptr };
    IBlackmagicRawJob *imageJob { nullptr };
    CVPixelBufferRef destPixelBuffer { nullptr };
    CFDictionaryRef rawSettings { nullptr };
    IBlackmagicRawClipProcessingAttributes *clipProcessingAttributes { nullptr };

    ~SpliceKitBRAWHostDecodeContext() {
        if (image) image->Release();
        if (imageJob) imageJob->Release();
        if (clipProcessingAttributes) clipProcessingAttributes->Release();
        if (rawSettings) CFRelease(rawSettings);
    }
};

class SpliceKitBRAWHostDecodeCallback : public IBlackmagicRawCallback {
public:
    void Bind(const std::shared_ptr<SpliceKitBRAWHostDecodeContext> &ctx) {
        std::lock_guard<std::mutex> lock(_mutex);
        _context = ctx;
    }
    void Unbind() {
        std::lock_guard<std::mutex> lock(_mutex);
        _context = nullptr;
    }

    void ReadComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawFrame *frame) override;

    void DecodeComplete(IBlackmagicRawJob *, HRESULT) override {}

    void ProcessComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawProcessedImage *processedImage) override;

    static bool EncodeMetalBlit(id<MTLBuffer> srcBuffer,
                                uint32_t w, uint32_t h,
                                CVPixelBufferRef destPixelBuffer,
                                std::string &errorOut);

    static bool EncodeMetalFisheyeToEquirect(id<MTLBuffer> srcBuffer,
                                             uint32_t sourceWidth,
                                             uint32_t sourceHeight,
                                             CVPixelBufferRef destPixelBuffer,
                                             double halfFovRadians,
                                             double lensRadiusScale,
                                             std::string &errorOut);

    void TrimProgress(IBlackmagicRawJob *, float) override {}
    void TrimComplete(IBlackmagicRawJob *, HRESULT) override {}
    void SidecarMetadataParseWarning(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void SidecarMetadataParseError(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void PreparePipelineComplete(void *, HRESULT) override {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID *) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef(void) override { return 1; }
    ULONG STDMETHODCALLTYPE Release(void) override { return 1; }

private:
    std::shared_ptr<SpliceKitBRAWHostDecodeContext> Snapshot() {
        std::lock_guard<std::mutex> lock(_mutex);
        return _context;
    }
    void Fail(const std::shared_ptr<SpliceKitBRAWHostDecodeContext> &ctx, const char *msg, HRESULT hr) {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        ctx->error = msg;
        ctx->processResult = hr;
        ctx->finished = true;
        ctx->cv.notify_all();
    }

    std::mutex _mutex;
    std::shared_ptr<SpliceKitBRAWHostDecodeContext> _context;
};

struct SpliceKitBRAWHostClipEntry {
    IBlackmagicRawFactory *factory { nullptr };
    IBlackmagicRaw *codec { nullptr };
    IBlackmagicRawConfiguration *config { nullptr };
    IBlackmagicRawClip *clip { nullptr };
    IBlackmagicRawClipAudio *audioClip { nullptr };
    // Optional — populated via QueryInterface when the clip is a
    // DJI/URSA Cine stereoscopic/immersive BRAW. Lets the per-eye decode
    // path use CreateJobImmersiveReadFrame(trackLeft | trackRight, …).
    IBlackmagicRawClipImmersiveVideo *immersiveClip { nullptr };
    SpliceKitBRAWHostDecodeCallback *callback { nullptr };
    NSString *path { nil };
};

// SpliceKitBRAWHostDecoderCallback.mm
bool SpliceKitBRAWRunDecodeJob(SpliceKitBRAWHostClipEntry *entry,
    const std::shared_ptr<SpliceKitBRAWHostDecodeContext> &context,
    uint32_t frameIndex,
    int eyeIndex /* -1 = monoscopic */);

// SpliceKitBRAWHostDecoderClipCache.mm
SpliceKitBRAWHostClipEntry *SpliceKitBRAWHostAcquireEntry(NSString *path, std::string &error);
void SpliceKitBRAWHostRetireEntry(SpliceKitBRAWHostClipEntry *entry);
dispatch_queue_t SpliceKitBRAWWorkQueue(void);
BlackmagicRawResolutionScale SpliceKitBRAWScaleForHint(uint32_t scaleHint);

// SpliceKitBRAWMetadataImmersive.mm
void SpliceKitBRAWAddImmersiveInfo(IBlackmagicRawClip *clip,
    NSMutableDictionary *result,
    uint32_t width,
    uint32_t height,
    BOOL forceFallback);

// SpliceKitBRAWFourCCShimAtoms.mm
void SpliceKitBRAWFindAllVideoFourCCFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets);
uint64_t SpliceKitBRAWFindFileFourCCOffset(NSString *path, uint32_t *outFourCC);
void SpliceKitBRAWFindMetaTrakFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets);
uint64_t SpliceKitBRAWFindFirstVideoTkhdDisplaySizeFileOffset(NSString *path);
void SpliceKitBRAWFindExtraVideoTrakFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets);
void SpliceKitBRAWFindStereoAtomFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets);

// SpliceKitBRAWSettings.mm
NSNumber *SpliceKitBRAWRAWNumberForKey(CFDictionaryRef settingsRef, NSString *key);
BOOL SpliceKitBRAWSetVariantFromNumber(Variant *variant, NSNumber *number);
void SpliceKitBRAWClampVariantToRange(Variant *value,
    const Variant *minValue,
    const Variant *maxValue);

// SpliceKitBRAWSettingsClip.mm
BOOL SpliceKitBRAWApplyClipSetting(IBlackmagicRawClipProcessingAttributes *attributes,
    BlackmagicRawClipProcessingAttribute attribute,
    NSNumber *number,
    NSString *key,
    NSString *path);
BOOL SpliceKitBRAWSetClipStringAttribute(IBlackmagicRawClipProcessingAttributes *attributes,
    BlackmagicRawClipProcessingAttribute attribute,
    NSString *stringValue,
    NSString *key,
    NSString *path);

// SpliceKitBRAWSettingsToneCurve.mm
void SpliceKitBRAWEnsureToneCurveModeIfNeeded(IBlackmagicRaw *codec,
    IBlackmagicRawClip *clip,
    IBlackmagicRawClipProcessingAttributes *attributes,
    NSNumber *saturation,
    NSNumber *contrast,
    NSNumber *highlights,
    NSNumber *shadows,
    NSString *path);

#pragma GCC visibility pop
#endif

#pragma GCC visibility push(hidden)

// SpliceKitBRAWWorkflowPlugins.mm
NSString *SpliceKitBRAWBundlePath(NSString *subpath);

#pragma GCC visibility pop

#endif
