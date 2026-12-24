//
//  SpliceKitLiveCamCapture.m
//  Configures and manages the LiveCam preview capture session.
//

#import "SpliceKitLiveCamInternal.h"

CGSize SpliceKitLiveCamResolutionForKey(NSString *key) {
    NSString *resolution = key.length > 0 ? key : @"1280x720";
    NSArray<NSString *> *parts = [resolution componentsSeparatedByString:@"x"];
    if (parts.count == 2) {
        CGFloat width = (CGFloat)[parts[0] integerValue];
        CGFloat height = (CGFloat)[parts[1] integerValue];
        if (width > 0 && height > 0) {
            return CGSizeMake(width, height);
        }
    }
    return CGSizeMake(1280, 720);
}

static AVCaptureSessionPreset SpliceKitLiveCamSessionPresetForResolution(CGSize size) {
    if (fabs(size.width - 3840.0) < 1.0 && fabs(size.height - 2160.0) < 1.0) {
        return AVCaptureSessionPreset3840x2160;
    }
    if (fabs(size.width - 1920.0) < 1.0 && fabs(size.height - 1080.0) < 1.0) {
        return AVCaptureSessionPreset1920x1080;
    }
    if (fabs(size.width - 1280.0) < 1.0 && fabs(size.height - 720.0) < 1.0) {
        return AVCaptureSessionPreset1280x720;
    }
    return AVCaptureSessionPresetHigh;
}

@implementation SpliceKitLiveCamPanel (Capture)

- (void)refreshBackgroundEffectState {
    AVCaptureDevice *device = [self selectedVideoDevice];
    self.systemBlurSupported = NO;
    self.systemBlurActive = NO;
    self.centerStageSupported = NO;
    self.centerStageActive = NO;
    self.studioLightActive = NO;

    if (!device) return;

    if (@available(macOS 12.0, *)) {
        AVCaptureDeviceFormat *format = device.activeFormat;
        if ([format respondsToSelector:@selector(isPortraitEffectSupported)]) {
            self.systemBlurSupported = format.isPortraitEffectSupported;
        }
        self.systemBlurActive = device.isPortraitEffectActive;
    }
    if (@available(macOS 12.3, *)) {
        AVCaptureDeviceFormat *format = device.activeFormat;
        if ([format respondsToSelector:@selector(isCenterStageSupported)]) {
            self.centerStageSupported = format.isCenterStageSupported;
        }
        self.centerStageActive = device.isCenterStageActive;
    }
    if (@available(macOS 13.0, *)) {
        self.studioLightActive = device.isStudioLightActive;
    }
}

- (void)configureVideoDevice:(AVCaptureDevice *)device
                  resolution:(CGSize)resolution
                   frameRate:(double)fps {
    if (!device) return;

    AVCaptureDeviceFormat *bestFormat = nil;
    double bestScore = DBL_MAX;

    for (AVCaptureDeviceFormat *format in device.formats) {
        CMFormatDescriptionRef description = format.formatDescription;
        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(description);

        BOOL fpsSupported = (fps <= 0.0);
        for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
            if (fps <= 0.0 || (range.minFrameRate <= fps && range.maxFrameRate >= fps)) {
                fpsSupported = YES;
                break;
            }
        }
        if (!fpsSupported) continue;

        double widthDelta = fabs((double)dimensions.width - resolution.width);
        double heightDelta = fabs((double)dimensions.height - resolution.height);
        double score = widthDelta + heightDelta;
        if (score < bestScore) {
            bestScore = score;
            bestFormat = format;
        }
    }

    if (!bestFormat) {
        SpliceKit_log(@"[LiveCamCapture] No format for %@ %.0fx%.0f @ %.0f fps",
                      device.localizedName, resolution.width, resolution.height, fps);
        return;
    }

    NSError *error = nil;
    if (![device lockForConfiguration:&error]) {
        SpliceKit_log(@"[LiveCamCapture] Could not lock %@ for configuration: %@",
                      device.localizedName, error.localizedDescription);
        return;
    }
    @try {
        device.activeFormat = bestFormat;
        if (fps > 0.0) {
            CMTime frameDuration = CMTimeMake(1000, (int32_t)lrint(fps * 1000.0));
            device.activeVideoMinFrameDuration = frameDuration;
            device.activeVideoMaxFrameDuration = frameDuration;
        }
        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(bestFormat.formatDescription);
        SpliceKit_log(@"[LiveCamCapture] %@ active format %dx%d @ %.0f fps",
                      device.localizedName, dimensions.width, dimensions.height, fps);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[LiveCamCapture] %@ rejected the capture format: %@", device.localizedName, exception.reason);
    } @finally {
        [device unlockForConfiguration];
    }
}

- (void)resetPreviewFrame {
    dispatch_sync(self.videoQueue, ^{
        @synchronized (self) {
            self.latestPreviewImage = nil;
        }
        [self.segmentationEngine reset];
        [self.renderer resetMaskHistory];
    });
}

- (void)reconfigurePreviewSessionKeepingStatus:(BOOL)keepStatus {
    if (!self.isVisible || !self.cameraAuthorized) return;
    if (self.recordingActive || self.finalizingRecording) {
        self.previewReconfigurePending = YES;
        return;
    }

    self.previewReconfigurePending = NO;
    self.previewReady = NO;
    NSUInteger generation = ++self.previewConfigurationGeneration;
    AVCaptureDevice *videoDevice = [self selectedVideoDevice];
    AVCaptureDevice *audioDevice = self.microphoneAuthorized ? [self selectedAudioDevice] : nil;
    NSString *resolution = [SpliceKitLiveCamString(self.resolutionPopup.selectedItem.representedObject) copy];
    NSString *frameRateTitle = self.frameRatePopup.titleOfSelectedItem ?: @"";
    CGSize targetResolution = SpliceKitLiveCamResolutionForKey(resolution);
    double frameRate = [self.frameRatePopup.selectedItem.representedObject doubleValue] ?: 30.0;

    [self updateControlsForState];
    [self updateSessionLabel:@"Configuring capture…"];
    if (!keepStatus) [self updateStatus:@"Opening camera preview…"];

    dispatch_async(self.sessionQueue, ^{
        if (generation != self.previewConfigurationGeneration) return;
        if (self.session.isRunning) {
            [self.session stopRunning];
        }

        AVCaptureSession *session = [[AVCaptureSession alloc] init];
        // Use an exact macOS capture preset where one exists. The old generic
        // "High" preset made a selected 720p preview arrive as 1920x1080 and
        // forced 2.25x as many pixels through every effect.
        AVCaptureSessionPreset requestedPreset =
            SpliceKitLiveCamSessionPresetForResolution(targetResolution);
        if ([session canSetSessionPreset:requestedPreset]) {
            session.sessionPreset = requestedPreset;
        } else if ([session canSetSessionPreset:AVCaptureSessionPresetHigh]) {
            session.sessionPreset = AVCaptureSessionPresetHigh;
        }

        NSError *inputError = nil;
        AVCaptureDeviceInput *videoInput = videoDevice
            ? [AVCaptureDeviceInput deviceInputWithDevice:videoDevice error:&inputError]
            : nil;
        if (videoInput && [session canAddInput:videoInput]) {
            [session addInput:videoInput];
            [self configureVideoDevice:videoDevice resolution:targetResolution frameRate:frameRate];
        } else {
            if (inputError) SpliceKit_log(@"[LiveCamCapture] Video input error: %@", inputError.localizedDescription);
            videoInput = nil;
        }

        AVCaptureDeviceInput *audioInput = nil;
        if (audioDevice) {
            NSError *audioError = nil;
            audioInput = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice error:&audioError];
            if (audioInput && [session canAddInput:audioInput]) {
                [session addInput:audioInput];
            } else {
                if (audioError) SpliceKit_log(@"[LiveCamCapture] Audio input error: %@", audioError.localizedDescription);
                audioInput = nil;
            }
        }
        self.audioInput = audioInput;

        AVCaptureVideoDataOutput *videoOutput = [[AVCaptureVideoDataOutput alloc] init];
        videoOutput.alwaysDiscardsLateVideoFrames = YES;
        videoOutput.videoSettings = @{
            (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (NSString *)kCVPixelBufferWidthKey: @((NSInteger)lrint(targetResolution.width)),
            (NSString *)kCVPixelBufferHeightKey: @((NSInteger)lrint(targetResolution.height)),
        };
        [videoOutput setSampleBufferDelegate:self queue:self.videoQueue];
        if (videoInput && [session canAddOutput:videoOutput]) {
            [session addOutput:videoOutput];
        } else {
            videoOutput = nil;
        }
        self.videoOutput = videoOutput;

        AVCaptureAudioDataOutput *audioOutput = [[AVCaptureAudioDataOutput alloc] init];
        // Preserve the hardware's native rate and channel layout. In
        // particular, the MVX2U is a 48 kHz mono source; forcing a stereo
        // capture format here adds an unnecessary real-time conversion before
        // the writer has even seen the source format.
        audioOutput.audioSettings = nil;
        [audioOutput setSampleBufferDelegate:self queue:self.audioQueue];
        if (audioInput && [session canAddOutput:audioOutput]) {
            [session addOutput:audioOutput];
        } else {
            audioOutput = nil;
        }
        self.audioOutput = audioOutput;

        AVCaptureConnection *videoConnection = [videoOutput connectionWithMediaType:AVMediaTypeVideo];
        if (videoConnection.isVideoMirroringSupported) {
            videoConnection.automaticallyAdjustsVideoMirroring = NO;
            videoConnection.videoMirrored = NO;
        }

        self.session = session;
        [self resetPreviewFrame];
        if (generation != self.previewConfigurationGeneration) return;
        if (videoOutput) [session startRunning];

        NSString *cameraName = videoInput.device.localizedName ?: @"No Camera";
        NSString *micName = audioOutput ? audioInput.device.localizedName : @"No Microphone";
        NSString *compactCameraName = [cameraName stringByReplacingOccurrencesOfString:@" Camera" withString:@""];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.previewConfigurationGeneration) return;
            self.previewReady = videoOutput && session.isRunning;
            [self refreshBackgroundUI];
            [self updateSessionLabel:[NSString stringWithFormat:@"%@ • %@ • %@ • %@",
                                      compactCameraName.length > 0 ? compactCameraName : cameraName,
                                      micName, resolution, frameRateTitle]];
            if (!keepStatus) {
                [self updateStatus:!self.previewReady ? @"LiveCam could not start the selected camera."
                    : audioOutput ? @"What you see is what gets recorded."
                                  : @"Video only. No microphone selected."];
            }
            [self persistDefaults];
        });
    });
}

- (void)stopPreviewSession {
    ++self.previewConfigurationGeneration;
    self.previewReady = NO;
    dispatch_async(self.sessionQueue, ^{
        if (self.session.isRunning) {
            [self.session stopRunning];
        }
        self.videoOutput = nil;
        self.audioOutput = nil;
        self.audioInput = nil;
        self.session = nil;
        [self resetPreviewFrame];
        dispatch_sync(self.audioQueue, ^{
            self.smoothedAudioLevel = 0.0;
            dispatch_async(dispatch_get_main_queue(), ^{ [self.audioMeter reset]; });
        });
    });
}

- (void)deviceSelectionChanged:(id)sender {
    if (sender == self.cameraPopup) {
        [self refreshResolutionOptionsPreservingSelection:nil frameRate:nil];
    }
    [self persistDefaults];
    [self refreshBackgroundUI];
    [self reconfigurePreviewSessionKeepingStatus:NO];
}

- (void)configurationChanged:(id)sender {
    if (sender == self.resolutionPopup) {
        [self refreshFrameRateOptionsPreservingSelection:nil];
    }
    [self refreshDestinationUI];
    [self refreshPresetButtons];
    [self refreshBackgroundUI];
    [self refreshNameHint];
    [self persistDefaults];
    if (sender == self.resolutionPopup || sender == self.frameRatePopup) {
        [self reconfigurePreviewSessionKeepingStatus:NO];
    }
}

@end
