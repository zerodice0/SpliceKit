//
//  SpliceKitLiveCamRendererMask.m
//  Refines keying masks and materializes temporal history in a bounded pixel buffer pool.
//

#import "SpliceKitLiveCamInternal.h"

@implementation SpliceKitLiveCamRenderer (Mask)

- (void)resetMaskHistory {
    if (self.maskHistoryFrames > 0) {
        SpliceKit_log(@"[LiveCamPerf] resetMaskHistory: released materialized history after %lu masks",
                      (unsigned long)self.maskHistoryFrames);
    }
    self.previousMaskForBlend = nil;
    self.previousMaskSourceGeneration = 0;
    self.previousMaskConfigurationValid = NO;
    self.maskHistoryFrames = 0;
    if (self.maskHistoryPool) {
        CVPixelBufferPoolFlush(self.maskHistoryPool, kCVPixelBufferPoolFlushExcessBuffers);
    }
}

// CIImage is a lazy recipe, not a pixel snapshot. Keeping a filtered CIImage as
// feedback for the next frame creates mask[n] -> mask[n-1] -> ... forever. Core
// Image recursively walks that graph during recording and eventually exhausts
// the 544 KB capture-queue stack. Materialize each completed mask into a bounded
// pool-backed pixel buffer so feedback always has constant graph depth.
- (CIImage *)materializedMaskForHistory:(CIImage *)mask extent:(CGRect)extent {
    if (!mask || CGRectIsEmpty(extent) || !self.ciContext) return nil;

    size_t width = (size_t)MAX(1.0, ceil(CGRectGetWidth(extent)));
    size_t height = (size_t)MAX(1.0, ceil(CGRectGetHeight(extent)));
    if (!self.maskHistoryPool || self.maskHistoryWidth != width || self.maskHistoryHeight != height) {
        if (self.maskHistoryPool) {
            CVPixelBufferPoolRelease(self.maskHistoryPool);
            self.maskHistoryPool = NULL;
        }

        NSDictionary *poolAttributes = @{
            (id)kCVPixelBufferPoolMinimumBufferCountKey: @3,
        };
        NSDictionary *bufferAttributes = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_OneComponent8),
            (id)kCVPixelBufferWidthKey: @(width),
            (id)kCVPixelBufferHeightKey: @(height),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        CVReturn poolStatus = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                       (__bridge CFDictionaryRef)poolAttributes,
                                                       (__bridge CFDictionaryRef)bufferAttributes,
                                                       &_maskHistoryPool);
        if (poolStatus != kCVReturnSuccess || !self.maskHistoryPool) {
            SpliceKit_log(@"[LiveCamPerf] mask history pool creation failed (%d) for %zux%zu",
                          (int)poolStatus, width, height);
            self.maskHistoryWidth = 0;
            self.maskHistoryHeight = 0;
            return nil;
        }
        self.maskHistoryWidth = width;
        self.maskHistoryHeight = height;
        SpliceKit_log(@"[LiveCamPerf] materialized mask history ready at %zux%zu", width, height);
    }

    CVPixelBufferRef historyBuffer = NULL;
    NSDictionary *allocationLimit = @{
        (id)kCVPixelBufferPoolAllocationThresholdKey: @8,
    };
    CVReturn bufferStatus = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        kCFAllocatorDefault,
        self.maskHistoryPool,
        (__bridge CFDictionaryRef)allocationLimit,
        &historyBuffer);
    if (bufferStatus != kCVReturnSuccess || !historyBuffer) {
        SpliceKit_log(@"[LiveCamPerf] mask history buffer unavailable (%d); using current-frame mask without feedback",
                      (int)bufferStatus);
        return nil;
    }

    CGRect targetExtent = CGRectMake(0, 0, width, height);
    CIImage *normalized = mask;
    if (fabs(CGRectGetMinX(extent)) > 0.001 || fabs(CGRectGetMinY(extent)) > 0.001) {
        normalized = [mask imageByApplyingTransform:CGAffineTransformMakeTranslation(-CGRectGetMinX(extent),
                                                                                     -CGRectGetMinY(extent))];
    }
    normalized = [normalized imageByCroppingToRect:targetExtent];
    [self.ciContext render:normalized
           toCVPixelBuffer:historyBuffer
                    bounds:targetExtent
                colorSpace:nil];

    CIImage *materialized = [CIImage imageWithCVPixelBuffer:historyBuffer
                                                   options:@{ kCIImageColorSpace: [NSNull null] }];
    CVPixelBufferRelease(historyBuffer);
    if (!materialized) return nil;

    materialized = [materialized imageByCroppingToRect:targetExtent];
    if (fabs(CGRectGetMinX(extent)) > 0.001 || fabs(CGRectGetMinY(extent)) > 0.001) {
        materialized = [materialized imageByApplyingTransform:CGAffineTransformMakeTranslation(CGRectGetMinX(extent),
                                                                                                CGRectGetMinY(extent))];
    }
    return [materialized imageByCroppingToRect:extent];
}

- (CIImage *)refinedMaskFor:(CIImage *)rawMask
                      guide:(CIImage *)guideImage
                 background:(CIImage *)backgroundImage
                     params:(SpliceKitLiveCamMaskParams *)params
                     extent:(CGRect)extent {
    BOOL sameSource = self.previousMaskForBlend &&
        self.previousMaskConfigurationValid &&
        params.sourceGeneration == self.previousMaskSourceGeneration &&
        fabs(params.edgeSoftness - self.previousMaskEdgeSoftness) < 0.0001 &&
        fabs(params.refinement - self.previousMaskRefinement) < 0.0001 &&
        fabs(params.choke - self.previousMaskChoke) < 0.0001 &&
        fabs(params.temporalSmoothing - self.previousMaskTemporalSmoothing) < 0.0001 &&
        self.maskHistoryWidth == (size_t)MAX(1.0, ceil(CGRectGetWidth(extent))) &&
        self.maskHistoryHeight == (size_t)MAX(1.0, ceil(CGRectGetHeight(extent)));
    if (sameSource) {
        // Vision intentionally updates every other capture frame. Reuse the
        // already-materialized matte on the intervening frame instead of
        // repeating morphology, blur, temporal blend, and a GPU render.
        return self.previousMaskForBlend;
    }

    CIImage *mask = [self imageFittedForCanvas:rawMask canvasSize:extent.size fill:YES];
    mask = [mask imageByCroppingToRect:extent];

    // Signed morphology on the mask: positive dilates (grows the cutout so more
    // of the subject is kept), negative erodes (shrinks it so edge halo goes
    // away). Matches FCP's own Background Remover "Contour" parameter semantics
    // and uses Apple's Metal-backed CIMorphology filters.
    if (fabs(params.refinement) > 0.02) {
        CGFloat radius = fabs(params.refinement) * 8.0;
        NSString *filterName = (params.refinement > 0) ? @"CIMorphologyMaximum" : @"CIMorphologyMinimum";
        CIImage *shaped = SpliceKitLiveCamApplyFilter(mask, filterName, @{
            kCIInputRadiusKey: @(radius),
        });
        if (shaped) mask = [shaped imageByCroppingToRect:extent];
    }

    // Choke before feathering so the gaussian softens the *new* boundary.
    if (fabs(params.choke) > 0.01) {
        CIImage *choked = [self applyColorKernelNamed:@"maskChoke"
                                             toExtent:extent
                                            arguments:@[mask, @(params.choke)]];
        if (choked) mask = [choked imageByCroppingToRect:extent];
    }

    // Temporal EMA against the previously composited mask. Killer for live video.
    if (params.temporalSmoothing > 0.01 && self.previousMaskForBlend) {
        CIImage *prev = [self imageFittedForCanvas:self.previousMaskForBlend
                                        canvasSize:extent.size
                                              fill:YES];
        prev = [prev imageByCroppingToRect:extent];
        CIImage *blended = [self applyColorKernelNamed:@"maskTemporalBlend"
                                              toExtent:extent
                                             arguments:@[mask, prev, @(params.temporalSmoothing)]];
        if (blended) mask = [blended imageByCroppingToRect:extent];
    }

    if (params.edgeSoftness > 0.01) {
        mask = SpliceKitLiveCamApplyFilter(mask, @"CIGaussianBlur", @{
            kCIInputRadiusKey: @(params.edgeSoftness * 6.0),
        });
        mask = [mask imageByCroppingToRect:extent];
    }

    CIImage *materialized = [self materializedMaskForHistory:mask extent:extent];
    if (materialized) {
        self.previousMaskForBlend = materialized;
        self.previousMaskSourceGeneration = params.sourceGeneration;
        self.previousMaskEdgeSoftness = params.edgeSoftness;
        self.previousMaskRefinement = params.refinement;
        self.previousMaskChoke = params.choke;
        self.previousMaskTemporalSmoothing = params.temporalSmoothing;
        self.previousMaskConfigurationValid = YES;
        self.maskHistoryFrames += 1;
        return materialized;
    }

    // Allocation/render failure must degrade to a single-frame mask. Never
    // retain the lazy result, or the recursive graph and crash return.
    self.previousMaskForBlend = nil;
    self.previousMaskConfigurationValid = NO;
    return mask;
}

@end
