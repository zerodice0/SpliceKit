//
//  SpliceKitLiveCamCaptureDevices.m
//  Discovers LiveCam capture devices, requests permissions, and populates format choices.
//

#import "SpliceKitLiveCamInternal.h"

static NSString * const kLiveCamNoMicrophoneIdentifier = @"__splicekit_livecam_no_microphone__";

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

@implementation SpliceKitLiveCamPanel (CaptureDevices)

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
        if (!self.isVisible) return;
        if (self.recordingActive || self.finalizingRecording) {
            self.previewReconfigurePending = YES;
            return;
        }
        [self reloadDevices];
        [self reconfigurePreviewSessionKeepingStatus:NO];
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

        [self reconfigurePreviewSessionKeepingStatus:NO];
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

@end
