//
//  MKVFormatReader.mm
//  Creates Matroska readers and tracks and exposes their properties and edits.
//

#import "MKVFormatReaderInternal.h"

using namespace SpliceKitMKV;

namespace {

__attribute__((constructor))
static void MKVFormatReaderBundleDidLoad()
{
    Log(@"reader", @"bundle loaded pid=%d", getpid());
}

// --------- MT callbacks: reader ------------------------------------------
static CFStringRef CopyReaderDebugDescription(CMBaseObjectRef) {
    return CFSTR("SpliceKit MKV format reader");
}

static void FinalizeReader(CMBaseObjectRef object) {
    Storage<MKVFormatReader>(object)->~MKVFormatReader();
}

static OSStatus ReaderCopyProperty(CMBaseObjectRef object, CFStringRef key,
                                    CFAllocatorRef allocator, void *valueOut)
{
    MKVFormatReader *reader = Storage<MKVFormatReader>(object);
    if (!reader || reader->status != noErr) {
        return reader ? reader->status : kMTPluginFormatReaderError_ParsingFailure;
    }
    if (CFEqual(key, kMTPluginFormatReaderProperty_Duration)) {
        CFDictionaryRef d = CMTimeCopyAsDictionary(reader->data.duration,
                                                    allocator ?: kCFAllocatorDefault);
        if (!d) return kCMBaseObjectError_ValueNotAvailable;
        *reinterpret_cast<CFDictionaryRef *>(valueOut) = d;
        return noErr;
    }
    return kCMBaseObjectError_ValueNotAvailable;
}

static const AlignedBaseClass kReaderBaseClass = {
    {},
    {
        kCMBaseObject_ClassVersion_1,
        sizeof(MKVFormatReader),
        nullptr, nullptr,
        FinalizeReader,
        CopyReaderDebugDescription,
        ReaderCopyProperty,
        nullptr, nullptr, nullptr,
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

// --------- MT callbacks: track --------------------------------------------
static CFStringRef CopyTrackDebugDescription(CMBaseObjectRef) {
    return CFSTR("SpliceKit MKV track reader");
}

static void FinalizeTrack(CMBaseObjectRef object) {
    Storage<MKVTrackReader>(object)->~MKVTrackReader();
}

static OSStatus TrackCopyProperty(CMBaseObjectRef object, CFStringRef key,
                                   CFAllocatorRef allocator, void *valueOut)
{
    MKVTrackReader *trackReader = Storage<MKVTrackReader>(object);
    if (!trackReader) return kCMBaseObjectError_ValueNotAvailable;
    const TrackInfo &track = trackReader->track();
    bool isAudio = (track.mediaType == kCMMediaType_Audio);

    if (CFEqual(key, kMTPluginTrackReaderProperty_Enabled)) {
        *reinterpret_cast<CFBooleanRef *>(valueOut) = kCFBooleanTrue;
        return noErr;
    }
    if (CFEqual(key, kMTPluginTrackReaderProperty_FormatDescriptionArray)) {
        const void *values[1] = { track.formatDescription };
        CFArrayRef arr = CFArrayCreate(allocator ?: trackReader->allocator,
                                       values, 1, &kCFTypeArrayCallBacks);
        *reinterpret_cast<CFArrayRef *>(valueOut) = arr;
        return arr ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }
    if (CFEqual(key, kMTPluginTrackReaderProperty_Dimensions)) {
        if (isAudio) return kCMBaseObjectError_ValueNotAvailable;
        int32_t dims[2] = { (int32_t)track.width, (int32_t)track.height };
        CFDataRef d = CFDataCreate(allocator ?: trackReader->allocator,
                                    (const UInt8 *)dims, (CFIndex)sizeof(dims));
        *reinterpret_cast<CFDataRef *>(valueOut) = d;
        return d ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }
    if (CFEqual(key, kMTPluginTrackReaderProperty_NominalFrameRate)) {
        if (isAudio || track.nominalFrameRate <= 0.0f) {
            return kCMBaseObjectError_ValueNotAvailable;
        }
        float r = track.nominalFrameRate;
        *reinterpret_cast<CFNumberRef *>(valueOut) = CFNumberCreate(
            allocator ?: trackReader->allocator, kCFNumberFloat32Type, &r);
        return noErr;
    }
    if (CFEqual(key, kMTPluginTrackReaderProperty_NaturalTimescale)) {
        int32_t ts = isAudio ? (int32_t)track.sampleRate : kPresentationTimescale;
        if (ts <= 0) ts = kPresentationTimescale;
        *reinterpret_cast<CFNumberRef *>(valueOut) = CFNumberCreate(
            allocator ?: trackReader->allocator, kCFNumberSInt32Type, &ts);
        return noErr;
    }
    if (CFEqual(key, kMTPluginTrackReaderProperty_UneditedDuration)) {
        CMTime d = ReaderFromRef(trackReader->owner)->data.duration;
        CFDictionaryRef dict = CMTimeCopyAsDictionary(d, allocator ?: trackReader->allocator);
        *reinterpret_cast<CFDictionaryRef *>(valueOut) = dict;
        return dict ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }
    return kCMBaseObjectError_ValueNotAvailable;
}

static const AlignedBaseClass kTrackBaseClass = {
    {},
    {
        kCMBaseObject_ClassVersion_1,
        sizeof(MKVTrackReader),
        nullptr, nullptr,
        FinalizeTrack,
        CopyTrackDebugDescription,
        TrackCopyProperty,
        nullptr, nullptr, nullptr,
    }
};

static OSStatus TrackGetTrackInfo(MTPluginTrackReaderRef trackRef,
                                   MTPersistentTrackID *trackIDOut,
                                   CMMediaType *mediaTypeOut)
{
    MKVTrackReader *tr = TrackFromRef(trackRef);
    if (!tr) return paramErr;
    const TrackInfo &info = tr->track();
    if (trackIDOut) *trackIDOut = (MTPersistentTrackID)info.persistentID;
    if (mediaTypeOut) *mediaTypeOut = info.mediaType;
    return noErr;
}

static CMItemCount TrackGetTrackEditCount(MTPluginTrackReaderRef) {
    return 1;
}

static OSStatus TrackGetTrackEditWithIndex(MTPluginTrackReaderRef trackRef,
                                            CMItemCount editIndex,
                                            CMTimeMapping *mappingOut)
{
    if (editIndex != 0 || !mappingOut) return paramErr;
    MKVTrackReader *tr = TrackFromRef(trackRef);
    if (!tr) return paramErr;
    CMTime d = ReaderFromRef(tr->owner)->data.duration;
    CMTimeRange r = CMTimeRangeMake(kCMTimeZero, d);
    mappingOut->source = r;
    mappingOut->target = r;
    return noErr;
}

static OSStatus TrackCreateCursorAtFirst(MTPluginTrackReaderRef trackRef,
                                          MTPluginSampleCursorRef *out)
{
    return CreateCursorForIndex(trackRef, 0, out);
}

static OSStatus TrackCreateCursorAtLast(MTPluginTrackReaderRef trackRef,
                                         MTPluginSampleCursorRef *out)
{
    MKVTrackReader *tr = TrackFromRef(trackRef);
    if (!tr) return paramErr;
    int64_t count = (int64_t)tr->track().blocks.size();
    return CreateCursorForIndex(trackRef, std::max<int64_t>(0, count - 1), out);
}

} // namespace

int64_t SampleIndexAtOrBefore(const std::vector<BlockEntry> &blocks, int64_t targetNs)
{
    // Preserve the existing PTS search over decode order, including reordered samples.
    int64_t lo = 0, hi = (int64_t)blocks.size() - 1, best = 0;
    while (lo <= hi) {
        int64_t mid = lo + (hi - lo) / 2;
        if (blocks[mid].presentationTimeNs <= targetNs) {
            best = mid;
            lo = mid + 1;
        } else {
            hi = mid - 1;
        }
    }
    return best;
}

namespace {

static int64_t SyncSampleIndex(const TrackInfo &track, int64_t index)
{
    if (index == 0 || track.blocks[index].keyframe) return index;
    // These runs are indexed in decode order, independently of B-frame PTS.
    const size_t *starts = track.dependentRunStarts.data();
    size_t lo = 0, hi = track.dependentRunStarts.size();
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (starts[mid] <= static_cast<size_t>(index)) lo = mid + 1;
        else hi = mid;
    }
    return lo == 0 ? 0 : static_cast<int64_t>(starts[lo - 1] - 1);
}

static OSStatus TrackCreateCursorAtPresentationTime(MTPluginTrackReaderRef trackRef,
                                                     CMTime ts,
                                                     MTPluginSampleCursorRef *out)
{
    MKVTrackReader *tr = TrackFromRef(trackRef);
    if (!tr) return paramErr;
    const auto &track = tr->track();
    if (track.blocks.empty()) return CreateCursorForIndex(trackRef, 0, out);

    int64_t targetNs = (int64_t)(CMTimeGetSeconds(ts) * 1e9);
    int64_t index = SampleIndexAtOrBefore(track.blocks, targetNs);
    return CreateCursorForIndex(trackRef, SyncSampleIndex(track, index), out);
}

static const MTPluginTrackReaderClass kTrackClass = {
    kMTPluginTrackReader_ClassVersion_1,
    TrackGetTrackInfo,
    TrackGetTrackEditCount,
    TrackGetTrackEditWithIndex,
    TrackCreateCursorAtPresentationTime,
    TrackCreateCursorAtFirst,
    TrackCreateCursorAtLast,
};

static const MTPluginTrackReaderVTable kTrackVTable = {
    { nullptr, &kTrackBaseClass.baseClass },
    &kTrackClass,
};

// --------- Reader: CopyTrackArray entry point -----------------------------
static OSStatus ReaderCopyTrackArray(MTPluginFormatReaderRef readerRef, CFArrayRef *trackArrayOut) {
    MKVFormatReader *reader = ReaderFromRef(readerRef);
    if (!reader || !trackArrayOut) return paramErr;
    if (reader->status != noErr) return reader->status;

    NSMutableArray *trackArray = [NSMutableArray arrayWithCapacity:reader->data.tracks.size()];
    for (size_t i = 0; i < reader->data.tracks.size(); ++i) {
        CMBaseObjectRef trackObject = nullptr;
        OSStatus st = CMDerivedObjectCreate(
            reader->allocator,
            &kTrackVTable.base,
            MTPluginTrackReaderGetClassID(),
            &trackObject);
        if (st != noErr || !trackObject) {
            return st ? st : kMTPluginFormatReaderError_AllocationFailure;
        }
        new (Storage<MKVTrackReader>(trackObject)) MKVTrackReader(
            reader->allocator, readerRef, i);
        [trackArray addObject:(__bridge id)trackObject];
        CFRelease(trackObject); // array retains
    }
    *trackArrayOut = (CFArrayRef)CFBridgingRetain([trackArray copy]);
    return noErr;
}

} // namespace

extern "C" __attribute__((visibility("default")))
OSStatus MKVPluginFormatReader_CreateInstance(
    MTPluginByteSourceRef byteSource,
    CFAllocatorRef allocator,
    CFDictionaryRef,
    MTPluginFormatReaderRef *readerOut)
{
    if (!byteSource || !readerOut) return paramErr;

    CFStringRef dbgPath = CopyStandardizedPathFromByteSource(byteSource);
    Log(@"reader", @"factory createInstance path=%@", CopyNSString(dbgPath));
    if (dbgPath) CFRelease(dbgPath);

    CMBaseObjectRef object = nullptr;
    OSStatus st = CMDerivedObjectCreate(
        allocator ?: kCFAllocatorDefault,
        &kReaderVTable.base,
        MTPluginFormatReaderGetClassID(),
        &object);
    if (st != noErr || !object) {
        return st ? st : kMTPluginFormatReaderError_AllocationFailure;
    }

    new (Storage<MKVFormatReader>(object)) MKVFormatReader(allocator, byteSource);
    MKVFormatReader *reader = Storage<MKVFormatReader>(object);
    if (reader->status != noErr) {
        OSStatus parseStatus = reader->status;
        CFRelease(object);
        return parseStatus;
    }
    *readerOut = reinterpret_cast<MTPluginFormatReaderRef>(object);
    return noErr;
}
