//
//  SpliceKitCommandPaletteDictation.m
//  Requests speech permissions and sends live dictation to the command search field.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (Dictation)

#pragma mark - Voice Dictation
- (void)toggleDictation:(id)sender {
    if (self.dictationActive) {
        [self stopDictation];
    } else {
        [self startDictation];
    }
}

- (void)requestDictationPermissions:(void (^)(BOOL, NSString *))completion {
    [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus status) {
        if (status != SFSpeechRecognizerAuthorizationStatusAuthorized) {
            SpliceKit_executeOnMainThreadAsync(^{
                completion(NO, @"Speech recognition permission is disabled for this Final Cut Pro build.");
            });
            return;
        }

        AVAuthorizationStatus micStatus = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        if (micStatus == AVAuthorizationStatusAuthorized) {
            SpliceKit_executeOnMainThreadAsync(^{ completion(YES, nil); });
            return;
        }
        if (micStatus == AVAuthorizationStatusDenied || micStatus == AVAuthorizationStatusRestricted) {
            SpliceKit_executeOnMainThreadAsync(^{
                completion(NO, @"Microphone permission is disabled for this Final Cut Pro build.");
            });
            return;
        }

        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            SpliceKit_executeOnMainThreadAsync(^{
                completion(granted, granted ? nil : @"Microphone permission is required for palette dictation.");
            });
        }];
    }];
}

- (void)startDictation {
    if (self.dictationActive) return;

    __weak typeof(self) weakSelf = self;
    [self requestDictationPermissions:^(BOOL granted, NSString *message) {
        SpliceKitCommandPalette *palette = weakSelf;
        if (!palette || palette.dictationActive) return;
        if (!granted) {
            palette.aiError = message;
            [palette updateStatusLabel];
            return;
        }

        @try {
            SFSpeechRecognizer *recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale currentLocale]];
            if (!recognizer.isAvailable) {
                palette.aiError = @"Apple speech dictation is unavailable right now.";
                [palette updateStatusLabel];
                return;
            }

            AVAudioEngine *engine = [[AVAudioEngine alloc] init];
            AVAudioInputNode *inputNode = engine.inputNode;
            AVAudioFormat *format = [inputNode outputFormatForBus:0];
            double sampleRate = format.sampleRate;
            if (!isfinite(sampleRate) || sampleRate <= 0 || format.channelCount == 0) {
                palette.aiError = @"No audio input device is available for dictation.";
                [palette updateStatusLabel];
                return;
            }

            SFSpeechAudioBufferRecognitionRequest *request = [[SFSpeechAudioBufferRecognitionRequest alloc] init];
            request.shouldReportPartialResults = YES;
            request.requiresOnDeviceRecognition = YES;
            request.taskHint = SFSpeechRecognitionTaskHintDictation;
            SEL punctuationSel = NSSelectorFromString(@"setAddsPunctuation:");
            if ([request respondsToSelector:punctuationSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(request, punctuationSel, YES);
            }

            palette.dictationAudioEngine = engine;
            palette.dictationRecognizer = recognizer;
            palette.dictationRequest = request;
            [inputNode installTapOnBus:0 bufferSize:1024 format:format
                                 block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
                [request appendAudioPCMBuffer:buffer];
            }];
            palette.dictationTapInstalled = YES;

            NSError *startError = nil;
            [engine prepare];
            if (![engine startAndReturnError:&startError]) {
                palette.aiError = startError.localizedDescription ?: @"Could not start audio engine for dictation.";
                [palette stopDictation];
                return;
            }

            palette.dictationSeedQuery = [palette.searchField.stringValue stringByTrimmingCharactersInSet:
                                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            palette.dictationTask = [recognizer recognitionTaskWithRequest:request
                resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
                    SpliceKit_executeOnMainThreadAsync(^{
                        SpliceKitCommandPalette *activePalette = weakSelf;
                        if (activePalette.dictationRequest != request) return;
                        if (result) {
                            [activePalette handleDictationText:result.bestTranscription.formattedString
                                                        final:result.isFinal];
                        }
                        if (error) {
                            activePalette.aiError = error.localizedDescription ?: @"Voice dictation stopped unexpectedly.";
                        }
                        if (error || result.isFinal) [activePalette stopDictation];
                    });
                }];
            palette.dictationActive = YES;
            palette.aiError = nil;
            [palette updateStatusLabel];
            [palette updateHeroStageAnimated:YES];
            [palette.panel makeFirstResponder:palette.searchField];
        } @catch (NSException *e) {
            SpliceKit_log(@"[Dictation] Setup failed: %@", e.reason ?: e.name);
            palette.aiError = @"Could not start audio engine for dictation.";
            [palette stopDictation];
        }
    }];
}

- (void)handleDictationText:(NSString *)text final:(BOOL)isFinal {
    NSString *spoken = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *combined = spoken ?: @"";
    if (self.dictationSeedQuery.length > 0) {
        combined = spoken.length > 0
            ? [NSString stringWithFormat:@"%@ %@", self.dictationSeedQuery, spoken]
            : self.dictationSeedQuery;
    }

    self.searchField.stringValue = combined ?: @"";
    [self refreshSearchResultsForCurrentQuery];
    [self.panel makeFirstResponder:self.searchField];

    if (isFinal && combined.length > 0) {
        self.aiError = nil;
    }
}

- (void)stopDictation {
    AVAudioEngine *engine = self.dictationAudioEngine;
    SFSpeechAudioBufferRecognitionRequest *request = self.dictationRequest;
    SFSpeechRecognitionTask *task = self.dictationTask;
    BOOL tapInstalled = self.dictationTapInstalled;

    self.dictationTask = nil;
    self.dictationRequest = nil;
    self.dictationAudioEngine = nil;
    self.dictationTapInstalled = NO;
    self.dictationSeedQuery = nil;
    self.dictationActive = NO;

    @try {
        @try {
            if (tapInstalled) [engine.inputNode removeTapOnBus:0];
        } @finally {
            if (engine.isRunning) [engine stop];
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Dictation] Audio cleanup failed: %@", e.reason ?: e.name);
    }
    @try {
        @try {
            [request endAudio];
        } @finally {
            [task cancel];
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Dictation] Recognition cleanup failed: %@", e.reason ?: e.name);
    }
    self.dictationRecognizer = nil;
    [self updateStatusLabel];
    [self updateHeroStageAnimated:YES];
}

@end
