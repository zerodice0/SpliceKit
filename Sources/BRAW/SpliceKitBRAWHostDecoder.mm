//
//  SpliceKitBRAWHostDecoder.mm
//  Decodes frames on the host into byte buffers and pixel buffers.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

static BOOL SpliceKitBRAWDecodePerfLoggingEnabled(void) {
    static BOOL enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *env = getenv("SPLICEKIT_BRAW_DECODE_PERF_LOG");
        if (env) {
            enabled = (env[0] == '1' || env[0] == 'y' || env[0] == 'Y');
            return;
        }
        enabled = SpliceKitBRAWBoolDefault(@"SpliceKitBRAWDecodePerfLogging", NO);
    });
    return enabled;
}

static BOOL SpliceKitBRAWDecodeFrameBytesOnWorkQueue(
    NSString *path,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    std::string error;
    SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
    if (!entry) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] acquire failed for %@: %s", path, error.c_str()]);
        return NO;
    }

    SpliceKitBRAWHostDecodeContext ctx;
    ctx.scale = SpliceKitBRAWScaleForHint(scaleHint);
    ctx.format = (formatHint == 1) ? blackmagicRawResourceFormatBGRAU8
                                    : blackmagicRawResourceFormatRGBAU8;
    ctx.rawSettings = SpliceKitBRAW_CopyRAWSettingsForPath((__bridge CFStringRef)path);

    if (!SpliceKitBRAWRunDecodeJob(entry, ctx, frameIndex, eyeIndex) || ctx.bytes.empty()) {
        if (ctx.rawSettings) CFRelease(ctx.rawSettings);
        return NO;
    }

    void *buffer = malloc(ctx.bytes.size());
    if (!buffer) {
        if (ctx.rawSettings) CFRelease(ctx.rawSettings);
        return NO;
    }
    memcpy(buffer, ctx.bytes.data(), ctx.bytes.size());
    *outWidth = ctx.width;
    *outHeight = ctx.height;
    *outSizeBytes = (uint32_t)ctx.bytes.size();
    *outBytes = buffer;
    if (ctx.rawSettings) CFRelease(ctx.rawSettings);
    return YES;
}

static BOOL SpliceKitBRAWDecodeIntoPixelBufferOnWorkQueue(
    NSString *path,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex /* -1 = monoscopic */,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    std::string error;
    SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
    if (!entry) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] acquire failed for %@: %s", path, error.c_str()]);
        return NO;
    }

    SpliceKitBRAWHostDecodeContext ctx;
    BlackmagicRawResolutionScale mappedScale = blackmagicRawResolutionScaleFull;
    uint32_t mappedW = 0, mappedH = 0;
    if (SpliceKitBRAWLookupPathScale(path, &mappedScale, &mappedW, &mappedH) &&
        mappedScale != blackmagicRawResolutionScaleFull) {
        // Shim picked this scale because the clip's native res exceeds
        // Metal's 16384 texture cap; honor it so source dims match the
        // destPB dims FCP allocated from the shim's stsd.
        ctx.scale = mappedScale;
    } else {
        ctx.scale = SpliceKitBRAWScaleForHint(scaleHint);
        // Fallback for the map-empty case (shim was built in a prior launch,
        // map hasn't been repopulated yet, but the shim on disk uses
        // downscaled dims): if the clip's native res exceeds Metal's cap,
        // pick a smaller scale preemptively. Costs one GetWidth/Height query.
        if (entry && entry->clip) {
            uint32_t clipW = 0, clipH = 0;
            entry->clip->GetWidth(&clipW);
            entry->clip->GetHeight(&clipH);
            if (clipW > kSpliceKitBRAWMaxMetalTextureDim ||
                clipH > kSpliceKitBRAWMaxMetalTextureDim) {
                ctx.scale = blackmagicRawResolutionScaleHalf;
            }
        }
    }
    // BGRAU8 matches kCVPixelFormatType_32BGRA on the destination so the blit
    // is a straight-line copy (no channel swap).
    ctx.format = blackmagicRawResourceFormatBGRAU8;
    ctx.destPixelBuffer = destPixelBuffer;
    ctx.rawSettings = SpliceKitBRAW_CopyRAWSettingsForPath((__bridge CFStringRef)path);
    ctx.remapImmersiveFisheyeToEquirect = (eyeIndex >= 0 && entry->immersiveClip != nullptr);
    if (ctx.remapImmersiveFisheyeToEquirect) {
        ctx.fisheyeHalfFovRadians = SpliceKitBRAWHalfFOVRadiansForImmersiveClip(entry->immersiveClip);
        ctx.fisheyeLensRadiusScale = SpliceKitBRAWLensRadiusScaleForImmersiveClip(entry->immersiveClip);
    }

    if (!SpliceKitBRAWRunDecodeJob(entry, ctx, frameIndex, eyeIndex)) {
        if (ctx.rawSettings) CFRelease(ctx.rawSettings);
        return NO;
    }
    if (!ctx.error.empty()) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] blit error frame=%u: %s",
                            frameIndex, ctx.error.c_str()]);
        if (ctx.rawSettings) CFRelease(ctx.rawSettings);
        return NO;
    }
    *outWidth = ctx.width;
    *outHeight = ctx.height;
    if (ctx.rawSettings) CFRelease(ctx.rawSettings);
    return YES;
}

// Synchronous decode: open-or-reuse clip, read+decode frame, copy bytes out.
// Returns YES on success. outBytes is malloc'd; caller must free().
// All BRAW SDK work is dispatched to our serial queue so the SDK sees a
// stable thread context, avoiding VT-worker-thread PAC issues.
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameBytes(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    if (!pathRef || !outWidth || !outHeight || !outSizeBytes || !outBytes) return NO;
    *outWidth = 0;
    *outHeight = 0;
    *outSizeBytes = 0;
    *outBytes = nullptr;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t w = 0, h = 0, sz = 0;
    __block void *bytes = nullptr;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        result = SpliceKitBRAWDecodeFrameBytesOnWorkQueue(path, frameIndex, scaleHint, -1, formatHint,
                                                         &w, &h, &sz, &bytes);
    });
    *outWidth = w;
    *outHeight = h;
    *outSizeBytes = sz;
    *outBytes = bytes;
    return result;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameBytesEye(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    if (!pathRef || !outWidth || !outHeight || !outSizeBytes || !outBytes) return NO;
    *outWidth = 0;
    *outHeight = 0;
    *outSizeBytes = 0;
    *outBytes = nullptr;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t w = 0, h = 0, sz = 0;
    __block void *bytes = nullptr;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        result = SpliceKitBRAWDecodeFrameBytesOnWorkQueue(path, frameIndex, scaleHint, eyeIndex, formatHint,
                                                         &w, &h, &sz, &bytes);
    });
    *outWidth = w;
    *outHeight = h;
    *outSizeBytes = sz;
    *outBytes = bytes;
    return result;
}

// Zero-copy Metal decode: BRAW SDK decodes on GPU and the resulting MTLBuffer
// is GPU-blitted directly into `destPixelBuffer`'s IOSurface-backed texture.
// No CPU-visible copies of the frame. Caller retains ownership of the pixel
// buffer; we fill it and return.
// Per-eye variant: for stereo/immersive clips the VT decoder extracts eye
// index from the incoming FD (via the 'seye' atom on our shim) and passes
// it through here so the BRAW SDK decodes the correct view. eyeIndex < 0
// means monoscopic — falls through to the legacy CreateJobReadFrame path.
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameIntoPixelBufferEye(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    if (!pathRef || !destPixelBuffer || !outWidth || !outHeight) return NO;
    *outWidth = 0;
    *outHeight = 0;

    // The destination must be BGRA so the blit matches the SDK's BGRAU8 output
    // without a channel-swap shader. IOSurface-backed buffers come from VT's
    // pool which we configured for 32BGRA in StartDecoderSession.
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(destPixelBuffer);
    if (pixelFormat != kCVPixelFormatType_32BGRA) {
        SpliceKitBRAWTrace([NSString stringWithFormat:
            @"[host-decode] destPixelBuffer format 0x%08x != 32BGRA", (unsigned)pixelFormat]);
        return NO;
    }

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t w = 0, h = 0;
    NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        result = SpliceKitBRAWDecodeIntoPixelBufferOnWorkQueue(
            path, frameIndex, scaleHint, eyeIndex, destPixelBuffer, &w, &h);
    });
    NSTimeInterval elapsedMs = ([NSDate timeIntervalSinceReferenceDate] - t0) * 1000.0;

    // Keep the decode hot path quiet by default. Per-frame logging opens the
    // trace file and copies RAW settings, which is measurable at 90 fps.
    BOOL shouldLogDecode = !result || elapsedMs >= 80.0 || SpliceKitBRAWDecodePerfLoggingEnabled();
    if (shouldLogDecode) {
        CFDictionaryRef settings = SpliceKitBRAW_CopyRAWSettingsForPath(pathRef);
        NSNumber *iso = nil;
        if (settings && CFGetTypeID(settings) == CFDictionaryGetTypeID()) {
            iso = ((__bridge NSDictionary *)settings)[@"iso"];
        }
        SpliceKitBRAWTrace([NSString stringWithFormat:
            @"[perf] decode frame=%u eye=%d %.1fms iso=%@ result=%@",
            frameIndex, eyeIndex, elapsedMs, iso ?: @"-", result ? @"ok" : @"fail"]);
        if (settings) CFRelease(settings);
    }
    *outWidth = w;
    *outHeight = h;
    return result;
}

// Legacy entrypoint — still used by older/in-flight VT decoder bundles.
// Forwards to the per-eye variant with eyeIndex=-1 (monoscopic).
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameIntoPixelBuffer(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    return SpliceKitBRAW_DecodeFrameIntoPixelBufferEye(
        pathRef, frameIndex, scaleHint, -1, destPixelBuffer, outWidth, outHeight);
}

#endif
