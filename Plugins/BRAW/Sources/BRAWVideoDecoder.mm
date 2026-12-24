//
//  BRAWVideoDecoder.mm
//  Creates VideoToolbox decoder objects and implements their session and property callbacks.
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
    std::lock_guard<std::mutex> lock(decoder->decodeMutex);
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

} // namespace

CFDictionaryRef CreatePixelBufferAttributes(CFAllocatorRef allocator, const ClipInfo &info)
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

namespace {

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

    CFStringRef currentPath = nullptr;
    if (decoder) {
        std::lock_guard<std::mutex> lock(decoder->decodeMutex);
        if (decoder->currentPath) currentPath = (CFStringRef)CFRetain(decoder->currentPath);
    }
    if (currentPath) {
        Boolean sameClip = resolved ? CFEqual(resolved, currentPath) : false;
        Log(@"decoder", @"canAccept fcc=%s fd=%p dims=%dx%d resolved=%@ currentPath=%@ -> %s",
            fcc, formatDescription, dims.width, dims.height,
            resolved ? CopyNSString(resolved) : @"<nil>",
            CopyNSString(currentPath),
            sameClip ? "accept" : "reject");
        if (resolved) CFRelease(resolved);
        CFRelease(currentPath);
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
