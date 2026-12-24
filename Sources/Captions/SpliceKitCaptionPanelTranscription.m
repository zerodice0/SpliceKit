//
//  SpliceKitCaptionPanelTranscription.m
//  Runs the configured Parakeet or Whisper engine and reports transcription results.
//

#import "SpliceKitCaptionPanelInternal.h"

@implementation SpliceKitCaptionPanel (Transcription)

#pragma mark - Transcription (Built-in Parakeet)
- (void)transcribeTimeline {
    self.status = SpliceKitCaptionStatusTranscribing;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.transcribeButton.enabled = NO;
        self.statusLabel.stringValue = @"Transcribing timeline...";
        if (self.progressBar) {
            self.progressBar.hidden = NO;
            self.progressBar.indeterminate = YES;
            [self.progressBar startAnimation:nil];
        }
    });

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self performCaptionTranscription];
    });
}

- (void)transcriptionFinishedWithWords:(NSArray<SpliceKitTranscriptWord *> *)words {
    NSArray<SpliceKitTranscriptWord *> *normalizedWords =
        [self normalizedCaptionWordsFromWords:words context:@"Transcriber output"];
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.mutableWords addObjectsFromArray:normalizedWords ?: @[]];
    }

    self.status = SpliceKitCaptionStatusReady;
    [self regroupSegments];

    dispatch_async(dispatch_get_main_queue(), ^{
        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        if (self.progressBar) {
            self.progressBar.hidden = YES;
        }
        self.transcribeButton.enabled = YES;
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%lu words, %lu segments",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSegments.count];
    });

    SpliceKit_log(@"[Captions] Transcription complete: %lu words",
                  (unsigned long)self.mutableWords.count);
}

- (void)transcriptionFailedWithError:(NSString *)error {
    self.status = SpliceKitCaptionStatusError;
    self.errorMessage = error;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        if (self.progressBar) {
            self.progressBar.hidden = YES;
        }
        self.transcribeButton.enabled = YES;
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", error];
    });
    SpliceKit_log(@"[Captions] Transcription error: %@", error);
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

- (void)performCaptionTranscription {
    NSString *engineID = [self currentEngineID];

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
        [self transcriptionFailedWithError:
            [NSString stringWithFormat:@"%@ transcriber not found. Re-run the SpliceKit patcher, or pick a different engine.", engineLabel]];
        return;
    }
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:binaryPath]) {
        [self transcriptionFailedWithError:
            [NSString stringWithFormat:@"%@ binary is not executable. Try: chmod +x ~/Applications/SpliceKit/tools/%@", engineLabel, binaryName]];
        return;
    }

    SpliceKit_log(@"[Captions] Using %@ at: %@", binaryName, binaryPath);
    SpliceKitTranscriptDiag_logBinaryInfo(binaryPath);

    // Collect clips from the active timeline
    __block NSArray *clips = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                [self transcriptionFailedWithError:@"No active timeline. Open a project first."];
                return;
            }

            // Detect frame rate
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitCaption_CMTime fd = ((SpliceKitCaption_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                    self.fdNum = (int)fd.value;
                    self.fdDen = (int)fd.timescale;
                }
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { [self transcriptionFailedWithError:@"No sequence in timeline."]; return; }

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;

            NSString *collectError = nil;
            clips = [self collectClipInfosForSequence:sequence
                                         primaryObject:primaryObj
                                          errorMessage:&collectError];
            if (!clips) {
                [self transcriptionFailedWithError:collectError ?: @"No items on timeline."];
                return;
            }
        } @catch (NSException *e) {
            [self transcriptionFailedWithError:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!clips || clips.count == 0) {
        if (self.status != SpliceKitCaptionStatusError) {
            [self transcriptionFailedWithError:@"No media clips found on timeline."];
        }
        return;
    }

    SpliceKit_log(@"[Captions] Found %lu items on timeline", (unsigned long)clips.count);
    SpliceKitTranscriptDiag_logClipInfos(clips, engineLabel);

    // Filter to clips with media URLs
    NSMutableArray *transcribableClips = [NSMutableArray array];
    for (NSDictionary *clipInfo in clips) {
        if (!clipInfo[@"mediaURL"]) continue;
        double dur = [clipInfo[@"duration"] doubleValue];
        if (dur < 0.5) continue;
        [transcribableClips addObject:clipInfo];
    }

    if (transcribableClips.count == 0) {
        [self transcriptionFailedWithError:@"No transcribable clips found on timeline."];
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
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
        ![self transcribeBatch:batch binaryPath:binaryPath model:modelArg engineLabel:engineLabel]) return;
    NSMutableArray<SpliceKitTranscriptWord *> *allWords = [NSMutableArray array];
    [batch appendWordsForClips:transcribableClips to:allWords forTranscript:NO];

    SpliceKit_log(@"[Captions] %@ transcription complete: %lu words", engineLabel, (unsigned long)allWords.count);
    [self transcriptionFinishedWithWords:allWords];
}

- (BOOL)transcribeBatch:(SpliceKitTranscriptionBatch *)batch binaryPath:(NSString *)binaryPath
                  model:(NSString *)modelArg engineLabel:(NSString *)engineLabel {
    NSString *manifestPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_caption_batch.json"];
    NSData *manifestData = [NSJSONSerialization dataWithJSONObject:batch.manifestEntries options:0 error:nil];
    if (![manifestData writeToFile:manifestPath atomically:YES]) {
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"Could not write the %@ batch manifest.", engineLabel]];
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
                    dispatch_async(dispatch_get_main_queue(), ^{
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
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"Could not launch %@: %@", engineLabel, e.reason]];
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
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"%@ transcription failed (exit code %d). Check log for details.", engineLabel, exitCode]];
        return NO;
    }

    // Parse JSON output
    NSData *jsonData = stdoutData;

    if (jsonData.length == 0) {
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"%@ produced no output. The audio may be silent or too short.", engineLabel]];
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
        [self transcriptionFailedWithError:[NSString stringWithFormat:@"%@ returned unexpected output. Check the log for details.", engineLabel]];
        return NO;
    }
    SpliceKitTranscriptDiag_logParsedResults(batchResults);
    [batch mergeResults:batchResults standardError:stderrData cacheEmptyWords:!hadCoreMLWarning];
    return YES;
}

@end
