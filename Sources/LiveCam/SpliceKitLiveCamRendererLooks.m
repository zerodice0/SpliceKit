//
//  SpliceKitLiveCamRendererLooks.m
//  Composes camera presets and fits rendered frames to the output canvas.
//

#import "SpliceKitLiveCamInternal.h"

static BOOL SpliceKitLiveCamTimestampOverlayEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id stored = [defaults objectForKey:kLiveCamTimestampOverlayKey];
    if (!stored) return YES;
    return [defaults boolForKey:kLiveCamTimestampOverlayKey];
}

CIImage *SpliceKitLiveCamApplyFilter(CIImage *image,
                                            NSString *filterName,
                                            NSDictionary<NSString *, id> *parameters) {
    CIFilter *filter = [CIFilter filterWithName:filterName];
    if (!filter) return image;
    [filter setDefaults];
    if (image) {
        [filter setValue:image forKey:kCIInputImageKey];
    }
    [parameters enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        if (value) [filter setValue:value forKey:key];
    }];
    CIImage *result = filter.outputImage;
    return result ?: image;
}

static CIImage *SpliceKitLiveCamSolidColorImage(CIColor *color, CGRect rect) {
    return [[[CIImage imageWithColor:color ?: [CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
        imageByCroppingToRect:rect] imageByCroppingToRect:rect];
}

@implementation SpliceKitLiveCamRenderer (Looks)

- (CIImage *)imageFittedForCanvas:(CIImage *)image
                       canvasSize:(CGSize)canvasSize
                             fill:(BOOL)fill {
    return [self imageFittedForCanvas:image canvasSize:canvasSize fill:fill preserveAlpha:NO];
}

- (CIImage *)imageFittedForCanvas:(CIImage *)image
                       canvasSize:(CGSize)canvasSize
                             fill:(BOOL)fill
                    preserveAlpha:(BOOL)preserveAlpha {
    if (!image || canvasSize.width <= 0 || canvasSize.height <= 0) return image;
    CGRect extent = image.extent;
    if (extent.size.width <= 0 || extent.size.height <= 0) return image;

    CGFloat scaleX = canvasSize.width / extent.size.width;
    CGFloat scaleY = canvasSize.height / extent.size.height;
    CGFloat scale = fill ? MAX(scaleX, scaleY) : MIN(scaleX, scaleY);
    if (!isfinite(scale) || scale <= 0.0) scale = 1.0;

    CIImage *scaled = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect scaledExtent = scaled.extent;
    CGFloat tx = (canvasSize.width - scaledExtent.size.width) * 0.5 - scaledExtent.origin.x;
    CGFloat ty = (canvasSize.height - scaledExtent.size.height) * 0.5 - scaledExtent.origin.y;
    scaled = [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(tx, ty)];

    CGRect canvasRect = CGRectMake(0, 0, canvasSize.width, canvasSize.height);
    if (preserveAlpha) {
        return [scaled imageByCroppingToRect:canvasRect];
    }
    CIImage *background = SpliceKitLiveCamSolidColorImage([CIColor colorWithRed:0 green:0 blue:0 alpha:1], canvasRect);
    return [[scaled imageByCompositingOverImage:background] imageByCroppingToRect:canvasRect];
}

- (CIImage *)composeSplitImage:(CIImage *)image mirrored:(BOOL)mirrored {
    CGRect extent = image.extent;
    CGFloat halfWidth = CGRectGetWidth(extent) * 0.5;
    CGRect leftRect = CGRectMake(CGRectGetMinX(extent), CGRectGetMinY(extent), halfWidth, CGRectGetHeight(extent));
    CIImage *left = [image imageByCroppingToRect:leftRect];
    CGAffineTransform transform = CGAffineTransformMake(-1, 0, 0, 1, CGRectGetWidth(extent), 0);
    CIImage *mirroredHalf = [left imageByApplyingTransform:transform];
    CIImage *background = SpliceKitLiveCamSolidColorImage([CIColor colorWithRed:0 green:0 blue:0 alpha:1], extent);
    background = [mirroredHalf imageByCompositingOverImage:background];
    background = [left imageByCompositingOverImage:background];
    return mirrored ? background : [background imageByCroppingToRect:extent];
}

- (CIImage *)composeSlitScanForImage:(CIImage *)image {
    CGRect extent = image.extent;
    if (CGRectIsEmpty(extent)) return image;

    [self.trailFrames insertObject:image atIndex:0];
    while (self.trailFrames.count > 10) {
        [self.trailFrames removeLastObject];
    }
    if (self.trailFrames.count < 2) return image;

    NSInteger slices = MIN((NSInteger)self.trailFrames.count, 8);
    CGFloat sliceWidth = CGRectGetWidth(extent) / (CGFloat)slices;
    CIImage *background = SpliceKitLiveCamSolidColorImage([CIColor colorWithRed:0 green:0 blue:0 alpha:1], extent);

    for (NSInteger idx = 0; idx < slices; idx++) {
        CIImage *frame = self.trailFrames[MIN(idx, (NSInteger)self.trailFrames.count - 1)];
        CGRect sliceRect = CGRectMake(CGRectGetMinX(extent) + sliceWidth * idx,
                                      CGRectGetMinY(extent),
                                      idx == slices - 1 ? CGRectGetWidth(extent) - sliceWidth * idx : sliceWidth,
                                      CGRectGetHeight(extent));
        CIImage *slice = [[frame imageByCroppingToRect:sliceRect] imageByCroppingToRect:sliceRect];
        background = [slice imageByCompositingOverImage:background];
    }
    return background;
}

- (CIImage *)renderedImageFromImage:(CIImage *)image
                             preset:(SpliceKitLiveCamPreset *)preset
                               time:(NSTimeInterval)time
                        adjustments:(SpliceKitLiveCamAdjustmentState *)adjustments
                          maskImage:(CIImage *)maskImage
                         maskParams:(SpliceKitLiveCamMaskParams *)maskParams
                    backgroundColor:(CIColor *)backgroundColor
                           mirrored:(BOOL)mirrored
                          recording:(BOOL)recording
                         canvasSize:(CGSize)canvasSize {
    if (!image) return nil;
    CGRect originalExtent = image.extent;
    NSString *identifier = preset.identifier ?: @"clean";
    CGFloat intensity = MAX(0.0, adjustments.intensity);

    if (mirrored) {
        CGFloat tx = CGRectGetMinX(originalExtent) + CGRectGetMaxX(originalExtent);
        CGAffineTransform mirrorTransform = CGAffineTransformMake(-1, 0, 0, 1, tx, 0);
        image = [[image imageByApplyingTransform:mirrorTransform] imageByCroppingToRect:originalExtent];
    }

    if (maskImage) {
        BOOL transparent = maskParams.transparentBackground;
        CIImage *background = SpliceKitLiveCamSolidColorImage(transparent
                                                              ? [CIColor colorWithRed:0 green:0 blue:0 alpha:0]
                                                              : (backgroundColor ?: SpliceKitLiveCamBackgroundCIColor(@"green")),
                                                              originalExtent);
        CIImage *mask = [self refinedMaskFor:maskImage
                                       guide:image
                                  background:background
                                      params:maskParams
                                      extent:originalExtent];

        if (maskParams.spill > 0.01) {
            CIImage *suppressed = [self applyColorKernelNamed:@"spillSuppress"
                                                     toExtent:originalExtent
                                                    arguments:@[image, mask, @(maskParams.spill)]];
            if (suppressed) image = [suppressed imageByCroppingToRect:originalExtent];
        }

        // Light wrap only makes sense when compositing onto a real background;
        // it would just dim the alpha edge in transparent mode.
        if (!transparent && maskParams.wrap > 0.01) {
            CIImage *wrapped = [self applyColorKernelNamed:@"lightWrap"
                                                  toExtent:originalExtent
                                                 arguments:@[image, mask, background, @(maskParams.wrap)]];
            if (wrapped) image = [wrapped imageByCroppingToRect:originalExtent];
        }

        image = SpliceKitLiveCamApplyFilter(image, @"CIBlendWithMask", @{
            kCIInputBackgroundImageKey: background,
            kCIInputMaskImageKey: mask,
        });
        image = [image imageByCroppingToRect:originalExtent];
    } else {
        // No mask this frame — drop history so the next composite starts clean.
        [self resetMaskHistory];
    }

    if (fabs(adjustments.exposure) > 0.001) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIExposureAdjust", @{
            kCIInputEVKey: @(adjustments.exposure * 1.6),
        });
    }
    image = SpliceKitLiveCamApplyFilter(image, @"CIColorControls", @{
        kCIInputContrastKey: @(MAX(0.2, adjustments.contrast)),
        kCIInputSaturationKey: @(MAX(0.0, adjustments.saturation)),
    });
    if (fabs(adjustments.temperature) > 0.01) {
        CIVector *neutral = [CIVector vectorWithX:6500 Y:0];
        CIVector *target = [CIVector vectorWithX:(6500.0 + adjustments.temperature * 2400.0) Y:0];
        image = SpliceKitLiveCamApplyFilter(image, @"CITemperatureAndTint", @{
            @"inputNeutral": neutral,
            @"inputTargetNeutral": target,
        });
    }
    if (adjustments.sharpness > 0.01) {
        image = SpliceKitLiveCamApplyFilter(image, @"CISharpenLuminance", @{
            kCIInputSharpnessKey: @(adjustments.sharpness * 1.8),
        });
    }
    if (adjustments.glow > 0.01) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIBloom", @{
            kCIInputRadiusKey: @(6.0 + adjustments.glow * 12.0),
            kCIInputIntensityKey: @(0.15 + adjustments.glow * 0.55),
        });
    }

    if ([identifier isEqualToString:@"vhs"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIGaussianBlur", @{ kCIInputRadiusKey: @(0.8 + intensity * 1.3) });
        image = [self applyWarpKernelNamed:@"vhsWarp" toImage:image arguments:@[@(time), @(0.18 + intensity * 0.28)]];
        image = [self applyColorKernelNamed:@"rgbSplit" toImage:image arguments:@[image, @(0.7 + intensity * 2.2), @(0.15)]];
        CIImage *noise = [self noiseImageForExtent:image.extent alpha:(0.05 + intensity * 0.08) monochrome:NO];
        if (noise) image = [noise imageByCompositingOverImage:image];
        image = [self applyColorKernelNamed:@"scanline" toImage:image arguments:@[image, @(0.22 + intensity * 0.25), @(time)]];
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorControls", @{
            kCIInputContrastKey: @(0.92),
            kCIInputSaturationKey: @(0.82),
        });
    } else if ([identifier isEqualToString:@"webcamFry"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CISharpenLuminance", @{ kCIInputSharpnessKey: @(1.2 + intensity * 1.6) });
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorControls", @{
            kCIInputContrastKey: @(1.28 + intensity * 0.55),
            kCIInputSaturationKey: @(1.05 + intensity * 0.35),
        });
        image = SpliceKitLiveCamApplyFilter(image, @"CIHighlightShadowAdjust", @{
            @"inputHighlightAmount": @(0.0),
            @"inputShadowAmount": @(0.35),
        });
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorPosterize", @{ @"inputLevels": @(18.0 - intensity * 7.0) });
    } else if ([identifier isEqualToString:@"crt"]) {
        image = [self applyWarpKernelNamed:@"bulgeWarp" toImage:image arguments:@[@(0.14 + intensity * 0.16), @(CGRectGetWidth(image.extent)), @(CGRectGetHeight(image.extent))]];
        image = [self applyColorKernelNamed:@"scanline" toImage:image arguments:@[image, @(0.42 + intensity * 0.3), @(time)]];
        image = [self applyColorKernelNamed:@"rgbSplit" toImage:image arguments:@[image, @(0.8 + intensity * 1.8), @(0.2)]];
        image = SpliceKitLiveCamApplyFilter(image, @"CIBloom", @{
            kCIInputRadiusKey: @(8.0),
            kCIInputIntensityKey: @(0.18 + intensity * 0.28),
        });
        image = SpliceKitLiveCamApplyFilter(image, @"CIVignette", @{
            kCIInputIntensityKey: @(0.52),
            kCIInputRadiusKey: @(1.45),
        });
    } else if ([identifier isEqualToString:@"securityCam"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIPhotoEffectMono", @{});
        image = SpliceKitLiveCamApplyFilter(image, @"CIFalseColor", @{
            @"inputColor0": [CIColor colorWithRed:0.05 green:0.11 blue:0.05 alpha:1],
            @"inputColor1": [CIColor colorWithRed:0.52 green:1.00 blue:0.62 alpha:1],
        });
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorControls", @{
            kCIInputContrastKey: @(1.35),
            kCIInputSaturationKey: @(0.6),
        });
        CIImage *noise = [self noiseImageForExtent:image.extent alpha:(0.08 + intensity * 0.08) monochrome:YES];
        if (noise) image = [noise imageByCompositingOverImage:image];
    } else if ([identifier isEqualToString:@"thermalFalseColor"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorControls", @{
            kCIInputSaturationKey: @0.0,
            kCIInputContrastKey: @(1.25),
        });
        image = [self applyColorKernelNamed:@"thermal" toImage:image arguments:@[image]];
        image = SpliceKitLiveCamApplyFilter(image, @"CISharpenLuminance", @{ kCIInputSharpnessKey: @(0.7) });
    } else if ([identifier isEqualToString:@"comicPoster"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIComicEffect", @{});
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorPosterize", @{ @"inputLevels": @(6.0 + intensity * 3.0) });
    } else if ([identifier isEqualToString:@"dreamGlow"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIBloom", @{
            kCIInputRadiusKey: @(15.0 + intensity * 12.0),
            kCIInputIntensityKey: @(0.4 + intensity * 0.5),
        });
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorControls", @{
            kCIInputContrastKey: @(0.86),
            kCIInputSaturationKey: @(0.92),
        });
        image = SpliceKitLiveCamApplyFilter(image, @"CITemperatureAndTint", @{
            @"inputNeutral": [CIVector vectorWithX:6500 Y:0],
            @"inputTargetNeutral": [CIVector vectorWithX:7800 Y:0],
        });
    } else if ([identifier isEqualToString:@"mirrorSplit"]) {
        image = [self composeSplitImage:image mirrored:mirrored];
    } else if ([identifier isEqualToString:@"kaleidoscope"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIKaleidoscope", @{
            kCIInputCenterKey: [CIVector vectorWithX:CGRectGetMidX(image.extent) Y:CGRectGetMidY(image.extent)],
            @"inputCount": @(6.0 + round(intensity * 2.0)),
            kCIInputAngleKey: @(time * 0.18),
        });
    } else if ([identifier isEqualToString:@"rgbSplit"]) {
        image = [self applyColorKernelNamed:@"rgbSplit" toImage:image arguments:@[image, @(1.0 + intensity * 5.0), @(0.3 + intensity * 1.4)]];
    } else if ([identifier isEqualToString:@"glitchJitter"]) {
        image = [self applyColorKernelNamed:@"glitch" toImage:image arguments:@[image, @(time), @(0.28 + intensity * 0.45)]];
        image = [self applyColorKernelNamed:@"rgbSplit" toImage:image arguments:@[image, @(0.6 + intensity * 2.5), @(0.0)]];
    } else if ([identifier isEqualToString:@"oldCamcorder"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorControls", @{
            kCIInputContrastKey: @(1.02),
            kCIInputSaturationKey: @(0.82),
        });
        image = SpliceKitLiveCamApplyFilter(image, @"CITemperatureAndTint", @{
            @"inputNeutral": [CIVector vectorWithX:6500 Y:0],
            @"inputTargetNeutral": [CIVector vectorWithX:5200 Y:0],
        });
        image = [self applyWarpKernelNamed:@"vhsWarp" toImage:image arguments:@[@(time), @(0.08 + intensity * 0.12)]];
        image = [self applyColorKernelNamed:@"scanline" toImage:image arguments:@[image, @(0.12), @(time)]];
    } else if ([identifier isEqualToString:@"badVideoCall"]) {
        image = SpliceKitLiveCamApplyFilter(image, @"CIPixellate", @{ kCIInputScaleKey: @(5.0 + intensity * 10.0) });
        image = SpliceKitLiveCamApplyFilter(image, @"CIColorControls", @{
            kCIInputContrastKey: @(1.2 + intensity * 0.25),
            kCIInputSaturationKey: @(0.74),
        });
        image = [self applyColorKernelNamed:@"glitch" toImage:image arguments:@[image, @(time), @(0.16 + intensity * 0.25)]];
    } else if ([identifier isEqualToString:@"liquidWarp"]) {
        image = [self applyWarpKernelNamed:@"liquidWarp" toImage:image arguments:@[@(time), @(0.12 + intensity * 0.4)]];
    } else if ([identifier isEqualToString:@"slitScanTrail"]) {
        image = [self composeSlitScanForImage:image];
    } else if ([identifier isEqualToString:@"fisheyeBulge"]) {
        image = [self applyWarpKernelNamed:@"bulgeWarp" toImage:image arguments:@[@(0.2 + intensity * 0.24), @(CGRectGetWidth(image.extent)), @(CGRectGetHeight(image.extent))]];
        image = SpliceKitLiveCamApplyFilter(image, @"CIVignette", @{
            kCIInputIntensityKey: @(0.24),
            kCIInputRadiusKey: @(1.6),
        });
    } else if ([identifier isEqualToString:@"neonStream"]) {
        CIImage *edges = SpliceKitLiveCamApplyFilter(image, @"CIEdges", @{ kCIInputIntensityKey: @(8.0 + intensity * 6.0) });
        edges = SpliceKitLiveCamApplyFilter(edges, @"CIColorInvert", @{});
        edges = SpliceKitLiveCamApplyFilter(edges, @"CIColorControls", @{
            kCIInputSaturationKey: @(1.8),
            kCIInputContrastKey: @(1.25),
        });
        image = [edges imageByCompositingOverImage:image];
        image = SpliceKitLiveCamApplyFilter(image, @"CIBloom", @{
            kCIInputRadiusKey: @(10.0),
            kCIInputIntensityKey: @(0.22 + intensity * 0.25),
        });
    } else if ([identifier isEqualToString:@"faceCamPunch"]) {
        CGRect extent = image.extent;
        CGFloat scale = 1.07 + intensity * 0.13;
        CIImage *scaled = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
        CGRect scaledExtent = scaled.extent;
        CGFloat tx = CGRectGetMidX(extent) - CGRectGetMidX(scaledExtent);
        CGFloat ty = CGRectGetMidY(extent) - CGRectGetMidY(scaledExtent);
        image = [[scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(tx, ty)] imageByCroppingToRect:extent];
        image = SpliceKitLiveCamApplyFilter(image, @"CIVignette", @{
            kCIInputIntensityKey: @(0.22 + intensity * 0.18),
            kCIInputRadiusKey: @(1.2),
        });
    }

    NSString *timestamp = nil;
    if (SpliceKitLiveCamTimestampOverlayEnabled() &&
        SpliceKitLiveCamPresetSupportsTimestampOverlay(identifier)) {
        timestamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                   dateStyle:NSDateFormatterShortStyle
                                                   timeStyle:NSDateFormatterMediumStyle];
        NSColor *tint = [identifier isEqualToString:@"securityCam"]
            ? [NSColor colorWithRed:0.80 green:1.00 blue:0.84 alpha:0.95]
            : [NSColor colorWithRed:1.00 green:0.93 blue:0.82 alpha:0.95];
        NSString *prefix = [identifier isEqualToString:@"badVideoCall"] ? @"NET UNSTABLE" : @"";
        CIImage *overlay = [self timestampOverlayForExtent:image.extent timestamp:timestamp tint:tint prefix:prefix];
        if (overlay) image = [overlay imageByCompositingOverImage:image];
    }

    if (recording) {
        NSString *clock = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                         dateStyle:NSDateFormatterNoStyle
                                                         timeStyle:NSDateFormatterMediumStyle];
        CIImage *recOverlay = [self recordingOverlayForExtent:image.extent timestamp:clock];
        if (recOverlay) image = [recOverlay imageByCompositingOverImage:image];
    }

    // Keep alpha intact for transparent-background mode. The preview path adds
    // its checkerboard later, and the recording path needs the untouched alpha
    // frame for ProRes 4444 output.
    BOOL preserveOutputAlpha = (maskParams != nil && maskParams.transparentBackground);
    return [self imageFittedForCanvas:[image imageByCroppingToRect:image.extent]
                           canvasSize:canvasSize
                                 fill:NO
                        preserveAlpha:preserveOutputAlpha];
}

@end
