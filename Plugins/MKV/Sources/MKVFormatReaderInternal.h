//
//  MKVFormatReaderInternal.h
//  Defines the reader and track state shared with sample cursors.
//

#ifndef MKVFormatReaderInternal_h
#define MKVFormatReaderInternal_h

#include "MKVCommon.h"
#include <CoreMedia/CMFormatDescription.h>
#include <CoreMedia/CMSampleBuffer.h>
#include <algorithm>
#include <cstring>
#include <unistd.h>

#if defined(__x86_64__)
constexpr size_t kCMBasePadSize = 4;
#else
constexpr size_t kCMBasePadSize = 0;
#endif

struct AlignedBaseClass {
    uint8_t pad[kCMBasePadSize];
    CMBaseClass baseClass;
};

struct MKVFormatReader;

struct MKVTrackReader;

struct MKVSampleCursor;

template<typename T>
inline T *Storage(CMBaseObjectRef object)
{
    return static_cast<T *>(CMBaseObjectGetDerivedStorage(object));
}

inline MKVFormatReader *ReaderFromRef(MTPluginFormatReaderRef r) {
    return Storage<MKVFormatReader>((CMBaseObjectRef)r);
}

inline MKVTrackReader *TrackFromRef(MTPluginTrackReaderRef t) {
    return Storage<MKVTrackReader>((CMBaseObjectRef)t);
}

// --------- Reader / Track / Cursor -----------------------------------------
struct MKVFormatReader {
    CFAllocatorRef allocator { nullptr };
    MTPluginByteSourceRef byteSource { nullptr };
    CFStringRef filePath { nullptr };
    SpliceKitMKV::FileData data;
    OSStatus status { noErr };

    MKVFormatReader(CFAllocatorRef inAllocator, MTPluginByteSourceRef source)
        : allocator((CFAllocatorRef)CFRetain(inAllocator ?: kCFAllocatorDefault))
        , byteSource((MTPluginByteSourceRef)CFRetain(source))
    {
        filePath = SpliceKitMKV::CopyStandardizedPathFromByteSource(source);
        if (!filePath) {
            status = kMTPluginFormatReaderError_ParsingFailure;
            SpliceKitMKV::Log(@"reader", @"could not get file path from byte source");
            return;
        }
        std::string err;
        status = SpliceKitMKV::ScanFile(filePath, data, err);
        if (status != noErr) {
            SpliceKitMKV::Log(@"reader", @"ScanFile failed for %@: %s", SpliceKitMKV::CopyNSString(filePath), err.c_str());
        }
    }

    ~MKVFormatReader()
    {
        for (auto &t : data.tracks) {
            if (t.formatDescription) {
                CFRelease(t.formatDescription);
                t.formatDescription = nullptr;
            }
        }
        if (filePath) CFRelease(filePath);
        if (byteSource) CFRelease(byteSource);
        if (allocator) CFRelease(allocator);
    }
};

struct MKVTrackReader {
    CFAllocatorRef allocator { nullptr };
    MTPluginFormatReaderRef owner { nullptr };
    size_t trackIndex { 0 }; // into reader->data.tracks

    MKVTrackReader(CFAllocatorRef inAllocator, MTPluginFormatReaderRef reader, size_t index)
        : allocator((CFAllocatorRef)CFRetain(inAllocator ?: kCFAllocatorDefault))
        , owner((MTPluginFormatReaderRef)CFRetain(reader))
        , trackIndex(index)
    {
    }

    ~MKVTrackReader()
    {
        if (owner) CFRelease(owner);
        if (allocator) CFRelease(allocator);
    }

    const SpliceKitMKV::TrackInfo &track() const {
        return ReaderFromRef(owner)->data.tracks[trackIndex];
    }
};

struct MKVSampleCursor {
    CFAllocatorRef allocator { nullptr };
    MTPluginTrackReaderRef track { nullptr };
    int64_t blockIndex { 0 }; // may be negative (before start) or >= blocks.size() (past end)

    MKVSampleCursor(CFAllocatorRef inAllocator, MTPluginTrackReaderRef trackRef, int64_t index)
        : allocator((CFAllocatorRef)CFRetain(inAllocator ?: kCFAllocatorDefault))
        , track((MTPluginTrackReaderRef)CFRetain(trackRef))
        , blockIndex(index)
    {
    }

    ~MKVSampleCursor()
    {
        if (track) CFRelease(track);
        if (allocator) CFRelease(allocator);
    }

    const SpliceKitMKV::TrackInfo &trackInfo() const { return TrackFromRef(track)->track(); }
    int64_t sampleCount() const { return (int64_t)trackInfo().blocks.size(); }
    bool valid() const { return blockIndex >= 0 && blockIndex < sampleCount(); }
};

#pragma GCC visibility push(hidden)

// MKVFormatReader.mm
int64_t SampleIndexAtOrBefore(const std::vector<SpliceKitMKV::BlockEntry> &blocks, int64_t targetNs);

// MKVFormatReaderCursors.mm
OSStatus CreateCursorForIndex(MTPluginTrackReaderRef trackRef, int64_t index,
    MTPluginSampleCursorRef *cursorOut);

#pragma GCC visibility pop

#endif
