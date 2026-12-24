//
//  BRAWVideoDecoderInternal.h
//  Defines the decoder state and private codec session interface.
//

#ifndef BRAWVideoDecoderInternal_h
#define BRAWVideoDecoderInternal_h

#include "BRAWCommon.h"
#include <Accelerate/Accelerate.h>
#include <CoreMedia/CMSampleBuffer.h>
#include <CoreVideo/CVPixelBuffer.h>
#include <VideoToolbox/VTDecompressionProperties.h>
#include "Private/VTVideoDecoderSPI.h"
#include <condition_variable>
#include <cmath>
#include <dlfcn.h>
#include <mutex>
#include <pthread.h>
#include <unistd.h>
#include <vector>

namespace SpliceKitBRAW {

template<typename T>
class ComPtr {
public:
    ComPtr() = default;
    ~ComPtr() { reset(); }

    T *get() const { return m_ptr; }
    T **out()
    {
        reset();
        return &m_ptr;
    }
    T *operator->() const { return m_ptr; }
    explicit operator bool() const { return m_ptr != nullptr; }

    void reset(T *value = nullptr)
    {
        if (m_ptr) {
            m_ptr->Release();
        }
        m_ptr = value;
    }

private:
    T *m_ptr { nullptr };
};

struct DecodeContext {
    std::mutex mutex;
    std::condition_variable cv;
    bool finished { false };
    HRESULT readResult { E_FAIL };
    HRESULT processResult { E_FAIL };
    std::string error;
    std::vector<uint8_t> bytes;
    uint32_t width { 0 };
    uint32_t height { 0 };
    uint32_t resourceSizeBytes { 0 };
};

class DecoderCallback final : public IBlackmagicRawCallback {
public:
    void Begin(DecodeContext *context)
    {
        std::lock_guard<std::mutex> lock(m_contextMutex);
        m_context = context;
    }

    void End()
    {
        std::lock_guard<std::mutex> lock(m_contextMutex);
        m_context = nullptr;
    }

    void ReadComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawFrame *frame) override
    {
        Log(@"decoder", @"ReadComplete enter result=0x%08X job=%p frame=%p",
            (uint32_t)result, job, frame);
        DecodeContext *context = SnapshotContext();
        if (job) {
            job->Release();
        }
        if (!context) {
            Log(@"decoder", @"ReadComplete no live context");
            return;
        }

        {
            std::lock_guard<std::mutex> lock(context->mutex);
            context->readResult = result;
        }

        if (result != S_OK || !frame) {
            Fail(context, "ReadComplete failed", result);
            return;
        }

        // Match the probe's known-good settings. Full-resolution BGRAU8 at 6144x3456
        // may be triggering SDK pipeline issues on worker threads; half-res RGBAU8
        // is what braw.probe uses successfully from the host side.
        frame->SetResolutionScale(blackmagicRawResolutionScaleHalf);
        frame->SetResourceFormat(blackmagicRawResourceFormatRGBAU8);

        IBlackmagicRawJob *decodeJob = nullptr;
        HRESULT decodeStatus = frame->CreateJobDecodeAndProcessFrame(nullptr, nullptr, &decodeJob);
        Log(@"decoder", @"CreateJobDecodeAndProcessFrame=0x%08X decodeJob=%p",
            (uint32_t)decodeStatus, decodeJob);
        if (decodeStatus != S_OK || !decodeJob) {
            if (decodeJob) {
                decodeJob->Release();
            }
            Fail(context, "CreateJobDecodeAndProcessFrame failed", decodeStatus);
            return;
        }

        decodeStatus = decodeJob->Submit();
        Log(@"decoder", @"decodeJob Submit=0x%08X", (uint32_t)decodeStatus);
        decodeJob->Release();
        if (decodeStatus != S_OK) {
            Fail(context, "Decode job submit failed", decodeStatus);
        }
    }

    void DecodeComplete(IBlackmagicRawJob *job, HRESULT) override
    {
        if (job) {
            job->Release();
        }
    }

    // Mirror the simpler, proven probe pattern. The decoder callback is always
    // called from a BRAW worker thread; keep the body tight and do nothing that
    // depends on decoder-level state other than the DecodeContext pointer.
    void ProcessComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawProcessedImage *processedImage) override
    {
        DecodeContext *context = SnapshotContext();

        if (result == S_OK && processedImage && context) {
            uint32_t width = 0, height = 0, sizeBytes = 0;
            void *resource = nullptr;
            processedImage->GetWidth(&width);
            processedImage->GetHeight(&height);
            processedImage->GetResourceSizeBytes(&sizeBytes);
            processedImage->GetResource(&resource);

            std::lock_guard<std::mutex> lock(context->mutex);
            context->processResult = result;
            context->width = width;
            context->height = height;
            context->resourceSizeBytes = sizeBytes;
            if (resource && sizeBytes > 0 && sizeBytes <= 512u * 1024u * 1024u) {
                const uint8_t *bytes = static_cast<const uint8_t *>(resource);
                try {
                    context->bytes.assign(bytes, bytes + sizeBytes);
                } catch (...) {
                    context->error = "failed to copy processed image bytes";
                }
            } else {
                context->error = "processed image returned invalid resource";
            }
            context->finished = true;
            context->cv.notify_all();
        } else if (context) {
            std::lock_guard<std::mutex> lock(context->mutex);
            context->processResult = result;
            context->error = "ProcessComplete failed";
            context->finished = true;
            context->cv.notify_all();
        }

        if (job) {
            job->Release();
        }
    }

    void TrimProgress(IBlackmagicRawJob *, float) override {}
    void TrimComplete(IBlackmagicRawJob *, HRESULT) override {}
    void SidecarMetadataParseWarning(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void SidecarMetadataParseError(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void PreparePipelineComplete(void *, HRESULT) override {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID *) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef(void) override { return 1; }
    ULONG STDMETHODCALLTYPE Release(void) override { return 1; }

private:
    DecodeContext *SnapshotContext()
    {
        std::lock_guard<std::mutex> lock(m_contextMutex);
        return m_context;
    }

    void Fail(DecodeContext *context, const char *message, HRESULT status)
    {
        std::lock_guard<std::mutex> lock(context->mutex);
        context->error = [[NSString stringWithFormat:@"%s %@", message, DescribeHRESULT(status)] UTF8String];
        context->finished = true;
        context->cv.notify_all();
    }

    std::mutex m_contextMutex;
    DecodeContext *m_context { nullptr };
};

struct BRAWVideoDecoder {
    CFAllocatorRef allocator { nullptr };
    VTVideoDecoderSession session { nullptr };
    CMVideoFormatDescriptionRef formatDescription { nullptr };
    CFStringRef currentPath { nullptr };
    // -1 = monoscopic; 0 = left eye; 1 = right eye. Resolved once at session
    // start via the 'seye' extension atom on the FD (for stereoscopic BRAWs
    // shimmed with multi-trak stereo support), and passed to the host on
    // every per-frame decode call.
    int eyeIndex { -1 };
    ClipInfo info {};
    uint32_t sourceWidth { 0 };
    uint32_t sourceHeight { 0 };
    uint32_t reducedRequestWidth { 0 };
    uint32_t reducedRequestHeight { 0 };
    uint32_t scaleWidths[4] { 0, 0, 0, 0 };
    uint32_t scaleHeights[4] { 0, 0, 0, 0 };
    bool scaleDimensionsKnown[4] { false, false, false, false };
    uint32_t lastLoggedScaleHint { 0xffffffffu };
    ComPtr<IBlackmagicRawFactory> factory;
    ComPtr<IBlackmagicRaw> codec;
    ComPtr<IBlackmagicRawConfiguration> configuration;
    ComPtr<IBlackmagicRawClip> clip;
    DecoderCallback callback;
    CFMutableDictionaryRef supportedProperties { nullptr };
    std::mutex decodeMutex;

    explicit BRAWVideoDecoder(CFAllocatorRef inAllocator)
        : allocator((CFAllocatorRef)CFRetain(inAllocator ?: kCFAllocatorDefault))
    {
        supportedProperties = CFDictionaryCreateMutable(
            allocator,
            0,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        if (supportedProperties) {
            CFDictionaryRef placeholder = CFDictionaryCreate(
                allocator,
                nullptr,
                nullptr,
                0,
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks);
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

    ~BRAWVideoDecoder()
    {
        CloseRuntime();
        if (supportedProperties) {
            CFRelease(supportedProperties);
        }
        if (allocator) {
            CFRelease(allocator);
        }
    }

    void CloseRuntime();
};

typedef int (*SpliceKitBRAWLookupEyeFn)(CMFormatDescriptionRef);

// Host-side decode helpers, resolved via dlsym. The pixel-buffer variant is
// the preferred zero-copy path: the host runs the BRAW Metal pipeline and
// GPU-blits the result straight into our IOSurface-backed pool buffer. The
// bytes variant is the legacy fallback when Metal isn't available on the
// device or the host build doesn't export the new symbol.
typedef BOOL (*SKBRAWHostDecodeFn)(CFStringRef, uint32_t, uint32_t, uint32_t,
                                    uint32_t *, uint32_t *, uint32_t *, void **);

typedef BOOL (*SKBRAWHostDecodeIntoPBFn)(CFStringRef, uint32_t, uint32_t,
                                          CVPixelBufferRef, uint32_t *, uint32_t *);

// Eye-aware variant — caller passes eyeIndex (0 = left, 1 = right, -1 = mono)
// so the host can select the correct view via IBlackmagicRawClipImmersiveVideo
// for stereoscopic/immersive clips. Missing from older host builds; we
// fall back to the monoscopic variant when unavailable.
typedef BOOL (*SKBRAWHostDecodeIntoPBEyeFn)(CFStringRef, uint32_t, uint32_t,
                                             int, CVPixelBufferRef,
                                             uint32_t *, uint32_t *);

#pragma GCC visibility push(hidden)

// BRAWVideoDecoderRuntime.mm
bool ConfigureDecoderRuntime(BRAWVideoDecoder *decoder, CFStringRef filePath, CMVideoFormatDescriptionRef fdHint);
SpliceKitBRAWLookupEyeFn ResolveHostLookupEyeFunction();
CFStringRef ResolveClipPathForFormatDescription(CMFormatDescriptionRef formatDescription);
SKBRAWHostDecodeFn ResolveHostDecodeFn();
SKBRAWHostDecodeIntoPBFn ResolveHostDecodeIntoPBFn();
SKBRAWHostDecodeIntoPBEyeFn ResolveHostDecodeIntoPBEyeFn();
bool ScaleDimensions(BRAWVideoDecoder *decoder,
    uint32_t scaleHint,
    uint32_t *outWidth,
    uint32_t *outHeight);
uint32_t ScaleHintForDecode(BRAWVideoDecoder *decoder, VTDecodeFrameFlags flags);

template<typename T>
static T *Storage(CMBaseObjectRef object)
{
    return static_cast<T *>(CMBaseObjectGetDerivedStorage(object));
}

static inline BRAWVideoDecoder *DecoderFromRef(VTVideoDecoderRef decoder)
{
    return Storage<BRAWVideoDecoder>(reinterpret_cast<CMBaseObjectRef>(decoder));
}

#pragma GCC visibility pop

} // namespace SpliceKitBRAW

#pragma GCC visibility push(hidden)

// BRAWVideoDecoder.mm
CFDictionaryRef CreatePixelBufferAttributes(CFAllocatorRef allocator, const SpliceKitBRAW::ClipInfo &info);

// BRAWVideoDecoderFrames.mm
OSStatus DecodeFrame(VTVideoDecoderRef decoderRef, VTVideoDecoderFrame frame, CMSampleBufferRef sampleBuffer, VTDecodeFrameFlags flags, VTDecodeInfoFlags *infoFlagsOut);

#pragma GCC visibility pop

#endif
