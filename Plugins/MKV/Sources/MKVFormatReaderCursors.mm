//
//  MKVFormatReaderCursors.mm
//  Navigates Matroska samples and exposes their timing, storage, and data.
//

#import "MKVFormatReaderInternal.h"

using namespace SpliceKitMKV;

namespace {

static MKVSampleCursor *CursorFromRef(MTPluginSampleCursorRef c) {
    return Storage<MKVSampleCursor>((CMBaseObjectRef)c);
}

// --------- MT callbacks: cursor -------------------------------------------
static CFStringRef CopyCursorDebugDescription(CMBaseObjectRef) {
    return CFSTR("SpliceKit MKV sample cursor");
}

static void FinalizeCursor(CMBaseObjectRef object) {
    Storage<MKVSampleCursor>(object)->~MKVSampleCursor();
}

static const AlignedBaseClass kCursorBaseClass = {
    {},
    {
        kCMBaseObject_ClassVersion_1,
        sizeof(MKVSampleCursor),
        nullptr, nullptr,
        FinalizeCursor,
        CopyCursorDebugDescription,
        nullptr, nullptr, nullptr, nullptr,
    }
};

static OSStatus CursorCopy(MTPluginSampleCursorRef cursorRef,
                            MTPluginSampleCursorRef *outCursor);
static OSStatus CursorStepDecode(MTPluginSampleCursorRef c, int64_t steps, int64_t *taken);
static OSStatus CursorStepPresentation(MTPluginSampleCursorRef c, int64_t steps, int64_t *taken);
static OSStatus CursorStepByDecodeTime(MTPluginSampleCursorRef c, CMTime dt, Boolean *positionedOut);
static OSStatus CursorStepByPresentationTime(MTPluginSampleCursorRef c, CMTime dt, Boolean *positionedOut);
static CFComparisonResult CursorCompare(MTPluginSampleCursorRef a, MTPluginSampleCursorRef b);
static OSStatus CursorGetSampleTiming(MTPluginSampleCursorRef c, CMSampleTimingInfo *out);
static OSStatus CursorGetSyncInfo(MTPluginSampleCursorRef c, MTPluginSampleCursorSyncInfo *out);
static OSStatus CursorGetDependencyInfo(MTPluginSampleCursorRef c, MTPluginSampleCursorDependencyInfo *out);
static Boolean  CursorTestReorder(MTPluginSampleCursorRef a, MTPluginSampleCursorRef b, MTPluginSampleCursorReorderingBoundary);

static OSStatus CursorCopySampleLocation(MTPluginSampleCursorRef c,
                                           MTPluginSampleCursorStorageRange *range,
                                           MTPluginByteSourceRef *source);

static OSStatus CursorCopyChunkDetails(MTPluginSampleCursorRef c,
                                        MTPluginByteSourceRef *source,
                                        MTPluginSampleCursorStorageRange *range,
                                        MTPluginSampleCursorChunkInfo *chunk,
                                        CMItemCount *itemCount);
static OSStatus CursorCopyFormatDescription(MTPluginSampleCursorRef c, CMFormatDescriptionRef *out);
static OSStatus CursorCreateSampleBuffer(MTPluginSampleCursorRef c, MTPluginSampleCursorRef, CMSampleBufferRef *out);
static OSStatus CursorGetPlayableHorizon(MTPluginSampleCursorRef c, CMTime *horizon);

static const MTPluginSampleCursorClass kCursorClass = {
    kMTPluginSampleCursor_ClassVersion_3,
    CursorCopy,
    CursorStepDecode,
    CursorStepPresentation,
    CursorStepByDecodeTime,
    CursorStepByPresentationTime,
    CursorCompare,
    CursorGetSampleTiming,
    CursorGetSyncInfo,
    CursorGetDependencyInfo,
    CursorTestReorder,
    CursorCopySampleLocation,
    CursorCopyChunkDetails,
    CursorCopyFormatDescription,
    CursorCreateSampleBuffer,
    nullptr, nullptr, nullptr,
    CursorGetPlayableHorizon,
};

static const MTPluginSampleCursorVTable kCursorVTable = {
    { nullptr, &kCursorBaseClass.baseClass },
    &kCursorClass,
    nullptr,
};

} // namespace

OSStatus CreateCursorForIndex(MTPluginTrackReaderRef trackRef, int64_t index,
                                      MTPluginSampleCursorRef *cursorOut)
{
    if (!trackRef || !cursorOut) return paramErr;
    MKVTrackReader *tr = TrackFromRef(trackRef);
    if (!tr) return paramErr;
    CMBaseObjectRef object = nullptr;
    OSStatus st = CMDerivedObjectCreate(tr->allocator,
                                         &kCursorVTable.base,
                                         MTPluginSampleCursorGetClassID(),
                                         &object);
    if (st != noErr || !object) {
        return st ? st : kMTPluginFormatReaderError_AllocationFailure;
    }
    new (Storage<MKVSampleCursor>(object)) MKVSampleCursor(tr->allocator, trackRef, index);
    *cursorOut = reinterpret_cast<MTPluginSampleCursorRef>(object);
    return noErr;
}

namespace {

static OSStatus CursorCopy(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorRef *outCursor) {
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !outCursor) return paramErr;
    return CreateCursorForIndex(cursor->track, cursor->blockIndex, outCursor);
}

static OSStatus CursorStepDecode(MTPluginSampleCursorRef cursorRef, int64_t steps, int64_t *takenOut) {
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor) return paramErr;
    int64_t count = cursor->sampleCount();
    int64_t before = cursor->blockIndex;
    cursor->blockIndex = std::max<int64_t>(-1, std::min<int64_t>(count, before + steps));
    if (takenOut) *takenOut = cursor->blockIndex - before;
    return noErr;
}

static OSStatus CursorStepPresentation(MTPluginSampleCursorRef c, int64_t steps, int64_t *takenOut) {
    return CursorStepDecode(c, steps, takenOut);
}

static OSStatus CursorStepByDecodeTime(MTPluginSampleCursorRef cursorRef, CMTime dt, Boolean *positionedOut) {
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor) return paramErr;
    const auto &blocks = cursor->trackInfo().blocks;
    if (blocks.empty()) {
        if (positionedOut) *positionedOut = false;
        return noErr;
    }
    int64_t idx = cursor->blockIndex;
    if (idx < 0) idx = 0;
    if (idx >= (int64_t)blocks.size()) idx = (int64_t)blocks.size() - 1;
    int64_t deltaNs = (int64_t)(CMTimeGetSeconds(dt) * 1e9);
    int64_t targetNs = blocks[idx].presentationTimeNs + deltaNs;

    cursor->blockIndex = SampleIndexAtOrBefore(blocks, targetNs);
    if (positionedOut) *positionedOut = true;
    return noErr;
}

static OSStatus CursorStepByPresentationTime(MTPluginSampleCursorRef c, CMTime dt, Boolean *positionedOut) {
    return CursorStepByDecodeTime(c, dt, positionedOut);
}

static CFComparisonResult CursorCompare(MTPluginSampleCursorRef a, MTPluginSampleCursorRef b) {
    MKVSampleCursor *ca = CursorFromRef(a);
    MKVSampleCursor *cb = CursorFromRef(b);
    if (!ca || !cb) return kCFCompareEqualTo;
    if (ca->blockIndex < cb->blockIndex) return kCFCompareLessThan;
    if (ca->blockIndex > cb->blockIndex) return kCFCompareGreaterThan;
    return kCFCompareEqualTo;
}

static CMTime PTSForBlock(const TrackInfo &track, const BlockEntry &blk) {
    if (track.mediaType == kCMMediaType_Audio) {
        // Express audio PTS in sample-rate timescale for best precision.
        int64_t samples = (int64_t)((double)blk.presentationTimeNs / 1e9 * (double)track.sampleRate);
        return CMTimeMake(samples, (int32_t)track.sampleRate);
    }
    // Microsecond timescale is safe for int32 for movies up to ~35 minutes; for
    // longer files use nanoseconds but lose precision. Most MKVs use <int32 us.
    int64_t us = blk.presentationTimeNs / 1000;
    return CMTimeMake(us, kPresentationTimescale);
}

static CMTime DurationForBlock(const TrackInfo &track, const BlockEntry &blk) {
    if (blk.durationNs > 0) {
        if (track.mediaType == kCMMediaType_Audio) {
            int64_t samples = (int64_t)((double)blk.durationNs / 1e9 * (double)track.sampleRate);
            return CMTimeMake(samples, (int32_t)track.sampleRate);
        }
        return CMTimeMake(blk.durationNs / 1000, kPresentationTimescale);
    }
    // Fall back to 1/framerate for video, 1024/rate for AAC.
    if (track.mediaType == kCMMediaType_Video) {
        float fr = track.nominalFrameRate > 0.0f ? track.nominalFrameRate : 24.0f;
        return CMTimeMake((int64_t)(1e6 / fr), kPresentationTimescale);
    }
    return CMTimeMake(1024, (int32_t)(track.sampleRate ? track.sampleRate : 48000));
}

static OSStatus CursorGetSampleTiming(MTPluginSampleCursorRef cursorRef, CMSampleTimingInfo *out) {
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !out) return paramErr;
    if (!cursor->valid()) return kMTPluginSampleCursorError_NoSamples;
    const TrackInfo &track = cursor->trackInfo();
    const BlockEntry &blk = track.blocks[cursor->blockIndex];
    out->duration = DurationForBlock(track, blk);
    out->presentationTimeStamp = PTSForBlock(track, blk);
    out->decodeTimeStamp = out->presentationTimeStamp;
    return noErr;
}

static OSStatus CursorGetSyncInfo(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorSyncInfo *out) {
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !out) return paramErr;
    if (!cursor->valid()) return kMTPluginSampleCursorError_NoSamples;
    const BlockEntry &blk = cursor->trackInfo().blocks[cursor->blockIndex];
    out->fullSync = blk.keyframe;
    out->partialSync = false;
    out->droppable = false;
    return noErr;
}

static OSStatus CursorGetDependencyInfo(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorDependencyInfo *out) {
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !out) return paramErr;
    if (!cursor->valid()) return kMTPluginSampleCursorError_NoSamples;
    const BlockEntry &blk = cursor->trackInfo().blocks[cursor->blockIndex];
    memset(out, 0, sizeof(*out));
    // Keyframe: doesn't depend on others
    out->sampleIndicatesWhetherItDependsOnOthers = true;
    out->sampleDependsOnOthers = !blk.keyframe;
    return noErr;
}

static Boolean CursorTestReorder(MTPluginSampleCursorRef, MTPluginSampleCursorRef, MTPluginSampleCursorReorderingBoundary) {
    return false; // MKV delivered in decode order with no reorder needed for single-cursor stepping
}

static OSStatus CursorCopySampleLocation(MTPluginSampleCursorRef cursorRef,
                                           MTPluginSampleCursorStorageRange *range,
                                           MTPluginByteSourceRef *source)
{
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !range || !source) return paramErr;
    if (!cursor->valid()) return kMTPluginSampleCursorError_NoSamples;
    MKVTrackReader *tr = TrackFromRef(cursor->track);
    MKVFormatReader *reader = ReaderFromRef(tr->owner);
    const BlockEntry &blk = cursor->trackInfo().blocks[cursor->blockIndex];
    range->offset = blk.fileOffset;
    range->length = blk.frameSize;
    *source = (MTPluginByteSourceRef)CFRetain(reader->byteSource);
    return noErr;
}

static OSStatus CursorCopyChunkDetails(MTPluginSampleCursorRef cursorRef,
                                        MTPluginByteSourceRef *source,
                                        MTPluginSampleCursorStorageRange *range,
                                        MTPluginSampleCursorChunkInfo *chunk,
                                        CMItemCount *itemCount)
{
    // Represent each MKV frame as its own "chunk" of 1 sample.
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor) return paramErr;
    if (!cursor->valid()) return kMTPluginSampleCursorError_NoSamples;
    const BlockEntry &blk = cursor->trackInfo().blocks[cursor->blockIndex];
    MKVTrackReader *tr = TrackFromRef(cursor->track);
    MKVFormatReader *reader = ReaderFromRef(tr->owner);

    if (range) { range->offset = blk.fileOffset; range->length = blk.frameSize; }
    if (source) *source = (MTPluginByteSourceRef)CFRetain(reader->byteSource);
    if (chunk) {
        chunk->chunkSampleCount = 1;
        chunk->chunkHasUniformSampleSizes = true;
        chunk->chunkHasUniformSampleDurations = true;
        chunk->chunkHasUniformFormatDescriptions = true;
        memset(chunk->pad, 0, sizeof(chunk->pad));
    }
    if (itemCount) *itemCount = 1;
    return noErr;
}

static OSStatus CursorCopyFormatDescription(MTPluginSampleCursorRef cursorRef, CMFormatDescriptionRef *out) {
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !out) return paramErr;
    const TrackInfo &track = cursor->trackInfo();
    *out = (CMFormatDescriptionRef)CFRetain(track.formatDescription);
    return noErr;
}

static OSStatus CursorCreateSampleBuffer(MTPluginSampleCursorRef cursorRef,
                                          MTPluginSampleCursorRef,
                                          CMSampleBufferRef *sampleBufferOut)
{
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !sampleBufferOut) return paramErr;
    if (!cursor->valid()) return kMTPluginSampleCursorError_NoSamples;
    const TrackInfo &track = cursor->trackInfo();
    const BlockEntry &blk = track.blocks[cursor->blockIndex];
    MKVTrackReader *tr = TrackFromRef(cursor->track);
    MKVFormatReader *reader = ReaderFromRef(tr->owner);

    void *buffer = malloc((size_t)blk.frameSize);
    if (!buffer) return kMTPluginFormatReaderError_AllocationFailure;
    size_t read = 0;
    OSStatus st = MTPluginByteSourceRead(reader->byteSource,
                                          (size_t)blk.frameSize,
                                          blk.fileOffset,
                                          buffer,
                                          &read);
    if (st != noErr || read != (size_t)blk.frameSize) {
        free(buffer);
        Log(@"cursor", @"byte-source read failed st=%d got=%zu want=%d", (int)st, read, blk.frameSize);
        return st ? st : kMTPluginFormatReaderError_ParsingFailure;
    }

    CMBlockBufferRef blockBuffer = nullptr;
    st = CMBlockBufferCreateWithMemoryBlock(
        tr->allocator,
        buffer,
        (size_t)blk.frameSize,
        kCFAllocatorMalloc,
        nullptr, 0,
        (size_t)blk.frameSize,
        0,
        &blockBuffer);
    if (st != noErr || !blockBuffer) {
        free(buffer);
        return st ? st : kMTPluginFormatReaderError_AllocationFailure;
    }

    CMSampleTimingInfo timing = {};
    timing.duration = DurationForBlock(track, blk);
    timing.presentationTimeStamp = PTSForBlock(track, blk);
    timing.decodeTimeStamp = timing.presentationTimeStamp;
    size_t sampleSize = (size_t)blk.frameSize;

    st = CMSampleBufferCreateReady(
        tr->allocator,
        blockBuffer,
        track.formatDescription,
        1, 1, &timing,
        1, &sampleSize,
        sampleBufferOut);
    CFRelease(blockBuffer);
    return st;
}

static OSStatus CursorGetPlayableHorizon(MTPluginSampleCursorRef cursorRef, CMTime *horizon) {
    MKVSampleCursor *cursor = CursorFromRef(cursorRef);
    if (!cursor || !horizon) return paramErr;
    const TrackInfo &track = cursor->trackInfo();
    if (track.blocks.empty()) { *horizon = kCMTimeZero; return noErr; }
    int64_t lastNs = track.blocks.back().presentationTimeNs + std::max<int64_t>(track.blocks.back().durationNs, 0);
    int64_t currentNs = (cursor->blockIndex >= 0 && cursor->blockIndex < (int64_t)track.blocks.size())
        ? track.blocks[cursor->blockIndex].presentationTimeNs : 0;
    int64_t remainingNs = std::max<int64_t>(0, lastNs - currentNs);
    *horizon = CMTimeMake(remainingNs / 1000, kPresentationTimescale);
    return noErr;
}

} // namespace
