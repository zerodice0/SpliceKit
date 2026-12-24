//
//  SpliceKitTranscriptPanelSpeechEngines.m
//  Loads Apple Speech, handles authorization, and recognizes speech from individual media files.
//

#import "SpliceKitTranscriptPanelInternal.h"

// FCP doesn't link against Speech.framework, so we load it at runtime.
// This avoids a hard dependency — if the framework isn't available (unlikely
// on macOS, but still), we just fall back to other engines.
static Class SFSpeechRecognizerClass = nil;
static Class SFSpeechURLRecognitionRequestClass = nil;

void SpliceKitTranscript_loadSpeechFramework(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *speechBundle = [NSBundle bundleWithPath:
            @"/System/Library/Frameworks/Speech.framework"];
        if ([speechBundle load]) {
            SFSpeechRecognizerClass = objc_getClass("SFSpeechRecognizer");
            SFSpeechURLRecognitionRequestClass = objc_getClass("SFSpeechURLRecognitionRequest");
            SpliceKit_log(@"[Transcript] Speech.framework loaded: recognizer=%@, request=%@",
                          SFSpeechRecognizerClass, SFSpeechURLRecognitionRequestClass);
        } else {
            SpliceKit_log(@"[Transcript] ERROR: Failed to load Speech.framework");
        }
    });
}

// macOS 26+ check for speaker diarization support
BOOL SpliceKitTranscript_isSpeakerDiarizationAvailable(void) {
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    // macOS 26 (Darwin 25.x) added SFSpeechRecognitionRequest.addsSpeakerAttribution
    return v.majorVersion >= 26;
}

@implementation SpliceKitTranscriptPanel (SpeechEngines)

#pragma mark - Speech Recognition Authorization
- (void)requestSpeechAuthorizationWithCompletion:(void(^)(BOOL authorized))completion {
    if (!SFSpeechRecognizerClass) {
        SpliceKit_log(@"[Transcript] Speech framework not loaded");
        completion(NO);
        return;
    }

    // Check current authorization status
    // SFSpeechRecognizerAuthorizationStatus: 0=notDetermined, 1=denied, 2=restricted, 3=authorized
    SEL statusSel = NSSelectorFromString(@"authorizationStatus");
    NSInteger status = ((NSInteger (*)(Class, SEL))objc_msgSend)(SFSpeechRecognizerClass, statusSel);
    SpliceKit_log(@"[Transcript] Speech authorization status: %ld", (long)status);

    if (status == 3) { // authorized
        completion(YES);
        return;
    }

    if (status == 0) { // notDetermined — request it, which should trigger the system dialog
        SpliceKit_log(@"[Transcript] Requesting speech recognition authorization...");
        SEL reqSel = NSSelectorFromString(@"requestAuthorization:");
        ((void (*)(Class, SEL, id))objc_msgSend)(SFSpeechRecognizerClass, reqSel,
            ^(NSInteger newStatus) {
                SpliceKit_log(@"[Transcript] Authorization callback: %ld", (long)newStatus);
                // Always proceed — FCP's process can't show the permission dialog (no
                // NSSpeechRecognitionUsageDescription), so authorization will typically
                // return denied. On-device recognition often works regardless.
                completion(YES);
            });
        return;
    }

    // denied or restricted — still try, on-device recognition may work without full authorization
    SpliceKit_log(@"[Transcript] Speech auth status %ld, attempting anyway (on-device may work)", (long)status);
    completion(YES);
}

#pragma mark - Speech Transcription
- (void)transcribeAudioFile:(NSURL *)audioURL
              timelineStart:(double)timelineStart
                  trimStart:(double)trimStart
               trimDuration:(double)trimDuration
                 clipHandle:(NSString *)clipHandle
                 completion:(void(^)(NSArray<SpliceKitTranscriptWord *> *, NSError *))completion {

    if (!SFSpeechRecognizerClass || !SFSpeechURLRecognitionRequestClass) {
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"Speech framework not available"}]);
        return;
    }

    if (![[NSFileManager defaultManager] fileExistsAtPath:audioURL.path]) {
        SpliceKit_log(@"[Transcript] File not found: %@", audioURL.path);
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"Media file not found"}]);
        return;
    }

    SpliceKit_log(@"[Transcript] Transcribing: %@ (timeline:%.2f, trim:%.2f, dur:%.2f)",
                  audioURL.lastPathComponent, timelineStart, trimStart, trimDuration);

    id recognizer = ((id (*)(id, SEL, id))objc_msgSend)(
        [SFSpeechRecognizerClass alloc],
        NSSelectorFromString(@"initWithLocale:"),
        [NSLocale localeWithLocaleIdentifier:@"en-US"]);

    if (!recognizer) {
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:3
            userInfo:@{NSLocalizedDescriptionKey: @"Could not create speech recognizer"}]);
        return;
    }

    BOOL isAvailable = ((BOOL (*)(id, SEL))objc_msgSend)(recognizer, NSSelectorFromString(@"isAvailable"));
    if (!isAvailable) {
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:4
            userInfo:@{NSLocalizedDescriptionKey: @"Speech recognizer not available"}]);
        return;
    }

    id request = ((id (*)(id, SEL, id))objc_msgSend)(
        [SFSpeechURLRecognitionRequestClass alloc],
        NSSelectorFromString(@"initWithURL:"),
        audioURL);

    if (!request) {
        completion(nil, [NSError errorWithDomain:@"SpliceKitTranscript" code:5
            userInfo:@{NSLocalizedDescriptionKey: @"Could not create recognition request"}]);
        return;
    }

    // Enable partial results so we get streaming progress for long clips
    ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
        NSSelectorFromString(@"setShouldReportPartialResults:"), YES);

    // Use on-device recognition — faster, no network needed, and avoids stricter
    // authorization requirements that can prevent the app from appearing in Settings
    SEL onDeviceSel = NSSelectorFromString(@"setRequiresOnDeviceRecognition:");
    if ([request respondsToSelector:onDeviceSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request, onDeviceSel, YES);
    }

    // macOS 26+: Enable speaker diarization if user opted in
    __block BOOL useSpeakerDiarization = NO;
    if (self.speakerDetectionEnabled && SpliceKitTranscript_isSpeakerDiarizationAvailable()) {
        SEL speakerSel = NSSelectorFromString(@"setAddsSpeakerAttribution:");
        if ([request respondsToSelector:speakerSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(request, speakerSel, YES);
            useSpeakerDiarization = YES;
            SpliceKit_log(@"[Transcript] Speaker diarization enabled (macOS 26+)");
        } else {
            SpliceKit_log(@"[Transcript] Speaker diarization selector not available on this request");
        }
    }

    // Track last partial word count for progress updates
    __block NSUInteger lastPartialCount = 0;

    SEL taskSel = NSSelectorFromString(@"recognitionTaskWithRequest:resultHandler:");
    ((id (*)(id, SEL, id, id))objc_msgSend)(recognizer, taskSel, request,
        ^(id result, NSError *error) {
            if (error && !result) {
                completion(nil, error);
                return;
            }

            BOOL isFinal = ((BOOL (*)(id, SEL))objc_msgSend)(result, NSSelectorFromString(@"isFinal"));

            id transcription = ((id (*)(id, SEL))objc_msgSend)(result,
                NSSelectorFromString(@"bestTranscription"));
            if (!transcription) {
                if (isFinal) completion(@[], nil);
                return;
            }

            id segments = ((id (*)(id, SEL))objc_msgSend)(transcription,
                NSSelectorFromString(@"segments"));
            if (!segments || ![segments isKindOfClass:[NSArray class]]) {
                if (isFinal) completion(@[], nil);
                return;
            }

            NSUInteger segCount = [(NSArray *)segments count];

            // Update progress on partial results (throttled to every 10 new words)
            if (!isFinal) {
                if (segCount > lastPartialCount + 10) {
                    lastPartialCount = segCount;
                    // Estimate progress based on latest word timestamp vs clip duration
                    double latestTime = 0;
                    if (segCount > 0) {
                        id lastSeg = [(NSArray *)segments lastObject];
                        latestTime = ((double (*)(id, SEL))objc_msgSend)(lastSeg,
                            NSSelectorFromString(@"timestamp"));
                    }
                    double progressFraction = (trimDuration > 0) ? (latestTime - trimStart) / trimDuration : 0;
                    progressFraction = MIN(MAX(progressFraction, 0), 0.99);

                    dispatch_async(dispatch_get_main_queue(), ^{
                        self.progressBar.indeterminate = NO;
                        self.progressBar.doubleValue = progressFraction;
                        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing... %lu words (%.0f%%)",
                            (unsigned long)segCount, progressFraction * 100]];
                    });
                }
                return; // Wait for final result
            }

            // Final result — extract all words
            NSMutableArray<SpliceKitTranscriptWord *> *words = [NSMutableArray array];
            NSMutableSet *speakerNames = [NSMutableSet set];

            for (id segment in (NSArray *)segments) {
                NSString *text = ((id (*)(id, SEL))objc_msgSend)(segment,
                    NSSelectorFromString(@"substring"));
                double timestamp = ((double (*)(id, SEL))objc_msgSend)(segment,
                    NSSelectorFromString(@"timestamp"));
                double duration = ((double (*)(id, SEL))objc_msgSend)(segment,
                    NSSelectorFromString(@"duration"));
                float confidence = ((float (*)(id, SEL))objc_msgSend)(segment,
                    NSSelectorFromString(@"confidence"));

                // macOS 26+: Extract speaker label from segment
                NSString *speakerLabel = @"Unknown";
                if (useSpeakerDiarization) {
                    // Try speakerAttribution property (SFSpeakerAttribution object)
                    SEL attrSel = NSSelectorFromString(@"speakerAttribution");
                    if ([segment respondsToSelector:attrSel]) {
                        id attribution = ((id (*)(id, SEL))objc_msgSend)(segment, attrSel);
                        if (attribution) {
                            // SFSpeakerAttribution has a 'speaker' property (SFSpeaker)
                            SEL speakerSel = NSSelectorFromString(@"speaker");
                            if ([attribution respondsToSelector:speakerSel]) {
                                id speaker = ((id (*)(id, SEL))objc_msgSend)(attribution, speakerSel);
                                if (speaker) {
                                    // SFSpeaker has identifier/name
                                    SEL nameSel = NSSelectorFromString(@"identifier");
                                    if ([speaker respondsToSelector:nameSel]) {
                                        NSString *name = ((id (*)(id, SEL))objc_msgSend)(speaker, nameSel);
                                        if (name.length > 0) {
                                            speakerLabel = [NSString stringWithFormat:@"Speaker %@", name];
                                        }
                                    }
                                    if ([speakerLabel isEqualToString:@"Unknown"]) {
                                        // Fallback: try description or displayName
                                        SEL dispSel = NSSelectorFromString(@"displayName");
                                        if ([speaker respondsToSelector:dispSel]) {
                                            NSString *dn = ((id (*)(id, SEL))objc_msgSend)(speaker, dispSel);
                                            if (dn.length > 0) speakerLabel = dn;
                                        }
                                    }
                                }
                            }
                            // Fallback: attribution might directly have speakerIdentifier
                            if ([speakerLabel isEqualToString:@"Unknown"]) {
                                SEL idSel = NSSelectorFromString(@"speakerIdentifier");
                                if ([attribution respondsToSelector:idSel]) {
                                    NSString *sid = ((id (*)(id, SEL))objc_msgSend)(attribution, idSel);
                                    if (sid.length > 0) {
                                        speakerLabel = [NSString stringWithFormat:@"Speaker %@", sid];
                                    }
                                }
                            }
                        }
                    }
                    [speakerNames addObject:speakerLabel];
                }

                if (timestamp >= trimStart && timestamp < trimStart + trimDuration) {
                    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                    word.text = text;
                    word.startTime = timelineStart + (timestamp - trimStart);
                    word.duration = MIN(duration, (trimStart + trimDuration) - timestamp);
                    word.confidence = confidence;
                    word.clipHandle = clipHandle;
                    word.clipTimelineStart = timelineStart;
                    word.sourceMediaOffset = trimStart;
                    word.sourceMediaTime = timestamp; // raw time in source file (immutable)
                    word.sourceMediaPath = audioURL.path;
                    word.speaker = speakerLabel;
                    [words addObject:word];
                }
            }

            if (useSpeakerDiarization) {
                SpliceKit_log(@"[Transcript] Got %lu words with %lu unique speakers from segments",
                    (unsigned long)words.count, (unsigned long)speakerNames.count);
            } else {
                SpliceKit_log(@"[Transcript] Got %lu words from segments", (unsigned long)words.count);
            }
            completion(words, nil);
        });
}

- (void)transcribeFromURL:(NSURL *)audioURL {
    [self transcribeFromURL:audioURL timelineStart:0 trimStart:0 trimDuration:HUGE_VAL];
}

- (void)transcribeFromURL:(NSURL *)audioURL
       timelineStart:(double)timelineStart
       trimStart:(double)trimStart
       trimDuration:(double)trimDuration {

    SpliceKit_log(@"[Transcript] Transcribing file: %@", audioURL.path);

    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusTranscribing;
        self.errorMessage = nil;
        [self updateStatusUI:@"Transcribing audio file..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        self.refreshButton.enabled = NO;
        self.deleteSilencesButton.enabled = NO;
    });

    [self requestSpeechAuthorizationWithCompletion:^(BOOL authorized) {
        if (!authorized) {
            [self openSpeechRecognitionSettings];
            [self setErrorState:@"Speech recognition not authorized. Opening System Settings..."];
            return;
        }

        [self.mutableWords removeAllObjects];
        [self.mutableSilences removeAllObjects];

        [self transcribeAudioFile:audioURL
                    timelineStart:timelineStart
                        trimStart:trimStart
                     trimDuration:(trimDuration == HUGE_VAL ? 7200.0 : trimDuration)
                       clipHandle:nil
                       completion:^(NSArray<SpliceKitTranscriptWord *> *words, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    [self setErrorState:[NSString stringWithFormat:@"Transcription error: %@",
                        error.localizedDescription]];
                } else {
                    @synchronized (self.mutableWords) {
                        [self.mutableWords addObjectsFromArray:words];
                        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                            self.mutableWords[i].wordIndex = i;
                        }
                    }

                    [self detectSilences];
                    [self assignSpeakers];

                    self.status = SpliceKitTranscriptStatusReady;
                    [self rebuildTextView];
                    [self startPlayheadTimer];
                    self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);

                    NSUInteger silenceCount = self.mutableSilences.count;
                    [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
                        (unsigned long)self.mutableWords.count, (unsigned long)silenceCount]];
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
                }

                self.spinner.hidden = YES;
                [self.spinner stopAnimation:nil];
                self.progressBar.hidden = YES;
                self.refreshButton.enabled = YES;
            });
        }];
    }];
}

@end
