//
//  SpliceKitLiveCamCapture.m
//  Discovers cameras and microphones, configures formats and permissions, and manages the preview capture session.
//

#import "SpliceKitLiveCamInternal.h"

static NSString * const kLiveCamNoMicrophoneIdentifier = @"__splicekit_livecam_no_microphone__";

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

static NSString *SpliceKitLiveCamResolutionKeyForDimensions(CGFloat width, CGFloat height) {
    if (width <= 0.0 || height <= 0.0) return @"";
    return [NSString stringWithFormat:@"%ldx%ld", (long)lrint(width), (long)lrint(height)];
}

static NSString *SpliceKitLiveCamResolutionTitleForKey(NSString *key) {
    CGSize size = SpliceKitLiveCamResolutionForKey(key);
    if (fabs(size.width - 3840.0) < 1.0 && fabs(size.height - 2160.0) < 1.0) {
        return @"3840x2160 (4K)";
    }
    if (fabs(size.width - 2560.0) < 1.0 && fabs(size.height - 1440.0) < 1.0) {
        return @"2560x1440 (1440p)";
    }
    if (fabs(size.width - 1920.0) < 1.0 && fabs(size.height - 1080.0) < 1.0) {
        return @"1920x1080 (1080p)";
    }
    if (fabs(size.width - 1280.0) < 1.0 && fabs(size.height - 720.0) < 1.0) {
        return @"1280x720 (720p)";
    }
    return [NSString stringWithFormat:@"%ldx%ld", (long)lrint(size.width), (long)lrint(size.height)];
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

- (void)reloadDevices {
    NSString *currentResolution = SpliceKitLiveCamString(self.resolutionPopup.selectedItem.representedObject);
    NSNumber *currentFPS = self.frameRatePopup.selectedItem.representedObject;

    AVCaptureDeviceDiscoverySession *videoSession =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[
            AVCaptureDeviceTypeBuiltInWideAngleCamera,
            AVCaptureDeviceTypeExternal,
        ]
                                                               mediaType:AVMediaTypeVideo
                                                                position:AVCaptureDevicePositionUnspecified];
    AVCaptureDeviceDiscoverySession *audioSession =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[
            AVCaptureDeviceTypeMicrophone,
            AVCaptureDeviceTypeExternal,
        ]
                                                               mediaType:AVMediaTypeAudio
                                                                position:AVCaptureDevicePositionUnspecified];
    self.videoDevices = videoSession.devices ?: @[];
    self.audioDevices = audioSession.devices ?: @[];

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *savedVideo = [defaults stringForKey:kLiveCamVideoDeviceKey];
    id savedAudioObject = [defaults objectForKey:kLiveCamAudioDeviceKey];
    NSString *savedAudio = [savedAudioObject isKindOfClass:[NSString class]] ? (NSString *)savedAudioObject : nil;
    NSString *defaultAudioID = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio].uniqueID ?: @"";

    [self.cameraPopup removeAllItems];
    NSInteger preferredVideoIndex = -1;
    for (AVCaptureDevice *device in self.videoDevices) {
        [self.cameraPopup addItemWithTitle:device.localizedName ?: @"Camera"];
        self.cameraPopup.lastItem.representedObject = device.uniqueID ?: @"";
        if (savedVideo.length > 0 && [device.uniqueID isEqualToString:savedVideo]) {
            preferredVideoIndex = self.cameraPopup.numberOfItems - 1;
        }
    }
    if (self.cameraPopup.numberOfItems > 0) {
        [self.cameraPopup selectItemAtIndex:(preferredVideoIndex >= 0 ? preferredVideoIndex : 0)];
    }

    [self.microphonePopup removeAllItems];
    NSInteger preferredAudioIndex = -1;
    NSInteger noMicIndex = -1;
    for (AVCaptureDevice *device in self.audioDevices) {
        [self.microphonePopup addItemWithTitle:device.localizedName ?: @"Microphone"];
        self.microphonePopup.lastItem.representedObject = device.uniqueID ?: @"";
        if ([savedAudio isEqualToString:kLiveCamNoMicrophoneIdentifier]) {
            continue;
        }
        if (savedAudio.length > 0 && [device.uniqueID isEqualToString:savedAudio]) {
            preferredAudioIndex = self.microphonePopup.numberOfItems - 1;
        } else if (preferredAudioIndex < 0 && defaultAudioID.length > 0 &&
                   [device.uniqueID isEqualToString:defaultAudioID]) {
            preferredAudioIndex = self.microphonePopup.numberOfItems - 1;
        }
    }
    [self.microphonePopup addItemWithTitle:@"No Microphone"];
    self.microphonePopup.lastItem.representedObject = kLiveCamNoMicrophoneIdentifier;
    noMicIndex = self.microphonePopup.numberOfItems - 1;

    if ([savedAudio isEqualToString:kLiveCamNoMicrophoneIdentifier]) {
        preferredAudioIndex = noMicIndex;
    } else if (preferredAudioIndex < 0) {
        preferredAudioIndex = (self.audioDevices.count > 0) ? 0 : noMicIndex;
    }
    [self.microphonePopup selectItemAtIndex:preferredAudioIndex];

    [self refreshResolutionOptionsPreservingSelection:currentResolution frameRate:currentFPS];
    [self persistDefaults];
}

- (void)deviceAvailabilityChanged:(NSNotification *)note {
    SpliceKit_log(@"[LiveCamCapture] Device availability changed: %@", note.name);
    dispatch_async(dispatch_get_main_queue(), ^{
        [self reloadDevices];
        if (self.isVisible && !self.finalizingRecording) {
            [self reconfigurePreviewSession];
        }
    });
}

- (void)requestPermissionsAndStartPreviewIfPossible {
    AVAuthorizationStatus videoStatus = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    AVAuthorizationStatus audioStatus = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];

    dispatch_group_t group = dispatch_group_create();
    __block BOOL videoGranted = (videoStatus == AVAuthorizationStatusAuthorized);
    __block BOOL audioGranted = (audioStatus == AVAuthorizationStatusAuthorized);

    if (videoStatus == AVAuthorizationStatusNotDetermined) {
        dispatch_group_enter(group);
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            videoGranted = granted;
            dispatch_group_leave(group);
        }];
    }
    if (audioStatus == AVAuthorizationStatusNotDetermined) {
        dispatch_group_enter(group);
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            audioGranted = granted;
            dispatch_group_leave(group);
        }];
    }

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        self.cameraAuthorized = videoGranted || videoStatus == AVAuthorizationStatusAuthorized;
        self.microphoneAuthorized = audioGranted || audioStatus == AVAuthorizationStatusAuthorized;
        if (!self.cameraAuthorized) {
            AVAuthorizationStatus currentVideoStatus = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            BOOL needsSystemSettings = (currentVideoStatus == AVAuthorizationStatusDenied ||
                                         currentVideoStatus == AVAuthorizationStatusRestricted);
            self.permissionButton.title = needsSystemSettings ? @"Open System Settings…" : @"Allow Camera…";
            self.permissionButton.hidden = NO;
            NSString *detail = needsSystemSettings
                ? @"Camera permission is off. Click Open System Settings… to turn on camera access for Final Cut Pro."
                : @"Camera permission is required for LiveCam. Click Allow Camera… to grant access.";
            [self updateStatus:detail];
            [self updateSessionLabel:@"Camera permission denied"];
            [self updateControlsForState];
            return;
        }
        self.permissionButton.hidden = YES;

        if (!self.microphoneAuthorized) {
            [self updateStatus:@"Microphone access is off, so LiveCam will preview video only until microphone permission is granted."];
        }

        [self reconfigurePreviewSession];
    });
}

- (void)permissionButtonClicked:(id)sender {
    AVAuthorizationStatus videoStatus = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (videoStatus == AVAuthorizationStatusNotDetermined) {
        [self requestPermissionsAndStartPreviewIfPossible];
        return;
    }
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (AVCaptureDevice *)selectedVideoDevice {
    NSString *identifier = SpliceKitLiveCamString(self.cameraPopup.selectedItem.representedObject);
    for (AVCaptureDevice *device in self.videoDevices) {
        if ([device.uniqueID isEqualToString:identifier]) return device;
    }
    return self.videoDevices.firstObject;
}

- (AVCaptureDevice *)selectedAudioDevice {
    NSString *identifier = SpliceKitLiveCamString(self.microphonePopup.selectedItem.representedObject);
    if (identifier.length == 0 || [identifier isEqualToString:kLiveCamNoMicrophoneIdentifier]) return nil;
    for (AVCaptureDevice *device in self.audioDevices) {
        if ([device.uniqueID isEqualToString:identifier]) return device;
    }
    return nil;
}

- (NSArray<NSNumber *> *)frameRatesForFormat:(AVCaptureDeviceFormat *)format {
    NSMutableOrderedSet<NSNumber *> *rates = [NSMutableOrderedSet orderedSet];
    NSArray<NSNumber *> *preferredRates = @[@24, @25, @30, @50, @60];

    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
        double minRate = range.minFrameRate;
        double maxRate = range.maxFrameRate;

        for (NSNumber *candidate in preferredRates) {
            double fps = candidate.doubleValue;
            if (fps + 0.001 >= minRate && fps - 0.001 <= maxRate) {
                [rates addObject:@((NSInteger)lrint(fps))];
            }
        }

        NSInteger roundedMax = (NSInteger)lrint(maxRate);
        if (roundedMax > 0 && roundedMax <= 120 &&
            roundedMax + 0.001 >= minRate && roundedMax - 0.001 <= maxRate) {
            [rates addObject:@(roundedMax)];
        }
    }

    NSArray<NSNumber *> *sorted = [[rates array] sortedArrayUsingComparator:^NSComparisonResult(NSNumber *lhs, NSNumber *rhs) {
        return [lhs compare:rhs];
    }];
    return sorted.count > 0 ? sorted : @[@30];
}

- (void)refreshFrameRateOptionsPreservingSelection:(NSNumber *)preferredFPS {
    NSString *selectedResolutionKey = SpliceKitLiveCamString(self.resolutionPopup.selectedItem.representedObject);
    NSArray<NSNumber *> *availableRates = self.availableFrameRatesByResolution[selectedResolutionKey];
    if (availableRates.count == 0) {
        availableRates = @[@24, @30, @60];
    }

    NSNumber *fallbackPreferredFPS = preferredFPS ?: self.frameRatePopup.selectedItem.representedObject;
    [self.frameRatePopup removeAllItems];
    for (NSNumber *fps in availableRates) {
        [self.frameRatePopup addItemWithTitle:[NSString stringWithFormat:@"%@ fps", fps]];
        self.frameRatePopup.lastItem.representedObject = fps;
    }

    NSInteger preferredIndex = [self.frameRatePopup indexOfItemWithRepresentedObject:fallbackPreferredFPS];
    if (preferredIndex < 0) {
        preferredIndex = [self.frameRatePopup indexOfItemWithRepresentedObject:@30];
    }
    [self.frameRatePopup selectItemAtIndex:(preferredIndex >= 0 ? preferredIndex : 0)];
}

- (void)refreshResolutionOptionsPreservingSelection:(NSString *)preferredResolution
                                          frameRate:(NSNumber *)preferredFPS {
    AVCaptureDevice *device = [self selectedVideoDevice];
    NSMutableDictionary<NSString *, NSMutableOrderedSet<NSNumber *> *> *mutableRates = [NSMutableDictionary dictionary];

    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        if (dimensions.width <= 0 || dimensions.height <= 0) continue;

        NSString *resolutionKey = SpliceKitLiveCamResolutionKeyForDimensions(dimensions.width, dimensions.height);
        if (resolutionKey.length == 0) continue;

        NSMutableOrderedSet<NSNumber *> *bucket = mutableRates[resolutionKey];
        if (!bucket) {
            bucket = [NSMutableOrderedSet orderedSet];
            mutableRates[resolutionKey] = bucket;
        }
        for (NSNumber *fps in [self frameRatesForFormat:format]) {
            [bucket addObject:fps];
        }
    }

    if (mutableRates.count == 0) {
        mutableRates[@"1280x720"] = [NSMutableOrderedSet orderedSetWithArray:@[@24, @30, @60]];
    }

    NSArray<NSString *> *sortedResolutionKeys = [[mutableRates allKeys] sortedArrayUsingComparator:^NSComparisonResult(NSString *lhs, NSString *rhs) {
        CGSize lhsSize = SpliceKitLiveCamResolutionForKey(lhs);
        CGSize rhsSize = SpliceKitLiveCamResolutionForKey(rhs);
        double lhsArea = lhsSize.width * lhsSize.height;
        double rhsArea = rhsSize.width * rhsSize.height;
        if (lhsArea > rhsArea) return NSOrderedAscending;
        if (lhsArea < rhsArea) return NSOrderedDescending;
        if (lhsSize.width > rhsSize.width) return NSOrderedAscending;
        if (lhsSize.width < rhsSize.width) return NSOrderedDescending;
        return [lhs compare:rhs];
    }];

    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *finalRates = [NSMutableDictionary dictionary];
    for (NSString *resolutionKey in sortedResolutionKeys) {
        NSArray<NSNumber *> *sortedRates = [[mutableRates[resolutionKey] array] sortedArrayUsingComparator:^NSComparisonResult(NSNumber *lhs, NSNumber *rhs) {
            return [lhs compare:rhs];
        }];
        finalRates[resolutionKey] = sortedRates.count > 0 ? sortedRates : @[@30];
    }

    self.availableResolutionKeys = sortedResolutionKeys;
    self.availableFrameRatesByResolution = finalRates;

    NSString *resolvedPreference = preferredResolution.length > 0 ? preferredResolution : [[NSUserDefaults standardUserDefaults] stringForKey:kLiveCamResolutionKey];
    [self.resolutionPopup removeAllItems];
    for (NSString *resolutionKey in self.availableResolutionKeys) {
        [self.resolutionPopup addItemWithTitle:SpliceKitLiveCamResolutionTitleForKey(resolutionKey)];
        self.resolutionPopup.lastItem.representedObject = resolutionKey;
    }

    NSInteger preferredIndex = [self.resolutionPopup indexOfItemWithRepresentedObject:resolvedPreference];
    if (preferredIndex < 0) {
        preferredIndex = [self.resolutionPopup indexOfItemWithRepresentedObject:@"1920x1080"];
    }
    if (preferredIndex < 0) {
        preferredIndex = [self.resolutionPopup indexOfItemWithRepresentedObject:@"1280x720"];
    }
    [self.resolutionPopup selectItemAtIndex:(preferredIndex >= 0 ? preferredIndex : 0)];
    [self refreshFrameRateOptionsPreservingSelection:preferredFPS];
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
