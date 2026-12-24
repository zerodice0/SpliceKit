//
//  BRAWFormatReaderTracksSamples.mm
//  Creates audio and video sample buffers and reads audio through the host bridge.
//

#import "BRAWFormatReaderInternal.h"

using namespace SpliceKitBRAW;

namespace {

// Host bridge: the reader asks the host (SpliceKit dylib) to read audio samples
// through its cached BRAW SDK clip. Keeps the SDK clip open across reads rather
// than re-opening per sample buffer.
typedef BOOL (*SKBRAWReadAudioFn)(CFStringRef, uint64_t, uint32_t, void *, uint32_t, uint32_t *, uint32_t *);

static SKBRAWReadAudioFn ResolveHostReadAudioFn()
{
    static SKBRAWReadAudioFn fn = (SKBRAWReadAudioFn)-1;
    if (fn == (SKBRAWReadAudioFn)-1) {
        fn = (SKBRAWReadAudioFn)dlsym(RTLD_DEFAULT, "SpliceKitBRAW_ReadAudioSamples");
        Log(@"reader", @"host ReadAudioSamples fn %@", fn ? @"available" : @"unavailable");
    }
    return fn;
}

static OSStatus CursorCreateVideoSampleBuffer(BRAWSampleCursor *cursor,
                                              const BRAWTrackReader *track,
                                              CMSampleBufferRef *sampleBufferOut)
{
    uint32_t frameIndex = (uint32_t)ClampUnit(track, cursor->frameIndex);
    CMBlockBufferRef blockBuffer = nullptr;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        track->allocator,
        nullptr,
        sizeof(frameIndex),
        kCFAllocatorDefault,
        nullptr,
        0,
        sizeof(frameIndex),
        0,
        &blockBuffer);
    if (status != noErr || !blockBuffer) {
        return status ? status : kMTPluginFormatReaderError_AllocationFailure;
    }

    status = CMBlockBufferReplaceDataBytes(&frameIndex, blockBuffer, 0, sizeof(frameIndex));
    if (status != noErr) {
        CFRelease(blockBuffer);
        return status;
    }

    CMSampleTimingInfo timing = {
        .duration = track->info.frameDuration,
        .presentationTimeStamp = PresentationTimeForUnit(track, frameIndex),
        .decodeTimeStamp = PresentationTimeForUnit(track, frameIndex),
    };
    size_t sampleSize = sizeof(frameIndex);
    status = CMSampleBufferCreateReady(
        track->allocator,
        blockBuffer,
        track->formatDescription,
        1,
        1,
        &timing,
        1,
        &sampleSize,
        sampleBufferOut);
    CFRelease(blockBuffer);
    return status;
}

static OSStatus CursorCreateAudioSampleBuffer(BRAWSampleCursor *cursor,
                                              const BRAWTrackReader *track,
                                              CMSampleBufferRef *sampleBufferOut)
{
    if (!track->audioChunkCount || track->audioBytesPerChunk == 0) {
        return kMTPluginSampleCursorError_NoSamples;
    }

    SKBRAWReadAudioFn readAudio = ResolveHostReadAudioFn();
    if (!readAudio) {
        Log(@"reader", @"audio read fn unavailable");
        return kMTPluginFormatReaderError_ParsingFailure;
    }

    uint32_t chunkIndex = (uint32_t)ClampUnit(track, cursor->frameIndex);
    uint64_t startSample = (uint64_t)chunkIndex * kAudioSamplesPerChunk;
    uint64_t total = track->info.audio.sampleCount;
    uint32_t requested = kAudioSamplesPerChunk;
    if (startSample + requested > total) {
        requested = (uint32_t)(total - startSample);
    }
    if (requested == 0) {
        return kMTPluginSampleCursorError_NoSamples;
    }
    uint32_t bytesPerFrame = (track->info.audio.bitDepth / 8) * track->info.audio.channelCount;
    uint32_t bufferBytes = requested * bytesPerFrame;

    void *buffer = malloc(bufferBytes);
    if (!buffer) {
        return kMTPluginFormatReaderError_AllocationFailure;
    }

    uint32_t samplesRead = 0, bytesRead = 0;
    BOOL ok = readAudio(track->filePath, startSample, requested, buffer, bufferBytes, &samplesRead, &bytesRead);
    if (!ok || samplesRead == 0 || bytesRead == 0) {
        free(buffer);
        Log(@"reader", @"audio read failed (start=%llu requested=%u ok=%d samplesRead=%u bytesRead=%u)",
            startSample, requested, (int)ok, samplesRead, bytesRead);
        return kMTPluginSampleCursorError_NoSamples;
    }

    CMBlockBufferRef blockBuffer = nullptr;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        track->allocator,
        buffer,
        bytesRead,
        kCFAllocatorMalloc,  // takes ownership of the malloc'd buffer
        nullptr,
        0,
        bytesRead,
        0,
        &blockBuffer);
    if (status != noErr || !blockBuffer) {
        free(buffer);
        return status ? status : kMTPluginFormatReaderError_AllocationFailure;
    }

    CMSampleTimingInfo timing = {
        .duration = CMTimeMake((int32_t)samplesRead, (int32_t)track->info.audio.sampleRate),
        .presentationTimeStamp = CMTimeMake((int64_t)startSample, (int32_t)track->info.audio.sampleRate),
        .decodeTimeStamp = CMTimeMake((int64_t)startSample, (int32_t)track->info.audio.sampleRate),
    };
    status = CMSampleBufferCreateReady(
        track->allocator,
        blockBuffer,
        track->formatDescription,
        (CMItemCount)samplesRead,
        1,
        &timing,
        0, nullptr,   // per-sample sizes omitted — all samples have equal size (ASBD mBytesPerFrame)
        sampleBufferOut);
    CFRelease(blockBuffer);
    return status;
}

} // namespace

OSStatus CursorCreateSampleBuffer(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorRef, CMSampleBufferRef *sampleBufferOut)
{
    BRAWSampleCursor *cursor = CursorFromRef(cursorRef);
    const BRAWTrackReader *track = TrackForCursor(cursor);
    if (!cursor || !track || !sampleBufferOut) {
        return paramErr;
    }
    if (track->mediaType == kCMMediaType_Audio) {
        return CursorCreateAudioSampleBuffer(cursor, track, sampleBufferOut);
    }
    return CursorCreateVideoSampleBuffer(cursor, track, sampleBufferOut);
}
