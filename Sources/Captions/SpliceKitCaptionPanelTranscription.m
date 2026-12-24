//
//  SpliceKitCaptionPanelTranscription.m
//  Runs the configured Parakeet or Whisper engine and reports transcription results.
//

#import "SpliceKitCaptionPanelInternal.h"
#import "../Server/SpliceKitServerInternal.h"

@implementation SpliceKitCaptionPanel (Transcription)

#pragma mark - Transcription (Built-in Parakeet)
- (void)transcribeTimeline {
    if (self.status == SpliceKitCaptionStatusTranscribing || self.status == SpliceKitCaptionStatusGenerating) return;
    @try {
        [self runCaptionTranscriptionForSequence:SpliceKitCaption_currentSequence() completion:^(NSString *error) {
            if (error) [self transcriptionFailedWithError:error];
        }];
    } @catch (NSException *e) {
        [self transcriptionFailedWithError:e.reason ?: @"Transcription failed"];
    }
}

- (void)finishCaptionTranscriptionUI {
    self.spinner.hidden = YES;
    [self.spinner stopAnimation:nil];
    self.progressBar.hidden = YES;
    [self.progressBar stopAnimation:nil];
    self.transcribeButton.enabled = YES;
    self.generateButton.enabled = YES;
}

- (void)supersedeCaptionTranscription {
    if (self.status != SpliceKitCaptionStatusTranscribing) return;
    self.captionTranscriptionGeneration++;
    [self finishCaptionTranscriptionUI];
}

- (void)transcriptionFailedWithError:(NSString *)error {
    self.status = SpliceKitCaptionStatusError;
    self.errorMessage = error;
    [self finishCaptionTranscriptionUI];
    self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", error];
    SpliceKit_log(@"[Captions] Transcription error: %@", error);
}

- (void)runCaptionTranscriptionForSequence:(id)sequence completion:(void (^)(NSString *error))completion {
    if (!sequence) {
        completion(@"No active timeline. Open a project first.");
        return;
    }
    NSString *engineID = [self currentEngineID];
    [self detectTimelineProperties];
    id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
    NSString *collectError = nil;
    NSArray<NSMutableDictionary *> *clips = [self collectClipInfosForSequence:sequence
                                                             primaryObject:primary errorMessage:&collectError];
    if (clips.count == 0) {
        completion(collectError ?: @"No media clips found on timeline.");
        return;
    }

    NSUInteger generation = ++self.captionTranscriptionGeneration;
    self.status = SpliceKitCaptionStatusTranscribing;
    self.errorMessage = nil;
    self.spinner.hidden = NO;
    [self.spinner startAnimation:nil];
    self.transcribeButton.enabled = NO;
    self.generateButton.enabled = NO;
    self.statusLabel.stringValue = @"Transcribing timeline...";
    self.progressBar.hidden = NO;
    self.progressBar.indeterminate = YES;
    [self.progressBar startAnimation:nil];

    double frameDuration = [self captionFrameDurationSeconds];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *error = nil;
        NSArray<SpliceKitTranscriptWord *> *words = nil;
        @try {
            NSArray *rawWords = [self transcribeClipInfos:clips engine:engineID generation:generation error:&error];
            if (rawWords) {
                words = [self normalizedCaptionWordsFromWords:rawWords frameDuration:frameDuration context:@"Transcriber output"];
            }
        } @catch (NSException *e) {
            error = e.reason ?: @"Transcription failed";
        }
        SpliceKit_executeOnMainThreadAsync(^{
            if (generation != self.captionTranscriptionGeneration) return;
            NSString *failure = error;
            @try {
                [self finishCaptionTranscriptionUI];
                if (!failure && SpliceKitCaption_currentSequence() != sequence) {
                    failure = @"The active project changed during transcription";
                }
                if (!failure) {
                    self.captionWords = words ?: @[];
                    [self regroupSegments];
                    self.status = SpliceKitCaptionStatusReady;
                    self.statusLabel.stringValue = [NSString stringWithFormat:@"%lu words, %lu segments",
                        (unsigned long)self.captionWords.count, (unsigned long)self.captionSegments.count];
                }
            } @catch (NSException *e) {
                failure = e.reason ?: @"Transcription failed";
            }
            completion(failure);
        });
    });
}

#pragma mark - Parakeet Transcription Engine
- (NSString *)parakeetTranscriberPath {
    return [self transcriberBinaryPathForName:@"parakeet-transcriber"];
}

- (NSString *)whisperTranscriberPath {
    return [self transcriberBinaryPathForName:@"whisper-transcriber"];
}

- (NSString *)transcriberBinaryPathForName:(NSString *)name {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1. Inside the FCP framework bundle (deployed by patcher)
    NSString *buildDir = [[[NSBundle mainBundle] bundlePath]
        stringByAppendingPathComponent:@"Contents/Frameworks/SpliceKit.framework/Versions/A/Resources"];
    NSString *builtPath = [buildDir stringByAppendingPathComponent:name];
    if ([fm fileExistsAtPath:builtPath]) return builtPath;

    // 2. Standard tool locations
    NSString *home = NSHomeDirectory();
    NSArray *searchPaths = @[
        [home stringByAppendingPathComponent:[@"Applications/SpliceKit/tools/" stringByAppendingString:name]],
        [home stringByAppendingPathComponent:[@"Library/Application Support/SpliceKit/tools/" stringByAppendingString:name]],
        [home stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/Caches/SpliceKit/tools/%@/.build/release/%@", name, name]],
    ];
    for (NSString *path in searchPaths) {
        if ([fm fileExistsAtPath:path]) return path;
    }
    return nil;
}

- (NSArray<SpliceKitTranscriptWord *> *)transcribeClipInfos:(NSArray<NSMutableDictionary *> *)clips
                                                    engine:(NSString *)engineID
                                                generation:(NSUInteger)generation error:(NSString **)error {
    // Engine-specific resolution: binary path, model arg, user-facing label.
    NSString *binaryPath = nil;
    NSString *modelArg = nil;
    NSString *engineLabel = nil;
    NSString *binaryName = nil;
    if ([engineID isEqualToString:@"whisperLargeV3"]) {
        binaryPath = [self whisperTranscriberPath];
        modelArg = @"large-v3";
        engineLabel = @"Whisper large-v3";
        binaryName = @"whisper-transcriber";
    } else if ([engineID isEqualToString:@"whisperLargeV3Turbo"]) {
        binaryPath = [self whisperTranscriberPath];
        modelArg = @"large-v3-turbo";
        engineLabel = @"Whisper large-v3-turbo";
        binaryName = @"whisper-transcriber";
    } else {
        binaryPath = [self parakeetTranscriberPath];
        modelArg = @"v3";
        engineLabel = @"Parakeet v3";
        binaryName = @"parakeet-transcriber";
    }

    SpliceKit_log(@"[Captions] Starting transcription with engine: %@", engineLabel);

    if (!binaryPath) {
        *error = [NSString stringWithFormat:@"%@ transcriber not found. Re-run the SpliceKit patcher, or pick a different engine.", engineLabel];
        return nil;
    }
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:binaryPath]) {
        *error = [NSString stringWithFormat:@"%@ binary is not executable. Try: chmod +x ~/Applications/SpliceKit/tools/%@", engineLabel, binaryName];
        return nil;
    }

    SpliceKit_log(@"[Captions] Using %@ at: %@", binaryName, binaryPath);
    SpliceKitTranscriptDiag_logBinaryInfo(binaryPath);

    NSMutableArray *transcribableClips = [NSMutableArray array];
    for (NSMutableDictionary *clipInfo in clips) {
        if ([clipInfo[@"duration"] doubleValue] < 0.5) continue;
        BOOL timedOut = NO;
        NSString *location = SpliceKit_getMediaURLForClipWithTimeoutStatus(clipInfo[@"mediaObject"], &timedOut);
        if (timedOut) {
            *error = @"Timed out locating media for transcription. Try again after Final Cut Pro finishes the current edit.";
            return nil;
        }
        NSURL *url = location ? [NSURL URLWithString:location] : nil;
        if (!url) continue;
        clipInfo[@"mediaURL"] = url;
        [transcribableClips addObject:clipInfo];
    }
    SpliceKitTranscriptDiag_logClipInfos(clips, engineLabel);
    if (transcribableClips.count == 0) {
        *error = @"No transcribable clips found on timeline.";
        return nil;
    }

    SpliceKit_executeOnMainThreadAsync(^{
        if (generation != self.captionTranscriptionGeneration || self.status != SpliceKitCaptionStatusTranscribing) return;
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Transcribing %lu clips with %@...",
            (unsigned long)transcribableClips.count, engineLabel];
        if (self.progressBar) {
            self.progressBar.hidden = NO;
            self.progressBar.indeterminate = NO;
            self.progressBar.doubleValue = 0;
        }
    });

    SpliceKitTranscriptionBatch *batch = [[SpliceKitTranscriptionBatch alloc]
        initWithClips:transcribableClips engine:binaryName model:modelArg speakers:NO toolPath:binaryPath];
    if (batch.manifestEntries.count &&
        ![self transcribeBatch:batch binaryPath:binaryPath model:modelArg engineLabel:engineLabel
                    generation:generation error:error]) return nil;
    NSMutableArray<SpliceKitTranscriptWord *> *allWords = [NSMutableArray array];
    [batch appendWordsForClips:transcribableClips to:allWords forTranscript:NO];

    SpliceKit_log(@"[Captions] %@ transcription complete: %lu words", engineLabel, (unsigned long)allWords.count);
    return allWords;
}

- (BOOL)transcribeBatch:(SpliceKitTranscriptionBatch *)batch binaryPath:(NSString *)binaryPath
                  model:(NSString *)modelArg engineLabel:(NSString *)engineLabel
             generation:(NSUInteger)generation error:(NSString **)error {
    // A superseded task may still be reading its manifest.
    NSString *manifestName = [NSString stringWithFormat:@"splicekit_caption_batch-%@.json", NSUUID.UUID.UUIDString];
    NSString *manifestPath = [NSTemporaryDirectory() stringByAppendingPathComponent:manifestName];
    NSData *manifestData = [NSJSONSerialization dataWithJSONObject:batch.manifestEntries options:0 error:nil];
    if (![manifestData writeToFile:manifestPath atomically:YES]) {
        *error = [NSString stringWithFormat:@"Could not write the %@ batch manifest.", engineLabel];
        return NO;
    }
    SpliceKitTranscriptDiag_logBatchManifest(batch.manifestEntries);

    // Run transcriber binary
    NSArray *taskArgs = @[@"--batch", manifestPath, @"--progress", @"--model", modelArg];

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = binaryPath;
    task.arguments = taskArgs;

    void (^onDiagnostic)(NSData *) = ^(NSData *data) {
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) return;
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            if ([line hasPrefix:@"PROGRESS:"]) {
                NSArray *parts = [line componentsSeparatedByString:@":"];
                if (parts.count >= 3) {
                    double frac = [parts[1] doubleValue];
                    NSString *msg = [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)]
                        componentsJoinedByString:@":"];
                    SpliceKit_executeOnMainThreadAsync(^{
                        if (generation != self.captionTranscriptionGeneration ||
                            self.status != SpliceKitCaptionStatusTranscribing) return;
                        if (self.progressBar) {
                            self.progressBar.indeterminate = NO;
                            self.progressBar.doubleValue = frac;
                        }
                        self.statusLabel.stringValue = [NSString stringWithFormat:@"%@: %@", engineLabel, msg];
                    });
                }
            }
        }
    };

    NSTimeInterval taskStart = [NSDate timeIntervalSinceReferenceDate];
    SpliceKitTranscriptDiag_logProcessLaunch(binaryPath, taskArgs);
    NSData *stdoutData = nil, *stderrData = nil;
    @try {
        stdoutData = [batch runTask:task standardError:&stderrData onDiagnostic:onDiagnostic];
    } @catch (NSException *e) {
        *error = [NSString stringWithFormat:@"Could not launch %@: %@", engineLabel, e.reason];
        return NO;
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:manifestPath error:nil];
    }
    NSTimeInterval taskElapsed = [NSDate timeIntervalSinceReferenceDate] - taskStart;
    // -[NSTask terminationStatus] throws if task is still running. Defensively
    // ensure exit before reading. See APPLE-MACOS-1D / APPLE-MACOS-17.
    int exitCode = -1;
    @try {
        if (task.isRunning) {
            SpliceKit_log(@"[Captions] WARNING: task still running after waitUntilExit; terminating");
            [task terminate];
            [task waitUntilExit];
        }
        exitCode = task.terminationStatus;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] ERROR: failed to read terminationStatus: %@", e.reason);
        exitCode = -1;
    }
    SpliceKitTranscriptDiag_logProcessExit(exitCode, stdoutData, stderrData, taskElapsed);

    if (exitCode != 0) {
        SpliceKit_log(@"[Captions] %@ failed (exit code %d)", engineLabel, exitCode);
        *error = [NSString stringWithFormat:@"%@ transcription failed (exit code %d). Check log for details.", engineLabel, exitCode];
        return NO;
    }

    // Parse JSON output
    NSData *jsonData = stdoutData;

    if (jsonData.length == 0) {
        *error = [NSString stringWithFormat:@"%@ produced no output. The audio may be silent or too short.", engineLabel];
        return NO;
    }
    SpliceKitTranscriptDiag_inspectRawOutput(jsonData);

    // CoreML's E5RT runtime can print error messages to stdout before the JSON.
    // Detect and strip any non-JSON prefix so parsing succeeds.
    NSString *rawOutput = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    BOOL hadCoreMLWarning = [rawOutput hasPrefix:@"E5RT "];
    if (hadCoreMLWarning) {
        NSRange bracketRange = [rawOutput rangeOfString:@"["];
        if (bracketRange.location != NSNotFound) {
            NSString *errPrefix = [rawOutput substringToIndex:bracketRange.location];
            SpliceKit_log(@"[Captions] CoreML warning on stdout (stripped): %@", [errPrefix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
            rawOutput = [rawOutput substringFromIndex:bracketRange.location];
            jsonData = [rawOutput dataUsingEncoding:NSUTF8StringEncoding];
        }
    }

    NSError *jsonError = nil;
    NSArray *batchResults = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonError];
    if (![batchResults isKindOfClass:[NSArray class]]) {
        *error = [NSString stringWithFormat:@"%@ returned unexpected output. Check the log for details.", engineLabel];
        return NO;
    }
    SpliceKitTranscriptDiag_logParsedResults(batchResults);
    [batch mergeResults:batchResults standardError:stderrData cacheEmptyWords:!hadCoreMLWarning];
    return YES;
}

@end
