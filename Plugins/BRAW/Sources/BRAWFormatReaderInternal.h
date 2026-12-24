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

#endif
