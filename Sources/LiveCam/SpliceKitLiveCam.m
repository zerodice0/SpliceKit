//
//  SpliceKitLiveCam.m
//  Owns the LiveCam panel lifecycle, capture and preview delegate callbacks, and RPC entry points.
//

#import "SpliceKitLiveCamInternal.h"

NSString * const SpliceKitLiveCamVisibilityDidChangeNotification =
    @"SpliceKitLiveCamVisibilityDidChangeNotification";

// Resident memory footprint of the current process in MB. Used by perf logging
// to surface mask-chain accumulation (which isn't heap-allocated itself but
// keeps CIContext intermediates + Metal textures resident).
static double SpliceKitLiveCamResidentMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    if (kr != KERN_SUCCESS) return -1.0;
    return (double)info.phys_footprint / (1024.0 * 1024.0);
}

@implementation SpliceKitLiveCamPanel

+ (instancetype)sharedPanel {
    static SpliceKitLiveCamPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;

    _renderer = [[SpliceKitLiveCamRenderer alloc] init];
    _segmentationEngine = [[SpliceKitLiveCamSegmentationEngine alloc] init];
    _adjustments = [[SpliceKitLiveCamAdjustmentState alloc] init];
    _sessionQueue = dispatch_queue_create("com.splicekit.livecam.session", DISPATCH_QUEUE_SERIAL);
    _videoQueue = dispatch_queue_create("com.splicekit.livecam.video", DISPATCH_QUEUE_SERIAL);
    // USB audio callbacks have hard real-time-ish deadlines. Keep them ahead of
    // the much heavier Core Image / 4K encode work so memory pressure or a busy
    // video frame cannot starve the microphone callback and turn an otherwise
    // valid Shure buffer into an audible discontinuity.
    dispatch_queue_attr_t audioQueueAttributes =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                 QOS_CLASS_USER_INTERACTIVE,
                                                 0);
    _audioQueue = dispatch_queue_create("com.splicekit.livecam.audio", audioQueueAttributes);
    _expectedNextAudioPTS = kCMTimeInvalid;
    _audioWriterStartTime = kCMTimeInvalid;
    _presets = @[
        [SpliceKitLiveCamPreset presetWithIdentifier:@"clean" name:@"Clean" category:@"Clean" summary:@"Natural camera image with no stylized treatment." premium:NO],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"faceCamPunch" name:@"Face-Cam Punch" category:@"Clean" summary:@"Tightens the framing for quick commentary pickups." premium:NO],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"vhs" name:@"VHS" category:@"Retro" summary:@"Soft tape blur, color drift, and low-fi scanlines." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"crt" name:@"CRT" category:@"Retro" summary:@"Curved glass, scanlines, bloom, and phosphor contrast." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"oldCamcorder" name:@"Old Camcorder" category:@"Retro" summary:@"Timestamped tape-era color and handheld camcorder texture." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"securityCam" name:@"Security Cam" category:@"Retro" summary:@"Green monochrome surveillance look with timestamp overlay." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"webcamFry" name:@"Webcam Fry" category:@"Glitch" summary:@"Harsh sharpening, ugly compression, and clipped digital contrast." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"rgbSplit" name:@"RGB Split" category:@"Glitch" summary:@"Chromatic channel drift for streamer-style aberration." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"glitchJitter" name:@"Glitch Jitter" category:@"Glitch" summary:@"Unstable signal jitter with blocky horizontal disruption." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"badVideoCall" name:@"Bad Video Call" category:@"Glitch" summary:@"Blocky low-bitrate video-call ugliness with digital instability." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"thermalFalseColor" name:@"Thermal False Color" category:@"Stylized" summary:@"Maps luminance into a bold hot-cold thermal palette." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"comicPoster" name:@"Comic / Poster" category:@"Stylized" summary:@"Bold contour edges and reduced posterized color." premium:NO],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"dreamGlow" name:@"Dream Glow" category:@"Stylized" summary:@"Bloom-heavy soft halation with a tinted haze." premium:NO],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"neonStream" name:@"Neon Stream" category:@"Stylized" summary:@"Punchy saturation, edge glow, and high-energy chroma." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"liquidWarp" name:@"Liquid Warp" category:@"Distortion" summary:@"Organic moving distortion that bends the live frame." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"slitScanTrail" name:@"Slit-Scan Trail" category:@"Distortion" summary:@"Temporal smearing for motion-trail time distortion." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"fisheyeBulge" name:@"Fisheye / Bulge" category:@"Distortion" summary:@"Comedic bulge-lens warp with rounded vignette." premium:YES],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"mirrorSplit" name:@"Mirror Split" category:@"Distortion" summary:@"Mirrors and duplicates the frame for performance-style symmetry." premium:NO],
        [SpliceKitLiveCamPreset presetWithIdentifier:@"kaleidoscope" name:@"Kaleidoscope" category:@"Distortion" summary:@"Rotational symmetry that turns motion into geometric pattern." premium:NO],
    ];
    _presetCategories = @[@"Clean", @"Retro", @"Glitch", @"Stylized", @"Distortion"];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(deviceAvailabilityChanged:)
                                                 name:AVCaptureDeviceWasConnectedNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(deviceAvailabilityChanged:)
                                                 name:AVCaptureDeviceWasDisconnectedNotification
                                               object:nil];

    [self loadDefaults];
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (BOOL)isVisible {
    return self.panel && self.panel.isVisible;
}

- (NSDictionary *)statusSnapshot {
    NSString *presetName = @"Clean";
    for (SpliceKitLiveCamPreset *preset in self.presets) {
        if ([preset.identifier isEqualToString:[self selectedPresetIdentifier]]) {
            presetName = preset.name;
            break;
        }
    }
    return @{
        @"visible": @(self.isVisible),
        @"recording": @(self.recordingActive),
        @"finalizing": @(self.finalizingRecording),
        @"panelFrame": self.panel ? NSStringFromRect(self.panel.frame) : @"",
        @"contentSize": self.panel ? NSStringFromSize(self.panel.contentView.bounds.size) : @"",
        @"layoutBackgroundSize": self.panel ? NSStringFromSize(self.panel.contentView.subviews.firstObject.bounds.size) : @"",
        @"layoutContentHostSize": self.mainColumn ? NSStringFromSize(self.mainColumn.superview.bounds.size) : @"",
        @"layoutMainColumnSize": self.mainColumn ? NSStringFromSize(self.mainColumn.bounds.size) : @"",
        @"preset": presetName,
        @"lookCategory": [self selectedPreset].category ?: @"",
        @"destination": @([self selectedDestination]),
        @"timelinePlacement": @([self selectedTimelinePlacement]),
        @"clipName": self.clipNameField.stringValue ?: @"",
        @"eventName": self.eventNameField.stringValue ?: @"",
        @"camera": self.cameraPopup.selectedItem.title ?: @"",
        @"microphone": self.microphonePopup.selectedItem.title ?: @"",
        @"resolution": self.resolutionPopup.selectedItem.title ?: @"",
        @"frameRate": self.frameRatePopup.selectedItem.title ?: @"",
        @"quality": self.qualityPopup.selectedItem.title ?: @"",
        @"backgroundMode": @([self selectedBackgroundMode]),
        @"backgroundModeName": [self selectedBackgroundModeName] ?: @"None",
        @"timestampOverlay": @(SpliceKitLiveCamPresetSupportsTimestampOverlay([self selectedPresetIdentifier]) &&
                              [self selectedTimestampOverlayEnabled]),
        @"systemBlurSupported": @(self.systemBlurSupported),
        @"systemBlurActive": @(self.systemBlurActive),
        @"centerStageActive": @(self.centerStageActive),
        @"outputPath": self.finalRecordingURL.path ?: @"",
        @"droppedVideoFrames": @(self.droppedVideoFrames),
        @"droppedAudioFrames": @(self.droppedAudioFrames),
        @"sourceAudioDiscontinuities": @(self.sourceAudioDiscontinuities),
        @"sourceAudioGapFrames": @(self.sourceAudioGapFrames),
        @"audioSampleRate": @(self.capturedAudioSampleRate),
        @"audioChannels": @(self.capturedAudioChannels),
        @"audioLevelDB": @(self.audioMeter.rmsDB),
        @"audioPeakDB": @(self.audioMeter.peakDB),
        @"audioMeterBuffersReceived": @(self.audioMeterBuffersReceived),
        @"audioMeterDecodedSamples": @(self.audioMeterDecodedSamples),
        @"audioMeterLastError": @(self.audioMeterLastError),
    };
}

- (void)postVisibilityChange {
    [[NSNotificationCenter defaultCenter] postNotificationName:SpliceKitLiveCamVisibilityDidChangeNotification
                                                        object:self
                                                      userInfo:@{@"visible": @(self.isVisible)}];
}

- (void)showPanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self showPanel]; });
        return;
    }

    [self setupPanelIfNeeded];
    self.advancedVisible = NO;
    [self refreshAdvancedUI];
    [self refreshNameHint];
    NSRect desiredFrame = [self preferredLiveCamFrame];
    [self.panel setFrame:desiredFrame display:NO];
    [self.panel makeKeyAndOrderFront:nil];
    [self postVisibilityChange];
    if (self.recordingActive || self.finalizingRecording) {
        if (!self.previewReady) self.previewReconfigurePending = YES;
        return;
    }
    [self reloadDevices];
    [self refreshBackgroundUI];
    [self requestPermissionsAndStartPreviewIfPossible];
}

- (NSRect)preferredLiveCamFrame {
    NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
    return NSMakeRect(NSMidX(screenFrame) - 390.0,
                      NSMidY(screenFrame) - 410.0,
                      780.0,
                      820.0);
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self hidePanel]; });
        return;
    }
    [self.panel orderOut:nil];
    [self postVisibilityChange];
    [self stopClicked:nil];
    [self stopPreviewSession];
}

- (void)controlTextDidChange:(NSNotification *)obj {
    [self refreshNameHint];
    [self persistDefaults];
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    @autoreleasepool {
    if (output == self.videoOutput) {
        CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (!imageBuffer) return;

        uint64_t frameStartTicks = mach_absolute_time();

        CIImage *source = [CIImage imageWithCVPixelBuffer:imageBuffer];
        if (!source) return;

        SpliceKitLiveCamCaptureSettings *settings;
        @synchronized (self) {
            settings = self.captureSettings;
        }
        if (!settings) return;

        if (settings.maskRevision != self.appliedMaskRevision) {
            self.segmentationEngine.quality = settings.segmentationQuality;
            [self.segmentationEngine reset];
            [self.renderer resetMaskHistory];
            self.appliedMaskRevision = settings.maskRevision;
        }

        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        NSTimeInterval seconds = CMTimeGetSeconds(pts);
        CIImage *maskImage = nil;
        SpliceKitLiveCamMaskParams *maskParams = nil;
        if (settings.backgroundMode == SpliceKitLiveCamBackgroundModeGreenScreen && self.segmentationEngine.supported) {
            maskImage = [self.segmentationEngine maskImageForSampleBuffer:sampleBuffer];
            if (maskImage) {
                maskParams = [[SpliceKitLiveCamMaskParams alloc] init];
                maskParams.edgeSoftness = settings.edgeSoftness;
                maskParams.refinement = settings.refinement;
                maskParams.choke = settings.choke;
                maskParams.spill = settings.spill;
                maskParams.wrap = settings.wrap;
                maskParams.temporalSmoothing = 0.45;
                maskParams.transparentBackground = settings.transparentBackground;
                maskParams.sourceGeneration = self.segmentationEngine.maskGeneration;
            }
        }

        CIImage *rendered = [self.renderer renderedImageFromImage:source
                                                           preset:settings.preset
                                                             time:seconds
                                                      adjustments:settings.adjustments
                                                         maskImage:maskImage
                                                       maskParams:maskParams
                                                   backgroundColor:settings.backgroundColor
                                                         mirrored:settings.mirrored
                                                 timestampOverlay:settings.timestampOverlay
                                                        recording:self.recordingActive
                                                       canvasSize:source.extent.size];
        // Preview composites alpha over a checkerboard so the user can see the cut.
        // The recording path keeps the untouched alpha-bearing frame.
        CIImage *previewImage = settings.transparentBackground
            ? [self.renderer imageByCompositingOverPreviewCheckerboard:rendered]
            : rendered;
        BOOL needsDraw;
        @synchronized (self) {
            self.latestPreviewImage = previewImage;
            needsDraw = !self.previewDrawPending;
            self.previewDrawPending = YES;
        }
        if (needsDraw) {
            dispatch_async(dispatch_get_main_queue(), ^{
                @synchronized (self) {
                    self.previewDrawPending = NO;
                }
                [self.previewView draw];
            });
        }

        if (self.recordingActive) {
            [self appendVideoFrame:rendered atTime:pts];
        }

        // Perf instrumentation: accumulate per-frame render time and log a
        // summary every ~2 seconds with the number of masks materialized into
        // bounded history buffers and process RSS. CIImage.description is not
        // a reliable graph-depth metric on current Core Image releases.
        static mach_timebase_info_data_t timebase = {0, 0};
        if (timebase.denom == 0) mach_timebase_info(&timebase);
        double frameMs = ((mach_absolute_time() - frameStartTicks) * timebase.numer / (double)timebase.denom) / 1.0e6;
        self.perfFrameCount += 1;
        self.perfFrameMsSum += frameMs;
        if (frameMs > self.perfFrameMsMax) self.perfFrameMsMax = frameMs;
        NSTimeInterval now = CACurrentMediaTime();
        if (self.perfLastLogTime == 0) self.perfLastLogTime = now;
        if (now - self.perfLastLogTime >= 2.0 && self.perfFrameCount > 0) {
            double avgMs = self.perfFrameMsSum / self.perfFrameCount;
            double rssMB = SpliceKitLiveCamResidentMB();
            SpliceKit_log(@"[LiveCamPerf] frames=%lu avg=%.1fms max=%.1fms materializedMasks=%lu rss=%.1fMB input=%.0fx%.0f bg=%ld refinement=%.2f choke=%.2f edge=%.2f spill=%.2f wrap=%.2f",
                          (unsigned long)self.perfFrameCount,
                          avgMs,
                          self.perfFrameMsMax,
                          (unsigned long)self.renderer.maskHistoryFrames,
                          rssMB,
                          CGRectGetWidth(source.extent),
                          CGRectGetHeight(source.extent),
                          (long)settings.backgroundMode,
                          settings.refinement, settings.choke, settings.edgeSoftness,
                          settings.spill, settings.wrap);
            self.perfFrameCount = 0;
            self.perfFrameMsSum = 0;
            self.perfFrameMsMax = 0;
            self.perfLastLogTime = now;
        }
    } else if (output == self.audioOutput) {
        [self trackAudioFormatAndContinuityFromSampleBuffer:sampleBuffer];
        [self handleAudioMeterFromSampleBuffer:sampleBuffer];
        if (self.recordingActive) {
            BOOL muted;
            @synchronized (self) {
                muted = self.captureSettings.muted;
            }
            if (!muted) [self appendAudioSampleBuffer:sampleBuffer];
        }
    }
    }
}

- (void)drawInMTKView:(MTKView *)view {
    CIImage *image = nil;
    @synchronized (self) {
        image = self.latestPreviewImage;
    }
    if (!image) return;

    CGSize drawableSize = view.drawableSize;
    if (drawableSize.width <= 0 || drawableSize.height <= 0) return;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!drawable) return;

    CIImage *fitted = [self.renderer imageFittedForCanvas:image
                                               canvasSize:drawableSize
                                                     fill:NO];

    id<MTLCommandBuffer> commandBuffer = [self.renderer.commandQueue commandBuffer];
    if (!commandBuffer) return;

    [self.renderer.ciContext render:fitted
                       toMTLTexture:drawable.texture
                      commandBuffer:commandBuffer
                             bounds:CGRectMake(0, 0, drawableSize.width, drawableSize.height)
                         colorSpace:self.renderer.colorSpace];
    [commandBuffer presentDrawable:drawable];
    [commandBuffer commit];
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
}

- (void)windowWillClose:(NSNotification *)notification {
    [self hidePanel];
}

@end

NSDictionary *SpliceKit_handleLiveCamShow(NSDictionary *params) {
    __block NSDictionary *status = nil;
    SpliceKit_executeOnMainThread(^{
        [[SpliceKitLiveCamPanel sharedPanel] showPanel];
        status = [[SpliceKitLiveCamPanel sharedPanel] statusSnapshot];
    });
    return status ?: @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleLiveCamHide(NSDictionary *params) {
    __block NSDictionary *status = nil;
    SpliceKit_executeOnMainThread(^{
        [[SpliceKitLiveCamPanel sharedPanel] hidePanel];
        status = [[SpliceKitLiveCamPanel sharedPanel] statusSnapshot];
    });
    return status ?: @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleLiveCamStatus(NSDictionary *params) {
    __block NSDictionary *status = nil;
    SpliceKit_executeOnMainThread(^{
        status = [[SpliceKitLiveCamPanel sharedPanel] statusSnapshot];
    });
    return status ?: @{@"visible": @NO, @"recording": @NO};
}
