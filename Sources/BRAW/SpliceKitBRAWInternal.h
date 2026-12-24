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

#endif
