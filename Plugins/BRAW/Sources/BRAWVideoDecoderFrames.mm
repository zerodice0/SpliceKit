//
//  BRAWVideoDecoderFrames.mm
//  Resolves sample frame indices, allocates output buffers, and decodes and emits frames.
//

#import "BRAWVideoDecoderInternal.h"

using namespace SpliceKitBRAW;

namespace {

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

} // namespace

OSStatus DecodeFrame(VTVideoDecoderRef decoderRef, VTVideoDecoderFrame frame, CMSampleBufferRef sampleBuffer, VTDecodeFrameFlags flags, VTDecodeInfoFlags *infoFlagsOut)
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
