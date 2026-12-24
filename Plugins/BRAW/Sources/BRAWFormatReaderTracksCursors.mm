//
//  BRAWFormatReaderTracksCursors.mm
//  Implements cursor allocation, navigation, timing, and format queries.
//

#import "BRAWFormatReaderInternal.h"

using namespace SpliceKitBRAW;

namespace {

static CFStringRef CopyCursorDebugDescription(CMBaseObjectRef)
{
    return CFSTR("SpliceKit BRAW sample cursor");
}

static void FinalizeCursor(CMBaseObjectRef object)
{
    Storage<BRAWSampleCursor>(object)->~BRAWSampleCursor();
}

} // namespace

const BRAWTrackReader *TrackForCursor(const BRAWSampleCursor *cursor)
{
    return cursor ? TrackFromRef(cursor->track) : nullptr;
}

// Number of cursor-addressable units in the track: video frames or audio chunks.
uint64_t TrackCursorUnitCount(const BRAWTrackReader *track)
{
    if (!track) return 0;
    if (track->mediaType == kCMMediaType_Audio) {
        return (uint64_t)track->audioChunkCount;
    }
    return track->info.frameCount;
}

uint64_t ClampUnit(const BRAWTrackReader *track, uint64_t unit)
{
    uint64_t count = TrackCursorUnitCount(track);
    if (count == 0) return 0;
    return std::min(unit, count - 1);
}

namespace {

// Back-compat alias for the video-specific helper used in timing lookups.
static uint64_t ClampFrameIndex(const BRAWTrackReader *track, uint64_t frameIndex)
{
    return ClampUnit(track, frameIndex);
}

} // namespace

CMTime PresentationTimeForUnit(const BRAWTrackReader *track, uint64_t unit)
{
    if (track->mediaType == kCMMediaType_Audio) {
        // Audio: unit == chunk index → time = chunk * chunkDuration.
        return CMTimeMake((int64_t)unit * (int64_t)kAudioSamplesPerChunk,
                          (int32_t)track->info.audio.sampleRate);
    }
    return CMTimeMultiply(track->info.frameDuration, (int32_t)unit);
}

namespace {

static CMTime PresentationTimeForFrame(const BRAWTrackReader *track, uint64_t frameIndex)
{
    return PresentationTimeForUnit(track, frameIndex);
}

static CMTime UnitDuration(const BRAWTrackReader *track)
{
    if (track->mediaType == kCMMediaType_Audio) {
        return track->audioChunkDuration;
    }
    return track->info.frameDuration;
}

static double UnitsPerSecond(const BRAWTrackReader *track)
{
    if (track->mediaType == kCMMediaType_Audio) {
        return (double)track->info.audio.sampleRate / (double)kAudioSamplesPerChunk;
    }
    return (double)track->info.frameRate;
}

static OSStatus CursorCopyProperty(CMBaseObjectRef, CFStringRef, CFAllocatorRef, void *)
{
    return kCMBaseObjectError_ValueNotAvailable;
}

static const AlignedBaseClass kCursorBaseClass = {
    {},
    {
        kCMBaseObject_ClassVersion_1,
        sizeof(BRAWSampleCursor),
        nullptr,
        nullptr,
        FinalizeCursor,
        CopyCursorDebugDescription,
        CursorCopyProperty,
        nullptr,
        nullptr,
        nullptr,
    }
};

static OSStatus CursorCopy(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorRef *cursorOut);
static OSStatus CursorStepInDecodeOrder(MTPluginSampleCursorRef cursorRef, int64_t steps, int64_t *stepsTaken);
static OSStatus CursorStepInPresentationOrder(MTPluginSampleCursorRef cursorRef, int64_t steps, int64_t *stepsTaken);
static OSStatus CursorStepByDecodeTime(MTPluginSampleCursorRef cursorRef, CMTime delta, Boolean *wasPinned);
static OSStatus CursorStepByPresentationTime(MTPluginSampleCursorRef cursorRef, CMTime delta, Boolean *wasPinned);
static CFComparisonResult CursorCompareInDecodeOrder(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorRef otherRef);
static OSStatus CursorGetSampleTiming(MTPluginSampleCursorRef cursorRef, CMSampleTimingInfo *timingOut);
static OSStatus CursorGetSyncInfo(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorSyncInfo *syncInfoOut);
static OSStatus CursorCopyFormatDescription(MTPluginSampleCursorRef cursorRef, CMFormatDescriptionRef *formatDescriptionOut);
static OSStatus CursorCopySampleLocation(MTPluginSampleCursorRef, MTPluginSampleCursorStorageRange *, MTPluginByteSourceRef *);

static OSStatus CursorGetPlayableHorizon(MTPluginSampleCursorRef cursorRef, CMTime *horizonOut);

static const MTPluginSampleCursorClass kCursorClass = {
    kMTPluginSampleCursor_ClassVersion_4,
    CursorCopy,
    CursorStepInDecodeOrder,
    CursorStepInPresentationOrder,
    CursorStepByDecodeTime,
    CursorStepByPresentationTime,
    CursorCompareInDecodeOrder,
    CursorGetSampleTiming,
    CursorGetSyncInfo,
    nullptr,
    nullptr,
    CursorCopySampleLocation,
    nullptr,
    CursorCopyFormatDescription,
    CursorCreateSampleBuffer,
    nullptr,
    nullptr,
    nullptr,
    CursorGetPlayableHorizon,
};

static const MTPluginSampleCursorVTable kCursorVTable = {
    { nullptr, &kCursorBaseClass.baseClass },
    &kCursorClass,
    nullptr,
};

} // namespace

OSStatus CreateCursor(CFAllocatorRef allocator, MTPluginTrackReaderRef trackRef, uint64_t frameIndex, MTPluginSampleCursorRef *cursorOut)
{
    CMBaseObjectRef object = nullptr;
    OSStatus status = CMDerivedObjectCreate(
        allocator ?: kCFAllocatorDefault,
        &kCursorVTable.base,
        MTPluginSampleCursorGetClassID(),
        &object);
    if (status != noErr || !object) {
        return status ? status : kMTPluginFormatReaderError_AllocationFailure;
    }

    new (Storage<BRAWSampleCursor>(object)) BRAWSampleCursor(allocator, trackRef, frameIndex);
    *cursorOut = reinterpret_cast<MTPluginSampleCursorRef>(object);
    return noErr;
}

namespace {

static OSStatus CursorCopy(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorRef *cursorOut)
{
    BRAWSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !cursorOut) {
        return paramErr;
    }
    return CreateCursor(cursor->allocator, cursor->track, cursor->frameIndex, cursorOut);
}

static OSStatus StepCursor(BRAWSampleCursor *cursor, int64_t steps, int64_t *stepsTaken)
{
    const BRAWTrackReader *track = TrackForCursor(cursor);
    if (!track || !stepsTaken) {
        return paramErr;
    }
    uint64_t total = TrackCursorUnitCount(track);
    if (total == 0) {
        *stepsTaken = 0;
        return kMTPluginSampleCursorError_NoSamples;
    }
    int64_t target = (int64_t)cursor->frameIndex + steps;
    target = std::max<int64_t>(0, std::min<int64_t>(target, (int64_t)total - 1));
    *stepsTaken = target - (int64_t)cursor->frameIndex;
    cursor->frameIndex = (uint64_t)target;
    return noErr;
}

static OSStatus CursorStepInDecodeOrder(MTPluginSampleCursorRef cursorRef, int64_t steps, int64_t *stepsTaken)
{
    return StepCursor(CursorFromRef(cursorRef), steps, stepsTaken);
}

static OSStatus CursorStepInPresentationOrder(MTPluginSampleCursorRef cursorRef, int64_t steps, int64_t *stepsTaken)
{
    return StepCursor(CursorFromRef(cursorRef), steps, stepsTaken);
}

static OSStatus StepCursorByTime(BRAWSampleCursor *cursor, CMTime delta, Boolean *wasPinned)
{
    const BRAWTrackReader *track = TrackForCursor(cursor);
    if (!track || !wasPinned) {
        return paramErr;
    }
    uint64_t total = TrackCursorUnitCount(track);
    if (!total) {
        *wasPinned = true;
        return kMTPluginSampleCursorError_NoSamples;
    }
    Float64 seconds = CMTimeGetSeconds(delta);
    int64_t steps = (int64_t)llround(seconds * UnitsPerSecond(track));
    int64_t taken = 0;
    OSStatus status = StepCursor(cursor, steps, &taken);
    *wasPinned = (taken != steps);
    return status;
}

static OSStatus CursorStepByDecodeTime(MTPluginSampleCursorRef cursorRef, CMTime delta, Boolean *wasPinned)
{
    return StepCursorByTime(CursorFromRef(cursorRef), delta, wasPinned);
}

static OSStatus CursorStepByPresentationTime(MTPluginSampleCursorRef cursorRef, CMTime delta, Boolean *wasPinned)
{
    return StepCursorByTime(CursorFromRef(cursorRef), delta, wasPinned);
}

static CFComparisonResult CursorCompareInDecodeOrder(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorRef otherRef)
{
    BRAWSampleCursor *cursor = CursorFromRef(cursorRef);
    BRAWSampleCursor *other = CursorFromRef(otherRef);
    if (!cursor || !other) {
        return kCFCompareLessThan;
    }
    if (cursor->track != other->track) {
        return kCFCompareLessThan;
    }
    if (cursor->frameIndex < other->frameIndex) {
        return kCFCompareLessThan;
    }
    if (cursor->frameIndex > other->frameIndex) {
        return kCFCompareGreaterThan;
    }
    return kCFCompareEqualTo;
}

static OSStatus CursorGetSampleTiming(MTPluginSampleCursorRef cursorRef, CMSampleTimingInfo *timingOut)
{
    BRAWSampleCursor *cursor = CursorFromRef(cursorRef);
    const BRAWTrackReader *track = TrackForCursor(cursor);
    if (!cursor || !track || !timingOut) {
        return paramErr;
    }
    uint64_t unit = ClampUnit(track, cursor->frameIndex);
    timingOut->duration = UnitDuration(track);
    timingOut->presentationTimeStamp = PresentationTimeForUnit(track, unit);
    timingOut->decodeTimeStamp = timingOut->presentationTimeStamp;
    return noErr;
}

static OSStatus CursorGetSyncInfo(MTPluginSampleCursorRef, MTPluginSampleCursorSyncInfo *syncInfoOut)
{
    if (!syncInfoOut) {
        return paramErr;
    }
    syncInfoOut->fullSync = true;
    syncInfoOut->partialSync = false;
    syncInfoOut->droppable = false;
    return noErr;
}

static OSStatus CursorCopyFormatDescription(MTPluginSampleCursorRef cursorRef, CMFormatDescriptionRef *formatDescriptionOut)
{
    BRAWSampleCursor *cursor = CursorFromRef(cursorRef);
    const BRAWTrackReader *track = TrackForCursor(cursor);
    if (!track || !formatDescriptionOut) {
        return paramErr;
    }
    *formatDescriptionOut = (CMFormatDescriptionRef)CFRetain(track->formatDescription);
    return noErr;
}

static OSStatus CursorCopySampleLocation(MTPluginSampleCursorRef, MTPluginSampleCursorStorageRange *, MTPluginByteSourceRef *)
{
    return kCMBaseObjectError_ValueNotAvailable;
}

static OSStatus CursorGetPlayableHorizon(MTPluginSampleCursorRef cursorRef, CMTime *horizonOut)
{
    BRAWSampleCursor *cursor = CursorFromRef(cursorRef);
    const BRAWTrackReader *track = TrackForCursor(cursor);
    if (!cursor || !track || !horizonOut) {
        return paramErr;
    }
    uint64_t total = TrackCursorUnitCount(track);
    uint64_t remaining = (total > cursor->frameIndex) ? (total - cursor->frameIndex) : 0;
    *horizonOut = CMTimeMultiply(UnitDuration(track), (int32_t)remaining);
    return noErr;
}

} // namespace
