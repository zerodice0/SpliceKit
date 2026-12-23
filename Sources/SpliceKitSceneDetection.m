#import "SpliceKitSceneDetection.h"
#import "SpliceKitAnalysisCache.h"
#import <Accelerate/Accelerate.h>
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <string.h>

// AVAssetReader's synchronous Objective-C API is needed on macOS 14.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

typedef struct {
    vImagePixelCount bins[4][256];
    double pixels;
    CMTime pts;
} SceneHistogram;

typedef struct {
    const CMTime *timestamps;
    NSUInteger start;
    NSUInteger end;
    CMTimeRange timeRange;
} SceneRange;

enum { SceneAlgorithmVersion = 1, SceneMaximumReaders = 4 };

typedef struct {
    NSMutableArray<NSDictionary *> *__strong cuts;
    SceneHistogram first;
    SceneHistogram last;
    int samples;
} SceneChunk;

static BOOL SceneReadHistogram(CVPixelBufferRef image, CMTime pts, SceneHistogram *histogram) {
    if (!image || CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        return NO;
    }
    size_t width = CVPixelBufferGetWidth(image);
    size_t height = CVPixelBufferGetHeight(image);
    vImage_Buffer buffer = {
        CVPixelBufferGetBaseAddress(image), height, width, CVPixelBufferGetBytesPerRow(image),
    };
    vImagePixelCount *bins[] = {
        histogram->bins[0], histogram->bins[1], histogram->bins[2], histogram->bins[3],
    };
    vImage_Error status = vImageHistogramCalculation_ARGB8888(&buffer, bins, kvImageNoFlags);
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    histogram->pixels = (double)(width * height);
    histogram->pts = pts;
    return status == kvImageNoError;
}

static void SceneAppendCut(NSMutableArray<NSDictionary *> *cuts, const SceneHistogram *previous,
                           const SceneHistogram *current, double threshold) {
    double difference = 0;
    // vImage's first three byte channels are B, G and R; ignore alpha.
    for (int channel = 0; channel < 3; channel++) {
        for (int bin = 0; bin < 256; bin++) {
            difference += fabs((double)current->bins[channel][bin] - (double)previous->bins[channel][bin]);
        }
    }
    double score = difference / (3.0 * current->pixels);
    if (score > threshold) {
        [cuts addObject:@{@"time": @(CMTimeGetSeconds(current->pts)), @"score": @(score)}];
    }
}

static NSMutableArray<NSDictionary *> *SceneReadRange(
    AVAssetReader *reader, AVAssetTrack *track, SceneRange range, NSUInteger stride,
    double threshold, int *sampledFrames, NSString **errorMessage,
    SceneHistogram *first, SceneHistogram *last, BOOL *complete) {
    if (range.timestamps) reader.timeRange = range.timeRange;
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:track
        outputSettings:@{(NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
    output.alwaysCopiesSampleData = NO;
    [reader addOutput:output];
    if (![reader startReading]) {
        if (errorMessage) {
            *errorMessage = [NSString stringWithFormat:@"Cannot start reading: %@", reader.error.localizedDescription];
        }
        return nil;
    }

    NSMutableArray<NSDictionary *> *cuts = [NSMutableArray array];
    SceneHistogram histograms[2];
    SceneHistogram *current = &histograms[0];
    SceneHistogram *previous = NULL;
    NSUInteger index = range.start;
    int samples = 0;
    BOOL matches = YES;
    while (reader.status == AVAssetReaderStatusReading) {
        @autoreleasepool {
            CMSampleBufferRef sample = [output copyNextSampleBuffer];
            if (!sample) break;
            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
            if (range.timestamps && (index >= range.end || CMTimeCompare(pts, range.timestamps[index]) != 0)) {
                matches = NO;
            } else if ((index + 1) % stride == 0) {
                samples++;
                if (SceneReadHistogram(CMSampleBufferGetImageBuffer(sample), pts, current)) {
                    if (previous) SceneAppendCut(cuts, previous, current, threshold);
                    else if (first) *first = *current;
                    previous = current;
                    current = current == &histograms[0] ? &histograms[1] : &histograms[0];
                } else {
                    matches = NO;
                }
            }
            CFRelease(sample);
            if (range.timestamps && !matches) break;
            index++;
        }
    }
    BOOL completed = reader.status == AVAssetReaderStatusCompleted;
    [reader cancelReading];
    if (range.timestamps && (!matches || !completed || index != range.end || !previous)) return nil;
    if (last && previous) *last = *previous;
    *sampledFrames = samples;
    if (complete) *complete = matches && completed;
    return cuts;
}

static NSMutableArray<NSDictionary *> *SceneReadSyncSamples(
    AVAsset *asset, AVSampleCursor *cursor, SceneRange range, NSUInteger stride,
    double threshold, SceneChunk *chunk, BOOL keepFirst, BOOL keepLast) {
    NSUInteger index = (range.start / stride + 1) * stride - 1;
    if ([cursor stepInPresentationOrderByCount:index] != (int64_t)index) return nil;

    AVSampleBufferGenerator *generator = [[AVSampleBufferGenerator alloc] initWithAsset:asset timebase:NULL];
    VTDecompressionSessionRef decoder = NULL;
    NSMutableArray<NSDictionary *> *cuts = [NSMutableArray array];
    SceneHistogram histograms[2];
    int samples = 0;

    for (; index < range.end; index += stride) {
        @autoreleasepool {
            // DirectionNone requests exactly one compressed sample, not its entire chunk.
            AVSampleBufferRequest *request = [[AVSampleBufferRequest alloc] initWithStartCursor:cursor];
            CMSampleBufferRef sample = [generator createSampleBufferForRequest:request error:NULL];
            if (!sample) break;

            OSStatus status = noErr;
            if (!decoder) {
                NSDictionary *specification = @{
                    (NSString *)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: @YES,
                };
                NSDictionary *attributes = @{
                    (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                    (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
                };
                status = VTDecompressionSessionCreate(
                    kCFAllocatorDefault, CMSampleBufferGetFormatDescription(sample),
                    (__bridge CFDictionaryRef)specification, (__bridge CFDictionaryRef)attributes,
                    NULL, &decoder);
            }

            SceneHistogram *current = &histograms[samples % 2];
            CMTime pts = range.timestamps[index];
            __block BOOL decoded = NO;
            if (status == noErr && CMSampleBufferGetNumSamples(sample) == 1 &&
                CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), cursor.presentationTimeStamp) == 0) {
                // With no async or temporal flags, the callback finishes before DecodeFrame returns.
                status = VTDecompressionSessionDecodeFrameWithOutputHandler(
                    decoder, sample, 0, NULL,
                    ^(OSStatus error, VTDecodeInfoFlags flags, CVImageBufferRef image, __unused CMTime mediaTime, __unused CMTime duration) {
                        decoded = error == noErr && !(flags & kVTDecodeInfo_FrameDropped) && image &&
                            CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA &&
                            SceneReadHistogram(image, pts, current);
                    });
            }
            CFRelease(sample);
            if (status != noErr || !decoded) break;

            if (samples) SceneAppendCut(cuts, &histograms[(samples - 1) % 2], current, threshold);
            else if (keepFirst) chunk->first = *current;
            samples++;

            if (index + stride < range.end &&
                [cursor stepInPresentationOrderByCount:stride] != (int64_t)stride) break;
        }
    }

    if (decoder) {
        VTDecompressionSessionInvalidate(decoder);
        CFRelease(decoder);
    }
    if (index < range.end) return nil;
    if (keepLast) chunk->last = histograms[(samples - 1) % 2];
    chunk->samples = samples;
    return cuts;
}

static NSData *ScenePresentationTimes(AVAssetTrack *track, CMTime duration, AVSampleCursor **syncStart) {
    NSArray<AVAssetTrackSegment *> *segments = track.segments;
    if (segments.count != 1 || segments[0].empty) return nil;
    CMTimeMapping mapping = segments[0].timeMapping;
    if (CMTimeCompare(mapping.source.duration, mapping.target.duration) != 0) return nil;

    AVSampleCursor *cursor = [track makeSampleCursorAtFirstSampleInDecodeOrder];
    if (!cursor) return nil;
    while ([cursor stepInPresentationOrderByCount:-1] != 0) {}

    // The cursor uses media times, but AVAssetReader reports them on the asset timeline.
    CMTime offset = CMTimeSubtract(mapping.target.start, mapping.source.start);
    NSMutableData *times = [NSMutableData data];
    CMTime previous = kCMTimeInvalid;
    CMTime trackEnd = CMTimeRangeGetEnd(mapping.target);
    // A leading edit can make AVAssetReader include a partially trimmed frame in the count.
    BOOL allSync = syncStart && CMTimeCompare(cursor.presentationTimeStamp, mapping.source.start) == 0 &&
        CMTimeCompare(mapping.target.start, kCMTimeZero) >= 0;
    AVSampleCursor *firstSync = nil;
    do {
        CMTime pts = CMTimeAdd(cursor.presentationTimeStamp, offset);
        if (!CMTIME_IS_NUMERIC(pts)) return nil;
        if (CMTimeCompare(pts, duration) >= 0) break;
        if (CMTimeCompare(pts, kCMTimeZero) < 0) continue;
        if (CMTIME_IS_VALID(previous) && CMTimeCompare(previous, pts) >= 0) return nil;
        [times appendBytes:&pts length:sizeof(pts)];
        previous = pts;
        // This only consults the sample index; it doesn't fetch compressed frame data.
        if (allSync) {
            allSync = CMTimeCompare(pts, trackEnd) < 0 && cursor.currentSampleSyncInfo.sampleIsFullSync;
            if (allSync && !firstSync) firstSync = [cursor copy];
        }
    } while ([cursor stepInPresentationOrderByCount:1] != 0);
    if (allSync) *syncStart = firstSync;
    return times;
}

static AVAssetReader *SceneOpenReader(AVAsset *asset, NSString **errorMessage) {
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (error || !reader) {
        if (errorMessage) {
            *errorMessage = [NSString stringWithFormat:@"Cannot read media: %@", error.localizedDescription];
        }
        return nil;
    }
    return reader;
}

static NSArray<NSDictionary *> *SceneAnalyze(
    NSURL *mediaURL, double threshold, double sampleInterval,
    double *duration, int *sampledFrames, NSString **errorMessage, BOOL *complete) {
    AVAsset *asset = [AVAsset assetWithURL:mediaURL];
    AVAssetReader *reader = SceneOpenReader(asset, errorMessage);
    if (!reader) return nil;

    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) {
        if (errorMessage) *errorMessage = @"No video track in media file";
        return nil;
    }

    CMTime assetDuration = asset.duration;
    *duration = CMTimeGetSeconds(assetDuration);
    NSUInteger stride = MAX(1, (int)(track.nominalFrameRate * sampleInterval));
    NSUInteger cores = NSProcessInfo.processInfo.activeProcessorCount;
    if (*duration >= 4 && cores >= 4) {
        __attribute__((objc_precise_lifetime)) NSArray *formats = track.formatDescriptions;
        CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)formats.firstObject;
        NSNumber *fieldCount = format ? (__bridge NSNumber *)CMFormatDescriptionGetExtension(
            format, kCMFormatDescriptionExtension_FieldCount) : nil;
        BOOL allowSparse = stride > 1 && formats.count == 1 && fieldCount.intValue <= 1;
        AVSampleCursor *syncStart = nil;
        __attribute__((objc_precise_lifetime)) NSData *times = ScenePresentationTimes(
            track, assetDuration, allowSparse ? &syncStart : NULL);
        NSUInteger count = times.length / sizeof(CMTime);
        NSUInteger workers = 2;
        // Four readers improved 1080p throughput, but extra readers slowed down dense 4K reads.
        if (cores >= 8 && count / stride >= 40) {
            if (format) {
                CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format);
                if ((int64_t)dimensions.width * dimensions.height <= 1920 * 1080) {
                    workers = SceneMaximumReaders;
                }
            }
        }
        if (count / workers / stride >= 2) {
            const CMTime *timestamps = times.bytes;
            SceneChunk chunks[SceneMaximumReaders] = {0};
            SceneChunk *results = chunks;
            NSMutableArray<AVSampleCursor *> *cursors = nil;
            if (syncStart && VTIsHardwareDecodeSupported(CMFormatDescriptionGetMediaSubType(format))) {
                cursors = [NSMutableArray arrayWithCapacity:workers];
                for (NSUInteger worker = 0; worker < workers; worker++) {
                    [cursors addObject:[syncStart copy]];
                }
            }
            dispatch_apply(workers, DISPATCH_APPLY_AUTO, ^(size_t worker) {
                @autoreleasepool {
                    NSUInteger start = count * worker / workers;
                    NSUInteger end = count * (worker + 1) / workers;
                    CMTime lower = start ? timestamps[start] : kCMTimeZero;
                    CMTime upper = end < count ? timestamps[end] : assetDuration;
                    SceneRange range = {timestamps, start, end, CMTimeRangeFromTimeToTime(lower, upper)};
                    SceneChunk *chunk = &results[worker];
                    if (cursors) {
                        chunk->cuts = SceneReadSyncSamples(asset, cursors[worker], range, stride, threshold,
                                                          chunk, start != 0, end < count);
                    } else {
                        AVAssetReader *rangeReader = worker == 0 ? reader : SceneOpenReader(asset, NULL);
                        if (rangeReader) {
                            chunk->cuts = SceneReadRange(rangeReader, track, range, stride, threshold,
                                                        &chunk->samples, NULL, start ? &chunk->first : NULL,
                                                        end < count ? &chunk->last : NULL, NULL);
                        }
                    }
                }
            });
            NSUInteger completed = 0;
            int samples = 0;
            while (completed < workers && chunks[completed].cuts) {
                samples += chunks[completed++].samples;
            }
            if (completed == workers) {
                NSMutableArray<NSDictionary *> *cuts = chunks[0].cuts;
                for (NSUInteger i = 1; i < workers; i++) {
                    // Use the adjacent histograms instead of decoding the boundary sample again.
                    SceneAppendCut(cuts, &chunks[i - 1].last, &chunks[i].first, threshold);
                    [cuts addObjectsFromArray:chunks[i].cuts];
                }
                *sampledFrames = samples;
                *complete = YES;
                return cuts;
            }
            // Preserve the sequential reader's behavior for unexpected timing or decode errors.
            if (!cursors) {
                reader = SceneOpenReader(asset, errorMessage);
                if (!reader) return nil;
            }
        }
    }
    return SceneReadRange(reader, track, (SceneRange){0}, stride, threshold, sampledFrames,
                          errorMessage, NULL, NULL, complete);
}

NSArray<NSDictionary *> *SpliceKit_analyzeSceneChanges(
    NSURL *mediaURL, double threshold, double sampleInterval,
    double *duration, int *sampledFrames, NSString **errorMessage) {
    NSString *path = mediaURL.isFileURL ? mediaURL.path : nil;
    NSDictionary *parameters = nil;
    NSString *key = nil;
    if (path) {
        // Keep the exact inputs even if the JSON number formatter rounds nearby doubles alike.
        uint64_t thresholdBits, intervalBits;
        memcpy(&thresholdBits, &threshold, sizeof(thresholdBits));
        memcpy(&intervalBits, &sampleInterval, sizeof(intervalBits));
        parameters = @{@"version": @(SceneAlgorithmVersion),
                       @"threshold": @(thresholdBits), @"sampleInterval": @(intervalBits)};
        key = SpliceKitAnalysisCache_key(@"scene", path, parameters, nil);
    }

    NSDictionary *cached = SpliceKitAnalysisCache_get(key);
    if ([cached isKindOfClass:NSDictionary.class] &&
        [cached[@"cuts"] isKindOfClass:NSArray.class] &&
        [cached[@"duration"] isKindOfClass:NSNumber.class] &&
        [cached[@"sampledFrames"] isKindOfClass:NSNumber.class]) {
        *duration = [cached[@"duration"] doubleValue];
        *sampledFrames = [cached[@"sampledFrames"] intValue];
        return cached[@"cuts"];
    }

    BOOL complete = NO;
    NSString *readError = nil;
    NSArray<NSDictionary *> *cuts =
        SceneAnalyze(mediaURL, threshold, sampleInterval, duration, sampledFrames, &readError, &complete);
    if (readError && errorMessage) *errorMessage = readError;
    if (key && cuts && complete && !readError &&
        [key isEqualToString:SpliceKitAnalysisCache_key(@"scene", path, parameters, nil)]) {
        SpliceKitAnalysisCache_put(key, @{@"cuts": cuts, @"duration": @(*duration), @"sampledFrames": @(*sampledFrames)});
    }
    return cuts;
}

#pragma clang diagnostic pop
