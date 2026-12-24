//
//  SpliceKitStabilizationTracking.m
//  Detects and tracks the reference subject in source video frames.
//

#import "SpliceKitStabilizationInternal.h"
#import <Vision/Vision.h>

NSDictionary *SpliceKit_trackStabilizationSubject(const SpliceKitStabilizationClip *clip,
                                                  SpliceKitStabilizationTracking *tracking) {
    AVAsset *asset = [AVAsset assetWithURL:clip->mediaURL];
    CMTime fileStart = CMTimeSubtract(clip->clippedRange.start, clip->mediaOrigin);
    if (!CMTIME_IS_NUMERIC(fileStart) || fileStart.value < 0) return @{@"error": @"Could not resolve the clip's range in the media file"};
    CMTime relativeTime = CMTimeSubtract(clip->playhead, clip->timelineRange.start);
    CMTime refTime = CMTimeAdd(fileStart, relativeTime);
    AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
    generator.appliesPreferredTrackTransform = NO;
    generator.requestedTimeToleranceBefore = kCMTimeZero;
    generator.requestedTimeToleranceAfter = kCMTimeZero;

    NSError *error = nil;
    CGImageRef refImage = [generator copyCGImageAtTime:refTime actualTime:NULL error:&error];
    if (!refImage) return @{@"error": error.localizedDescription ?: @"Could not read the reference frame"};

    CGRect bounds = CGRectMake(0.3, 0.3, 0.4, 0.4);
    size_t width, height;
    @try {
        width = CGImageGetWidth(refImage);
        height = CGImageGetHeight(refImage);
        VNDetectHumanRectanglesRequest *request = [[VNDetectHumanRectanglesRequest alloc] init];
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:refImage options:@{}];
        if (![handler performRequests:@[request] error:&error]) {
            return @{@"error": error.localizedDescription ?: @"Could not detect the subject"};
        }
        if (request.results.firstObject) bounds = request.results.firstObject.boundingBox;
    } @finally {
        CGImageRelease(refImage);
    }

    AVAssetTrack *videoTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!videoTrack) return @{@"error": @"No video track in media"};
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
    if (!reader) return @{@"error": error.localizedDescription ?: @"Could not open the clip reader"};
    reader.timeRange = CMTimeRangeMake(fileStart, clip->timelineRange.duration);
    AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:videoTrack
        outputSettings:@{(NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) return @{@"error": @"Could not configure video frame reading"};
    [reader addOutput:output];
    if (![reader startReading]) return @{@"error": reader.error.localizedDescription ?: @"Could not start reading video"};

    NSMutableArray *deltas = [NSMutableArray array];
    double centerX = CGRectGetMidX(bounds), centerY = CGRectGetMidY(bounds);
    VNDetectedObjectObservation *observation = [VNDetectedObjectObservation observationWithBoundingBox:bounds];
    VNSequenceRequestHandler *handler = [[VNSequenceRequestHandler alloc] init];
    int frameCount = 0;
    @try {
        CMSampleBufferRef sample;
        while ((sample = [output copyNextSampleBuffer]) != NULL) {
            @try {
                @autoreleasepool {
                    if (++frameCount > 7200) return @{@"error": @"Source exceeds the 7,200-frame stabilization limit"};
                    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
                    CMTime time = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), fileStart);
                    if (!pixels || !CMTIME_IS_NUMERIC(time) || CMTimeCompare(time, kCMTimeZero) < 0) continue;
                    VNTrackObjectRequest *request = [[VNTrackObjectRequest alloc] initWithDetectedObjectObservation:observation];
                    request.trackingLevel = VNRequestTrackingLevelFast;
                    NSError *trackError = nil;
                    if (![handler performRequests:@[request] onCVPixelBuffer:pixels error:&trackError]) {
                        return @{@"error": trackError.localizedDescription ?: @"Could not track the subject in a video frame"};
                    }
                    VNDetectedObjectObservation *next = request.results.firstObject;
                    if (!next) continue;
                    observation = next;
                    double dx = CGRectGetMidX(next.boundingBox) - centerX;
                    double dy = CGRectGetMidY(next.boundingBox) - centerY;
                    if (isfinite(dx) && isfinite(dy)) {
                        [deltas addObject:@{@"time": @(CMTimeGetSeconds(time)), @"dx": @(dx), @"dy": @(dy)}];
                    }
                }
            } @finally {
                CFRelease(sample);
            }
        }
        if (reader.status == AVAssetReaderStatusFailed || reader.status == AVAssetReaderStatusCancelled) {
            return @{@"error": reader.error.localizedDescription ?: @"Video reading did not finish"};
        }
    } @finally {
        if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
    }

    if (deltas.count == 0) return @{@"error": @"No tracking data obtained"};
    *tracking = (SpliceKitStabilizationTracking){
        .frameDeltas = deltas,
        .imgWidth = width,
        .imgHeight = height,
        .refCenterX = centerX,
        .refCenterY = centerY,
        .frameCount = frameCount,
    };
    return nil;
}
