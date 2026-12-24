//
//  BRAWVideoDecoder.mm
//  Registers the VideoToolbox decoder and implements its session and frame callbacks.
//

#import "BRAWVideoDecoderInternal.h"

using namespace SpliceKitBRAW;

namespace {

__attribute__((constructor))
static void BRAWVideoDecoderBundleDidLoad()
{
    Log(@"decoder", @"bundle loaded pid=%d", getpid());
}

#if defined(__x86_64__)
constexpr size_t kCMBasePadSize = 4;
#else
constexpr size_t kCMBasePadSize = 0;
#endif

struct AlignedBaseClass {
    uint8_t pad[kCMBasePadSize];
    CMBaseClass baseClass;
};

template<typename T>
static T *Storage(CMBaseObjectRef object)
{
    return static_cast<T *>(CMBaseObjectGetDerivedStorage(object));
}

static BRAWVideoDecoder *DecoderFromRef(VTVideoDecoderRef decoder)
{
    return Storage<BRAWVideoDecoder>(reinterpret_cast<CMBaseObjectRef>(decoder));
}

static CFArrayRef CopySupportedPixelFormatArray(CFAllocatorRef allocator)
{
    int32_t value = kCVPixelFormatType_32BGRA;
    CFNumberRef number = CFNumberCreate(allocator ?: kCFAllocatorDefault, kCFNumberSInt32Type, &value);
    if (!number) {
        return nullptr;
    }
    const void *values[1] = { number };
    CFArrayRef array = CFArrayCreate(allocator ?: kCFAllocatorDefault, values, 1, &kCFTypeArrayCallBacks);
    CFRelease(number);
    return array;
}

static CFStringRef CopyDecoderDebugDescription(CMBaseObjectRef)
{
    return CFSTR("SpliceKit BRAW decoder");
}

static OSStatus InvalidateDecoder(CMBaseObjectRef object)
{
    BRAWVideoDecoder *decoder = Storage<BRAWVideoDecoder>(object);
    if (!decoder) {
        return paramErr;
    }
    decoder->CloseRuntime();
    return noErr;
}

static void FinalizeDecoder(CMBaseObjectRef object)
{
    Storage<BRAWVideoDecoder>(object)->~BRAWVideoDecoder();
}

static OSStatus DecoderCopyProperty(CMBaseObjectRef object, CFStringRef key, CFAllocatorRef allocator, void *valueOut)
{
    BRAWVideoDecoder *decoder = Storage<BRAWVideoDecoder>(object);
    if (!decoder || !key || !valueOut) {
        return paramErr;
    }

    if (CFEqual(key, kVTDecompressionPropertyKey_SupportedPixelFormatsOrderedByQuality) ||
        CFEqual(key, kVTDecompressionPropertyKey_SupportedPixelFormatsOrderedByPerformance) ||
        CFEqual(key, kVTDecompressionPropertyKey_PixelFormatsWithReducedResolutionSupport)) {
        *reinterpret_cast<CFArrayRef *>(valueOut) = CopySupportedPixelFormatArray(allocator ?: decoder->allocator);
        return *reinterpret_cast<CFArrayRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    if (CFEqual(key, kVTDecompressionPropertyKey_ContentHasInterframeDependencies) ||
        CFEqual(key, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder)) {
        *reinterpret_cast<CFBooleanRef *>(valueOut) = kCFBooleanFalse;
        return noErr;
    }

    return kCMBaseObjectError_ValueNotAvailable;
}

static const AlignedBaseClass kDecoderBaseClass = {
    {},
    {
        kCMBaseObject_ClassVersion_1,
        sizeof(BRAWVideoDecoder),
        nullptr,
        InvalidateDecoder,
        FinalizeDecoder,
        CopyDecoderDebugDescription,
        DecoderCopyProperty,
        nullptr,
        nullptr,
        nullptr,
    }
};

static OSStatus StartDecoderSession(VTVideoDecoderRef decoderRef, VTVideoDecoderSession session, CMVideoFormatDescriptionRef formatDescription);
static OSStatus DecodeFrame(VTVideoDecoderRef decoderRef, VTVideoDecoderFrame frame, CMSampleBufferRef sampleBuffer, VTDecodeFrameFlags, VTDecodeInfoFlags *infoFlagsOut);
static OSStatus CopySupportedPropertyDictionary(VTVideoDecoderRef decoderRef, CFDictionaryRef *dictionaryOut);
static OSStatus SetDecoderProperties(VTVideoDecoderRef, CFDictionaryRef);
static OSStatus CopySerializableProperties(VTVideoDecoderRef, CFDictionaryRef *dictionaryOut);
static Boolean CanAcceptFormatDescription(VTVideoDecoderRef decoderRef, CMVideoFormatDescriptionRef formatDescription);
static OSStatus FinishDelayedFrames(VTVideoDecoderRef);

static const VTVideoDecoderClass kDecoderClass = {
    kVTVideoDecoder_ClassVersion_1,
    StartDecoderSession,
    DecodeFrame,
    CopySupportedPropertyDictionary,
    SetDecoderProperties,
    CopySerializableProperties,
    CanAcceptFormatDescription,
    FinishDelayedFrames,
    nullptr,
    nullptr,
    nullptr,
};

static const VTVideoDecoderVTable kDecoderVTable = {
    { nullptr, &kDecoderBaseClass.baseClass },
    &kDecoderClass,
};

static CFDictionaryRef CreatePixelBufferAttributes(CFAllocatorRef allocator, const ClipInfo &info)
{
    int32_t width = (int32_t)info.width;
    int32_t height = (int32_t)info.height;
    int32_t pixelFormat = kCVPixelFormatType_32BGRA;
    CFNumberRef widthNumber = CFNumberCreate(allocator, kCFNumberSInt32Type, &width);
    CFNumberRef heightNumber = CFNumberCreate(allocator, kCFNumberSInt32Type, &height);
    CFNumberRef pixelFormatNumber = CFNumberCreate(allocator, kCFNumberSInt32Type, &pixelFormat);
    CFMutableDictionaryRef ioSurface = CFDictionaryCreateMutable(
        allocator,
        0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    // Metal compatibility is required so the host-side zero-copy path can wrap
    // this pixel buffer's IOSurface as an MTLTexture (via CVMetalTextureCache)
    // and GPU-blit decoded pixels into it.
    const void *keys[5] = {
        kCVPixelBufferWidthKey,
        kCVPixelBufferHeightKey,
        kCVPixelBufferPixelFormatTypeKey,
        kCVPixelBufferIOSurfacePropertiesKey,
        kCVPixelBufferMetalCompatibilityKey,
    };
    const void *values[5] = {
        widthNumber,
        heightNumber,
        pixelFormatNumber,
        ioSurface,
        kCFBooleanTrue,
    };
    CFDictionaryRef attributes = CFDictionaryCreate(
        allocator,
        keys,
        values,
        5,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (widthNumber) CFRelease(widthNumber);
    if (heightNumber) CFRelease(heightNumber);
    if (pixelFormatNumber) CFRelease(pixelFormatNumber);
    if (ioSurface) CFRelease(ioSurface);
    return attributes;
}

static bool ExtractFrameIndex(CMSampleBufferRef sampleBuffer, uint32_t &frameIndexOut)
{
    if (!sampleBuffer || CMSampleBufferGetNumSamples(sampleBuffer) < 1) {
        return false;
    }

    CMBlockBufferRef dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!dataBuffer) {
        return false;
    }

    // Our format reader produces 4-byte synthetic sample buffers that carry the
    // frame index. Real BRAW frame bytes coming from AVFoundation's QT reader are
    // much larger, so the size check disambiguates the two routing paths.
    size_t totalSize = CMBlockBufferGetDataLength(dataBuffer);
    if (totalSize != sizeof(uint32_t)) {
        return false;
    }

    CMBlockBufferRef contiguous = nullptr;
    if (!CMBlockBufferIsRangeContiguous(dataBuffer, 0, 0)) {
        if (CMBlockBufferCreateContiguous(kCFAllocatorDefault, dataBuffer, kCFAllocatorDefault, nullptr, 0, 0, 0, &contiguous) != noErr || !contiguous) {
            return false;
        }
        dataBuffer = contiguous;
    }

    char *data = nullptr;
    OSStatus status = CMBlockBufferGetDataPointer(dataBuffer, 0, nullptr, nullptr, &data);
    if (contiguous) {
        CFRelease(contiguous);
    }
    if (status != noErr || !data) {
        return false;
    }

    memcpy(&frameIndexOut, data, sizeof(frameIndexOut));
    return true;
}

static CVPixelBufferRef CreatePixelBuffer(BRAWVideoDecoder *decoder,
                                          uint32_t width,
                                          uint32_t height,
                                          bool allowSessionPool)
{
    CVPixelBufferRef pixelBuffer = nullptr;
    if (allowSessionPool) {
        CVPixelBufferPoolRef pool = decoder->session ? VTDecoderSessionGetPixelBufferPool(decoder->session) : nullptr;
        if (pool && CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == noErr && pixelBuffer) {
            return pixelBuffer;
        }
    }

    ClipInfo outputInfo = decoder->info;
    outputInfo.width = width;
    outputInfo.height = height;
    CFDictionaryRef attributes = CreatePixelBufferAttributes(decoder->allocator, outputInfo);
    CVReturn status = CVPixelBufferCreate(
        decoder->allocator,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attributes,
        &pixelBuffer);
    if (attributes) {
        CFRelease(attributes);
    }
    if (status != kCVReturnSuccess) {
        return nullptr;
    }
    return pixelBuffer;
}

static CVPixelBufferRef CreatePixelBuffer(BRAWVideoDecoder *decoder)
{
    return CreatePixelBuffer(decoder, decoder->info.width, decoder->info.height, true);
}

static OSStatus StartDecoderSession(VTVideoDecoderRef decoderRef, VTVideoDecoderSession session, CMVideoFormatDescriptionRef formatDescription)
{
    BRAWVideoDecoder *decoder = DecoderFromRef(decoderRef);
    if (!decoder || !session || !formatDescription) {
        return paramErr;
    }

    std::lock_guard<std::mutex> lock(decoder->decodeMutex);
    CFStringRef path = ResolveClipPathForFormatDescription(formatDescription);
    if (!path) {
        Log(@"decoder", @"no path for format description (no BrwP atom and no host-side registration)");
        return kVTVideoDecoderBadDataErr;
    }

    bool ready = ConfigureDecoderRuntime(decoder, path, formatDescription);
    CFRelease(path);
    if (!ready) {
        return kVTVideoDecoderBadDataErr;
    }

    decoder->session = session;
    if (decoder->formatDescription) {
        CFRelease(decoder->formatDescription);
    }
    decoder->formatDescription = (CMVideoFormatDescriptionRef)CFRetain(formatDescription);

    // Resolve eye index once per session from the FD's 'seye' extension atom.
    // Monoscopic clips have no seye atom, so this returns -1 — that value flows
    // through the host decode calls as "don't use immersive SDK", preserving
    // the existing single-eye path for non-stereo BRAWs.
    decoder->eyeIndex = -1;
    if (SpliceKitBRAWLookupEyeFn lookupEye = ResolveHostLookupEyeFunction()) {
        decoder->eyeIndex = lookupEye(formatDescription);
        if (decoder->eyeIndex >= 0) {
            Log(@"decoder", @"session eye=%d for %@", decoder->eyeIndex, CopyNSString(decoder->currentPath));
        }
    }

    CFDictionaryRef pixelBufferAttributes = CreatePixelBufferAttributes(decoder->allocator, decoder->info);
    if (pixelBufferAttributes) {
        VTDecoderSessionSetPixelBufferAttributes(session, pixelBufferAttributes);
        CFRelease(pixelBufferAttributes);
    }

    Log(@"decoder", @"session ready for %@ (%ux%u %.3f fps)",
        CopyNSString(decoder->currentPath), decoder->info.width, decoder->info.height, decoder->info.frameRate);
    return noErr;
}

static uint32_t FrameIndexForSampleBuffer(const BRAWVideoDecoder *decoder, CMSampleBufferRef sampleBuffer)
{
    // Preferred: presentation time stamp → frame index using the clip's frame rate.
    CMSampleTimingInfo timing = {};
    if (CMSampleBufferGetSampleTimingInfo(sampleBuffer, 0, &timing) == noErr &&
        CMTIME_IS_NUMERIC(timing.presentationTimeStamp)) {
        uint64_t idx = FrameIndexForTime(timing.presentationTimeStamp, decoder->info);
        return (uint32_t)idx;
    }
    return 0;
}

static bool SKBRAWEnvFlag(const char *name, BOOL defaultValue)
{
    const char *env = getenv(name);
    if (!env) return defaultValue;
    return (env[0] == '1' || env[0] == 'Y' || env[0] == 'y');
}

// Real host-delegated decode is now the default. Set SPLICEKIT_BRAW_STUB_DECODE=1
// to fall back to gray placeholder frames (useful for isolating BRAW SDK
// issues from the format reader / session plumbing).
static bool SKBRAWStubDecodeEnabled()
{
    static BOOL value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        value = SKBRAWEnvFlag("SPLICEKIT_BRAW_STUB_DECODE", NO);
        if (!value) {
            value = [[NSUserDefaults standardUserDefaults] boolForKey:@"SpliceKitBRAWStubDecode"];
        }
    });
    return value;
}

// Host decode is on by default. Set SPLICEKIT_BRAW_HOST_DECODE=0 to disable
// (then the stub fallback emits gray frames).
static bool SKBRAWHostDecodeOptedIn()
{
    static BOOL value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        value = SKBRAWEnvFlag("SPLICEKIT_BRAW_HOST_DECODE", YES);
    });
    return value;
}

static void FillBytesSolid(CVPixelBufferRef pixelBuffer)
{
    if (!pixelBuffer) return;
    CVPixelBufferLockBaseAddress(pixelBuffer, 0);
    uint8_t *base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(pixelBuffer));
    size_t bpr = CVPixelBufferGetBytesPerRow(pixelBuffer);
    size_t h = CVPixelBufferGetHeight(pixelBuffer);
    if (base) {
        // kCVPixelFormatType_32BGRA. Fill with opaque mid-gray so a stubbed
        // frame is visibly distinct from a real decode.
        for (size_t row = 0; row < h; row++) {
            uint32_t *px = reinterpret_cast<uint32_t *>(base + row * bpr);
            size_t w = bpr / 4;
            for (size_t i = 0; i < w; i++) {
                px[i] = 0xFF808080;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
}

static void BlitBGRA_FromBGRA(uint8_t *dst, size_t dstBytesPerRow,
                               const uint8_t *src, size_t srcBytesPerRow,
                               size_t height)
{
    size_t copyBytes = std::min(dstBytesPerRow, srcBytesPerRow);
    for (size_t row = 0; row < height; row++) {
        memcpy(dst + row * dstBytesPerRow, src + row * srcBytesPerRow, copyBytes);
    }
}

static OSStatus EmitDecodedFrame_FromHostBytes(BRAWVideoDecoder *decoder,
                                                VTVideoDecoderFrame frame,
                                                uint32_t width,
                                                uint32_t height,
                                                uint32_t sizeBytes,
                                                const uint8_t *bytes)
{
    if (!bytes || width == 0 || height == 0 || sizeBytes == 0) {
        return kVTVideoDecoderBadDataErr;
    }

    bool fullSize = (width == decoder->info.width && height == decoder->info.height);
    CVPixelBufferRef pixelBuffer = CreatePixelBuffer(decoder, width, height, fullSize);
    if (!pixelBuffer) {
        Log(@"decoder", @"failed to get pixel buffer");
        return kVTAllocationFailedErr;
    }

    size_t pbW = CVPixelBufferGetWidth(pixelBuffer);
    size_t pbH = CVPixelBufferGetHeight(pixelBuffer);
    size_t pbBpr = CVPixelBufferGetBytesPerRow(pixelBuffer);
    size_t expectedSrcBpr = (size_t)width * 4;
    size_t srcBpr = height > 0 ? (sizeBytes / height) : expectedSrcBpr;

    static bool loggedOnce = false;
    if (!loggedOnce) {
        Log(@"decoder", @"pool buffer %zux%zu bpr=%zu, src %ux%u bpr=%zu (expected %zu)",
            pbW, pbH, pbBpr, width, height, srcBpr, expectedSrcBpr);
        loggedOnce = true;
    }

    // Sanity: the SDK promised RGBAU8 at w*h*4 bytes. Anything else means the
    // pipeline returned a non-CPU resource, or the format was downgraded without
    // our knowledge. Bailing out prevents writing nonsense into the IOSurface.
    if (srcBpr != expectedSrcBpr) {
        Log(@"decoder", @"srcBpr %zu != expected %zu; bailing", srcBpr, expectedSrcBpr);
        CFRelease(pixelBuffer);
        return kVTVideoDecoderBadDataErr;
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, 0);
    uint8_t *dst = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(pixelBuffer));

    size_t copyW = std::min<size_t>(width, pbW);
    size_t copyH = std::min<size_t>(height, pbH);

    // If the pool buffer is larger than the decoded frame (padded format
    // description), clear the whole surface first so the leftover strip on the
    // right/bottom doesn't show stale pixels from a previously recycled buffer.
    if (pbW > copyW || pbH > copyH) {
        memset(dst, 0, pbBpr * pbH);
    }

    // Host returns RGBAU8; pool buffer is 32BGRA. SIMD channel swap via vImage.
    vImage_Buffer srcBuf = { (void *)bytes, (vImagePixelCount)copyH, (vImagePixelCount)copyW, srcBpr };
    vImage_Buffer dstBuf = { dst, (vImagePixelCount)copyH, (vImagePixelCount)copyW, pbBpr };
    const uint8_t channelMap[4] = { 2, 1, 0, 3 };  // RGBA → BGRA
    vImage_Error err = vImagePermuteChannels_ARGB8888(&srcBuf, &dstBuf, channelMap, kvImageDoNotTile);
    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);

    if (err != kvImageNoError) {
        Log(@"decoder", @"vImagePermuteChannels failed %ld", (long)err);
        CFRelease(pixelBuffer);
        return kVTVideoDecoderBadDataErr;
    }

    OSStatus status = VTDecoderSessionEmitDecodedFrame(decoder->session, frame, noErr, 0, pixelBuffer);
    CFRelease(pixelBuffer);
    return status;
}

static OSStatus DecodeFrame(VTVideoDecoderRef decoderRef, VTVideoDecoderFrame frame, CMSampleBufferRef sampleBuffer, VTDecodeFrameFlags flags, VTDecodeInfoFlags *infoFlagsOut)
{
    BRAWVideoDecoder *decoder = DecoderFromRef(decoderRef);
    if (!decoder || !sampleBuffer) {
        return paramErr;
    }

    std::lock_guard<std::mutex> lock(decoder->decodeMutex);

    uint32_t frameIndex = 0;
    if (!ExtractFrameIndex(sampleBuffer, frameIndex)) {
        frameIndex = FrameIndexForSampleBuffer(decoder, sampleBuffer);
    }

    if (infoFlagsOut) *infoFlagsOut = 0;

    uint32_t scaleHint = ScaleHintForDecode(decoder, flags);
    uint32_t outputWidth = decoder->info.width;
    uint32_t outputHeight = decoder->info.height;
    if (scaleHint > 0 &&
        !ScaleDimensions(decoder, scaleHint, &outputWidth, &outputHeight)) {
        scaleHint = 0;
        outputWidth = decoder->info.width;
        outputHeight = decoder->info.height;
    }
    bool reducedOutput = (scaleHint > 0);
    if (decoder->lastLoggedScaleHint != scaleHint) {
        decoder->lastLoggedScaleHint = scaleHint;
        Log(@"decoder", @"%@ decode scale=%u output=%ux%u source=%ux%u fps=%.2f reducedRequest=%ux%u flags=0x%x",
            decoder->eyeIndex >= 0 ? @"immersive" : @"mono",
            scaleHint,
            outputWidth,
            outputHeight,
            decoder->sourceWidth,
            decoder->sourceHeight,
            (double)decoder->info.frameRate,
            decoder->reducedRequestWidth,
            decoder->reducedRequestHeight,
            (unsigned)flags);
    }

    // Stub path: safest default. Emits gray frames without touching BRAW SDK,
    // keeps FCP stable.
    if (SKBRAWStubDecodeEnabled()) {
        CVPixelBufferRef pb = CreatePixelBuffer(decoder);
        if (!pb) return kVTAllocationFailedErr;
        FillBytesSolid(pb);
        OSStatus s = VTDecoderSessionEmitDecodedFrame(decoder->session, frame, noErr, 0, pb);
        CFRelease(pb);
        return s;
    }

    if (SKBRAWHostDecodeOptedIn() && decoder->currentPath) {
        // Preferred path: zero-copy Metal. The host runs BRAW's Metal pipeline,
        // blits the result straight into this CVPixelBuffer's IOSurface via a
        // GPU blit command, and returns once the command buffer has completed.
        // No CPU memcpy of the ~170 MB frame, no vImage channel swap.
        // Prefer the eye-aware variant so stereoscopic/immersive clips route
        // the request through IBlackmagicRawClipImmersiveVideo for the correct
        // left/right view. For monoscopic clips eyeIndex is -1 and the host
        // falls through to the legacy CreateJobReadFrame path.
        if (SKBRAWHostDecodeIntoPBEyeFn hostDecodePBEye = ResolveHostDecodeIntoPBEyeFn()) {
            CVPixelBufferRef pb = CreatePixelBuffer(decoder, outputWidth, outputHeight, !reducedOutput);
            if (pb) {
                uint32_t w = 0, h = 0;
                BOOL ok = hostDecodePBEye(decoder->currentPath, frameIndex, scaleHint, decoder->eyeIndex, pb, &w, &h);
                if (ok) {
                    OSStatus s = VTDecoderSessionEmitDecodedFrame(decoder->session, frame, noErr, 0, pb);
                    CFRelease(pb);
                    return s;
                }
                CFRelease(pb);
                Log(@"decoder", @"host decode-into-PB-eye failed frame=%u eye=%d; falling back", frameIndex, decoder->eyeIndex);
            }
        } else if (SKBRAWHostDecodeIntoPBFn hostDecodePB = ResolveHostDecodeIntoPBFn()) {
            // Older host build without eye-aware export — fall back to mono.
            CVPixelBufferRef pb = CreatePixelBuffer(decoder, outputWidth, outputHeight, !reducedOutput);
            if (pb) {
                uint32_t w = 0, h = 0;
                BOOL ok = hostDecodePB(decoder->currentPath, frameIndex, scaleHint, pb, &w, &h);
                if (ok) {
                    OSStatus s = VTDecoderSessionEmitDecodedFrame(decoder->session, frame, noErr, 0, pb);
                    CFRelease(pb);
                    return s;
                }
                CFRelease(pb);
                Log(@"decoder", @"host decode-into-PB failed frame=%u; falling back to bytes path", frameIndex);
            }
        }

        // Fallback: CPU-bytes path. Slower but still correct.
        if (SKBRAWHostDecodeFn hostDecode = ResolveHostDecodeFn()) {
            uint32_t w = 0, h = 0, sz = 0;
            void *hostBytes = nullptr;
            BOOL ok = hostDecode(decoder->currentPath, frameIndex, scaleHint, 0, &w, &h, &sz, &hostBytes);
            if (ok && hostBytes && sz > 0) {
                OSStatus status = EmitDecodedFrame_FromHostBytes(decoder, frame, w, h, sz, (const uint8_t *)hostBytes);
                free(hostBytes);
                return status;
            }
            if (hostBytes) free(hostBytes);
            Log(@"decoder", @"host decode-bytes failed frame=%u", frameIndex);
        }
    }

    // Nothing handled the frame — emit gray as a last-resort so the session
    // doesn't starve the pipeline.
    CVPixelBufferRef pb = CreatePixelBuffer(decoder);
    if (!pb) return kVTAllocationFailedErr;
    FillBytesSolid(pb);
    OSStatus s = VTDecoderSessionEmitDecodedFrame(decoder->session, frame, noErr, 0, pb);
    CFRelease(pb);
    return s;
}

static OSStatus CopySupportedPropertyDictionary(VTVideoDecoderRef decoderRef, CFDictionaryRef *dictionaryOut)
{
    BRAWVideoDecoder *decoder = DecoderFromRef(decoderRef);
    if (!decoder || !dictionaryOut || !decoder->supportedProperties) {
        return paramErr;
    }
    *dictionaryOut = CFDictionaryCreateCopy(decoder->allocator, decoder->supportedProperties);
    return *dictionaryOut ? noErr : kCMBaseObjectError_ValueNotAvailable;
}

static bool CopyUInt32FromDictionary(CFDictionaryRef dictionary, CFStringRef key, uint32_t *outValue)
{
    if (!dictionary || !key || !outValue) return false;
    CFTypeRef value = CFDictionaryGetValue(dictionary, key);
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) return false;
    int64_t parsed = 0;
    if (!CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &parsed) || parsed <= 0) {
        return false;
    }
    *outValue = (uint32_t)std::min<int64_t>(parsed, UINT32_MAX);
    return true;
}

static OSStatus SetDecoderProperties(VTVideoDecoderRef decoderRef, CFDictionaryRef properties)
{
    BRAWVideoDecoder *decoder = DecoderFromRef(decoderRef);
    if (!decoder) return paramErr;
    if (!properties) return noErr;

    std::lock_guard<std::mutex> lock(decoder->decodeMutex);
    CFTypeRef reduced = CFDictionaryGetValue(properties, kVTDecompressionPropertyKey_ReducedResolutionDecode);
    if (!reduced) {
        return noErr;
    }

    uint32_t width = 0;
    uint32_t height = 0;
    if (CFGetTypeID(reduced) == CFDictionaryGetTypeID() &&
        CopyUInt32FromDictionary((CFDictionaryRef)reduced, kVTDecompressionResolutionKey_Width, &width) &&
        CopyUInt32FromDictionary((CFDictionaryRef)reduced, kVTDecompressionResolutionKey_Height, &height)) {
        decoder->reducedRequestWidth = width;
        decoder->reducedRequestHeight = height;
    } else {
        decoder->reducedRequestWidth = 0;
        decoder->reducedRequestHeight = 0;
    }
    decoder->lastLoggedScaleHint = 0xffffffffu;
    return noErr;
}

static OSStatus CopySerializableProperties(VTVideoDecoderRef decoderRef, CFDictionaryRef *dictionaryOut)
{
    if (!dictionaryOut) {
        return paramErr;
    }
    BRAWVideoDecoder *decoder = DecoderFromRef(decoderRef);
    *dictionaryOut = CFDictionaryCreate(
        decoder ? decoder->allocator : kCFAllocatorDefault,
        nullptr,
        nullptr,
        0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    return *dictionaryOut ? noErr : kCMBaseObjectError_ValueNotAvailable;
}

static Boolean CanAcceptFormatDescription(VTVideoDecoderRef decoderRef, CMVideoFormatDescriptionRef formatDescription)
{
    if (!formatDescription) {
        return false;
    }
    FourCharCode subType = CMFormatDescriptionGetMediaSubType(formatDescription);
    if (subType != kCodecType && subType != 'brxq' && subType != 'brst' &&
        subType != 'brvn' && subType != 'brs2' && subType != 'brxh') {
        return false;
    }

    BRAWVideoDecoder *decoder = DecoderFromRef(decoderRef);

    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(formatDescription);
    char fcc[5] = { (char)((subType >> 24) & 0xff), (char)((subType >> 16) & 0xff),
                    (char)((subType >> 8) & 0xff), (char)(subType & 0xff), 0 };

    // If VideoToolbox is probing whether it can keep using this decoder across
    // a session boundary, we MUST verify that the new format description still
    // points at the same .braw clip we previously bound to. Otherwise VT will
    // reuse the session and decode the wrong file.
    //
    // When the decoder has no bound clip yet, accept if we can resolve any path
    // (either from a BrwP atom or the host's path registry). If resolution
    // fails entirely, reject so VT knows to surface the error rather than
    // fall back on stale decoder state.
    CFStringRef resolved = ResolveClipPathForFormatDescription(formatDescription);

    if (decoder && decoder->currentPath) {
        Boolean sameClip = resolved ? CFEqual(resolved, decoder->currentPath) : false;
        Log(@"decoder", @"canAccept fcc=%s fd=%p dims=%dx%d resolved=%@ currentPath=%@ -> %s",
            fcc, formatDescription, dims.width, dims.height,
            resolved ? CopyNSString(resolved) : @"<nil>",
            CopyNSString(decoder->currentPath),
            sameClip ? "accept" : "reject");
        if (resolved) CFRelease(resolved);
        return sameClip;
    }

    Boolean haveAPath = resolved != nullptr;
    Log(@"decoder", @"canAccept fcc=%s fd=%p dims=%dx%d resolved=%@ (fresh decoder) -> %s",
        fcc, formatDescription, dims.width, dims.height,
        resolved ? CopyNSString(resolved) : @"<nil>",
        haveAPath ? "accept" : "reject");
    if (resolved) CFRelease(resolved);
    return haveAPath;
}

static OSStatus FinishDelayedFrames(VTVideoDecoderRef)
{
    return noErr;
}

} // namespace

extern "C" __attribute__((visibility("default")))
OSStatus BRAWVideoDecoder_CreateInstance(FourCharCode, CFAllocatorRef allocator, VTVideoDecoderRef *decoderOut)
{
    if (!decoderOut) {
        return paramErr;
    }

    Log(@"decoder", @"factory createInstance");

    VTVideoDecoderRef decoder = nullptr;
    OSStatus status = CMDerivedObjectCreate(
        allocator ?: kCFAllocatorDefault,
        &kDecoderVTable.base,
        VTVideoDecoderGetClassID(),
        reinterpret_cast<CMBaseObjectRef *>(&decoder));
    if (status != noErr || !decoder) {
        return status ? status : kVTAllocationFailedErr;
    }

    new (Storage<BRAWVideoDecoder>(reinterpret_cast<CMBaseObjectRef>(decoder))) BRAWVideoDecoder(allocator);
    *decoderOut = decoder;
    return noErr;
}
