//
//  BRAWFormatReader.mm
//  Registers the CoreMedia format reader, loads clip metadata, and enumerates its tracks.
//

#import "BRAWFormatReaderInternal.h"

using namespace SpliceKitBRAW;

namespace {

__attribute__((constructor))
static void BRAWFormatReaderBundleDidLoad()
{
    Log(@"reader", @"bundle loaded pid=%d", getpid());
}

struct BRAWFormatReader;

static BRAWFormatReader *ReaderFromRef(MTPluginFormatReaderRef reader)
{
    return Storage<BRAWFormatReader>((CMBaseObjectRef)reader);
}

struct BRAWFormatReader {
    CFAllocatorRef allocator { nullptr };
    MTPluginByteSourceRef byteSource { nullptr };
    CFStringRef filePath { nullptr };
    ClipInfo info {};
    CMVideoFormatDescriptionRef formatDescription { nullptr };
    CMAudioFormatDescriptionRef audioFormatDescription { nullptr };
    OSStatus status { noErr };

    BRAWFormatReader(CFAllocatorRef inAllocator, MTPluginByteSourceRef source)
        : allocator((CFAllocatorRef)CFRetain(inAllocator ?: kCFAllocatorDefault))
        , byteSource((MTPluginByteSourceRef)CFRetain(source))
    {
        filePath = CopyStandardizedPathFromByteSource(source);
        if (!filePath) {
            status = kMTPluginFormatReaderError_ParsingFailure;
            Log(@"reader", @"failed to resolve file path from byte source");
            return;
        }

#if SPLICEKIT_BRAW_SDK_AVAILABLE
        std::string error;
        if (!ReadClipInfo(filePath, info, error)) {
            status = kMTPluginFormatReaderError_ParsingFailure;
            Log(@"reader", @"ReadClipInfo failed for %@: %s", CopyNSString(filePath), error.c_str());
            return;
        }
#else
        status = kMTPluginFormatReaderError_ParsingFailure;
        Log(@"reader", @"BRAW SDK headers are unavailable");
        return;
#endif

        formatDescription = CreateVideoFormatDescription(allocator, filePath, info);
        if (!formatDescription) {
            status = kMTPluginFormatReaderError_ParsingFailure;
            Log(@"reader", @"failed to create format description for %@", CopyNSString(filePath));
            return;
        }

        if (info.audio.present) {
            audioFormatDescription = CreateAudioFormatDescription(allocator, info.audio);
            if (audioFormatDescription) {
                Log(@"reader", @"audio track: %u Hz, %u ch, %u-bit, %llu samples",
                    info.audio.sampleRate, info.audio.channelCount,
                    info.audio.bitDepth, info.audio.sampleCount);
            } else {
                Log(@"reader", @"failed to build audio FD (%u Hz, %u ch, %u-bit) — skipping audio track",
                    info.audio.sampleRate, info.audio.channelCount, info.audio.bitDepth);
            }
        }

        Log(@"reader", @"prepared %@ (%ux%u %.3f fps %llu frames)",
            CopyNSString(filePath), info.width, info.height, info.frameRate, info.frameCount);
    }

    ~BRAWFormatReader()
    {
        if (audioFormatDescription) {
            CFRelease(audioFormatDescription);
        }
        if (formatDescription) {
            CFRelease(formatDescription);
        }
        if (filePath) {
            CFRelease(filePath);
        }
        if (byteSource) {
            CFRelease(byteSource);
        }
        if (allocator) {
            CFRelease(allocator);
        }
    }
};

static CFStringRef CopyReaderDebugDescription(CMBaseObjectRef)
{
    return CFSTR("SpliceKit BRAW format reader");
}

static void FinalizeReader(CMBaseObjectRef object)
{
    Storage<BRAWFormatReader>(object)->~BRAWFormatReader();
}

static OSStatus ReaderCopyProperty(CMBaseObjectRef object, CFStringRef key, CFAllocatorRef allocator, void *valueOut)
{
    BRAWFormatReader *reader = Storage<BRAWFormatReader>(object);
    if (!reader || reader->status != noErr) {
        return reader ? reader->status : kMTPluginFormatReaderError_ParsingFailure;
    }
    if (!CFEqual(key, kMTPluginFormatReaderProperty_Duration)) {
        return kCMBaseObjectError_ValueNotAvailable;
    }
    CFDictionaryRef duration = CMTimeCopyAsDictionary(reader->info.duration, allocator ?: kCFAllocatorDefault);
    if (!duration) {
        return kCMBaseObjectError_ValueNotAvailable;
    }
    *reinterpret_cast<CFDictionaryRef *>(valueOut) = duration;
    return noErr;
}

static const AlignedBaseClass kReaderBaseClass = {
    {},
    {
        kCMBaseObject_ClassVersion_1,
        sizeof(BRAWFormatReader),
        nullptr,
        nullptr,
        FinalizeReader,
        CopyReaderDebugDescription,
        ReaderCopyProperty,
        nullptr,
        nullptr,
        nullptr,
    }
};

static OSStatus ReaderCopyTrackArray(MTPluginFormatReaderRef readerRef, CFArrayRef *trackArrayOut);

static const MTPluginFormatReaderClass kReaderClass = {
    kMTPluginFormatReader_ClassVersion_1,
    ReaderCopyTrackArray,
    nullptr,
};

static const MTPluginFormatReaderVTable kReaderVTable = {
    { nullptr, &kReaderBaseClass.baseClass },
    &kReaderClass,
};

static OSStatus ReaderCopyTrackArray(MTPluginFormatReaderRef readerRef, CFArrayRef *trackArrayOut)
{
    if (!trackArrayOut) {
        return paramErr;
    }
    BRAWFormatReader *reader = ReaderFromRef(readerRef);
    if (!reader) {
        return kMTPluginFormatReaderError_ParsingFailure;
    }
    if (reader->status != noErr) {
        return reader->status;
    }

    Log(@"reader", @"copyTrackArray for %@ (audio=%@)",
        CopyNSString(reader->filePath),
        reader->audioFormatDescription ? @"yes" : @"no");

    MTPluginTrackReaderRef videoTrack = nullptr;
    OSStatus status = CreateTrackReader(reader->allocator, readerRef, reader->info,
                                        reader->formatDescription, kCMMediaType_Video,
                                        reader->filePath, 1, &videoTrack);
    if (status != noErr || !videoTrack) {
        return status ? status : kMTPluginFormatReaderError_AllocationFailure;
    }

    MTPluginTrackReaderRef audioTrack = nullptr;
    if (reader->audioFormatDescription) {
        status = CreateTrackReader(reader->allocator, readerRef, reader->info,
                                   reader->audioFormatDescription, kCMMediaType_Audio,
                                   reader->filePath, 2, &audioTrack);
        if (status != noErr) {
            Log(@"reader", @"failed to create audio track (status=0x%08x); continuing video-only",
                (unsigned)status);
            audioTrack = nullptr;
        }
    }

    CFIndex trackCount = audioTrack ? 2 : 1;
    const void *values[2] = { videoTrack, audioTrack };
    *trackArrayOut = CFArrayCreate(reader->allocator, values, trackCount, &kCFTypeArrayCallBacks);
    CFRelease(videoTrack);
    if (audioTrack) CFRelease(audioTrack);
    return *trackArrayOut ? noErr : kMTPluginFormatReaderError_AllocationFailure;
}

} // namespace

extern "C" __attribute__((visibility("default")))
OSStatus BRAWPluginFormatReader_CreateInstance(
    MTPluginByteSourceRef byteSource,
    CFAllocatorRef allocator,
    CFDictionaryRef,
    MTPluginFormatReaderRef *readerOut)
{
    if (!byteSource || !readerOut) {
        return paramErr;
    }

    CFStringRef debugPath = CopyStandardizedPathFromByteSource(byteSource);
    Log(@"reader", @"factory createInstance path=%@", CopyNSString(debugPath));
    if (debugPath) {
        CFRelease(debugPath);
    }

    CMBaseObjectRef object = nullptr;
    OSStatus status = CMDerivedObjectCreate(
        allocator ?: kCFAllocatorDefault,
        &kReaderVTable.base,
        MTPluginFormatReaderGetClassID(),
        &object);
    if (status != noErr || !object) {
        return status ? status : kMTPluginFormatReaderError_AllocationFailure;
    }

    new (Storage<BRAWFormatReader>(object)) BRAWFormatReader(allocator, byteSource);
    *readerOut = reinterpret_cast<MTPluginFormatReaderRef>(object);
    return noErr;
}
