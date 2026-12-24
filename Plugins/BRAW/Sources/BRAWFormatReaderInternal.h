//
//  BRAWFormatReaderInternal.h
//  Defines the private track factory and shared CoreMedia object layout.
//

#ifndef BRAWFormatReaderInternal_h
#define BRAWFormatReaderInternal_h

#include "BRAWCommon.h"
#include <CoreGraphics/CGAffineTransform.h>
#include <CoreMedia/CMFormatDescription.h>
#include <CoreMedia/CMSampleBuffer.h>
#include <cmath>
#include <dlfcn.h>
#include <unistd.h>

namespace {

#if defined(__x86_64__)
constexpr size_t kCMBasePadSize = 4;
#else
constexpr size_t kCMBasePadSize = 0;
#endif

struct AlignedBaseClass {
    uint8_t pad[kCMBasePadSize];
    CMBaseClass baseClass;
};

template<typename T>
static T *Storage(CMBaseObjectRef object)
{
    return static_cast<T *>(CMBaseObjectGetDerivedStorage(object));
}

} // namespace

#pragma GCC visibility push(hidden)

// BRAWFormatReaderTracks.mm
OSStatus CreateTrackReader(CFAllocatorRef allocator,
    MTPluginFormatReaderRef readerRef,
    const SpliceKitBRAW::ClipInfo &info,
    CMFormatDescriptionRef description,
    CMMediaType mediaType,
    CFStringRef filePath,
    MTPersistentTrackID trackID,
    MTPluginTrackReaderRef *trackOut);

#pragma GCC visibility pop

struct BRAWTrackReader;

struct BRAWSampleCursor;

// Audio chunk size — 1024 samples per CMSampleBuffer is a common AVFoundation-friendly cadence.
constexpr uint32_t kAudioSamplesPerChunk = 1024;

struct BRAWTrackReader {
    CFAllocatorRef allocator { nullptr };
    MTPluginFormatReaderRef owner { nullptr };
    CMFormatDescriptionRef formatDescription { nullptr };
    SpliceKitBRAW::ClipInfo info {};
    MTPersistentTrackID trackID { 1 };
    CMMediaType mediaType { kCMMediaType_Video };
    CFStringRef filePath { nullptr }; // retained; used for audio reads via host RPC

    // Precomputed for audio tracks; zero for video.
    uint32_t audioChunkCount { 0 };
    uint32_t audioBytesPerChunk { 0 };
    CMTime audioChunkDuration { kCMTimeInvalid };

    BRAWTrackReader(CFAllocatorRef inAllocator,
                    MTPluginFormatReaderRef readerRef,
                    const SpliceKitBRAW::ClipInfo &clipInfo,
                    CMFormatDescriptionRef description,
                    CMMediaType type,
                    CFStringRef path,
                    MTPersistentTrackID ident)
        : allocator((CFAllocatorRef)CFRetain(inAllocator ?: kCFAllocatorDefault))
        , owner((MTPluginFormatReaderRef)CFRetain(readerRef))
        , formatDescription((CMFormatDescriptionRef)CFRetain(description))
        , info(clipInfo)
        , trackID(ident)
        , mediaType(type)
        , filePath(path ? (CFStringRef)CFRetain(path) : nullptr)
    {
        if (type == kCMMediaType_Audio && info.audio.present && info.audio.sampleRate > 0) {
            audioBytesPerChunk = kAudioSamplesPerChunk * (info.audio.bitDepth / 8) * info.audio.channelCount;
            uint64_t total = info.audio.sampleCount;
            audioChunkCount = (uint32_t)((total + kAudioSamplesPerChunk - 1) / kAudioSamplesPerChunk);
            audioChunkDuration = CMTimeMake((int32_t)kAudioSamplesPerChunk, (int32_t)info.audio.sampleRate);
        }
    }

    ~BRAWTrackReader()
    {
        if (filePath) {
            CFRelease(filePath);
        }
        if (formatDescription) {
            CFRelease(formatDescription);
        }
        if (owner) {
            CFRelease(owner);
        }
        if (allocator) {
            CFRelease(allocator);
        }
    }
};

struct BRAWSampleCursor {
    CFAllocatorRef allocator { nullptr };
    MTPluginTrackReaderRef track { nullptr };
    uint64_t frameIndex { 0 };

    BRAWSampleCursor(CFAllocatorRef inAllocator, MTPluginTrackReaderRef trackRef, uint64_t inFrameIndex)
        : allocator((CFAllocatorRef)CFRetain(inAllocator ?: kCFAllocatorDefault))
        , track((MTPluginTrackReaderRef)CFRetain(trackRef))
        , frameIndex(inFrameIndex)
    {
    }

    ~BRAWSampleCursor()
    {
        if (track) {
            CFRelease(track);
        }
        if (allocator) {
            CFRelease(allocator);
        }
    }
};

static inline BRAWTrackReader *TrackFromRef(MTPluginTrackReaderRef track)
{
    return Storage<BRAWTrackReader>((CMBaseObjectRef)track);
}

static inline BRAWSampleCursor *CursorFromRef(MTPluginSampleCursorRef cursor)
{
    return Storage<BRAWSampleCursor>((CMBaseObjectRef)cursor);
}

#pragma GCC visibility push(hidden)

// BRAWFormatReaderTracksCursors.mm
const BRAWTrackReader *TrackForCursor(const BRAWSampleCursor *cursor);
uint64_t TrackCursorUnitCount(const BRAWTrackReader *track);
uint64_t ClampUnit(const BRAWTrackReader *track, uint64_t unit);
CMTime PresentationTimeForUnit(const BRAWTrackReader *track, uint64_t unit);
OSStatus CreateCursor(CFAllocatorRef allocator, MTPluginTrackReaderRef trackRef, uint64_t frameIndex, MTPluginSampleCursorRef *cursorOut);

// BRAWFormatReaderTracksSamples.mm
OSStatus CursorCreateSampleBuffer(MTPluginSampleCursorRef cursorRef, MTPluginSampleCursorRef, CMSampleBufferRef *sampleBufferOut);

#pragma GCC visibility pop

#endif
