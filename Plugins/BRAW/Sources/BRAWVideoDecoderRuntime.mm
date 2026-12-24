//
//  BRAWVideoDecoderRuntime.mm
//  Resolves the host BRAW codec bridge and manages clip metadata and decode scaling.
//

#import "BRAWVideoDecoderInternal.h"

namespace SpliceKitBRAW {

namespace {

// Forward declaration so CloseRuntime() below can call it — the full definition
// sits next to the other host-dlsym resolvers further down.
typedef void (*SKBRAWHostReleaseFn)(CFStringRef);
static SKBRAWHostReleaseFn ResolveHostReleaseFn();

} // namespace

void BRAWVideoDecoder::CloseRuntime()
{
    callback.End();
    clip.reset();
    configuration.reset();
    codec.reset();
    factory.reset();
    if (formatDescription) {
        CFRelease(formatDescription);
        formatDescription = nullptr;
    }
    if (currentPath) {
        // Drop the host-side cached BRAW clip entry so the SDK state doesn't
        // accumulate across decoder teardowns. Host keeps a fresh entry when
        // a subsequent decode asks for the same path.
        if (SKBRAWHostReleaseFn release = ResolveHostReleaseFn()) {
            release(currentPath);
        }
        CFRelease(currentPath);
        currentPath = nullptr;
    }
    session = nullptr;
    info = ClipInfo {};
    sourceWidth = 0;
    sourceHeight = 0;
    reducedRequestWidth = 0;
    reducedRequestHeight = 0;
    for (size_t i = 0; i < 4; ++i) {
        scaleWidths[i] = 0;
        scaleHeights[i] = 0;
        scaleDimensionsKnown[i] = false;
    }
    lastLoggedScaleHint = 0xffffffffu;
}

namespace {

typedef BOOL (*SKBRAWHostMetaFn)(CFStringRef, uint32_t *, uint32_t *, float *, uint64_t *);

static SKBRAWHostMetaFn ResolveHostMetaFunction()
{
    static SKBRAWHostMetaFn fn = (SKBRAWHostMetaFn)-1;
    if (fn == (SKBRAWHostMetaFn)-1) {
        fn = (SKBRAWHostMetaFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAW_ReadClipMetadata");
    }
    return fn;
}

static bool PopulateInfoFromFormatDescription(BRAWVideoDecoder *decoder, CMVideoFormatDescriptionRef fd, CFStringRef path)
{
    if (!fd) return false;
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fd);
    if (dims.width <= 0 || dims.height <= 0) return false;

    // The format description's dimensions are encoded-frame dims, often padded
    // up to the container's macroblock alignment (e.g. 6176x3472 for a true
    // 6144x3456 clip). Prefer the BRAW SDK's actual clip dimensions so the pool
    // buffer matches exactly what the decode job emits — otherwise we blit a
    // smaller image into a larger buffer and the uncovered strip keeps whatever
    // stale pixels the pool cycled in.
    uint32_t fdW = (uint32_t)dims.width;
    uint32_t fdH = (uint32_t)dims.height;
    decoder->info.width = fdW;
    decoder->info.height = fdH;

    float fps = 24.0f;
    uint64_t count = 0;
    SKBRAWHostMetaFn hostMeta = ResolveHostMetaFunction();
    if (hostMeta && path) {
        uint32_t sdkW = 0, sdkH = 0;
        if (hostMeta(path, &sdkW, &sdkH, &fps, &count)) {
            if (sdkW > 0 && sdkH > 0) {
                decoder->info.width = sdkW;
                decoder->info.height = sdkH;
                Log(@"decoder", @"using SDK dims %ux%u (fd was %ux%u)",
                    sdkW, sdkH, fdW, fdH);
            }
        }
    }
    if (fps <= 0.0f) fps = 24.0f;
    if (count == 0) {
        // Last-ditch fallback: assume the clip is 10 minutes at 24fps. The
        // actual PTS-driven frame index will never exceed this in practice.
        count = 24u * 60u * 10u;
    }
    decoder->info.frameRate = fps;
    decoder->info.frameCount = count;
    decoder->info.frameDuration = FrameDurationForRate(fps);
    decoder->info.duration = CMTimeMultiplyByFloat64(decoder->info.frameDuration, (Float64)count);
    decoder->sourceWidth = decoder->info.width;
    decoder->sourceHeight = decoder->info.height;
    decoder->scaleWidths[0] = decoder->sourceWidth;
    decoder->scaleHeights[0] = decoder->sourceHeight;
    decoder->scaleDimensionsKnown[0] = true;
    for (size_t i = 1; i < 4; ++i) {
        decoder->scaleWidths[i] = 0;
        decoder->scaleHeights[i] = 0;
        decoder->scaleDimensionsKnown[i] = false;
    }
    return true;
}

} // namespace

bool ConfigureDecoderRuntime(BRAWVideoDecoder *decoder, CFStringRef filePath, CMVideoFormatDescriptionRef fdHint)
{
    if (!decoder || !filePath) {
        return false;
    }

    if (decoder->currentPath && CFEqual(decoder->currentPath, filePath) &&
        decoder->info.width && decoder->info.height) {
        return true;
    }

    decoder->CloseRuntime();

    // Metadata comes from the format description FCP handed us plus host-side
    // BRAW SDK state (for framerate/frameCount). We deliberately do not open
    // the BRAW clip in-bundle: BRAW SDK callbacks fire on its own worker
    // threads, and when the decoder bundle is loaded inside a live VT decoder
    // session those callbacks faulted (PAC / EXC_BAD_ACCESS). All actual
    // decode work runs through the host helper on its serial queue.
    if (!fdHint || !PopulateInfoFromFormatDescription(decoder, fdHint, filePath)) {
        Log(@"decoder", @"failed to populate metadata for %@", CopyNSString(filePath));
        return false;
    }

    decoder->currentPath = (CFStringRef)CFRetain(filePath);
    Log(@"decoder", @"metadata: %ux%u @ %.3f fps, %llu frames",
        decoder->info.width, decoder->info.height,
        (double)decoder->info.frameRate, decoder->info.frameCount);
    return true;
}

namespace {

// The decoder bundle is built with -fvisibility=hidden and links cleanly, so it
// can't directly reference host-side SpliceKit symbols. When loaded inside an
// FCP process that has SpliceKit injected, dlsym(RTLD_DEFAULT, ...) locates
// the host-side lookup helper. When loaded in a different host, this resolves
// to NULL and we fall back to the format description's embedded BrwP atom.
typedef NSString *(*SpliceKitBRAWLookupFn)(CMFormatDescriptionRef);

static SpliceKitBRAWLookupFn ResolveHostLookupFunction()
{
    static SpliceKitBRAWLookupFn fn = (SpliceKitBRAWLookupFn)-1;
    if (fn == (SpliceKitBRAWLookupFn)-1) {
        fn = (SpliceKitBRAWLookupFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAWLookupPathForFormatDescription");
        Log(@"decoder", @"host lookup fn %@", fn ? @"available" : @"unavailable");
    }
    return fn;
}

} // namespace

// Separate resolver for the eye-index lookup. Returns 0/1 for stereoscopic
// BRAW traks (seye extension atom present on the FD), -1 otherwise. If the
// host binary is older and doesn't export this symbol we treat every FD as
// monoscopic, which matches pre-stereo behavior.
SpliceKitBRAWLookupEyeFn ResolveHostLookupEyeFunction()
{
    static SpliceKitBRAWLookupEyeFn fn = (SpliceKitBRAWLookupEyeFn)-1;
    if (fn == (SpliceKitBRAWLookupEyeFn)-1) {
        fn = (SpliceKitBRAWLookupEyeFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAWLookupEyeForFormatDescription");
        Log(@"decoder", @"host lookup-eye fn %@", fn ? @"available" : @"unavailable");
    }
    return fn;
}

CFStringRef ResolveClipPathForFormatDescription(CMFormatDescriptionRef formatDescription)
{
    CFStringRef path = CopyPathFromFormatDescription(formatDescription);
    if (path) {
        return path;
    }
    SpliceKitBRAWLookupFn hostLookup = ResolveHostLookupFunction();
    if (hostLookup) {
        @autoreleasepool {
            NSString *resolved = hostLookup(formatDescription);
            if (resolved.length) {
                return (CFStringRef)CFBridgingRetain([resolved copy]);
            }
        }
    }
    return nullptr;
}

namespace {

typedef BOOL (*SKBRAWHostScaledDimensionsFn)(CFStringRef, uint32_t,
                                             uint32_t *, uint32_t *);

} // namespace

SKBRAWHostDecodeFn ResolveHostDecodeFn()
{
    static SKBRAWHostDecodeFn fn = (SKBRAWHostDecodeFn)-1;
    if (fn == (SKBRAWHostDecodeFn)-1) {
        fn = (SKBRAWHostDecodeFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAW_DecodeFrameBytes");
        Log(@"decoder", @"host decode fn %@", fn ? @"available" : @"unavailable");
    }
    return fn;
}

SKBRAWHostDecodeIntoPBFn ResolveHostDecodeIntoPBFn()
{
    static SKBRAWHostDecodeIntoPBFn fn = (SKBRAWHostDecodeIntoPBFn)-1;
    if (fn == (SKBRAWHostDecodeIntoPBFn)-1) {
        fn = (SKBRAWHostDecodeIntoPBFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAW_DecodeFrameIntoPixelBuffer");
        Log(@"decoder", @"host decode-into-PB fn %@", fn ? @"available" : @"unavailable");
    }
    return fn;
}

SKBRAWHostDecodeIntoPBEyeFn ResolveHostDecodeIntoPBEyeFn()
{
    static SKBRAWHostDecodeIntoPBEyeFn fn = (SKBRAWHostDecodeIntoPBEyeFn)-1;
    if (fn == (SKBRAWHostDecodeIntoPBEyeFn)-1) {
        fn = (SKBRAWHostDecodeIntoPBEyeFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAW_DecodeFrameIntoPixelBufferEye");
        Log(@"decoder", @"host decode-into-PB-eye fn %@", fn ? @"available" : @"unavailable");
    }
    return fn;
}

namespace {

static SKBRAWHostScaledDimensionsFn ResolveHostScaledDimensionsFn()
{
    static SKBRAWHostScaledDimensionsFn fn = (SKBRAWHostScaledDimensionsFn)-1;
    if (fn == (SKBRAWHostScaledDimensionsFn)-1) {
        fn = (SKBRAWHostScaledDimensionsFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAW_GetScaledDimensions");
        Log(@"decoder", @"host scaled-dimensions fn %@", fn ? @"available" : @"unavailable");
    }
    return fn;
}

static SKBRAWHostReleaseFn ResolveHostReleaseFn()
{
    static SKBRAWHostReleaseFn fn = (SKBRAWHostReleaseFn)-1;
    if (fn == (SKBRAWHostReleaseFn)-1) {
        fn = (SKBRAWHostReleaseFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAW_ReleaseClip");
    }
    return fn;
}

} // namespace

bool ScaleDimensions(BRAWVideoDecoder *decoder,
                            uint32_t scaleHint,
                            uint32_t *outWidth,
                            uint32_t *outHeight)
{
    if (!decoder || !outWidth || !outHeight || scaleHint > 3) return false;
    if (decoder->scaleDimensionsKnown[scaleHint] &&
        decoder->scaleWidths[scaleHint] > 0 &&
        decoder->scaleHeights[scaleHint] > 0) {
        *outWidth = decoder->scaleWidths[scaleHint];
        *outHeight = decoder->scaleHeights[scaleHint];
        return true;
    }
    if (!decoder->currentPath) return false;

    SKBRAWHostScaledDimensionsFn hostDims = ResolveHostScaledDimensionsFn();
    if (!hostDims) return false;

    uint32_t width = 0;
    uint32_t height = 0;
    if (!hostDims(decoder->currentPath, scaleHint, &width, &height) ||
        width == 0 ||
        height == 0) {
        return false;
    }
    decoder->scaleWidths[scaleHint] = width;
    decoder->scaleHeights[scaleHint] = height;
    decoder->scaleDimensionsKnown[scaleHint] = true;
    *outWidth = width;
    *outHeight = height;
    return true;
}

namespace {

static uint64_t PixelCount(uint32_t width, uint32_t height)
{
    return (uint64_t)width * (uint64_t)height;
}

static uint32_t ScaleHintForTarget(BRAWVideoDecoder *decoder,
                                   uint32_t targetWidth,
                                   uint32_t targetHeight)
{
    if (!decoder || targetWidth == 0 || targetHeight == 0) return 0;

    uint32_t bestHint = 0;
    uint64_t bestPixels = UINT64_MAX;
    for (uint32_t hint = 0; hint <= 3; ++hint) {
        uint32_t width = 0;
        uint32_t height = 0;
        if (!ScaleDimensions(decoder, hint, &width, &height)) continue;
        if (width < targetWidth || height < targetHeight) continue;
        uint64_t pixels = PixelCount(width, height);
        if (pixels < bestPixels) {
            bestPixels = pixels;
            bestHint = hint;
        }
    }
    return (bestPixels == UINT64_MAX) ? 0 : bestHint;
}

static uint32_t RealtimeScaleHint(BRAWVideoDecoder *decoder)
{
    if (!decoder || decoder->sourceWidth == 0 || decoder->sourceHeight == 0) return 0;

    double fps = decoder->info.frameRate > 1.0f ? (double)decoder->info.frameRate : 1.0;
    double pixelsPerSecond = (double)decoder->sourceWidth * (double)decoder->sourceHeight * fps;
    if (pixelsPerSecond < 1500000000.0) {
        return 0;
    }

    double aspect = (double)decoder->sourceWidth / (double)decoder->sourceHeight;
    if (aspect < 0.1) aspect = 0.1;
    uint32_t targetWidth = pixelsPerSecond >= 4000000000.0 ? 1280 : 1920;
    uint32_t targetHeight = (uint32_t)ceil((double)targetWidth / aspect);
    if (targetHeight == 0) targetHeight = 1;
    return ScaleHintForTarget(decoder, targetWidth, targetHeight);
}

} // namespace

uint32_t ScaleHintForDecode(BRAWVideoDecoder *decoder, VTDecodeFrameFlags flags)
{
    if (!decoder || decoder->eyeIndex < 0) {
        return 0;
    }

    if (decoder->reducedRequestWidth > 0 && decoder->reducedRequestHeight > 0) {
        return ScaleHintForTarget(decoder, decoder->reducedRequestWidth, decoder->reducedRequestHeight);
    }

    // FCP 12.2's BRAW playback path sets asynchronous decode (0x1) but does
    // not reliably set kVTDecodeFrame_1xRealTimePlayback, even while the
    // player is actively dropping frames. Keep this scoped to immersive/stereo
    // BRAW so ordinary BRAW viewing remains full-resolution.
    return RealtimeScaleHint(decoder);
}

} // namespace SpliceKitBRAW
