//
//  BRAWMERAWProcessor.mm
//  Creates RAW processor instances, handles processing requests, and copies output frames.
//

#import "BRAWMERAWProcessorInternal.h"

namespace {

static BOOL BRAWMERAWProcessorSupportsCodecType(FourCharCode codecType)
{
    switch (codecType) {
        case 'braw':
        case 'brxq':
        case 'brst':
        case 'brvn':
        case 'brs2':
        case 'brxh':
            return YES;
        default:
            return NO;
    }
}

static NSString *BRAWMERAWFourCCString(FourCharCode value)
{
    char bytes[5] = {
        (char)((value >> 24) & 0xFF),
        (char)((value >> 16) & 0xFF),
        (char)((value >> 8) & 0xFF),
        (char)(value & 0xFF),
        '\0',
    };
    return [NSString stringWithUTF8String:bytes] ?: [NSString stringWithFormat:@"0x%08X", (unsigned int)value];
}

static NSError *BRAWMERAWProcessorError(MEError code, NSString *description)
{
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    if (description.length) {
        userInfo[NSLocalizedDescriptionKey] = description;
    }
    return [NSError errorWithDomain:MediaExtensionErrorDomain code:code userInfo:userInfo];
}

static void BRAWMERAWProcessorFillBlack(CVPixelBufferRef pixelBuffer)
{
    CVPixelBufferLockBaseAddress(pixelBuffer, 0);
    size_t planeCount = CVPixelBufferGetPlaneCount(pixelBuffer);
    if (planeCount == 0) {
        void *baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
        if (baseAddress) {
            memset(baseAddress, 0, CVPixelBufferGetBytesPerRow(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer));
        }
    } else {
        for (size_t planeIndex = 0; planeIndex < planeCount; planeIndex++) {
            void *baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, planeIndex);
            if (!baseAddress) {
                continue;
            }
            memset(baseAddress,
                   0,
                   CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, planeIndex) *
                   CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex));
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
}

static NSString *BRAWMERAWClipPathString(CMFormatDescriptionRef formatDescription)
{
    CFStringRef path = SpliceKitBRAW::CopyPathFromFormatDescription(formatDescription);
    if (!path) {
        return nil;
    }
    NSString *result = SpliceKitBRAW::CopyNSString(path);
    CFRelease(path);
    return result;
}

static NSString *BRAWMERAWTruncatedDescription(id object)
{
    NSString *description = [object description] ?: @"";
    if (description.length <= 800) {
        return description;
    }
    return [[description substringToIndex:800] stringByAppendingString:@"…"];
}

static NSDictionary<NSString *, id> *BRAWMERAWPixelBufferAttributesForInputFrame(CVPixelBufferRef inputFrame)
{
    if (!inputFrame) {
        return nil;
    }
    return @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(CVPixelBufferGetPixelFormatType(inputFrame)),
        (id)kCVPixelBufferWidthKey: @(CVPixelBufferGetWidth(inputFrame)),
        (id)kCVPixelBufferHeightKey: @(CVPixelBufferGetHeight(inputFrame)),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
}

static void BRAWMERAWCopyRowBytes(const uint8_t *sourceBaseAddress,
                                  size_t sourceBytesPerRow,
                                  uint8_t *destinationBaseAddress,
                                  size_t destinationBytesPerRow,
                                  size_t height)
{
    if (!sourceBaseAddress || !destinationBaseAddress) {
        return;
    }
    size_t bytesPerRow = std::min(sourceBytesPerRow, destinationBytesPerRow);
    for (size_t row = 0; row < height; row++) {
        memcpy(destinationBaseAddress + (row * destinationBytesPerRow),
               sourceBaseAddress + (row * sourceBytesPerRow),
               bytesPerRow);
        if (destinationBytesPerRow > bytesPerRow) {
            memset(destinationBaseAddress + (row * destinationBytesPerRow) + bytesPerRow,
                   0,
                   destinationBytesPerRow - bytesPerRow);
        }
    }
}

static BOOL BRAWMERAWCopyPixelBuffer(CVPixelBufferRef sourceFrame, CVPixelBufferRef destinationFrame)
{
    if (!sourceFrame || !destinationFrame) {
        return NO;
    }

    if (CVPixelBufferGetPixelFormatType(sourceFrame) != CVPixelBufferGetPixelFormatType(destinationFrame) ||
        CVPixelBufferGetWidth(sourceFrame) != CVPixelBufferGetWidth(destinationFrame) ||
        CVPixelBufferGetHeight(sourceFrame) != CVPixelBufferGetHeight(destinationFrame)) {
        return NO;
    }

    BOOL copied = YES;
    CVPixelBufferLockBaseAddress(sourceFrame, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(destinationFrame, 0);

    size_t sourcePlaneCount = CVPixelBufferGetPlaneCount(sourceFrame);
    size_t destinationPlaneCount = CVPixelBufferGetPlaneCount(destinationFrame);
    if (sourcePlaneCount != destinationPlaneCount) {
        copied = NO;
    } else if (sourcePlaneCount == 0) {
        BRAWMERAWCopyRowBytes((const uint8_t *)CVPixelBufferGetBaseAddress(sourceFrame),
                              CVPixelBufferGetBytesPerRow(sourceFrame),
                              (uint8_t *)CVPixelBufferGetBaseAddress(destinationFrame),
                              CVPixelBufferGetBytesPerRow(destinationFrame),
                              CVPixelBufferGetHeight(sourceFrame));
    } else {
        for (size_t planeIndex = 0; planeIndex < sourcePlaneCount; planeIndex++) {
            BRAWMERAWCopyRowBytes((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(sourceFrame, planeIndex),
                                  CVPixelBufferGetBytesPerRowOfPlane(sourceFrame, planeIndex),
                                  (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(destinationFrame, planeIndex),
                                  CVPixelBufferGetBytesPerRowOfPlane(destinationFrame, planeIndex),
                                  CVPixelBufferGetHeightOfPlane(sourceFrame, planeIndex));
        }
    }

    CVPixelBufferUnlockBaseAddress(destinationFrame, 0);
    CVPixelBufferUnlockBaseAddress(sourceFrame, kCVPixelBufferLock_ReadOnly);

    if (!copied) {
        return NO;
    }

    CFDictionaryRef attachments = CVBufferCopyAttachments(sourceFrame, kCVAttachmentMode_ShouldPropagate);
    if (attachments) {
        CVBufferSetAttachments(destinationFrame, attachments, kCVAttachmentMode_ShouldPropagate);
        CFRelease(attachments);
    }

    return YES;
}

} // namespace

@interface BRAWMERAWProcessor : NSObject <MERAWProcessor>

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithFormatDescription:(CMVideoFormatDescriptionRef)formatDescription
                      pixelBufferManager:(MERAWProcessorPixelBufferManager *)pixelBufferManager
                                   error:(NSError **)error;

@property (nonatomic, readonly) NSArray<MERAWProcessingParameter *> *processingParameters;
@property (nonatomic, readonly, getter=isReadyForMoreMediaData) BOOL readyForMoreMediaData;

@end

@interface BRAWMERAWProcessorFactory : NSObject <MERAWProcessorExtension>
@end

@implementation BRAWMERAWProcessorFactory

- (id<MERAWProcessor>)processorWithFormatDescription:(CMVideoFormatDescriptionRef)formatDescription
                        extensionPixelBufferManager:(MERAWProcessorPixelBufferManager *)extensionPixelBufferManager
                                              error:(NSError **)error
{
    if (!formatDescription || !extensionPixelBufferManager) {
        if (error) {
            *error = BRAWMERAWProcessorError(MEErrorInvalidParameter,
                                            @"RAW processor requires a format description and pixel buffer manager.");
        }
        return nil;
    }

    if (CMFormatDescriptionGetMediaType(formatDescription) != kCMMediaType_Video) {
        if (error) {
            *error = BRAWMERAWProcessorError(MEErrorUnsupportedFeature,
                                            @"RAW processor only supports video format descriptions.");
        }
        return nil;
    }

    FourCharCode codecType = CMVideoFormatDescriptionGetCodecType(formatDescription);
    if (!BRAWMERAWProcessorSupportsCodecType(codecType)) {
        if (error) {
            *error = BRAWMERAWProcessorError(MEErrorUnsupportedFeature,
                                            @"RAW processor does not support this codec type.");
        }
        return nil;
    }

    return [[BRAWMERAWProcessor alloc] initWithFormatDescription:formatDescription
                                             pixelBufferManager:extensionPixelBufferManager
                                                          error:error];
}

@end

@implementation BRAWMERAWProcessor

{
    CMVideoFormatDescriptionRef _formatDescription;
    MERAWProcessorPixelBufferManager *_pixelBufferManager;
    NSArray<MERAWProcessingParameter *> *_processingParameters;
    NSString *_clipPath;
    NSString *_lastLoggedParameterSnapshot;
    NSUInteger _loggedInputFrameCount;
}

- (instancetype)initWithFormatDescription:(CMVideoFormatDescriptionRef)formatDescription
                      pixelBufferManager:(MERAWProcessorPixelBufferManager *)pixelBufferManager
                                   error:(NSError **)error
{
    self = [super init];
    if (!self) {
        return nil;
    }

    _formatDescription = formatDescription ? (CMVideoFormatDescriptionRef)CFRetain(formatDescription) : nil;
    _pixelBufferManager = pixelBufferManager;
    _clipPath = BRAWMERAWClipPathString(formatDescription);

    CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription);
    if (dimensions.width <= 0 || dimensions.height <= 0) {
        if (error) {
            *error = BRAWMERAWProcessorError(MEErrorParsingFailure,
                                            @"RAW processor received invalid image dimensions.");
        }
        return nil;
    }

    _pixelBufferManager.pixelBufferAttributes = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey: @(dimensions.width),
        (id)kCVPixelBufferHeightKey: @(dimensions.height),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    _processingParameters = BRAWMERAWBuildParameters(_clipPath);

    SpliceKitBRAW::Log(@"rawproc",
                       @"Created processor codec=%@ dimensions=%dx%d path=%@ parameterCount=%lu",
                       BRAWMERAWFourCCString(CMVideoFormatDescriptionGetCodecType(formatDescription)),
                       dimensions.width,
                       dimensions.height,
                       _clipPath ?: @"<missing>",
                       (unsigned long)_processingParameters.count);
    return self;
}

- (void)dealloc
{
    if (_formatDescription) {
        CFRelease(_formatDescription);
        _formatDescription = nil;
    }
}

- (NSArray<MERAWProcessingParameter *> *)processingParameters
{
    return _processingParameters;
}

- (BOOL)isReadyForMoreMediaData
{
    return YES;
}

- (NSDictionary<NSString *, NSNumber *> *)currentParameterSnapshot
{
    NSMutableDictionary<NSString *, NSNumber *> *snapshot = [NSMutableDictionary dictionaryWithCapacity:_processingParameters.count];
    for (MERAWProcessingParameter *parameter in _processingParameters) {
        if ([parameter isKindOfClass:[MERAWProcessingIntegerParameter class]]) {
            snapshot[parameter.key] = @(((MERAWProcessingIntegerParameter *)parameter).currentValue);
        } else if ([parameter isKindOfClass:[MERAWProcessingFloatParameter class]]) {
            snapshot[parameter.key] = @(((MERAWProcessingFloatParameter *)parameter).currentValue);
        } else if ([parameter isKindOfClass:[MERAWProcessingBooleanParameter class]]) {
            snapshot[parameter.key] = @(((MERAWProcessingBooleanParameter *)parameter).currentValue);
        } else if ([parameter isKindOfClass:[MERAWProcessingListParameter class]]) {
            snapshot[parameter.key] = @(((MERAWProcessingListParameter *)parameter).currentValue);
        }
    }
    return snapshot;
}

- (void)logInputFrame:(CVPixelBufferRef)inputFrame
{
    if (!inputFrame || _loggedInputFrameCount >= 3) {
        return;
    }

    _loggedInputFrameCount += 1;
    CFDictionaryRef attachments = CVBufferCopyAttachments(inputFrame, kCVAttachmentMode_ShouldPropagate);
    SpliceKitBRAW::Log(@"rawproc",
                       @"Input frame[%lu] clip=%@ pixelFormat=%@ size=%zux%zu attachments=%@",
                       (unsigned long)_loggedInputFrameCount,
                       _clipPath ?: @"<missing>",
                       BRAWMERAWFourCCString((FourCharCode)CVPixelBufferGetPixelFormatType(inputFrame)),
                       CVPixelBufferGetWidth(inputFrame),
                       CVPixelBufferGetHeight(inputFrame),
                       BRAWMERAWTruncatedDescription((__bridge id)attachments));
    if (attachments) {
        CFRelease(attachments);
    }
}

- (void)logParameterChangesIfNeeded
{
    NSString *snapshot = BRAWMERAWTruncatedDescription([self currentParameterSnapshot]);
    if ([_lastLoggedParameterSnapshot isEqualToString:snapshot]) {
        return;
    }
    _lastLoggedParameterSnapshot = snapshot;
    SpliceKitBRAW::Log(@"rawproc",
                       @"Parameter snapshot clip=%@ values=%@",
                       _clipPath ?: @"<missing>",
                       snapshot);
}

- (void)processFrameFromImageBuffer:(CVPixelBufferRef)inputFrame
                  completionHandler:(void (^)(CVPixelBufferRef _Nullable imageBuffer,
                                              NSError * _Nullable error))completionHandler
{
    if (!completionHandler) {
        return;
    }
    if (!inputFrame) {
        completionHandler(nil, BRAWMERAWProcessorError(MEErrorInvalidParameter,
                                                       @"RAW processor received a null input frame."));
        return;
    }

    [self logInputFrame:inputFrame];
    [self logParameterChangesIfNeeded];

    _pixelBufferManager.pixelBufferAttributes = BRAWMERAWPixelBufferAttributesForInputFrame(inputFrame);

    NSError *error = nil;
    CVPixelBufferRef outputFrame = [_pixelBufferManager createPixelBufferAndReturnError:&error];
    if (!outputFrame) {
        completionHandler(nil, error ?: BRAWMERAWProcessorError(MEErrorInternalFailure,
                                                                @"RAW processor failed to allocate an output pixel buffer."));
        return;
    }

    if (!BRAWMERAWCopyPixelBuffer(inputFrame, outputFrame)) {
        BRAWMERAWProcessorFillBlack(outputFrame);
        SpliceKitBRAW::Log(@"rawproc",
                           @"Falling back to black output clip=%@ inputFormat=%@ outputFormat=%@",
                           _clipPath ?: @"<missing>",
                           BRAWMERAWFourCCString((FourCharCode)CVPixelBufferGetPixelFormatType(inputFrame)),
                           BRAWMERAWFourCCString((FourCharCode)CVPixelBufferGetPixelFormatType(outputFrame)));
    }

    completionHandler(outputFrame, nil);
    CFRelease(outputFrame);
}

@end
