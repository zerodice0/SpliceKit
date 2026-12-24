//
//  SpliceKitBRAWHostDecoderClipInfo.mm
//  Reads clip metadata and audio through the cached host SDK clips.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

// Query audio track metadata for a clip. Returns YES if the clip has audio and
// all fields were populated. The host's cached BRAW SDK clip is reused (the
// audio clip interface is acquired once per-entry).
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_GetAudioMetadata(
    CFStringRef pathRef,
    uint32_t *outSampleRate,
    uint32_t *outChannelCount,
    uint32_t *outBitDepth,
    uint64_t *outSampleCount)
{
    if (!pathRef) return NO;
    if (outSampleRate) *outSampleRate = 0;
    if (outChannelCount) *outChannelCount = 0;
    if (outBitDepth) *outBitDepth = 0;
    if (outSampleCount) *outSampleCount = 0;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t sr = 0, ch = 0, bd = 0;
    __block uint64_t sc = 0;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        std::string error;
        SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
        if (!entry || !entry->audioClip) {
            return;
        }
        HRESULT a = entry->audioClip->GetAudioSampleRate(&sr);
        HRESULT b = entry->audioClip->GetAudioChannelCount(&ch);
        HRESULT c = entry->audioClip->GetAudioBitDepth(&bd);
        HRESULT d = entry->audioClip->GetAudioSampleCount(&sc);
        result = (a == S_OK && b == S_OK && c == S_OK && d == S_OK && sr > 0 && ch > 0 && bd > 0 && sc > 0) ? YES : NO;
    });
    if (result) {
        if (outSampleRate) *outSampleRate = sr;
        if (outChannelCount) *outChannelCount = ch;
        if (outBitDepth) *outBitDepth = bd;
        if (outSampleCount) *outSampleCount = sc;
    }
    return result;
}

// Read a range of audio samples via the host's cached BRAW SDK clip. Caller
// provides the destination buffer + capacity. Returns YES on success with the
// actual counts via out params.
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_ReadAudioSamples(
    CFStringRef pathRef,
    uint64_t startSample,
    uint32_t maxSampleCount,
    void *buffer,
    uint32_t bufferSizeBytes,
    uint32_t *outSamplesRead,
    uint32_t *outBytesRead)
{
    if (!pathRef || !buffer || bufferSizeBytes == 0 || maxSampleCount == 0) return NO;
    if (outSamplesRead) *outSamplesRead = 0;
    if (outBytesRead) *outBytesRead = 0;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t samplesRead = 0, bytesRead = 0;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        std::string error;
        SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
        if (!entry || !entry->audioClip) {
            return;
        }
        HRESULT hr = entry->audioClip->GetAudioSamples((int64_t)startSample,
                                                        buffer,
                                                        bufferSizeBytes,
                                                        maxSampleCount,
                                                        &samplesRead,
                                                        &bytesRead);
        result = (hr == S_OK) ? YES : NO;
    });
    if (outSamplesRead) *outSamplesRead = samplesRead;
    if (outBytesRead) *outBytesRead = bytesRead;
    return result;
}

// Read clip metadata via the host's BRAW SDK state. Lets the decoder bundle
// avoid touching the SDK directly in its StartDecoderSession path. Runs on
// the BRAW work queue so the SDK sees a stable thread context.
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_ReadClipMetadata(
    CFStringRef pathRef,
    uint32_t *outWidth,
    uint32_t *outHeight,
    float *outFrameRate,
    uint64_t *outFrameCount)
{
    if (!pathRef) return NO;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outFrameRate) *outFrameRate = 0.0f;
    if (outFrameCount) *outFrameCount = 0;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL ok = NO;
    __block uint32_t w = 0, h = 0;
    __block float fps = 0.0f;
    __block uint64_t count = 0;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        std::string error;
        SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
        if (!entry || !entry->clip) {
            return;
        }
        entry->clip->GetWidth(&w);
        entry->clip->GetHeight(&h);
        entry->clip->GetFrameRate(&fps);
        entry->clip->GetFrameCount(&count);
        ok = (w > 0 && h > 0 && fps > 0 && count > 0);
    });
    if (outWidth) *outWidth = w;
    if (outHeight) *outHeight = h;
    if (outFrameRate) *outFrameRate = fps;
    if (outFrameCount) *outFrameCount = count;
    return ok;
}

#endif
