//
//  SpliceKitLiveCamRecording.m
//  Names recordings, configures the movie writer, appends rendered frames, and finalizes the file for import.
//

#import "SpliceKitLiveCamInternal.h"

NSString *SpliceKitLiveCamSanitizeFilename(NSString *input) {
    NSString *trimmed = SpliceKitLiveCamTrimmedString(input);
    if (trimmed.length == 0) return @"LiveCam";

    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/:\\?%*|\"<>"];
    NSArray<NSString *> *parts = [trimmed componentsSeparatedByCharactersInSet:bad];
    NSString *joined = [[parts componentsJoinedByString:@"-"]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    while ([joined containsString:@"  "]) {
        joined = [joined stringByReplacingOccurrencesOfString:@"  " withString:@" "];
    }
    while ([joined containsString:@"--"]) {
        joined = [joined stringByReplacingOccurrencesOfString:@"--" withString:@"-"];
    }

    return joined.length > 0 ? joined : @"LiveCam";
}

static NSString *SpliceKitLiveCamEnsureDirectory(NSString *path) {
    if (path.length == 0) return @"";
    [[NSFileManager defaultManager] createDirectoryAtPath:path
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return path;
}

static NSString *SpliceKitLiveCamOutputDirectory(void) {
    return SpliceKitLiveCamEnsureDirectory([NSHomeDirectory()
        stringByAppendingPathComponent:@"Movies/SpliceKit/LiveCam"]);
}

static NSString *SpliceKitLiveCamTemporaryDirectory(void) {
    return SpliceKitLiveCamEnsureDirectory([NSHomeDirectory()
        stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/LiveCam/Temp"]);
}

static NSString *SpliceKitLiveCamTimestampForFilename(NSDate *date) {
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"yyyyMMdd_HHmmss";
    });
    return [formatter stringFromDate:date ?: [NSDate date]] ?: @"00000000_000000";
}

static NSString *SpliceKitLiveCamUniquePath(NSString *directory,
                                            NSString *baseName,
                                            NSString *extension) {
    NSString *safeBase = SpliceKitLiveCamSanitizeFilename(baseName);
    NSString *safeExt = extension.length > 0 ? extension : @"mov";
    NSString *candidate = [directory stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.%@", safeBase, safeExt]];
    NSInteger suffix = 1;
    while ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
        candidate = [directory stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@-%ld.%@", safeBase, (long)suffix, safeExt]];
        suffix++;
    }
    return candidate;
}

@implementation SpliceKitLiveCamPanel (Recording)

- (NSString *)recordingBaseName {
    NSString *baseName = SpliceKitLiveCamTrimmedString(self.clipNameField.stringValue);
    if (baseName.length == 0) baseName = @"LiveCam";
    NSString *timestamp = SpliceKitLiveCamTimestampForFilename([NSDate date]);
    return [NSString stringWithFormat:@"%@_%@", SpliceKitLiveCamSanitizeFilename(baseName), timestamp];
}

- (double)selectedBitRate {
    NSString *quality = SpliceKitLiveCamString(self.qualityPopup.selectedItem.representedObject);
    if ([quality isEqualToString:@"fast"]) return 6.0 * 1000.0 * 1000.0;
    if ([quality isEqualToString:@"high"]) return 20.0 * 1000.0 * 1000.0;
    return 12.0 * 1000.0 * 1000.0;
}

- (NSString *)prepareWriterWithBitRate:(double)bitRate audioSettings:(NSDictionary *)audioSettings {
    NSError *writerError = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:self.temporaryRecordingURL
                                                     fileType:AVFileTypeQuickTimeMovie
                                                        error:&writerError];
    if (!writer) return writerError.localizedDescription ?: @"Could not create the movie writer.";
    self.assetWriter = writer;

    NSDictionary *videoSettings;
    if (self.recordingIsTransparent) {
        // Without kVTCompressionPropertyKey_AlphaChannelMode the ProRes encoder
        // reserves the alpha plane in the file (yuva444p12le) but writes 1.0 into
        // every pixel, ignoring the source buffer's A channel.
        videoSettings = @{
            AVVideoCodecKey: AVVideoCodecTypeAppleProRes4444,
            AVVideoWidthKey: @((NSInteger)self.recordingCanvasSize.width),
            AVVideoHeightKey: @((NSInteger)self.recordingCanvasSize.height),
            AVVideoCompressionPropertiesKey: @{
                (id)kVTCompressionPropertyKey_AlphaChannelMode: (id)kVTAlphaChannelMode_PremultipliedAlpha,
            },
        };
    } else {
        videoSettings = @{
            AVVideoCodecKey: AVVideoCodecTypeH264,
            AVVideoWidthKey: @((NSInteger)self.recordingCanvasSize.width),
            AVVideoHeightKey: @((NSInteger)self.recordingCanvasSize.height),
            AVVideoCompressionPropertiesKey: @{
                AVVideoAverageBitRateKey: @(bitRate),
                AVVideoMaxKeyFrameIntervalKey: @30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            }
        };
    }
    if (![writer canApplyOutputSettings:videoSettings forMediaType:AVMediaTypeVideo]) {
        return @"The movie writer does not support the selected video format.";
    }
    AVAssetWriterInput *videoInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
    videoInput.expectsMediaDataInRealTime = YES;
    if (![writer canAddInput:videoInput]) return @"Could not add video to the movie writer.";
    [writer addInput:videoInput];
    self.videoWriterInput = videoInput;

    NSDictionary *pixelBufferAttributes = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferWidthKey: @((NSInteger)self.recordingCanvasSize.width),
        (NSString *)kCVPixelBufferHeightKey: @((NSInteger)self.recordingCanvasSize.height),
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    self.pixelBufferAdaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:videoInput
                                   sourcePixelBufferAttributes:pixelBufferAttributes];

    AVAssetWriterInput *audioInput = nil;
    if (audioSettings) {
        audioInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:audioSettings];
        audioInput.expectsMediaDataInRealTime = YES;
        if ([writer canAddInput:audioInput]) {
            [writer addInput:audioInput];
            SpliceKit_log(@"[LiveCamAudio] writer format rate=%.0fHz channels=%lu codec=%@ bitrate=%@",
                          [audioSettings[AVSampleRateKey] doubleValue],
                          (unsigned long)[audioSettings[AVNumberOfChannelsKey] unsignedIntegerValue],
                          audioSettings[AVFormatIDKey] ?: @"",
                          audioSettings[AVEncoderBitRateKey] ?: @"");
        } else {
            audioInput = nil;
        }
    }
    dispatch_sync(self.audioQueue, ^{
        self.audioWriterInput = audioInput;
        self.expectedNextAudioPTS = kCMTimeInvalid;
        self.sourceAudioDiscontinuities = 0;
        self.sourceAudioGapFrames = 0;
    });
    return nil;
}

- (void)startElapsedTimer {
    [self.elapsedTimer invalidate];
    self.elapsedTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                         target:self
                                                       selector:@selector(updateElapsedTime)
                                                       userInfo:nil
                                                        repeats:YES];
}

- (void)updateElapsedTime {
    if (!self.recordingStartDate) {
        self.elapsedLabel.stringValue = @"00:00:00";
        return;
    }
    NSInteger total = (NSInteger)round([[NSDate date] timeIntervalSinceDate:self.recordingStartDate]);
    NSInteger hours = total / 3600;
    NSInteger minutes = (total / 60) % 60;
    NSInteger seconds = total % 60;
    self.elapsedLabel.stringValue = [NSString stringWithFormat:@"%02ld:%02ld:%02ld",
                                     (long)hours, (long)minutes, (long)seconds];
}

- (void)recordClicked:(id)sender {
    if (self.recordingActive || self.finalizingRecording) return;
    if (!self.cameraAuthorized) {
        [self updateStatus:@"LiveCam needs camera permission before it can record."];
        return;
    }
    if (!self.previewReady || !self.session.isRunning) {
        [self updateStatus:@"The camera session is not running yet. Wait for preview, then record."];
        return;
    }

    self.recordingDestination = [self selectedDestination];
    self.recordingPlacement = [self selectedTimelinePlacement];
    self.recordingSequenceIdentity = nil;
    self.recordingEventName = SpliceKitLiveCamTrimmedString(self.eventNameField.stringValue);
    self.recordingClipName = [self recordingBaseName];

    if (self.recordingDestination == SpliceKitLiveCamDestinationTimeline) {
        NSDictionary *identity = SpliceKitLiveCamCurrentTimelineIdentity();
        if (identity.count == 0) {
            SpliceKit_log(@"[LiveCamTimeline] No active timeline at record start; LiveCam will fall back to Library.");
            self.recordingDestination = SpliceKitLiveCamDestinationLibrary;
        } else {
            self.recordingSequenceIdentity = identity;
        }
    }

    BOOL transparent = self.captureSettings.transparentBackground;
    NSDictionary *audioSettings = self.microphoneAuthorized && !self.captureSettings.muted && self.audioOutput
        ? [self audioWriterSettingsForCurrentSession] : nil;
    CGSize canvas = SpliceKitLiveCamResolutionForKey(SpliceKitLiveCamString(self.resolutionPopup.selectedItem.representedObject));
    double bitRate = [self selectedBitRate];
    NSString *clipName = self.recordingClipName;
    NSString *finalPath = SpliceKitLiveCamUniquePath(SpliceKitLiveCamOutputDirectory(), clipName, @"mov");
    self.finalRecordingURL = [NSURL fileURLWithPath:finalPath];
    self.writerFailure = nil;
    self.droppedVideoFrames = 0;
    self.droppedAudioFrames = 0;
    self.recordingActive = YES;
    dispatch_async(self.videoQueue, ^{
        if (!self.recordingActive) return;
        self.recordingCanvasSize = canvas;
        self.recordingIsTransparent = transparent;
        NSString *temporaryName = [NSUUID.UUID.UUIDString stringByAppendingString:@".partial.mov"];
        self.temporaryRecordingURL = [NSURL fileURLWithPath:
            [SpliceKitLiveCamTemporaryDirectory() stringByAppendingPathComponent:temporaryName]];
        @try {
            NSString *failure = [self prepareWriterWithBitRate:bitRate audioSettings:audioSettings];
            if (failure) [self reportRecordingFailure:failure];
        } @catch (NSException *exception) {
            [self reportRecordingFailure:self.assetWriter.error.localizedDescription ?: exception.reason];
        }
    });

    self.recordingStartDate = [NSDate date];
    [self startElapsedTimer];
    [self updateElapsedTime];
    [self updateStatus:[NSString stringWithFormat:@"Recording %@. Stop to finalize, import, and %@.",
                        self.recordingClipName,
                        self.recordingDestination == SpliceKitLiveCamDestinationTimeline ? @"place it on the timeline" : @"import it into the Library"]];
    [self updateSessionLabel:[NSString stringWithFormat:@"REC • %@ • %@",
                              self.resolutionPopup.titleOfSelectedItem ?: @"",
                              self.frameRatePopup.titleOfSelectedItem ?: @""]];
    [self updateControlsForState];

    SpliceKit_log(@"[LiveCamRecord] start clip=%@ camera=%@ mic=%@ preset=%@ destination=%@ placement=%ld",
                  self.recordingClipName,
                  self.cameraPopup.selectedItem.title ?: @"",
                  self.microphonePopup.selectedItem.title ?: @"",
                  [self selectedPreset].name ?: @"Clean",
                  self.recordingDestination == SpliceKitLiveCamDestinationTimeline ? @"timeline" : @"library",
                  (long)self.recordingPlacement);
}

- (void)completeRecordingWithStatus:(NSString *)status {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.finalizingRecording = NO;
        self.elapsedLabel.stringValue = @"00:00:00";
        [self updateStatus:status];
        if (self.isVisible && self.previewReconfigurePending) {
            [self reloadDevices];
            [self reconfigurePreviewSessionKeepingStatus:YES];
        } else {
            NSString *camera = self.cameraPopup.titleOfSelectedItem ?: @"No Camera";
            NSString *compactCamera = [camera stringByReplacingOccurrencesOfString:@" Camera" withString:@""];
            [self updateSessionLabel:[NSString stringWithFormat:@"Ready • %@ • %@",
                                      compactCamera.length ? compactCamera : camera,
                                      self.microphonePopup.titleOfSelectedItem ?: @"No Microphone"]];
            [self updateControlsForState];
        }
    });
}

- (void)discardRecordingAtURL:(NSURL *)tempURL failure:(NSString *)failure {
    if (tempURL) [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
    if (failure) SpliceKit_log(@"[LiveCamRecord] Recording failed: %@", failure);
    [self completeRecordingWithStatus:failure
        ? [NSString stringWithFormat:@"LiveCam recording failed: %@", failure]
        : @"LiveCam stopped before any frames were written, so nothing was imported."];
}

- (void)ingestCompletedRecordingFromURL:(NSURL *)tempURL toURL:(NSURL *)finalURL {
    NSError *moveError = nil;
    if (![[NSFileManager defaultManager] moveItemAtURL:tempURL toURL:finalURL error:&moveError]) {
        SpliceKit_log(@"[LiveCamRecord] Failed to move final clip: %@", moveError.localizedDescription);
        [self completeRecordingWithStatus:[NSString stringWithFormat:@"Finalized, but could not move the clip: %@",
                                           moveError.localizedDescription ?: @"Unknown error"]];
        return;
    }

    SpliceKit_log(@"[LiveCamRecord] finalized output=%@ droppedVideo=%lu droppedAudio=%lu sourceAudioDiscontinuities=%lu sourceAudioGapFrames=%lu audio=%.0fHz/%luch",
                  finalURL.path,
                  (unsigned long)self.droppedVideoFrames,
                  (unsigned long)self.droppedAudioFrames,
                  (unsigned long)self.sourceAudioDiscontinuities,
                  (unsigned long)self.sourceAudioGapFrames,
                  self.capturedAudioSampleRate,
                  (unsigned long)self.capturedAudioChannels);

    [self updateStatus:@"Finalizing complete. Importing into Final Cut Pro…"];
    [self updateSessionLabel:@"Importing…"];
    NSDictionary *result = [self ingestFinalizedRecordingAtURL:finalURL];
    NSString *message = SpliceKitLiveCamString(result[@"message"]);
    [self completeRecordingWithStatus:message.length ? message : @"LiveCam finished."];
}

- (void)finishWriterAndIngest {
    // AVAssetWriter requires all appends to return before finish or cancel.
    dispatch_sync(self.audioQueue, ^{
        self.audioWriterStartTime = kCMTimeInvalid;
        self.audioWriterInput = nil;
    });
    AVAssetWriter *writer = self.assetWriter;
    NSURL *tempURL = self.temporaryRecordingURL;
    NSURL *finalURL = self.finalRecordingURL;
    self.assetWriter = nil;
    self.videoWriterInput = nil;
    self.pixelBufferAdaptor = nil;
    self.temporaryRecordingURL = nil;

    NSString *failure = self.writerFailure;
    @try {
        AVAssetWriterStatus status = writer.status;
        if (status == AVAssetWriterStatusWriting && !failure) {
            // Finishing also marks any remaining inputs finished.
            [writer finishWritingWithCompletionHandler:^{
                if (writer.status == AVAssetWriterStatusCompleted) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        [self ingestCompletedRecordingFromURL:tempURL toURL:finalURL];
                    });
                } else {
                    [self discardRecordingAtURL:tempURL failure:writer.error.localizedDescription ?: @"Could not finish writing."];
                }
            }];
            return;
        }
        if (writer && status != AVAssetWriterStatusUnknown) {
            failure = failure ?: writer.error.localizedDescription ?: @"The movie writer stopped unexpectedly.";
        }
    } @catch (NSException *exception) {
        failure = failure ?: writer.error.localizedDescription ?: exception.reason;
    }
    @try {
        if (writer && (writer.status == AVAssetWriterStatusUnknown || writer.status == AVAssetWriterStatusWriting)) {
            [writer cancelWriting];
        }
    } @catch (NSException *exception) {
        failure = failure ?: writer.error.localizedDescription ?: exception.reason;
    }
    [self discardRecordingAtURL:tempURL failure:failure];
}

- (void)reportRecordingFailure:(NSString *)failure {
    @synchronized (self) {
        if (self.writerFailure) return;
        self.writerFailure = failure.length ? failure : @"Unknown writer error.";
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self stopClicked:nil]; });
}

- (void)stopClicked:(id)sender {
    if (!self.recordingActive) return;
    self.recordingActive = NO;
    self.finalizingRecording = YES;
    [self.elapsedTimer invalidate];
    self.elapsedTimer = nil;
    [self updateStatus:@"Stopping capture and finalizing the LiveCam clip…"];
    [self updateControlsForState];
    dispatch_async(self.videoQueue, ^{ [self finishWriterAndIngest]; });
}

- (BOOL)renderRecordingImage:(CIImage *)image toPixelBuffer:(CVPixelBufferRef)pixelBuffer {
    BOOL transparent = self.recordingIsTransparent;
    CGSize canvas = self.recordingCanvasSize;
    CIImage *fitted = [self.renderer imageFittedForCanvas:image canvasSize:canvas fill:NO preserveAlpha:transparent];
    if (transparent) {
        // Rendering directly into a CVPixelBuffer makes Core Image overwrite alpha.
        CIRenderDestination *dest = [[CIRenderDestination alloc] initWithPixelBuffer:pixelBuffer];
        dest.alphaMode = CIRenderDestinationAlphaPremultiplied;
        if (self.renderer.colorSpace) dest.colorSpace = self.renderer.colorSpace;
        NSError *error = nil;
        CIRenderTask *task = [self.renderer.ciContext startTaskToRender:fitted toDestination:dest error:&error];
        if (task && [task waitUntilCompletedAndReturnError:&error]) return YES;
        SpliceKit_log(@"[LiveCamRecord] alpha render failed: %@", error.localizedDescription);
        return NO;
    }
    [self.renderer.ciContext render:fitted
                    toCVPixelBuffer:pixelBuffer
                             bounds:CGRectMake(0, 0, canvas.width, canvas.height)
                         colorSpace:self.renderer.colorSpace];
    return YES;
}

- (void)appendVideoFrame:(CIImage *)image atTime:(CMTime)presentationTime {
    AVAssetWriter *writer = self.assetWriter;
    if (!writer || !self.recordingActive || self.writerFailure || !CMTIME_IS_NUMERIC(presentationTime)) return;

    CVPixelBufferRef pixelBuffer = NULL;
    @try {
        if (writer.status == AVAssetWriterStatusUnknown) {
            if (![writer startWriting]) {
                [self reportRecordingFailure:writer.error.localizedDescription ?: @"Could not start writing."];
                return;
            }
            [writer startSessionAtSourceTime:presentationTime];
            dispatch_sync(self.audioQueue, ^{
                self.audioWriterStartTime = presentationTime;
            });
            SpliceKit_log(@"[LiveCamRecord] session started at %.3fs", CMTimeGetSeconds(presentationTime));
        }

        if (writer.status != AVAssetWriterStatusWriting) {
            [self reportRecordingFailure:writer.error.localizedDescription ?: @"The writer stopped accepting video."];
            return;
        }
        AVAssetWriterInput *input = self.videoWriterInput;
        if (!input.readyForMoreMediaData) {
            self.droppedVideoFrames++;
            return;
        }

        AVAssetWriterInputPixelBufferAdaptor *adaptor = self.pixelBufferAdaptor;
        CVPixelBufferPoolRef pool = adaptor.pixelBufferPool;
        if (!pool || CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pixelBuffer) != kCVReturnSuccess ||
            !pixelBuffer || ![self renderRecordingImage:image toPixelBuffer:pixelBuffer]) {
            self.droppedVideoFrames++;
            return;
        }
        if (!self.recordingActive || self.writerFailure) return;
        if (writer.status != AVAssetWriterStatusWriting) {
            [self reportRecordingFailure:writer.error.localizedDescription ?: @"The writer stopped accepting video."];
            return;
        }
        if (!input.readyForMoreMediaData ||
            ![adaptor appendPixelBuffer:pixelBuffer withPresentationTime:presentationTime]) {
            self.droppedVideoFrames++;
            if (writer.status != AVAssetWriterStatusWriting) {
                [self reportRecordingFailure:writer.error.localizedDescription ?: @"Could not append video."];
            }
        }
    } @catch (NSException *exception) {
        [self reportRecordingFailure:writer.error.localizedDescription ?: exception.reason];
    } @finally {
        if (pixelBuffer) CVPixelBufferRelease(pixelBuffer);
    }
}

@end
