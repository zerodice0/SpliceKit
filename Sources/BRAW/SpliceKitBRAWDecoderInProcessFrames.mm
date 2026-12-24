//
//  SpliceKitBRAWDecoderInProcessFrames.mm
//  Starts decoder sessions, selects output dimensions, and decodes frames into pixel buffers.
//

#import "SpliceKitBRAWDecoderInProcessInternal.h"

namespace splicekit_braw_decoder {

// -------- VT vtable callbacks ------------------------------------------------
static CFDictionaryRef createPixelBufferAttributes(CFAllocatorRef allocator,
                                                    uint32_t width, uint32_t height) {
    int32_t widthI = (int32_t)width;
    int32_t heightI = (int32_t)height;
    int32_t pixelFormat = kCVPixelFormatType_32BGRA;
    CFNumberRef widthNumber = CFNumberCreate(allocator, kCFNumberSInt32Type, &widthI);
    CFNumberRef heightNumber = CFNumberCreate(allocator, kCFNumberSInt32Type, &heightI);
    CFNumberRef pixelFormatNumber = CFNumberCreate(allocator, kCFNumberSInt32Type, &pixelFormat);
    CFMutableDictionaryRef ioSurface = CFDictionaryCreateMutable(
        allocator, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    const void *keys[5] = {
        kCVPixelBufferWidthKey,
        kCVPixelBufferHeightKey,
        kCVPixelBufferPixelFormatTypeKey,
        kCVPixelBufferIOSurfacePropertiesKey,
        kCVPixelBufferMetalCompatibilityKey,
    };
    const void *values[5] = {
        widthNumber, heightNumber, pixelFormatNumber, ioSurface, kCFBooleanTrue,
    };
    CFDictionaryRef attributes = CFDictionaryCreate(
        allocator, keys, values, 5,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (widthNumber) CFRelease(widthNumber);
    if (heightNumber) CFRelease(heightNumber);
    if (pixelFormatNumber) CFRelease(pixelFormatNumber);
    if (ioSurface) CFRelease(ioSurface);
    return attributes;
}

static bool scaleDimensions(BRAWDecoderInstance *d,
                            uint32_t scaleHint,
                            uint32_t *outWidth,
                            uint32_t *outHeight) {
    if (!d || !outWidth || !outHeight || scaleHint > 3) return false;
    if (d->scaleDimensionsKnown[scaleHint] &&
        d->scaleWidths[scaleHint] > 0 &&
        d->scaleHeights[scaleHint] > 0) {
        *outWidth = d->scaleWidths[scaleHint];
        *outHeight = d->scaleHeights[scaleHint];
        return true;
    }
    if (!d->currentPath) return false;

    uint32_t width = 0;
    uint32_t height = 0;
    if (!SpliceKitBRAW_GetScaledDimensions(d->currentPath, scaleHint, &width, &height) ||
        width == 0 ||
        height == 0) {
        return false;
    }
    d->scaleWidths[scaleHint] = width;
    d->scaleHeights[scaleHint] = height;
    d->scaleDimensionsKnown[scaleHint] = true;
    *outWidth = width;
    *outHeight = height;
    return true;
}

static uint64_t pixelCount(uint32_t width, uint32_t height) {
    return (uint64_t)width * (uint64_t)height;
}

static uint32_t scaleHintForTarget(BRAWDecoderInstance *d,
                                   uint32_t targetWidth,
                                   uint32_t targetHeight) {
    if (!d || targetWidth == 0 || targetHeight == 0) return 0;

    uint32_t bestHint = 0;
    uint64_t bestPixels = UINT64_MAX;
    for (uint32_t hint = 0; hint <= 3; ++hint) {
        uint32_t width = 0;
        uint32_t height = 0;
        if (!scaleDimensions(d, hint, &width, &height)) continue;
        if (width < targetWidth || height < targetHeight) continue;
        uint64_t pixels = pixelCount(width, height);
        if (pixels < bestPixels) {
            bestPixels = pixels;
            bestHint = hint;
        }
    }
    return (bestPixels == UINT64_MAX) ? 0 : bestHint;
}

static uint32_t realtimeScaleHint(BRAWDecoderInstance *d) {
    if (!d || d->sourceWidth == 0 || d->sourceHeight == 0) return 0;
    double pixelsPerSecond = (double)d->sourceWidth * (double)d->sourceHeight * MAX(1.0, (double)d->frameRate);
    if (pixelsPerSecond < 1500000000.0) {
        return 0;
    }

    double aspect = (double)d->sourceWidth / (double)MAX(1u, d->sourceHeight);
    uint32_t targetWidth = pixelsPerSecond >= 4000000000.0 ? 1280 : 1920;
    uint32_t targetHeight = (uint32_t)ceil((double)targetWidth / MAX(0.1, aspect));
    return scaleHintForTarget(d, targetWidth, MAX(1u, targetHeight));
}

static uint32_t scaleHintForDecode(BRAWDecoderInstance *d, VTDecodeFrameFlags flags) {
    if (!d || d->eyeIndex < 0) {
        return 0;
    }

    if (d->reducedRequestWidth > 0 && d->reducedRequestHeight > 0) {
        return scaleHintForTarget(d, d->reducedRequestWidth, d->reducedRequestHeight);
    }

    // FCP 12.2's BRAW playback path sets asynchronous decode (0x1) but does
    // not reliably set kVTDecodeFrame_1xRealTimePlayback, even while the
    // player is actively dropping frames. Keep this scoped to immersive/stereo
    // BRAW so ordinary BRAW viewing remains full-resolution.
    return realtimeScaleHint(d);
}

static CVPixelBufferRef createPixelBuffer(BRAWDecoderInstance *d,
                                          uint32_t width,
                                          uint32_t height,
                                          bool allowSessionPool) {
    CVPixelBufferRef pb = nullptr;
    if (allowSessionPool) {
        CVPixelBufferPoolRef pool = d->session ? VTDecoderSessionGetPixelBufferPool(d->session) : nullptr;
        if (pool && CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == noErr && pb) {
            return pb;
        }
    }
    CFDictionaryRef attrs = createPixelBufferAttributes(d->allocator, width, height);
    CVReturn status = CVPixelBufferCreate(d->allocator, width, height,
                                          kCVPixelFormatType_32BGRA, attrs, &pb);
    if (attrs) CFRelease(attrs);
    return (status == kCVReturnSuccess) ? pb : nullptr;
}

static bool extractFrameIndex(CMSampleBufferRef sampleBuffer, uint32_t &frameIndexOut) {
    // Our format reader emits 4-byte sentinels carrying the frame index. Real
    // frame bytes from AVFoundation's QT reader are much larger.
    if (!sampleBuffer || CMSampleBufferGetNumSamples(sampleBuffer) < 1) return false;
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!bb) return false;
    size_t total = CMBlockBufferGetDataLength(bb);
    if (total != sizeof(uint32_t)) return false;

    CMBlockBufferRef contig = nullptr;
    if (!CMBlockBufferIsRangeContiguous(bb, 0, 0)) {
        if (CMBlockBufferCreateContiguous(kCFAllocatorDefault, bb, kCFAllocatorDefault,
                                          nullptr, 0, 0, 0, &contig) != noErr || !contig) return false;
        bb = contig;
    }
    char *data = nullptr;
    OSStatus s = CMBlockBufferGetDataPointer(bb, 0, nullptr, nullptr, &data);
    if (contig) CFRelease(contig);
    if (s != noErr || !data) return false;

    memcpy(&frameIndexOut, data, sizeof(frameIndexOut));
    return true;
}

static uint32_t frameIndexForSampleBuffer(const BRAWDecoderInstance *d,
                                           CMSampleBufferRef sampleBuffer) {
    CMSampleTimingInfo timing = {};
    if (CMSampleBufferGetSampleTimingInfo(sampleBuffer, 0, &timing) == noErr &&
        CMTIME_IS_NUMERIC(timing.presentationTimeStamp) &&
        d->frameRate > 0.0f) {
        Float64 secs = CMTimeGetSeconds(timing.presentationTimeStamp);
        if (secs <= 0.0) return 0;
        uint64_t idx = (uint64_t)floor(secs * d->frameRate + 0.0001);
        if (d->frameCount > 0 && idx >= d->frameCount) idx = d->frameCount - 1;
        return (uint32_t)idx;
    }
    return 0;
}

OSStatus startDecoderSession(VTVideoDecoderRef decoderRef,
                                    VTVideoDecoderSession session,
                                    CMVideoFormatDescriptionRef fd) {
    BRAWDecoderInstance *d = instanceFromRef(decoderRef);
    if (!d || !session || !fd) return paramErr;

    std::lock_guard<std::mutex> lock(d->decodeMutex);
    CFStringRef path = copyClipPathForFormatDescription(fd);
    if (!path) return kVTVideoDecoderBadDataErr;

    // Refresh metadata if the format description's path changed.
    if (!d->currentPath || !CFEqual(d->currentPath, path)) {
        if (d->currentPath) { CFRelease(d->currentPath); d->currentPath = nullptr; }
        d->currentPath = (CFStringRef)CFRetain(path);
        if (!populateFromFormatDescription(d, fd, path)) {
            CFRelease(path);
            return kVTVideoDecoderBadDataErr;
        }
    }
    CFRelease(path);

    d->session = session;
    if (d->formatDescription) CFRelease(d->formatDescription);
    d->formatDescription = (CMVideoFormatDescriptionRef)CFRetain(fd);
    d->eyeIndex = SpliceKitBRAWLookupEyeForFormatDescription(fd);

    CFDictionaryRef attrs = createPixelBufferAttributes(d->allocator, d->width, d->height);
    if (attrs) {
        VTDecoderSessionSetPixelBufferAttributes(session, attrs);
        CFRelease(attrs);
    }
    return noErr;
}

OSStatus decodeFrame(VTVideoDecoderRef decoderRef,
                            VTVideoDecoderFrame frame,
                            CMSampleBufferRef sampleBuffer,
                            VTDecodeFrameFlags flags,
                            VTDecodeInfoFlags *infoFlagsOut) {
    BRAWDecoderInstance *d = instanceFromRef(decoderRef);
    if (!d || !sampleBuffer) return paramErr;

    std::lock_guard<std::mutex> lock(d->decodeMutex);
    if (infoFlagsOut) *infoFlagsOut = 0;

    uint32_t frameIndex = 0;
    if (!extractFrameIndex(sampleBuffer, frameIndex)) {
        frameIndex = frameIndexForSampleBuffer(d, sampleBuffer);
    }

    if (!d->currentPath) return kVTVideoDecoderBadDataErr;

    uint32_t scaleHint = scaleHintForDecode(d, flags);
    uint32_t outputWidth = d->width;
    uint32_t outputHeight = d->height;
    if (scaleHint > 0) {
        if (!scaleDimensions(d, scaleHint, &outputWidth, &outputHeight)) {
            scaleHint = 0;
            outputWidth = d->width;
            outputHeight = d->height;
        }
    }

    bool reducedOutput = (scaleHint > 0);
    if (d->lastLoggedScaleHint != scaleHint) {
        d->lastLoggedScaleHint = scaleHint;
        NSLog(@"[SpliceKitBRAWDecoder] %@ decode scale=%u output=%ux%u source=%ux%u fps=%.2f reducedRequest=%ux%u flags=0x%x",
              d->eyeIndex >= 0 ? @"immersive" : @"mono",
              scaleHint,
              outputWidth,
              outputHeight,
              d->sourceWidth,
              d->sourceHeight,
              d->frameRate,
              d->reducedRequestWidth,
              d->reducedRequestHeight,
              (unsigned)flags);
    }

    CVPixelBufferRef pb = createPixelBuffer(d, outputWidth, outputHeight, !reducedOutput);
    if (!pb) return kVTAllocationFailedErr;

    uint32_t outW = 0, outH = 0;
    BOOL ok = SpliceKitBRAW_DecodeFrameIntoPixelBufferEye(
        d->currentPath, frameIndex, scaleHint, d->eyeIndex, pb, &outW, &outH);
    if (!ok) {
        // Emit a black frame so the pipeline doesn't stall.
        CVPixelBufferLockBaseAddress(pb, 0);
        uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
        size_t bpr = CVPixelBufferGetBytesPerRow(pb);
        size_t h = CVPixelBufferGetHeight(pb);
        if (base) memset(base, 0, bpr * h);
        CVPixelBufferUnlockBaseAddress(pb, 0);
    }

    OSStatus emitStatus = VTDecoderSessionEmitDecodedFrame(d->session, frame, noErr, 0, pb);
    CFRelease(pb);
    return emitStatus;
}

} // namespace splicekit_braw_decoder
