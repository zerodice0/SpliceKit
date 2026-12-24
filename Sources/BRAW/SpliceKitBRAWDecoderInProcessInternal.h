//
//  SpliceKitBRAWDecoderInProcessInternal.h
//  Defines the in-process decoder state and private session callbacks.
//

#ifndef SpliceKitBRAWDecoderInProcessInternal_h
#define SpliceKitBRAWDecoderInProcessInternal_h

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTDecompressionProperties.h>
#import <Accelerate/Accelerate.h>
#include "../../Plugins/BRAW/Sources/Private/CMBaseObjectSPI.h"
#include "../../Plugins/BRAW/Sources/Private/VTVideoDecoderSPI.h"
#include <mutex>
#include <string>
#include <vector>
#include <new>
#include <cmath>

// -------- Host-side helpers defined in Sources/BRAW ----------------------
// Same dylib → direct link, no dlsym. These match the signatures declared
// at extern "C" in Sources/BRAW.
extern "C" {

BOOL SpliceKitBRAW_ReadClipMetadata(CFStringRef pathRef,
                                    uint32_t *width,
                                    uint32_t *height,
                                    float *frameRate,
                                    uint64_t *frameCount);

BOOL SpliceKitBRAW_DecodeFrameIntoPixelBufferEye(CFStringRef pathRef,
                                                  uint32_t frameIndex,
                                                  uint32_t scaleHint,
                                                  int eyeIndex,
                                                  CVPixelBufferRef pixelBuffer,
                                                  uint32_t *outWidth,
                                                  uint32_t *outHeight);

BOOL SpliceKitBRAW_GetScaledDimensions(CFStringRef pathRef,
                                        uint32_t scaleHint,
                                        uint32_t *outWidth,
                                        uint32_t *outHeight);

void SpliceKitBRAW_ReleaseClip(CFStringRef pathRef);

NSString *SpliceKitBRAWLookupPathForFormatDescription(CMFormatDescriptionRef fd);

int SpliceKitBRAWLookupEyeForFormatDescription(CMFormatDescriptionRef fd);
}

namespace splicekit_braw_decoder {

struct BRAWDecoderInstance {
    CFAllocatorRef allocator { nullptr };
    VTVideoDecoderSession session { nullptr };
    CMVideoFormatDescriptionRef formatDescription { nullptr };
    CFStringRef currentPath { nullptr };
    int eyeIndex { -1 };           // -1 = mono, 0 = left, 1 = right
    uint32_t width { 0 };
    uint32_t height { 0 };
    uint32_t sourceWidth { 0 };
    uint32_t sourceHeight { 0 };
    uint32_t reducedRequestWidth { 0 };
    uint32_t reducedRequestHeight { 0 };
    uint32_t scaleWidths[4] { 0, 0, 0, 0 };
    uint32_t scaleHeights[4] { 0, 0, 0, 0 };
    bool scaleDimensionsKnown[4] { false, false, false, false };
    uint32_t lastLoggedScaleHint { 0xffffffffu };
    float frameRate { 24.0f };
    uint64_t frameCount { 0 };
    CMTime frameDuration { kCMTimeInvalid };
    CFMutableDictionaryRef supportedProperties { nullptr };
    std::mutex decodeMutex;

    explicit BRAWDecoderInstance(CFAllocatorRef inAllocator)
        : allocator((CFAllocatorRef)CFRetain(inAllocator ?: kCFAllocatorDefault))
    {
        supportedProperties = CFDictionaryCreateMutable(
            allocator, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (supportedProperties) {
            CFDictionaryRef placeholder = CFDictionaryCreate(
                allocator, nullptr, nullptr, 0,
                &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            if (placeholder) {
                CFDictionaryAddValue(supportedProperties, kVTDecompressionPropertyKey_SupportedPixelFormatsOrderedByQuality, placeholder);
                CFDictionaryAddValue(supportedProperties, kVTDecompressionPropertyKey_SupportedPixelFormatsOrderedByPerformance, placeholder);
                CFDictionaryAddValue(supportedProperties, kVTDecompressionPropertyKey_PixelFormatsWithReducedResolutionSupport, placeholder);
                CFDictionaryAddValue(supportedProperties, kVTDecompressionPropertyKey_ContentHasInterframeDependencies, placeholder);
                CFDictionaryAddValue(supportedProperties, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, placeholder);
                CFRelease(placeholder);
            }
        }
    }

    ~BRAWDecoderInstance() {
        closeRuntime();
        if (supportedProperties) CFRelease(supportedProperties);
        if (allocator) CFRelease(allocator);
    }

    void closeRuntime() {
        if (formatDescription) { CFRelease(formatDescription); formatDescription = nullptr; }
        if (currentPath) {
            SpliceKitBRAW_ReleaseClip(currentPath);
            CFRelease(currentPath);
            currentPath = nullptr;
        }
        session = nullptr;
    }
};

template<typename T>
static T *storage(CMBaseObjectRef object) {
    return static_cast<T *>(CMBaseObjectGetDerivedStorage(object));
}

static inline BRAWDecoderInstance *instanceFromRef(VTVideoDecoderRef decoder) {
    return storage<BRAWDecoderInstance>(reinterpret_cast<CMBaseObjectRef>(decoder));
}

#pragma GCC visibility push(hidden)

// SpliceKitBRAWDecoderInProcess.mm
CFStringRef copyClipPathForFormatDescription(CMVideoFormatDescriptionRef fd);
bool populateFromFormatDescription(BRAWDecoderInstance *d,
    CMVideoFormatDescriptionRef fd,
    CFStringRef path);

// SpliceKitBRAWDecoderInProcessFrames.mm
OSStatus startDecoderSession(VTVideoDecoderRef decoderRef,
    VTVideoDecoderSession session,
    CMVideoFormatDescriptionRef fd);
OSStatus decodeFrame(VTVideoDecoderRef decoderRef,
    VTVideoDecoderFrame frame,
    CMSampleBufferRef sampleBuffer,
    VTDecodeFrameFlags flags,
    VTDecodeInfoFlags *infoFlagsOut);

#pragma GCC visibility pop

} // namespace splicekit_braw_decoder

#endif
