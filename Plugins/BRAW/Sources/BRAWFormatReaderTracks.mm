//
//  BRAWFormatReaderTracks.mm
//  Creates audio and video tracks and supplies their properties, edits, and cursor entry points.
//

#import "BRAWFormatReaderInternal.h"

using namespace SpliceKitBRAW;

namespace {

static CMItemCount TrackGetTrackEditCount(MTPluginTrackReaderRef trackRef);
static OSStatus TrackGetTrackEditWithIndex(MTPluginTrackReaderRef trackRef, CMItemCount editIndex, CMTimeMapping *mappingOut);

static CFStringRef CopyTrackDebugDescription(CMBaseObjectRef)
{
    return CFSTR("SpliceKit BRAW track reader");
}

static void FinalizeTrack(CMBaseObjectRef object)
{
    Storage<BRAWTrackReader>(object)->~BRAWTrackReader();
}

static OSStatus TrackCopyProperty(CMBaseObjectRef object, CFStringRef key, CFAllocatorRef allocator, void *valueOut)
{
    BRAWTrackReader *track = Storage<BRAWTrackReader>(object);
    if (!track) {
        return kCMBaseObjectError_ValueNotAvailable;
    }

    bool isAudio = (track->mediaType == kCMMediaType_Audio);

    if (CFEqual(key, kMTPluginTrackReaderProperty_Enabled)) {
        *reinterpret_cast<CFBooleanRef *>(valueOut) = kCFBooleanTrue;
        return noErr;
    }

    if (CFEqual(key, kMTPluginTrackReaderProperty_FormatDescriptionArray)) {
        const void *values[1] = { track->formatDescription };
        *reinterpret_cast<CFArrayRef *>(valueOut) = CFArrayCreate(
            allocator ?: track->allocator,
            values,
            1,
            &kCFTypeArrayCallBacks);
        return *reinterpret_cast<CFArrayRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    if (CFEqual(key, kMTPluginTrackReaderProperty_Dimensions)) {
        if (isAudio) {
            return kCMBaseObjectError_ValueNotAvailable;
        }
        int32_t dimensions[2] = {
            (int32_t)track->info.width,
            (int32_t)track->info.height,
        };
        *reinterpret_cast<CFDataRef *>(valueOut) = CFDataCreate(
            allocator ?: track->allocator,
            reinterpret_cast<const UInt8 *>(dimensions),
            (CFIndex)sizeof(dimensions));
        return *reinterpret_cast<CFDataRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    if (CFEqual(key, kMTPluginTrackReaderProperty_NominalFrameRate)) {
        if (isAudio) {
            return kCMBaseObjectError_ValueNotAvailable;
        }
        float rate = track->info.frameRate;
        *reinterpret_cast<CFNumberRef *>(valueOut) = CFNumberCreate(
            allocator ?: track->allocator,
            kCFNumberFloat32Type,
            &rate);
        return *reinterpret_cast<CFNumberRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    if (CFEqual(key, kMTPluginTrackReaderProperty_NaturalTimescale)) {
        int32_t timescale = isAudio
            ? (int32_t)track->info.audio.sampleRate
            : (track->info.frameDuration.timescale > 0 ? track->info.frameDuration.timescale : 600000);
        if (timescale <= 0) timescale = 48000;
        *reinterpret_cast<CFNumberRef *>(valueOut) = CFNumberCreate(
            allocator ?: track->allocator,
            kCFNumberSInt32Type,
            &timescale);
        return *reinterpret_cast<CFNumberRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    if (CFEqual(key, kMTPluginTrackReaderProperty_UneditedDuration)) {
        CMTime duration;
        if (isAudio) {
            duration = CMTimeMake((int64_t)track->info.audio.sampleCount,
                                  (int32_t)track->info.audio.sampleRate);
        } else {
            duration = track->info.duration;
        }
        *reinterpret_cast<CFDictionaryRef *>(valueOut) = CMTimeCopyAsDictionary(
            duration,
            allocator ?: track->allocator);
        return *reinterpret_cast<CFDictionaryRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    if (CFEqual(key, kMTPluginTrackReaderProperty_TotalSampleDataLength)) {
        int64_t totalLength = isAudio
            ? (int64_t)track->info.audio.sampleCount * (int64_t)(track->info.audio.bitDepth / 8) * (int64_t)track->info.audio.channelCount
            : (int64_t)track->info.frameCount * (int64_t)sizeof(uint32_t);
        *reinterpret_cast<CFNumberRef *>(valueOut) = CFNumberCreate(
            allocator ?: track->allocator,
            kCFNumberSInt64Type,
            &totalLength);
        return *reinterpret_cast<CFNumberRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    if (CFEqual(key, kMTPluginTrackReaderProperty_EstimatedDataRate)) {
        Float64 dataRate;
        if (isAudio) {
            dataRate = (Float64)track->info.audio.sampleRate * 8.0 * (track->info.audio.bitDepth / 8) * track->info.audio.channelCount;
        } else {
            dataRate = (Float64)sizeof(uint32_t) * 8.0 * (track->info.frameRate > 0.0 ? track->info.frameRate : 24.0);
        }
        *reinterpret_cast<CFNumberRef *>(valueOut) = CFNumberCreate(
            allocator ?: track->allocator,
            kCFNumberFloat64Type,
            &dataRate);
        return *reinterpret_cast<CFNumberRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    if (CFEqual(key, kMTPluginTrackReaderProperty_PreferredTransform)) {
        if (isAudio) {
            return kCMBaseObjectError_ValueNotAvailable;
        }
        CGAffineTransform identity = { 1.0, 0.0, 0.0, 1.0, 0.0, 0.0 };
        *reinterpret_cast<CFDataRef *>(valueOut) = CFDataCreate(
            allocator ?: track->allocator,
            reinterpret_cast<const UInt8 *>(&identity),
            (CFIndex)sizeof(identity));
        return *reinterpret_cast<CFDataRef *>(valueOut) ? noErr : kCMBaseObjectError_ValueNotAvailable;
    }

    return kCMBaseObjectError_ValueNotAvailable;
}

static const AlignedBaseClass kTrackBaseClass = {
    {},
    {
        kCMBaseObject_ClassVersion_1,
        sizeof(BRAWTrackReader),
        nullptr,
        nullptr,
        FinalizeTrack,
        CopyTrackDebugDescription,
        TrackCopyProperty,
        nullptr,
        nullptr,
        nullptr,
    }
};

static OSStatus TrackGetTrackInfo(MTPluginTrackReaderRef trackRef, MTPersistentTrackID *trackIDOut, CMMediaType *mediaTypeOut);
static OSStatus TrackCreateCursorAtPresentationTime(MTPluginTrackReaderRef trackRef, CMTime time, MTPluginSampleCursorRef *cursorOut);
static OSStatus TrackCreateCursorAtFirst(MTPluginTrackReaderRef trackRef, MTPluginSampleCursorRef *cursorOut);
static OSStatus TrackCreateCursorAtLast(MTPluginTrackReaderRef trackRef, MTPluginSampleCursorRef *cursorOut);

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

} // namespace

OSStatus CreateTrackReader(CFAllocatorRef allocator,
                                  MTPluginFormatReaderRef readerRef,
                                  const ClipInfo &info,
                                  CMFormatDescriptionRef description,
                                  CMMediaType mediaType,
                                  CFStringRef filePath,
                                  MTPersistentTrackID trackID,
                                  MTPluginTrackReaderRef *trackOut)
{
    CMBaseObjectRef object = nullptr;
    OSStatus status = CMDerivedObjectCreate(
        allocator ?: kCFAllocatorDefault,
        &kTrackVTable.base,
        MTPluginTrackReaderGetClassID(),
        &object);
    if (status != noErr || !object) {
        return status ? status : kMTPluginFormatReaderError_AllocationFailure;
    }

    new (Storage<BRAWTrackReader>(object)) BRAWTrackReader(allocator, readerRef, info, description, mediaType, filePath, trackID);
    *trackOut = reinterpret_cast<MTPluginTrackReaderRef>(object);
    return noErr;
}

namespace {

static OSStatus TrackGetTrackInfo(MTPluginTrackReaderRef trackRef, MTPersistentTrackID *trackIDOut, CMMediaType *mediaTypeOut)
{
    BRAWTrackReader *track = TrackFromRef(trackRef);
    if (!track || !trackIDOut || !mediaTypeOut) {
        return paramErr;
    }
    *trackIDOut = track->trackID;
    *mediaTypeOut = track->mediaType;
    return noErr;
}

static CMItemCount TrackGetTrackEditCount(MTPluginTrackReaderRef trackRef)
{
    BRAWTrackReader *track = TrackFromRef(trackRef);
    return track ? 1 : 0;
}

static OSStatus TrackGetTrackEditWithIndex(MTPluginTrackReaderRef trackRef, CMItemCount editIndex, CMTimeMapping *mappingOut)
{
    BRAWTrackReader *track = TrackFromRef(trackRef);
    if (!track || !mappingOut || editIndex != 0) {
        return paramErr;
    }

    CMTime duration;
    if (track->mediaType == kCMMediaType_Audio) {
        duration = CMTimeMake((int64_t)track->info.audio.sampleCount,
                              (int32_t)track->info.audio.sampleRate);
    } else {
        duration = track->info.duration;
    }
    mappingOut->source.start = kCMTimeZero;
    mappingOut->source.duration = duration;
    mappingOut->target = mappingOut->source;
    return noErr;
}

static uint64_t UnitForTime(const BRAWTrackReader *track, CMTime time)
{
    if (!track) return 0;
    if (track->mediaType == kCMMediaType_Audio) {
        if (!CMTIME_IS_NUMERIC(time) || CMTIME_COMPARE_INLINE(time, <=, kCMTimeZero)) {
            return 0;
        }
        Float64 seconds = CMTimeGetSeconds(time);
        if (!(seconds > 0.0)) return 0;
        uint64_t sampleIdx = (uint64_t)floor(seconds * track->info.audio.sampleRate + 0.0001);
        uint64_t chunkIdx = sampleIdx / kAudioSamplesPerChunk;
        if (track->audioChunkCount && chunkIdx >= track->audioChunkCount) {
            chunkIdx = track->audioChunkCount - 1;
        }
        return chunkIdx;
    }
    return FrameIndexForTime(time, track->info);
}

static OSStatus TrackCreateCursorAtPresentationTime(MTPluginTrackReaderRef trackRef, CMTime time, MTPluginSampleCursorRef *cursorOut)
{
    if (!cursorOut) {
        return paramErr;
    }
    BRAWTrackReader *track = TrackFromRef(trackRef);
    if (!track) {
        return kMTPluginSampleCursorError_NoSamples;
    }
    uint64_t unit = UnitForTime(track, time);
    return CreateCursor(track->allocator, trackRef, unit, cursorOut);
}

static OSStatus TrackCreateCursorAtFirst(MTPluginTrackReaderRef trackRef, MTPluginSampleCursorRef *cursorOut)
{
    BRAWTrackReader *track = TrackFromRef(trackRef);
    if (!track || !cursorOut) {
        return paramErr;
    }
    return CreateCursor(track->allocator, trackRef, 0, cursorOut);
}

static OSStatus TrackCreateCursorAtLast(MTPluginTrackReaderRef trackRef, MTPluginSampleCursorRef *cursorOut)
{
    BRAWTrackReader *track = TrackFromRef(trackRef);
    if (!track || !cursorOut) {
        return paramErr;
    }
    uint64_t total = TrackCursorUnitCount(track);
    uint64_t last = total ? total - 1 : 0;
    return CreateCursor(track->allocator, trackRef, last, cursorOut);
}

} // namespace
