//
//  SpliceKitImmersivePreviewPanelFrames.mm
//  Decodes BRAW eye frames and composes packed BGRA pixels for CPU previews.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

NSError *SKIPImmersivePreviewError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"SpliceKitImmersivePreview"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"Immersive preview failed"}];
}

static BOOL SKIPExpectedDecodeDimensions(NSDictionary *clipSummary,
                                         uint32_t scaleHint,
                                         uint32_t *outWidth,
                                         uint32_t *outHeight) {
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;

    NSArray *resolutions = [clipSummary[@"immersive"][@"resolutions"] isKindOfClass:[NSArray class]]
        ? clipSummary[@"immersive"][@"resolutions"]
        : nil;
    if (resolutions.count > 0) {
        NSUInteger index = MIN((NSUInteger)scaleHint, resolutions.count - 1);
        NSDictionary *resolution = [resolutions[index] isKindOfClass:[NSDictionary class]]
            ? resolutions[index]
            : nil;
        uint32_t width = [resolution[@"width"] respondsToSelector:@selector(unsignedIntValue)]
            ? [resolution[@"width"] unsignedIntValue]
            : 0;
        uint32_t height = [resolution[@"height"] respondsToSelector:@selector(unsignedIntValue)]
            ? [resolution[@"height"] unsignedIntValue]
            : 0;
        if (width > 0 && height > 0) {
            if (outWidth) *outWidth = width;
            if (outHeight) *outHeight = height;
            return YES;
        }
    }

    uint32_t width = [clipSummary[@"width"] respondsToSelector:@selector(unsignedIntValue)]
        ? [clipSummary[@"width"] unsignedIntValue]
        : 0;
    uint32_t height = [clipSummary[@"height"] respondsToSelector:@selector(unsignedIntValue)]
        ? [clipSummary[@"height"] unsignedIntValue]
        : 0;
    if (width == 0 || height == 0) {
        return NO;
    }

    uint32_t divisor = 1;
    if (scaleHint == 1) divisor = 2;
    else if (scaleHint == 2) divisor = 4;
    else if (scaleHint >= 3) divisor = 8;

    width = MAX(1, width / divisor);
    height = MAX(1, height / divisor);
    if (outWidth) *outWidth = width;
    if (outHeight) *outHeight = height;
    return YES;
}

static NSData *SKIPCopyPackedBGRADataFromPixelBuffer(CVPixelBufferRef pixelBuffer,
                                                     uint32_t width,
                                                     uint32_t height) {
    if (!pixelBuffer || width == 0 || height == 0) return nil;

    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    void *baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
    if (!baseAddress || bytesPerRow == 0) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return nil;
    }
    size_t requiredSourceBytes = (size_t)(height - 1) * bytesPerRow + (size_t)width * 4;
    size_t dataSize = CVPixelBufferGetDataSize(pixelBuffer);
    if (bytesPerRow < (size_t)width * 4 || (dataSize > 0 && dataSize < requiredSourceBytes)) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return nil;
    }

    NSMutableData *packed = [NSMutableData dataWithLength:(NSUInteger)width * (NSUInteger)height * 4];
    uint8_t *dst = (uint8_t *)packed.mutableBytes;
    const uint8_t *src = (const uint8_t *)baseAddress;
    for (uint32_t row = 0; row < height; row++) {
        memcpy(dst + ((size_t)row * width * 4),
               src + ((size_t)row * bytesPerRow),
               (size_t)width * 4);
    }

    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    return packed;
}

NSData *SKIPDecodeEyeBytes(NSString *path,
                                  uint32_t frameIndex,
                                  uint32_t scaleHint,
                                  int eyeIndex,
                                  NSDictionary *clipSummary,
                                  uint32_t *outWidth,
                                  uint32_t *outHeight,
                                  NSError **error) {
    uint32_t expectedWidth = 0, expectedHeight = 0;
    if (SKIPExpectedDecodeDimensions(clipSummary, scaleHint, &expectedWidth, &expectedHeight) &&
        expectedWidth > 0 && expectedHeight > 0) {
        CVPixelBufferRef pixelBuffer = NULL;
        NSDictionary *attrs = @{
            (id)kCVPixelBufferWidthKey: @(expectedWidth),
            (id)kCVPixelBufferHeightKey: @(expectedHeight),
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
            (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        CVReturn createStatus = CVPixelBufferCreate(kCFAllocatorDefault,
                                                    expectedWidth,
                                                    expectedHeight,
                                                    kCVPixelFormatType_32BGRA,
                                                    (__bridge CFDictionaryRef)attrs,
                                                    &pixelBuffer);
        if (createStatus == kCVReturnSuccess && pixelBuffer) {
            uint32_t width = 0, height = 0;
            BOOL pixelBufferOK = SpliceKitBRAW_DecodeFrameIntoPixelBufferEye((__bridge CFStringRef)path,
                                                                             frameIndex,
                                                                             scaleHint,
                                                                             eyeIndex,
                                                                             pixelBuffer,
                                                                             &width,
                                                                             &height);
            if (pixelBufferOK && width > 0 && height > 0) {
                NSData *packed = SKIPCopyPackedBGRADataFromPixelBuffer(pixelBuffer, width, height);
                CVPixelBufferRelease(pixelBuffer);
                if (packed.length > 0) {
                    if (outWidth) *outWidth = width;
                    if (outHeight) *outHeight = height;
                    return packed;
                }
            } else {
                CVPixelBufferRelease(pixelBuffer);
            }
        }
    }

    uint32_t width = 0, height = 0, sizeBytes = 0;
    void *bytes = nullptr;
    BOOL ok = SpliceKitBRAW_DecodeFrameBytesEye((__bridge CFStringRef)path,
                                                frameIndex,
                                                scaleHint,
                                                eyeIndex,
                                                1,
                                                &width,
                                                &height,
                                                &sizeBytes,
                                                &bytes);
    if (!ok || !bytes || width == 0 || height == 0 || sizeBytes == 0) {
        if (bytes) free(bytes);
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitImmersivePreview" code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Unable to decode %@ eye for frame %u",
                                                                            eyeIndex == 0 ? @"left" : @"right",
                                                                            frameIndex]}];
        }
        return nil;
    }
    if (outWidth) *outWidth = width;
    if (outHeight) *outHeight = height;
    return [NSData dataWithBytesNoCopy:bytes length:sizeBytes freeWhenDone:YES];
}

static void SKIPSampleBGRA(const uint8_t *src,
                           size_t srcWidth,
                           size_t srcHeight,
                           double sampleX,
                           double sampleY,
                           uint8_t *dstPixel) {
    if (!src || !dstPixel || srcWidth == 0 || srcHeight == 0) return;
    if (sampleX < 0.0 || sampleY < 0.0 || sampleX > (double)(srcWidth - 1) || sampleY > (double)(srcHeight - 1)) {
        dstPixel[0] = 0;
        dstPixel[1] = 0;
        dstPixel[2] = 0;
        dstPixel[3] = 255;
        return;
    }

    size_t x0 = (size_t)floor(sampleX);
    size_t y0 = (size_t)floor(sampleY);
    size_t x1 = MIN(x0 + 1, srcWidth - 1);
    size_t y1 = MIN(y0 + 1, srcHeight - 1);
    double tx = sampleX - (double)x0;
    double ty = sampleY - (double)y0;

    const uint8_t *p00 = src + ((y0 * srcWidth + x0) * 4);
    const uint8_t *p10 = src + ((y0 * srcWidth + x1) * 4);
    const uint8_t *p01 = src + ((y1 * srcWidth + x0) * 4);
    const uint8_t *p11 = src + ((y1 * srcWidth + x1) * 4);

    for (int c = 0; c < 4; c++) {
        double top = (double)p00[c] + ((double)p10[c] - (double)p00[c]) * tx;
        double bottom = (double)p01[c] + ((double)p11[c] - (double)p01[c]) * tx;
        double value = top + (bottom - top) * ty;
        dstPixel[c] = (uint8_t)SKIPClamp(value, 0.0, 255.0);
    }
}

static NSData *SKIPRenderFisheyeMode(NSData *sourceData,
                                     size_t sourceWidth,
                                     size_t sourceHeight,
                                     size_t outputWidth,
                                     size_t outputHeight,
                                     double yawDegrees,
                                     double pitchDegrees,
                                     double fovDegrees,
                                     BOOL latLongMode) {
    if (!sourceData || sourceWidth == 0 || sourceHeight == 0 || outputWidth == 0 || outputHeight == 0) return nil;

    NSMutableData *output = [NSMutableData dataWithLength:outputWidth * outputHeight * 4];
    const uint8_t *src = (const uint8_t *)sourceData.bytes;
    uint8_t *dst = (uint8_t *)output.mutableBytes;
    double yaw = yawDegrees * M_PI / 180.0;
    double pitch = pitchDegrees * M_PI / 180.0;
    double tanHalfFov = tan((SKIPClamp(fovDegrees, 30.0, 160.0) * M_PI / 180.0) * 0.5);
    double radius = (double)MIN(sourceWidth, sourceHeight) * 0.5;
    double centerX = (double)sourceWidth * 0.5;
    double centerY = (double)sourceHeight * 0.5;

    for (size_t y = 0; y < outputHeight; y++) {
        for (size_t x = 0; x < outputWidth; x++) {
            double dirX = 0.0;
            double dirY = 0.0;
            double dirZ = 1.0;

            if (latLongMode) {
                double lon = (((double)x + 0.5) / (double)outputWidth - 0.5) * M_PI;
                double lat = (0.5 - ((double)y + 0.5) / (double)outputHeight) * M_PI;
                dirX = cos(lat) * sin(lon);
                dirY = sin(lat);
                dirZ = cos(lat) * cos(lon);
            } else {
                double ndcX = ((((double)x + 0.5) / (double)outputWidth) * 2.0 - 1.0) * tanHalfFov;
                double ndcY = (1.0 - (((double)y + 0.5) / (double)outputHeight) * 2.0) * tanHalfFov;
                double invLen = 1.0 / sqrt(ndcX * ndcX + ndcY * ndcY + 1.0);
                dirX = ndcX * invLen;
                dirY = ndcY * invLen;
                dirZ = invLen;
            }

            double rotatedX = cos(yaw) * dirX + sin(yaw) * dirZ;
            double rotatedZ = -sin(yaw) * dirX + cos(yaw) * dirZ;
            double rotatedY = cos(pitch) * dirY - sin(pitch) * rotatedZ;
            rotatedZ = sin(pitch) * dirY + cos(pitch) * rotatedZ;

            rotatedZ = SKIPClamp(rotatedZ, -1.0, 1.0);
            double theta = acos(rotatedZ);
            uint8_t *dstPixel = dst + ((y * outputWidth + x) * 4);
            if (theta > M_PI_2) {
                dstPixel[0] = 0;
                dstPixel[1] = 0;
                dstPixel[2] = 0;
                dstPixel[3] = 255;
                continue;
            }

            double phi = atan2(rotatedY, rotatedX);
            double radial = (theta / M_PI_2) * radius;
            double sampleX = centerX + cos(phi) * radial;
            double sampleY = centerY - sin(phi) * radial;
            double distance = hypot(sampleX - centerX, sampleY - centerY);
            if (distance > radius) {
                dstPixel[0] = 0;
                dstPixel[1] = 0;
                dstPixel[2] = 0;
                dstPixel[3] = 255;
                continue;
            }
            SKIPSampleBGRA(src, sourceWidth, sourceHeight, sampleX, sampleY, dstPixel);
        }
    }

    return output;
}

static NSData *SKIPCombineHorizontal(NSData *leftData,
                                     size_t leftWidth,
                                     size_t leftHeight,
                                     NSData *rightData,
                                     size_t rightWidth,
                                     size_t rightHeight,
                                     size_t gap) {
    if (!leftData || !rightData || leftHeight != rightHeight) return nil;
    size_t outWidth = leftWidth + gap + rightWidth;
    size_t outHeight = leftHeight;
    NSMutableData *combined = [NSMutableData dataWithLength:outWidth * outHeight * 4];
    uint8_t *dst = (uint8_t *)combined.mutableBytes;
    memset(dst, 0, combined.length);

    const uint8_t *left = (const uint8_t *)leftData.bytes;
    const uint8_t *right = (const uint8_t *)rightData.bytes;
    for (size_t row = 0; row < outHeight; row++) {
        memcpy(dst + ((row * outWidth) * 4),
               left + ((row * leftWidth) * 4),
               leftWidth * 4);
        memcpy(dst + ((row * outWidth + leftWidth + gap) * 4),
               right + ((row * rightWidth) * 4),
               rightWidth * 4);
    }
    return combined;
}

static NSData *SKIPCropCenteredBGRA(NSData *sourceData,
                                    size_t sourceWidth,
                                    size_t sourceHeight,
                                    size_t cropWidth,
                                    size_t cropHeight) {
    if (!sourceData || cropWidth == 0 || cropHeight == 0 ||
        cropWidth > sourceWidth || cropHeight > sourceHeight) {
        return nil;
    }

    size_t originX = (sourceWidth - cropWidth) / 2;
    size_t originY = (sourceHeight - cropHeight) / 2;
    NSMutableData *cropped = [NSMutableData dataWithLength:cropWidth * cropHeight * 4];
    const uint8_t *src = (const uint8_t *)sourceData.bytes;
    uint8_t *dst = (uint8_t *)cropped.mutableBytes;
    for (size_t row = 0; row < cropHeight; row++) {
        const uint8_t *srcRow = src + ((((row + originY) * sourceWidth) + originX) * 4);
        memcpy(dst + ((row * cropWidth) * 4), srcRow, cropWidth * 4);
    }
    return cropped;
}

static void SKIPComputePreviewOutputDimensions(NSString *viewMode,
                                               size_t decodedWidth,
                                               size_t decodedHeight,
                                               NSSize displaySize,
                                               CGFloat backingScale,
                                               BOOL interactive,
                                               size_t *outWidth,
                                               size_t *outHeight) {
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (decodedWidth == 0 || decodedHeight == 0) return;

    BOOL needsViewport = [viewMode isEqualToString:@"viewport"];
    BOOL needsLatLong = [viewMode isEqualToString:@"latlong"];
    CGFloat safeScale = backingScale > 0.0 ? backingScale : 1.0;
    CGFloat renderScale = interactive ? 0.35 : 1.0;
    CGFloat targetWidth = displaySize.width > 0.0 ? displaySize.width * safeScale * renderScale : 0.0;
    CGFloat targetHeight = displaySize.height > 0.0 ? displaySize.height * safeScale * renderScale : 0.0;

    if (needsViewport) {
        size_t square = interactive ? 384 : 960;
        if (targetWidth > 0.0 && targetHeight > 0.0) {
            CGFloat floor = interactive ? 256.0 : 320.0;
            square = (size_t)llround(MAX(floor, MIN(targetWidth, targetHeight)));
        }
        square = MIN(square, MIN(decodedWidth, decodedHeight));
        square = MAX(interactive ? (size_t)256 : (size_t)320, square);
        if (outWidth) *outWidth = square;
        if (outHeight) *outHeight = square;
        return;
    }

    if (needsLatLong) {
        size_t width = interactive ? 512 : 960;
        if (targetWidth > 0.0 && targetHeight > 0.0) {
            CGFloat floor = interactive ? 384.0 : 480.0;
            width = (size_t)llround(MAX(floor, MIN(targetWidth, targetHeight * 2.0)));
        }
        width = MIN(width, decodedWidth);
        width = MAX(interactive ? (size_t)384 : (size_t)480, width);
        size_t height = MAX(interactive ? (size_t)192 : (size_t)240, MIN(decodedHeight, width / 2));
        if (outWidth) *outWidth = width;
        if (outHeight) *outHeight = height;
        return;
    }

    size_t square = MIN(decodedWidth, decodedHeight);
    size_t target = interactive ? 512 : square;
    if (targetWidth > 0.0 && targetHeight > 0.0) {
        CGFloat floor = interactive ? 384.0 : 480.0;
        target = (size_t)llround(MAX(floor, MIN(targetWidth, targetHeight)));
    }
    target = MIN(target, square);
    target = MAX(interactive ? (size_t)384 : (size_t)480, target);
    if (outWidth) *outWidth = target;
    if (outHeight) *outHeight = target;
}

NSDictionary *SKIPBuildPreviewImageData(NSData *leftDecodedData,
                                               NSData *rightDecodedData,
                                               size_t decodedWidth,
                                               size_t decodedHeight,
                                               NSString *eyeMode,
                                               NSString *viewMode,
                                               NSInteger heroEyeIndex,
                                               double yawDegrees,
                                               double pitchDegrees,
                                               double fovDegrees,
                                               NSSize displaySize,
                                               CGFloat backingScale,
                                               BOOL interactive) {
    if (!leftDecodedData || !rightDecodedData || decodedWidth == 0 || decodedHeight == 0) return nil;

    NSData *primaryData = (heroEyeIndex == 0) ? leftDecodedData : rightDecodedData;
    NSData *secondaryData = (heroEyeIndex == 0) ? rightDecodedData : leftDecodedData;
    BOOL needsViewport = [viewMode isEqualToString:@"viewport"];
    BOOL needsLatLong = [viewMode isEqualToString:@"latlong"];

    size_t singleWidth = 0;
    size_t singleHeight = 0;
    SKIPComputePreviewOutputDimensions(viewMode,
                                       decodedWidth,
                                       decodedHeight,
                                       displaySize,
                                       backingScale,
                                       interactive,
                                       &singleWidth,
                                       &singleHeight);
    if (singleWidth == 0 || singleHeight == 0) return nil;

    NSData* (^renderMode)(NSData *) = ^NSData *(NSData *sourceData) {
        if (needsViewport || needsLatLong) {
            return SKIPRenderFisheyeMode(sourceData,
                                         decodedWidth,
                                         decodedHeight,
                                         singleWidth,
                                         singleHeight,
                                         yawDegrees,
                                         pitchDegrees,
                                         fovDegrees,
                                         needsLatLong);
        }
        if (decodedWidth != singleWidth || decodedHeight != singleHeight) {
            NSData *cropped = SKIPCropCenteredBGRA(sourceData,
                                                   decodedWidth,
                                                   decodedHeight,
                                                   singleWidth,
                                                   singleHeight);
            if (cropped.length > 0) return cropped;
        }
        return sourceData;
    };

    NSData *rendered = nil;
    size_t outputWidth = singleWidth;
    size_t outputHeight = singleHeight;
    if ([eyeMode isEqualToString:@"left"]) {
        rendered = renderMode(leftDecodedData);
    } else if ([eyeMode isEqualToString:@"right"]) {
        rendered = renderMode(rightDecodedData);
    } else if ([eyeMode isEqualToString:@"stereo"]) {
        NSData *leftRendered = renderMode(leftDecodedData);
        NSData *rightRendered = renderMode(rightDecodedData);
        rendered = SKIPCombineHorizontal(leftRendered,
                                         singleWidth,
                                         singleHeight,
                                         rightRendered,
                                         singleWidth,
                                         singleHeight,
                                         12);
        outputWidth = singleWidth * 2 + 12;
    } else {
        rendered = renderMode(primaryData ?: secondaryData);
    }

    if (!rendered || rendered.length == 0) return nil;
    return @{
        @"data": rendered,
        @"width": @(outputWidth),
        @"height": @(outputHeight),
    };
}

NSImage *SKIPImageFromBGRAData(NSData *data, size_t width, size_t height) {
    if (!data || width == 0 || height == 0) return nil;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    if (!provider) return nil;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGImageRef imageRef = CGImageCreate(width,
                                        height,
                                        8,
                                        32,
                                        width * 4,
                                        colorSpace,
                                        kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst,
                                        provider,
                                        NULL,
                                        false,
                                        kCGRenderingIntentDefault);
    CGColorSpaceRelease(colorSpace);
    CGDataProviderRelease(provider);
    if (!imageRef) return nil;
    NSImage *image = [[NSImage alloc] initWithCGImage:imageRef size:NSMakeSize(width, height)];
    CGImageRelease(imageRef);
    return image;
}
