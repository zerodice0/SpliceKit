//
//  SpliceKitBRAWDecoderInProcess.mm
//  Registers the VideoToolbox decoder directly in the host instead of loading
//  a plug-in bundle, and implements its object and property callbacks.
//

#import "SpliceKitBRAWDecoderInProcessInternal.h"

// -------- SPI shim for CFBundleRef-less in-process registration --------------

// VTRegisterVideoDecoder has been a stable private VT SPI for years; declared
// in our local VTVideoDecoderSPI.h. The header gives us the function pointer
// signature and the CMBaseObject bridging types we need.
namespace splicekit_braw_decoder {

struct DecoderRegistrationState {
    FourCharCode codec;
    BOOL registered;
};

static DecoderRegistrationState kDecoderRegistrationStates[] = {
    { 'braw', NO },
    { 'brxq', NO },
    { 'brst', NO },
    { 'brvn', NO },
    { 'brs2', NO },
    { 'brxh', NO },
};

static DecoderRegistrationState *registrationStateForCodec(FourCharCode codec) {
    for (size_t i = 0; i < sizeof(kDecoderRegistrationStates) / sizeof(DecoderRegistrationState); ++i) {
        if (kDecoderRegistrationStates[i].codec == codec) {
            return &kDecoderRegistrationStates[i];
        }
    }
    return nullptr;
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

// -------- BRAW codec detection ----------------------------------------------
static BOOL isBRAWFourCC(FourCharCode c) {
    return c == 'braw' || c == 'brxq' || c == 'brst' ||
           c == 'brvn' || c == 'brs2' || c == 'brxh';
}

// Extract the clip path from a BRAW format description — either directly from
// the sample-description extension atoms (the shim writes a "BrwP" atom) or
// via SpliceKitBRAWLookupPathForFormatDescription (which checks SpliceKit's
// fd→path registry populated during AVURLAsset.initWithURL: swizzle).
CFStringRef copyClipPathForFormatDescription(CMVideoFormatDescriptionRef fd) {
    if (!fd) return nullptr;

    // Check SampleDescriptionExtensionAtoms -> BrwP first.
    CFDictionaryRef extensions = (CFDictionaryRef)CMFormatDescriptionGetExtension(
        fd, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    if (extensions && CFGetTypeID(extensions) == CFDictionaryGetTypeID()) {
        CFDataRef data = (CFDataRef)CFDictionaryGetValue(extensions, CFSTR("BrwP"));
        if (data && CFGetTypeID(data) == CFDataGetTypeID()) {
            CFStringRef string = CFStringCreateFromExternalRepresentation(
                kCFAllocatorDefault, data, kCFStringEncodingUTF8);
            if (string) {
                @autoreleasepool {
                    NSString *standardized = [(__bridge NSString *)string stringByStandardizingPath];
                    CFRelease(string);
                    if (standardized.length) {
                        return (CFStringRef)CFBridgingRetain([standardized copy]);
                    }
                }
            }
        }
    }

    // Fall back to host-side registry (AV initWithURL: path hook).
    @autoreleasepool {
        NSString *resolved = SpliceKitBRAWLookupPathForFormatDescription(fd);
        if (resolved.length) {
            return (CFStringRef)CFBridgingRetain([resolved copy]);
        }
    }
    return nullptr;
}

// -------- Per-instance metadata population -----------------------------------
bool populateFromFormatDescription(BRAWDecoderInstance *d,
                                          CMVideoFormatDescriptionRef fd,
                                          CFStringRef path) {
    if (!fd) return false;
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fd);
    if (dims.width <= 0 || dims.height <= 0) return false;

    d->width = (uint32_t)dims.width;
    d->height = (uint32_t)dims.height;
    d->frameRate = 24.0f;
    d->frameCount = 0;

    uint32_t sdkW = 0, sdkH = 0;
    float fps = 0.0f;
    uint64_t frames = 0;
    if (path && SpliceKitBRAW_ReadClipMetadata(path, &sdkW, &sdkH, &fps, &frames)) {
        if (sdkW > 0 && sdkH > 0) {
            d->width = sdkW;
            d->height = sdkH;
        }
        if (fps > 0.0f) d->frameRate = fps;
        if (frames > 0) d->frameCount = frames;
    }
    if (d->frameCount == 0) {
        // 10 minutes at 24fps — generous fallback, never actually hit since
        // the FCP playhead is PTS-driven.
        d->frameCount = 24ull * 60ull * 10ull;
    }
    d->sourceWidth = d->width;
    d->sourceHeight = d->height;
    d->scaleWidths[0] = d->sourceWidth;
    d->scaleHeights[0] = d->sourceHeight;
    d->scaleDimensionsKnown[0] = true;
    for (size_t i = 1; i < 4; ++i) {
        d->scaleWidths[i] = 0;
        d->scaleHeights[i] = 0;
        d->scaleDimensionsKnown[i] = false;
    }
    d->frameDuration = CMTimeMakeWithSeconds(1.0 / d->frameRate, 600000);
    return true;
}

// -------- CMBaseClass callbacks ---------------------------------------------
static CFStringRef copyDecoderDebugDescription(CMBaseObjectRef) {
    return CFSTR("SpliceKit BRAW in-process decoder");
}

static OSStatus invalidateDecoder(CMBaseObjectRef object) {
    BRAWDecoderInstance *d = storage<BRAWDecoderInstance>(object);
    if (!d) return paramErr;
    std::lock_guard<std::mutex> lock(d->decodeMutex);
    d->closeRuntime();
    return noErr;
}

static void finalizeDecoder(CMBaseObjectRef object) {
    storage<BRAWDecoderInstance>(object)->~BRAWDecoderInstance();
}

static CFArrayRef copySupportedPixelFormatArray(CFAllocatorRef allocator) {
    int32_t value = kCVPixelFormatType_32BGRA;
    CFNumberRef number = CFNumberCreate(allocator ?: kCFAllocatorDefault,
                                        kCFNumberSInt32Type, &value);
    if (!number) return nullptr;
    const void *values[1] = { number };
    CFArrayRef array = CFArrayCreate(allocator ?: kCFAllocatorDefault,
                                     values, 1, &kCFTypeArrayCallBacks);
    CFRelease(number);
    return array;
}

static OSStatus decoderCopyProperty(CMBaseObjectRef object, CFStringRef key,
                                    CFAllocatorRef allocator, void *valueOut) {
    BRAWDecoderInstance *d = storage<BRAWDecoderInstance>(object);
    if (!d || !key || !valueOut) return paramErr;

    if (CFEqual(key, kVTDecompressionPropertyKey_SupportedPixelFormatsOrderedByQuality) ||
        CFEqual(key, kVTDecompressionPropertyKey_SupportedPixelFormatsOrderedByPerformance) ||
        CFEqual(key, kVTDecompressionPropertyKey_PixelFormatsWithReducedResolutionSupport)) {
        *reinterpret_cast<CFArrayRef *>(valueOut) =
            copySupportedPixelFormatArray(allocator ?: d->allocator);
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
        sizeof(BRAWDecoderInstance),
        nullptr,              // derivedStorageSize
        invalidateDecoder,
        finalizeDecoder,
        copyDecoderDebugDescription,
        decoderCopyProperty,
        nullptr, nullptr, nullptr,
    }
};

static OSStatus copySupportedPropertyDictionary(VTVideoDecoderRef decoderRef,
                                                 CFDictionaryRef *out) {
    BRAWDecoderInstance *d = instanceFromRef(decoderRef);
    if (!d || !out || !d->supportedProperties) return paramErr;
    *out = CFDictionaryCreateCopy(d->allocator, d->supportedProperties);
    return *out ? noErr : kCMBaseObjectError_ValueNotAvailable;
}

static bool copyUInt32FromDictionary(CFDictionaryRef dictionary, CFStringRef key, uint32_t *outValue) {
    if (!dictionary || !key || !outValue) return false;
    CFTypeRef value = CFDictionaryGetValue(dictionary, key);
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) return false;
    int64_t parsed = 0;
    if (!CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &parsed) || parsed <= 0) {
        return false;
    }
    *outValue = (uint32_t)MIN(parsed, (int64_t)UINT32_MAX);
    return true;
}

static OSStatus setDecoderProperties(VTVideoDecoderRef decoderRef, CFDictionaryRef properties) {
    BRAWDecoderInstance *d = instanceFromRef(decoderRef);
    if (!d) return paramErr;
    if (!properties) return noErr;

    std::lock_guard<std::mutex> lock(d->decodeMutex);
    CFTypeRef reduced = CFDictionaryGetValue(properties, kVTDecompressionPropertyKey_ReducedResolutionDecode);
    if (!reduced) {
        return noErr;
    }

    uint32_t width = 0;
    uint32_t height = 0;
    if (CFGetTypeID(reduced) == CFDictionaryGetTypeID() &&
        copyUInt32FromDictionary((CFDictionaryRef)reduced, kVTDecompressionResolutionKey_Width, &width) &&
        copyUInt32FromDictionary((CFDictionaryRef)reduced, kVTDecompressionResolutionKey_Height, &height)) {
        d->reducedRequestWidth = width;
        d->reducedRequestHeight = height;
    } else {
        d->reducedRequestWidth = 0;
        d->reducedRequestHeight = 0;
    }
    d->lastLoggedScaleHint = 0xffffffffu;
    return noErr;
}

static OSStatus copySerializableProperties(VTVideoDecoderRef decoderRef,
                                            CFDictionaryRef *out) {
    if (!out) return paramErr;
    BRAWDecoderInstance *d = instanceFromRef(decoderRef);
    *out = CFDictionaryCreate(d ? d->allocator : kCFAllocatorDefault,
                              nullptr, nullptr, 0,
                              &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
    return *out ? noErr : kCMBaseObjectError_ValueNotAvailable;
}

static Boolean canAcceptFormatDescription(VTVideoDecoderRef decoderRef,
                                           CMVideoFormatDescriptionRef fd) {
    if (!fd) return false;
    FourCharCode sub = CMFormatDescriptionGetMediaSubType(fd);
    if (!isBRAWFourCC(sub)) return false;

    BRAWDecoderInstance *d = instanceFromRef(decoderRef);
    CFStringRef resolved = copyClipPathForFormatDescription(fd);

    std::unique_lock<std::mutex> lock;
    if (d) lock = std::unique_lock<std::mutex>(d->decodeMutex);
    if (d && d->currentPath) {
        Boolean same = resolved ? CFEqual(resolved, d->currentPath) : false;
        if (resolved) CFRelease(resolved);
        return same;
    }
    Boolean haveAPath = (resolved != nullptr);
    if (resolved) CFRelease(resolved);
    return haveAPath;
}

static OSStatus finishDelayedFrames(VTVideoDecoderRef) { return noErr; }

static const VTVideoDecoderClass kDecoderClass = {
    kVTVideoDecoder_ClassVersion_1,
    startDecoderSession,
    decodeFrame,
    copySupportedPropertyDictionary,
    setDecoderProperties,
    copySerializableProperties,
    canAcceptFormatDescription,
    finishDelayedFrames,
    nullptr, nullptr, nullptr,
};

static const VTVideoDecoderVTable kDecoderVTable = {
    { nullptr, &kDecoderBaseClass.baseClass },
    &kDecoderClass,
};

// -------- Create-instance entry point ----------------------------------------
extern "C" OSStatus SpliceKitBRAWInProcess_CreateInstance(FourCharCode /*codecType*/,
                                                           CFAllocatorRef allocator,
                                                           VTVideoDecoderRef *decoderOut) {
    if (!decoderOut) return paramErr;
    VTVideoDecoderRef decoder = nullptr;
    OSStatus status = CMDerivedObjectCreate(
        allocator ?: kCFAllocatorDefault,
        &kDecoderVTable.base,
        VTVideoDecoderGetClassID(),
        reinterpret_cast<CMBaseObjectRef *>(&decoder));
    if (status != noErr || !decoder) {
        return status ? status : kVTAllocationFailedErr;
    }
    new (storage<BRAWDecoderInstance>(reinterpret_cast<CMBaseObjectRef>(decoder)))
        BRAWDecoderInstance(allocator);
    *decoderOut = decoder;
    return noErr;
}

} // namespace splicekit_braw_decoder

// -------- Public registration entry point ------------------------------------
extern "C" BOOL SpliceKitBRAW_isInProcessDecoderRegisteredForCodec(uint32_t codec) {
    splicekit_braw_decoder::DecoderRegistrationState *state =
        splicekit_braw_decoder::registrationStateForCodec((FourCharCode)codec);
    return state ? state->registered : NO;
}

extern "C" BOOL SpliceKitBRAW_registerInProcessDecoder(void) {
    static dispatch_once_t once;
    static BOOL registered = NO;
    dispatch_once(&once, ^{
        // All BRAW FourCC variants we support. Each call binds one codec type
        // to our CreateInstance factory in VT's in-process decoder registry.
        BOOL anyOK = NO;
        for (size_t i = 0; i < sizeof(splicekit_braw_decoder::kDecoderRegistrationStates) / sizeof(splicekit_braw_decoder::DecoderRegistrationState); ++i) {
            FourCharCode codec = splicekit_braw_decoder::kDecoderRegistrationStates[i].codec;
            OSStatus s = VTRegisterVideoDecoder(codec,
                &splicekit_braw_decoder::SpliceKitBRAWInProcess_CreateInstance);
            BOOL didRegister = (s == noErr);
            splicekit_braw_decoder::kDecoderRegistrationStates[i].registered = didRegister;
            if (didRegister) anyOK = YES;
            NSString *msg = [NSString stringWithFormat:@"[decoder-in-process] register %c%c%c%c status=%d",
                (char)((codec >> 24) & 0xFF),
                (char)((codec >> 16) & 0xFF),
                (char)((codec >> 8) & 0xFF),
                (char)(codec & 0xFF),
                (int)s];
            NSLog(@"%@", msg);
            // Also append to the BRAW log so we can diagnose without Console.
            FILE *f = fopen("/tmp/splicekit-braw.log", "a");
            if (f) { fprintf(f, "%s %s\n", [NSDate date].description.UTF8String, msg.UTF8String); fclose(f); }
        }
        registered = anyOK;
    });
    return registered;
}
