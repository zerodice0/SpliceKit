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

    NSError *error = nil;
    if (![device lockForConfiguration:&error]) {
        SpliceKit_log(@"[LiveCamCapture] Could not lock %@ for configuration: %@",
                      device.localizedName, error.localizedDescription);
        return;
    }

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

    if (bestFormat) {
        device.activeFormat = bestFormat;
        if (fps > 0.0) {
            CMTime frameDuration = CMTimeMake(1000, (int32_t)lrint(fps * 1000.0));
            device.activeVideoMinFrameDuration = frameDuration;
            device.activeVideoMaxFrameDuration = frameDuration;
        }
        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(bestFormat.formatDescription);
        SpliceKit_log(@"[LiveCamCapture] %@ active format %dx%d @ %.0f fps",
                      device.localizedName ?: @"Camera",
                      dimensions.width,
                      dimensions.height,
                      fps);
    } else {
        SpliceKit_log(@"[LiveCamCapture] No exact format match for %@ %.0fx%.0f @ %.0f fps",
                      device.localizedName ?: @"Camera",
                      resolution.width,
                      resolution.height,
                      fps);
    }

    [device unlockForConfiguration];
}

- (void)reconfigurePreviewSession {
    if (!self.cameraAuthorized) return;

    AVCaptureDevice *videoDevice = [self selectedVideoDevice];
    AVCaptureDevice *audioDevice = self.microphoneAuthorized ? [self selectedAudioDevice] : nil;
    CGSize targetResolution = SpliceKitLiveCamResolutionForKey(SpliceKitLiveCamString(self.resolutionPopup.selectedItem.representedObject));
    double frameRate = [self.frameRatePopup.selectedItem.representedObject doubleValue] ?: 30.0;

    [self updateSessionLabel:@"Configuring capture…"];
    [self updateStatus:@"Opening camera preview…"];

    dispatch_async(self.sessionQueue, ^{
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
            self.videoInput = videoInput;
        }

        if (videoDevice) {
            [self configureVideoDevice:videoDevice resolution:targetResolution frameRate:frameRate];
        }

        AVCaptureDeviceInput *audioInput = nil;
        if (audioDevice) {
            NSError *audioError = nil;
            audioInput = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice error:&audioError];
            if (audioInput && [session canAddInput:audioInput]) {
                [session addInput:audioInput];
                self.audioInput = audioInput;
            } else if (audioError) {
                SpliceKit_log(@"[LiveCamCapture] Audio input error: %@", audioError.localizedDescription);
            }
        } else {
            self.audioInput = nil;
        }

        AVCaptureVideoDataOutput *videoOutput = [[AVCaptureVideoDataOutput alloc] init];
        videoOutput.alwaysDiscardsLateVideoFrames = YES;
        videoOutput.videoSettings = @{
            (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (NSString *)kCVPixelBufferWidthKey: @((NSInteger)lrint(targetResolution.width)),
            (NSString *)kCVPixelBufferHeightKey: @((NSInteger)lrint(targetResolution.height)),
        };
        [videoOutput setSampleBufferDelegate:self queue:self.videoQueue];
        if ([session canAddOutput:videoOutput]) {
            [session addOutput:videoOutput];
            self.videoOutput = videoOutput;
        }

        AVCaptureAudioDataOutput *audioOutput = [[AVCaptureAudioDataOutput alloc] init];
        // Preserve the hardware's native rate and channel layout. In
        // particular, the MVX2U is a 48 kHz mono source; forcing a stereo
        // capture format here adds an unnecessary real-time conversion before
        // the writer has even seen the source format.
        audioOutput.audioSettings = nil;
        [audioOutput setSampleBufferDelegate:self queue:self.audioQueue];
        if (audioDevice && [session canAddOutput:audioOutput]) {
            [session addOutput:audioOutput];
            self.audioOutput = audioOutput;
        } else {
            self.audioOutput = nil;
        }

        AVCaptureConnection *videoConnection = [videoOutput connectionWithMediaType:AVMediaTypeVideo];
        if (videoConnection.isVideoMirroringSupported) {
            videoConnection.automaticallyAdjustsVideoMirroring = NO;
            videoConnection.videoMirrored = NO;
        }

        self.session = session;
        dispatch_sync(self.videoQueue, ^{
            self.latestPreviewImage = nil;
            [self.segmentationEngine reset];
            [self.renderer resetMaskHistory];
        });

        if (self.isVisible) {
            [session startRunning];
        }

        NSString *cameraName = videoDevice.localizedName ?: @"No Camera";
        NSString *micName = audioDevice.localizedName ?: @"No Microphone";
        NSString *statusCopy = audioDevice
            ? @"What you see is what gets recorded."
            : @"Video only. No microphone selected.";
        NSString *compactCameraName = [cameraName stringByReplacingOccurrencesOfString:@" Camera" withString:@""];
        NSString *compactResolution = SpliceKitLiveCamString(self.resolutionPopup.selectedItem.representedObject);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshBackgroundUI];
            [self updateSessionLabel:[NSString stringWithFormat:@"%@ • %@ • %@ • %@",
                                      compactCameraName.length > 0 ? compactCameraName : cameraName,
                                      micName,
                                      compactResolution.length > 0 ? compactResolution : (self.resolutionPopup.titleOfSelectedItem ?: @""),
                                      self.frameRatePopup.titleOfSelectedItem ?: @""]];
            [self updateStatus:statusCopy];
            [self updateControlsForState];
            [self persistDefaults];
        });
    });
}

- (void)stopPreviewSession {
    dispatch_async(self.sessionQueue, ^{
        if (self.session.isRunning) {
            [self.session stopRunning];
        }
        dispatch_sync(self.videoQueue, ^{
            self.latestPreviewImage = nil;
            [self.segmentationEngine reset];
            [self.renderer resetMaskHistory];
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            self.smoothedAudioLevel = 0.0;
            [self.audioMeter reset];
        });
    });
}

- (void)deviceSelectionChanged:(id)sender {
    if (sender == self.cameraPopup) {
        [self refreshResolutionOptionsPreservingSelection:nil frameRate:nil];
    }
    [self persistDefaults];
    [self refreshBackgroundUI];
    if (self.isVisible && !self.recordingActive && !self.finalizingRecording) {
        [self reconfigurePreviewSession];
    }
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
        if (self.isVisible && !self.recordingActive && !self.finalizingRecording) {
            [self reconfigurePreviewSession];
        }
    }
}

@end
