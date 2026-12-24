//
//  SpliceKitBRAWSDKFallbacks.mm
//  Supplies the BRAW entry points used when SDK headers are unavailable.
//

#import "SpliceKitBRAWInternal.h"

#if !(SPLICEKIT_HAS_BRAW_SDK)

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWProbe(NSDictionary *params) {
    (void)params;
    return @{
        @"error": @"Blackmagic RAW SDK headers are not available at /Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Include/BlackmagicRawAPI.h",
    };
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWDescribeImmersive(NSDictionary *params) {
    return SpliceKit_handleBRAWProbe(params);
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWReadMotionSamples(NSDictionary *params) {
    return SpliceKit_handleBRAWProbe(params);
}

SPLICEKIT_BRAW_EXTERN_C NSString *SpliceKitBRAWResolveOriginalPathForPublic(NSString *path) {
    return path;
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKit_installBRAWProviderShim(void) {
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWUTITypeConformanceHook(void) {
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWAVURLAssetMIMEHook(void) {
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWProviderProbe(NSDictionary *params) {
    (void)params;
    return @{
        @"error": @"Blackmagic RAW SDK headers are not available at /Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Include/BlackmagicRawAPI.h",
    };
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameBytes(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    (void)pathRef; (void)frameIndex; (void)scaleHint; (void)formatHint;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outSizeBytes) *outSizeBytes = 0;
    if (outBytes) *outBytes = nullptr;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameBytesEye(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    (void)pathRef; (void)frameIndex; (void)scaleHint; (void)eyeIndex; (void)formatHint;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outSizeBytes) *outSizeBytes = 0;
    if (outBytes) *outBytes = nullptr;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKitBRAW_ReleaseClip(CFStringRef pathRef) {
    (void)pathRef;
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKitBRAW_SetRAWSettingsForPath(CFStringRef pathRef, CFDictionaryRef settingsRef) {
    (void)pathRef;
    (void)settingsRef;
}

SPLICEKIT_BRAW_EXTERN_C CFDictionaryRef SpliceKitBRAW_CopyRAWSettingsForPath(CFStringRef pathRef) {
    (void)pathRef;
    return nullptr;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_ReadClipMetadata(
    CFStringRef pathRef,
    uint32_t *outWidth,
    uint32_t *outHeight,
    float *outFrameRate,
    uint64_t *outFrameCount)
{
    (void)pathRef;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outFrameRate) *outFrameRate = 0;
    if (outFrameCount) *outFrameCount = 0;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameIntoPixelBuffer(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    (void)pathRef; (void)frameIndex; (void)scaleHint; (void)destPixelBuffer;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameIntoPixelBufferEye(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    (void)pathRef; (void)frameIndex; (void)scaleHint; (void)eyeIndex; (void)destPixelBuffer;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    return NO;
}

// The path registry is filled only by the AV hook in the SDK build, so without
// the SDK every lookup is a miss.
SPLICEKIT_BRAW_EXTERN_C NSString *SpliceKitBRAWLookupPathForFormatDescription(CMFormatDescriptionRef fd) {
    (void)fd;
    return nil;
}

SPLICEKIT_BRAW_EXTERN_C int SpliceKitBRAWLookupEyeForFormatDescription(CMFormatDescriptionRef fd) {
    (void)fd;
    return -1;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_GetScaledDimensions(
    CFStringRef pathRef,
    uint32_t scaleHint,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    (void)pathRef; (void)scaleHint;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_GetAudioMetadata(
    CFStringRef pathRef,
    uint32_t *outSampleRate,
    uint32_t *outChannelCount,
    uint32_t *outBitDepth,
    uint64_t *outSampleCount)
{
    (void)pathRef;
    if (outSampleRate) *outSampleRate = 0;
    if (outChannelCount) *outChannelCount = 0;
    if (outBitDepth) *outBitDepth = 0;
    if (outSampleCount) *outSampleCount = 0;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_ReadAudioSamples(
    CFStringRef pathRef,
    uint64_t startSample,
    uint32_t maxSampleCount,
    void *buffer,
    uint32_t bufferSizeBytes,
    uint32_t *outSamplesRead,
    uint32_t *outBytesRead)
{
    (void)pathRef; (void)startSample; (void)maxSampleCount;
    (void)buffer; (void)bufferSizeBytes;
    if (outSamplesRead) *outSamplesRead = 0;
    if (outBytesRead) *outBytesRead = 0;
    return NO;
}

#endif
