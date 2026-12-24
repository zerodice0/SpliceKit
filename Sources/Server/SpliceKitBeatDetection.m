//
//  SpliceKitBeatDetection.m
//  scene.* and beats.* handlers.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Scene Change Detection
//
// Detects visual cuts in timeline media by comparing histogram differences
// between consecutive frames. Optionally places markers or blades at cuts.
//
NSDictionary *SpliceKit_handleDetectSceneChanges(NSDictionary *params) {
    // Get parameters
    double threshold = [params[@"threshold"] doubleValue] ?: 0.35;
    double sampleInterval = [params[@"sampleInterval"] doubleValue] ?: 0.1; // check every 0.1s
    NSString *action = params[@"action"] ?: @"detect"; // "detect", "markers", "blade"

    // Get media URL from timeline's first clip, or use provided URL
    __block NSURL *mediaURL = nil;
    NSString *urlStr = params[@"fileURL"];
    if (urlStr) {
        mediaURL = [NSURL fileURLWithPath:urlStr];
    } else {
        // Get from timeline
        SpliceKit_executeOnMainThread(^{
            @try {
                id timeline = SpliceKit_getActiveTimelineModule();
                if (!timeline) return;
                id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
                if (!sequence) return;

                // Get primary object -> containedItems -> first clip -> media URL
                SEL poSel = NSSelectorFromString(@"primaryObject");
                if (![sequence respondsToSelector:poSel]) return;
                id primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, poSel);
                if (!primaryObj) return;

                SEL ciSel = @selector(containedItems);
                if (![primaryObj respondsToSelector:ciSel]) return;
                id items = ((id (*)(id, SEL))objc_msgSend)(primaryObj, ciSel);
                if (!items) return;

                // Find the longest clip (skip tiny remnants)
                id bestItem = nil;
                double bestDur = 0;
                for (id item in (NSArray *)items) {
                    if ([item respondsToSelector:@selector(duration)]) {
                        SpliceKit_CMTime d = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
                        double dur = (d.timescale > 0) ? (double)d.value / d.timescale : 0;
                        if (dur > bestDur) { bestDur = dur; bestItem = item; }
                    }
                }
                if (bestItem) {
                    @try {
                        id mediaObj = bestItem;
                        if ([bestItem respondsToSelector:ciSel]) {
                            id innerItems = ((id (*)(id, SEL))objc_msgSend)(bestItem, ciSel);
                            if ([innerItems isKindOfClass:[NSArray class]] && [(NSArray *)innerItems count] > 0) {
                                mediaObj = [(NSArray *)innerItems objectAtIndex:0];
                            }
                        }
                        id media = [mediaObj valueForKey:@"media"];
                        if (media) {
                            id rep = [media valueForKey:@"originalMediaRep"];
                            if (rep) {
                                id url = [rep valueForKey:@"fileURL"];
                                if (url && [url isKindOfClass:[NSURL class]]) {
                                    mediaURL = url;
                                }
                            }
                        }
                    } @catch (NSException *e) {}
                }
            } @catch (NSException *e) {
                SpliceKit_log(@"Exception getting media URL: %@", e.reason);
            }
        });
    }

    if (!mediaURL) {
        return @{@"error": @"No media file found. Open a project with media on the timeline."};
    }

    SpliceKit_log(@"Scene detection starting on: %@ (threshold=%.2f, interval=%.2fs)",
                  mediaURL.path, threshold, sampleInterval);

    double duration;
    int sampledFrames;
    NSString *errorMessage = nil;
    NSArray<NSDictionary *> *sceneChanges = SpliceKit_analyzeSceneChanges(
        mediaURL, threshold, sampleInterval, &duration, &sampledFrames, &errorMessage);
    if (!sceneChanges) return @{@"error": errorMessage};

    for (NSDictionary *change in sceneChanges) {
        SpliceKit_log(@"Scene change at %.2fs (score=%.3f)",
                      [change[@"time"] doubleValue], [change[@"score"] doubleValue]);
    }

    SpliceKit_log(@"Scene detection complete: %lu changes found in %.1fs (%d frames sampled)",
                  (unsigned long)sceneChanges.count, duration, sampledFrames);

    NSMutableDictionary *result = [@{
        @"sceneChanges": sceneChanges,
        @"count": @(sceneChanges.count),
        @"duration": @(duration),
        @"threshold": @(threshold),
        @"action": action,
        @"mediaFile": mediaURL.lastPathComponent ?: @"",
    } mutableCopy];

    if ([action isEqualToString:@"blade"]) {
        NSMutableArray *times = [NSMutableArray arrayWithCapacity:sceneChanges.count];
        for (NSDictionary *change in sceneChanges) [times addObject:change[@"time"]];
        NSDictionary *blade = SpliceKit_handleBladeAtTimes(@{@"times": times});
        result[@"applied"] = blade[@"applied"] ?: @0;
        if (blade[@"undoSteps"]) result[@"undoSteps"] = blade[@"undoSteps"];
        if (blade[@"error"]) {
            // A string error would replace the whole result in the RPC wrapper.
            result[@"error"] = @{@"code": @(-32000), @"message": blade[@"error"]};
        }
    } else if ([action isEqualToString:@"markers"] && sceneChanges.count > 0) {
        __block NSInteger applied = 0;
        SpliceKit_executeOnMainThread(^{
            @try {
                id timeline = SpliceKit_getActiveTimelineModule();
                if (!timeline) return;
                id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
                if (!sequence) return;

                id root = [timeline respondsToSelector:@selector(rootItem)]
                    ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
                if (!root) return;
                CMTime timelineStart = SpliceKit_markerTimelineStart(root);
                CMTime frameDur = SpliceKit_readEditTime(sequence, @selector(frameDuration));
                if (!CMTIME_IS_NUMERIC(frameDur) || frameDur.value <= 0) frameDur = CMTimeMake(1, 24);
                SEL addSel = @selector(actionAddMarkerToAnchoredObject:isToDo:isChapter:withRange:error:);
                if (![sequence respondsToSelector:addSel]) {
                    SpliceKit_log(@"Scene detection: sequence does not respond to actionAddMarkerToAnchoredObject:");
                    return;
                }

                typedef BOOL (*AddMarkerFn)(id, SEL, id, BOOL, BOOL, CMTimeRange, NSError **);
                AddMarkerFn addMarker = (AddMarkerFn)objc_msgSend;

                for (NSDictionary *sc in sceneChanges) {
                    double t = [sc[@"time"] doubleValue];
                    CMTime time = CMTimeAdd(timelineStart, CMTimeMakeWithSeconds(t, frameDur.timescale));
                    id targetClip = nil;
                    CMTimeRange range = SpliceKit_projectMarkerRange(root, time, frameDur, &targetClip);
                    if (!CMTIMERANGE_IS_VALID(range)) continue;
                    NSError *err = nil;
                    BOOL ok = addMarker(sequence, addSel, targetClip, NO, NO, range, &err);
                    if (ok) applied++;
                    else SpliceKit_log(@"Scene marker failed at %.2fs: %@", t, err);
                }
            } @catch (NSException *e) {
                SpliceKit_log(@"Scene action error: %@", e.reason);
            }
        });
        if (applied > 0) result[@"applied"] = @(applied);
    }

    return result;
}

#pragma mark - Beat Detection (Any Audio File)

// Beat detection using AVFoundation spectral analysis.
// Reads any audio file (MP3, WAV, M4A, etc.) and detects beats, bars, tempo.
// Beat detection cannot run inside FCP's process (AVFoundation/popen deadlock in hardened runtime).
// The MCP server runs the beat-detector tool directly as an external process.
// This RPC endpoint accepts pre-computed beat data for passthrough.
NSDictionary *SpliceKit_handleBeatsDetect(NSDictionary *params) {
    // If called with pre-computed data (from MCP), just pass it through
    if (params[@"beats"] && params[@"bars"] && params[@"bpm"]) {
        return params; // Already has beat data
    }

    return @{@"error": @"Beat detection must run via the MCP server (detect_beats tool). "
             @"FCP's hardened runtime prevents audio file access from in-process code. "
             @"Use the detect_beats() MCP tool which runs the beat-detector externally."};
}

#if 0 // Old AVFoundation-based beat detection (deadlocks inside FCP's process)
            NSURL *fileURL = [NSURL fileURLWithPath:filePath];
            if (![[NSFileManager defaultManager] fileExistsAtPath:filePath]) {
                return @{@"error": [NSString stringWithFormat:@"File not found: %@", filePath]};
            }

            // Read audio file with AVFoundation
            AVURLAsset *asset = [AVURLAsset assetWithURL:fileURL];
            NSError *error = nil;

            // Get duration
            CMTime assetDuration = [asset duration];
            double totalDuration = CMTimeGetSeconds(assetDuration);
            if (totalDuration <= 0) {
                return @{@"error": @"Could not determine audio duration"};
            }

            // Create audio reader
            AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
            if (!reader || error) {
                return @{@"error": [NSString stringWithFormat:@"Cannot read audio: %@", error.localizedDescription]};
            }

            NSArray *audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
            if (audioTracks.count == 0) {
                return @{@"error": @"No audio tracks in file"};
            }

            // Read as mono float PCM at 44100 Hz
            NSDictionary *outputSettings = @{
                AVFormatIDKey: @(kAudioFormatLinearPCM),
                AVLinearPCMBitDepthKey: @32,
                AVLinearPCMIsFloatKey: @YES,
                AVLinearPCMIsBigEndianKey: @NO,
                AVLinearPCMIsNonInterleaved: @NO,
                AVSampleRateKey: @44100,
                AVNumberOfChannelsKey: @1
            };

            AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput
                assetReaderTrackOutputWithTrack:audioTracks[0]
                outputSettings:outputSettings];
            [reader addOutput:output];
            [reader startReading];

            // Read all samples into buffer
            NSMutableData *pcmData = [NSMutableData data];
            while (reader.status == AVAssetReaderStatusReading) {
                CMSampleBufferRef sampleBuffer = [output copyNextSampleBuffer];
                if (!sampleBuffer) break;
                CMBlockBufferRef blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
                size_t length = 0;
                char *dataPointer = NULL;
                CMBlockBufferGetDataPointer(blockBuffer, 0, NULL, &length, &dataPointer);
                if (dataPointer && length > 0) {
                    [pcmData appendBytes:dataPointer length:length];
                }
                CFRelease(sampleBuffer);
            }

            if (pcmData.length == 0) {
                return @{@"error": @"Could not read audio samples"};
            }

            float *samples = (float *)pcmData.bytes;
            NSUInteger sampleCount = pcmData.length / sizeof(float);
            double sampleRate = 44100.0;

            SpliceKit_log(@"[BeatDetect] Read %lu samples (%.1fs) from %@",
                (unsigned long)sampleCount, totalDuration, [filePath lastPathComponent]);

            // === Onset detection via spectral energy ===
            // Compute energy in short windows, detect peaks = onsets/beats

            NSUInteger hopSize = 512;       // ~11.6ms at 44100Hz
            NSUInteger windowSize = 1024;   // ~23.2ms
            double hopDuration = (double)hopSize / sampleRate;

            // Compute RMS energy per window
            NSUInteger numFrames = (sampleCount > windowSize) ? (sampleCount - windowSize) / hopSize : 0;
            if (numFrames < 10) {
                return @{@"error": @"Audio too short for beat detection"};
            }

            float *energy = (float *)calloc(numFrames, sizeof(float));
            for (NSUInteger i = 0; i < numFrames; i++) {
                NSUInteger offset = i * hopSize;
                float sum = 0;
                for (NSUInteger j = 0; j < windowSize && (offset + j) < sampleCount; j++) {
                    float s = samples[offset + j];
                    sum += s * s;
                }
                energy[i] = sqrtf(sum / windowSize);
            }

            // Compute local average energy (sliding window for adaptive threshold)
            NSUInteger avgWindow = (NSUInteger)(0.5 / hopDuration); // 500ms window
            if (avgWindow < 4) avgWindow = 4;

            float *localAvg = (float *)calloc(numFrames, sizeof(float));
            for (NSUInteger i = 0; i < numFrames; i++) {
                float sum = 0;
                NSUInteger count = 0;
                NSUInteger start = (i > avgWindow) ? i - avgWindow : 0;
                NSUInteger end = MIN(i + avgWindow, numFrames);
                for (NSUInteger j = start; j < end; j++) {
                    sum += energy[j];
                    count++;
                }
                localAvg[i] = (count > 0) ? sum / count : 0;
            }

            // Detect onsets: energy peaks above local average * threshold
            double threshold = 1.3 + (1.0 - sensitivity) * 1.0; // sensitivity 0->2.3x, 1->1.3x
            double minOnsetInterval = 60.0 / maxBPM; // min time between beats

            NSMutableArray *onsets = [NSMutableArray array];
            double lastOnsetTime = -999;

            for (NSUInteger i = 1; i < numFrames - 1; i++) {
                double t = (double)(i * hopSize) / sampleRate;
                // Peak: higher than neighbors and above threshold * local average
                if (energy[i] > energy[i-1] && energy[i] > energy[i+1] &&
                    energy[i] > localAvg[i] * threshold &&
                    (t - lastOnsetTime) >= minOnsetInterval) {
                    [onsets addObject:@(t)];
                    lastOnsetTime = t;
                }
            }

            free(energy);
            free(localAvg);

            if (onsets.count < 4) {
                return @{@"error": @"Could not detect enough beats in audio"};
            }

            // === Estimate tempo from onset intervals ===
            NSMutableArray *intervals = [NSMutableArray array];
            for (NSUInteger i = 1; i < onsets.count; i++) {
                double interval = [onsets[i] doubleValue] - [onsets[i-1] doubleValue];
                if (interval > 0.1 && interval < 2.0) {
                    [intervals addObject:@(interval)];
                }
            }

            // Find most common interval via histogram
            double bestInterval = 0.5; // default 120 BPM
            if (intervals.count > 0) {
                // Sort and find median cluster
                NSArray *sorted = [intervals sortedArrayUsingSelector:@selector(compare:)];
                NSUInteger medianIdx = sorted.count / 2;
                double median = [sorted[medianIdx] doubleValue];

                // Average intervals near the median (within 20%)
                double sum = 0;
                NSUInteger count = 0;
                for (NSNumber *iv in sorted) {
                    double v = [iv doubleValue];
                    if (fabs(v - median) / median < 0.2) {
                        sum += v;
                        count++;
                    }
                }
                if (count > 0) bestInterval = sum / count;
            }

            double bpm = 60.0 / bestInterval;
            // Ensure BPM is in reasonable range (double or halve if needed)
            while (bpm < minBPM && bpm > 0) bpm *= 2.0;
            while (bpm > maxBPM) bpm /= 2.0;
            double beatInterval = 60.0 / bpm;

            // === Generate quantized beat grid ===
            // Find the offset that best aligns with detected onsets
            double bestOffset = 0;
            double bestScore = -1;
            NSUInteger testSteps = 20;
            for (NSUInteger s = 0; s < testSteps; s++) {
                double testOffset = (beatInterval * s) / testSteps;
                double score = 0;
                for (NSNumber *onset in onsets) {
                    double t = [onset doubleValue];
                    double dist = fmod(t - testOffset, beatInterval);
                    if (dist > beatInterval / 2) dist = beatInterval - dist;
                    // Score inversely proportional to distance from grid
                    score += 1.0 / (1.0 + dist * 20.0);
                }
                if (score > bestScore) {
                    bestScore = score;
                    bestOffset = testOffset;
                }
            }

            // Generate beat timestamps aligned to the grid
            NSMutableArray *beats = [NSMutableArray array];
            for (double t = bestOffset; t < totalDuration; t += beatInterval) {
                [beats addObject:@(t)];
            }

            // Generate bar timestamps (every 4 beats)
            NSMutableArray *bars = [NSMutableArray array];
            for (NSUInteger i = 0; i < beats.count; i += 4) {
                [bars addObject:beats[i]];
            }

            // Generate section timestamps (every 16 beats / 4 bars)
            NSMutableArray *sections = [NSMutableArray array];
            for (NSUInteger i = 0; i < beats.count; i += 16) {
                [sections addObject:beats[i]];
            }

            SpliceKit_log(@"[BeatDetect] Detected %.1f BPM, %lu beats, %lu bars, %lu sections in %.1fs",
                bpm, (unsigned long)beats.count, (unsigned long)bars.count,
                (unsigned long)sections.count, totalDuration);

            result = @{
                @"beats": beats,
                @"bars": bars,
                @"sections": sections,
                @"bpm": @(round(bpm * 10.0) / 10.0),
                @"beatInterval": @(beatInterval),
                @"beatCount": @(beats.count),
                @"barCount": @(bars.count),
                @"sectionCount": @(sections.count),
                @"duration": @(totalDuration),
                @"onsetCount": @(onsets.count),
                @"filePath": filePath
            };

        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    } // @autoreleasepool

    return result ?: @{@"error": @"Beat detection failed"};
}
#endif

// Helper: get the original media URL from a browser or timeline clip
// NOTE: Many FFAsset/FFMediaRep methods deadlock when called from main thread
// inside SpliceKit_executeOnMainThread. This helper runs on a background thread
// with a timeout to avoid hanging the RPC server.
NSString *SpliceKit_getMediaURLForClipWithTimeoutStatus(id clip, BOOL *timedOut) {
    if (timedOut) *timedOut = NO;
    if (!clip) return nil;

    __block NSString *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            id clipForMedia = clip;
            SEL primarySel = NSSelectorFromString(@"primaryObject");
            if ([clipForMedia respondsToSelector:primarySel]) {
                id primary = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, primarySel);
                if (primary) clipForMedia = primary;
            }
            SEL containedSel = NSSelectorFromString(@"containedItems");
            if ([clip respondsToSelector:containedSel]) {
                id contained = ((id (*)(id, SEL))objc_msgSend)(clip, containedSel);
                NSArray *containedItems = SpliceKit_mixerArrayFromContainer(contained);
                for (id child in containedItems) {
                    NSString *className = NSStringFromClass([child class]);
                    if ([className containsString:@"MediaComponent"] ||
                        [className containsString:@"Asset"] ||
                        [className containsString:@"Clip"]) {
                        clipForMedia = child;
                        break;
                    }
                }
            }
            if ([clipForMedia respondsToSelector:containedSel]) {
                id contained = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, containedSel);
                NSArray *containedItems = SpliceKit_mixerArrayFromContainer(contained);
                for (id child in containedItems) {
                    NSString *className = NSStringFromClass([child class]);
                    if ([className containsString:@"MediaComponent"] ||
                        [className containsString:@"Asset"] ||
                        [className containsString:@"Clip"]) {
                        clipForMedia = child;
                        break;
                    }
                }
            }

            SEL origSel = NSSelectorFromString(@"originalMediaURL");
            if ([clipForMedia respondsToSelector:origSel]) {
                id url = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, origSel);
                if (url && [url isKindOfClass:[NSURL class]]) {
                    result = [url absoluteString];
                }
            }

            if (!result) {
                id media = nil;
                SEL mediaSel = NSSelectorFromString(@"media");
                if ([clipForMedia respondsToSelector:mediaSel]) {
                    media = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, mediaSel);
                }
                if (media && [media respondsToSelector:origSel]) {
                    id url = ((id (*)(id, SEL))objc_msgSend)(media, origSel);
                    if ([url isKindOfClass:[NSURL class]]) result = [url absoluteString];
                }
                if (!result && media) {
                    SEL repSel = NSSelectorFromString(@"originalMediaRep");
                    if ([media respondsToSelector:repSel]) {
                        id rep = ((id (*)(id, SEL))objc_msgSend)(media, repSel);
                        SEL fileURLsSel = NSSelectorFromString(@"fileURLs");
                        if (rep && [rep respondsToSelector:fileURLsSel]) {
                            NSArray *urls = ((id (*)(id, SEL))objc_msgSend)(rep, fileURLsSel);
                            if ([urls isKindOfClass:[NSArray class]] && urls.count > 0 &&
                                [urls.firstObject isKindOfClass:[NSURL class]]) {
                                result = [urls.firstObject absoluteString];
                            }
                        }
                    }
                }
                if (!result && media) {
                    SEL repSel = NSSelectorFromString(@"currentRep");
                    if ([media respondsToSelector:repSel]) {
                        id rep = ((id (*)(id, SEL))objc_msgSend)(media, repSel);
                        SEL fileURLsSel = NSSelectorFromString(@"fileURLs");
                        if (rep && [rep respondsToSelector:fileURLsSel]) {
                            NSArray *urls = ((id (*)(id, SEL))objc_msgSend)(rep, fileURLsSel);
                            if ([urls isKindOfClass:[NSArray class]] && urls.count > 0 &&
                                [urls.firstObject isKindOfClass:[NSURL class]]) {
                                result = [urls.firstObject absoluteString];
                            }
                        }
                    }
                }
            }

            if (!result) {
                SEL refSel = NSSelectorFromString(@"assetMediaReference");
                if ([clipForMedia respondsToSelector:refSel]) {
                    id ref = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, refSel);
                    SEL resolvedSel = NSSelectorFromString(@"resolvedURL");
                    if (ref && [ref respondsToSelector:resolvedSel]) {
                        id url = ((id (*)(id, SEL))objc_msgSend)(ref, resolvedSel);
                        if ([url isKindOfClass:[NSURL class]]) result = [url absoluteString];
                    }
                }
            }

            if (!result) {
                @try {
                    id url = [clipForMedia valueForKeyPath:@"media.fileURL"];
                    if ([url isKindOfClass:[NSURL class]]) result = [url absoluteString];
                } @catch (NSException *e) {}
            }
            if (!result) {
                @try {
                    id url = [clipForMedia valueForKeyPath:@"clipInPlace.asset.originalMediaURL"];
                    if ([url isKindOfClass:[NSURL class]]) result = [url absoluteString];
                } @catch (NSException *e) {}
            }
        } @catch (NSException *e) { /* ignore */ }
        dispatch_semaphore_signal(sem);
    });

    // A timeout is not a completed lookup: the background block can still
    // be updating its result. Read it only after the semaphore signals.
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0) {
        if (timedOut) *timedOut = YES;
        return nil;
    }
    return result;
}

NSString *SpliceKit_getMediaURLForClip(id clip) {
    return SpliceKit_getMediaURLForClipWithTimeoutStatus(clip, NULL);
}
