//
//  SpliceKitTranscriptPanelParakeet.m
//  Locates and builds the Parakeet tool, runs batch transcription, and processes its output.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (Parakeet)

#pragma mark - Parakeet Transcription (NVIDIA Parakeet TDT via CLI tool)
- (NSString *)parakeetTranscriberPath {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1. Inside the FCP framework bundle (deployed by patcher)
    NSString *buildDir = [[[NSBundle mainBundle] bundlePath]
        stringByAppendingPathComponent:@"Contents/Frameworks/SpliceKit.framework/Versions/A/Resources"];
    NSString *builtPath = [buildDir stringByAppendingPathComponent:@"parakeet-transcriber"];
    if ([fm fileExistsAtPath:builtPath]) {
        SpliceKit_log(@"[Transcript] Found parakeet-transcriber in framework bundle");
        return builtPath;
    }

    // 2. Standard tool locations (portable — no user-specific paths)
    NSString *home = NSHomeDirectory();
    NSArray *searchPaths = @[
        [home stringByAppendingPathComponent:@"Applications/SpliceKit/tools/parakeet-transcriber"],
        [home stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/tools/parakeet-transcriber"],
        [home stringByAppendingPathComponent:@"Library/Caches/SpliceKit/tools/parakeet-transcriber/.build/release/parakeet-transcriber"],
    ];
    SpliceKit_log(@"[Transcript] Searching for parakeet-transcriber binary...");
    for (NSString *path in searchPaths) {
        BOOL exists = [fm fileExistsAtPath:path];
        SpliceKit_log(@"[Transcript]   %@ %@", exists ? @"FOUND" : @"not found:", path);
        if (exists) return path;
    }

    SpliceKit_log(@"[Transcript] parakeet-transcriber not found in any search path");
    return nil;
}

- (NSString *)findParakeetTranscriberProjectDir {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = NSHomeDirectory();
    NSArray *candidates = @[
        [home stringByAppendingPathComponent:@"Library/Caches/SpliceKit/tools/parakeet-transcriber"],
        [home stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/tools/parakeet-transcriber"],
    ];
    SpliceKit_log(@"[Transcript] Searching for Parakeet source project (Package.swift)...");
    for (NSString *path in candidates) {
        BOOL exists = [fm fileExistsAtPath:[path stringByAppendingPathComponent:@"Package.swift"]];
        SpliceKit_log(@"[Transcript]   %@ %@", exists ? @"FOUND" : @"not found:", path);
        if (exists) return path;
    }
    SpliceKit_log(@"[Transcript] No Parakeet source project found — cannot build from source");
    return nil;
}

- (BOOL)buildParakeetTranscriberWithStatus:(void(^)(NSString *status))statusUpdate {
    NSString *projectDir = [self findParakeetTranscriberProjectDir];
    if (!projectDir) {
        SpliceKit_log(@"[Transcript] Parakeet transcriber project not found in any known location");
        return NO;
    }

    statusUpdate(@"Building Parakeet transcriber (first time only)...");
    SpliceKit_log(@"[Transcript] Building Parakeet transcriber...");

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/usr/bin/swift";
    task.arguments = @[@"build", @"-c", @"release"];
    task.currentDirectoryPath = projectDir;

    NSPipe *outputPipe = [NSPipe pipe];
    task.standardOutput = outputPipe;
    task.standardError = outputPipe;

    @try {
        [task launch];
        [task waitUntilExit];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Failed to launch swift build: %@", e.reason);
        return NO;
    }

    NSData *outputData = [outputPipe.fileHandleForReading readDataToEndOfFile];
    NSString *output = [[NSString alloc] initWithData:outputData encoding:NSUTF8StringEncoding];

    if (task.terminationStatus != 0) {
        SpliceKit_log(@"[Transcript] Parakeet build failed (exit code %d)", task.terminationStatus);
        // Log last 500 chars of build output for diagnostics
        NSString *tail = output.length > 500 ? [output substringFromIndex:output.length - 500] : output;
        SpliceKit_log(@"[Transcript] Build output (last 500 chars): %@", tail);

        // Check for specific build failures
        if ([output containsString:@"xcrun: error"] || [output containsString:@"xcode-select"]) {
            SpliceKit_log(@"[Transcript] CAUSE: Xcode Command Line Tools not installed");
        } else if ([output containsString:@"no such module"]) {
            SpliceKit_log(@"[Transcript] CAUSE: Swift package dependency resolution failed — check network");
        } else if ([output containsString:@"No space left"]) {
            SpliceKit_log(@"[Transcript] CAUSE: Disk full during build");
        } else if ([output containsString:@"Cannot find"]) {
            SpliceKit_log(@"[Transcript] CAUSE: Source files may be corrupted — re-run patcher");
        }
        return NO;
    }

    SpliceKit_log(@"[Transcript] Parakeet transcriber built successfully");
    return YES;
}

- (void)performParakeetTranscription {
    SpliceKit_log(@"[Transcript] ────────────────────────────────────────");
    SpliceKit_log(@"[Transcript] Starting Parakeet transcription (FluidAudio on-device)");
    SpliceKit_log(@"[Transcript] Model: Parakeet %@, Speakers: %@",
        self.parakeetModelVersion ?: @"v3",
        self.speakerDetectionEnabled ? @"ON" : @"OFF");

    // Diagnostic: system info and environment
    NSDate *diagStartTime = [NSDate date];
    SpliceKitTranscriptDiag_logSystemInfo();

    // Check / build the CLI tool
    NSString *binaryPath = [self parakeetTranscriberPath];
    if (!binaryPath) {
        SpliceKit_log(@"[Transcript] Pre-built binary not found, attempting to build from source...");
        __block BOOL buildOK = NO;
        buildOK = [self buildParakeetTranscriberWithStatus:^(NSString *status) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateStatusUI:status];
                self.progressBar.indeterminate = YES;
            });
        }];
        if (!buildOK) {
            NSString *xcodeCheck = @"";
            NSTask *xcTask = [[NSTask alloc] init];
            xcTask.launchPath = @"/usr/bin/xcode-select";
            xcTask.arguments = @[@"-p"];
            NSPipe *xcPipe = [NSPipe pipe];
            xcTask.standardOutput = xcPipe;
            xcTask.standardError = xcPipe;
            @try {
                [xcTask launch];
                [xcTask waitUntilExit];
                if (xcTask.terminationStatus != 0) {
                    xcodeCheck = @"\n\nXcode Command Line Tools are NOT installed.\nRun this in Terminal: xcode-select --install";
                }
            } @catch (NSException *e) {}

            NSString *home = NSHomeDirectory();
            NSString *msg = [NSString stringWithFormat:
                @"Parakeet transcriber not found.\n\n"
                @"To fix this, either:\n"
                @"  1. Re-run the SpliceKit patcher app\n"
                @"  2. Or copy the binary manually to:\n"
                @"     %@/Applications/SpliceKit/tools/parakeet-transcriber\n\n"
                @"You can also switch to \"Apple Speech\" engine in the dropdown above.%@",
                home, xcodeCheck];
            [self setErrorState:msg];
            SpliceKit_log(@"[Transcript] ERROR: Parakeet transcriber not found and could not be built.");
            SpliceKit_log(@"[Transcript] FIX: Re-run SpliceKit patcher, or copy binary to ~/Applications/SpliceKit/tools/");
            return;
        }
        binaryPath = [self parakeetTranscriberPath];
        if (!binaryPath) {
            [self setErrorState:@"Parakeet transcriber binary not found after build. Try switching to Apple Speech engine."];
            return;
        }
    }

    SpliceKit_log(@"[Transcript] Using parakeet-transcriber at: %@", binaryPath);
    SpliceKitTranscriptDiag_logBinaryInfo(binaryPath);

    // Verify the binary is executable
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:binaryPath]) {
        SpliceKit_log(@"[Transcript] ERROR: parakeet-transcriber exists but is not executable");
        [self setErrorState:@"Parakeet binary is not executable. Try: chmod +x ~/Applications/SpliceKit/tools/parakeet-transcriber"];
        return;
    }

    // Collect clips from timeline (reuse existing logic)
    __block NSArray *clips = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) {
                [self setErrorState:@"No active timeline. Open a project first."];
                return;
            }

            // Detect frame rate
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                }
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { [self setErrorState:@"No sequence in timeline."]; return; }

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;

            NSString *collectError = nil;
            clips = [self collectClipInfosForSequence:sequence
                                         primaryObject:primaryObj
                                          errorMessage:&collectError];
            if (!clips) {
                [self setErrorState:collectError ?: @"No items on timeline."];
                return;
            }
        } @catch (NSException *e) {
            [self setErrorState:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!clips || clips.count == 0) {
        if (self.status != SpliceKitTranscriptStatusError) {
            [self setErrorState:@"No media clips found on timeline. Make sure you have a project open with clips."];
            SpliceKit_log(@"[Transcript] No clips found. Is a project/timeline open?");
        }
        return;
    }

    SpliceKit_log(@"[Transcript] Found %lu items on timeline", (unsigned long)clips.count);
    SpliceKitTranscriptDiag_logClipInfos(clips, @"Parakeet");

    // Filter to clips with media URLs
    NSMutableArray *transcribableClips = [NSMutableArray array];
    NSUInteger skippedNoMedia = 0;
    NSUInteger skippedTooShort = 0;
    for (NSDictionary *clipInfo in clips) {
        if (!clipInfo[@"mediaURL"]) {
            skippedNoMedia++;
            continue;
        }
        double dur = [clipInfo[@"duration"] doubleValue];
        if (dur < 0.5) {
            skippedTooShort++;
            SpliceKit_log(@"[Transcript] Skipping clip (%.2fs, too short for transcription): %@",
                dur, [clipInfo[@"mediaURL"] lastPathComponent]);
            continue;
        }
        [transcribableClips addObject:clipInfo];
    }

    if (skippedNoMedia > 0) {
        SpliceKit_log(@"[Transcript] Skipped %lu items without source media (gaps, generators, titles)",
            (unsigned long)skippedNoMedia);
    }
    if (skippedTooShort > 0) {
        SpliceKit_log(@"[Transcript] Skipped %lu clips shorter than 0.5s (too short for speech recognition)",
            (unsigned long)skippedTooShort);
    }

    // Deduplicate clip infos that share the same source file and time range.
    // FCP stores video (v1) and audio (a1) as separate FFAnchoredMediaComponent
    // objects — without dedup, the same words get mapped to both, doubling the count.
    {
        NSMutableArray *deduped = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        for (NSDictionary *clipInfo in transcribableClips) {
            NSURL *mediaURL = clipInfo[@"mediaURL"];
            double trimStart = [clipInfo[@"trimStart"] doubleValue];
            double duration = [clipInfo[@"duration"] doubleValue];
            NSString *key = [NSString stringWithFormat:@"%@|%.2f|%.2f", mediaURL.path, trimStart, duration];
            if ([seen containsObject:key]) {
                SpliceKit_log(@"[Transcript] Dedup: skipping duplicate component for %@", mediaURL.lastPathComponent);
                continue;
            }
            [seen addObject:key];
            [deduped addObject:clipInfo];
        }
        if (deduped.count < transcribableClips.count) {
            SpliceKit_log(@"[Transcript] Deduplicated %lu → %lu clip infos (removed audio/video duplicates)",
                (unsigned long)transcribableClips.count, (unsigned long)deduped.count);
        }
        transcribableClips = deduped;
    }

    if (transcribableClips.count == 0) {
        NSString *reason = @"No transcribable clips found on timeline.";
        if (skippedTooShort > 0 && skippedNoMedia == 0) {
            reason = [NSString stringWithFormat:
                @"All %lu clips are too short for transcription (< 0.5 seconds). "
                @"Parakeet needs at least 1 second of audio.", (unsigned long)skippedTooShort];
        } else if (skippedNoMedia > 0) {
            reason = @"No clips with source media files found. The timeline may only contain gaps, generators, or titles.";
        }
        [self setErrorState:reason];
        SpliceKit_log(@"[Transcript] %@", reason);
        return;
    }

    [self.mutableWords removeAllObjects];
    [self.mutableSilences removeAllObjects];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing %lu clips with Parakeet...",
            (unsigned long)transcribableClips.count]];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = NO;
        self.progressBar.doubleValue = 0;
    });

    NSString *model = self.parakeetModelVersion ?: @"v3";
    BOOL speakers = self.speakerDetectionEnabled;
    SpliceKitTranscriptionBatch *batch = [[SpliceKitTranscriptionBatch alloc]
        initWithClips:transcribableClips engine:@"parakeet-transcriber" model:model speakers:speakers toolPath:binaryPath];
    BOOL hadCoreMLWarning = NO;
    if (batch.manifestEntries.count &&
        ![self transcribeParakeetBatch:batch binaryPath:binaryPath model:model speakers:speakers
                       hadCoreMLWarning:&hadCoreMLWarning]) return;
    NSUInteger totalWords;
    @synchronized (self.mutableWords) {
        [batch appendWordsForClips:transcribableClips to:self.mutableWords forTranscript:YES];
        totalWords = self.mutableWords.count;
    }

    if (hadCoreMLWarning && totalWords == 0) {
        SpliceKit_log(@"[Transcript] ERROR: CoreML returned 0 words due to E5RT shape error. "
                       "This is a macOS CoreML compatibility issue with the current model.");
        [self setErrorState:@"CoreML model error (0 words). Try: (1) update macOS, "
                            "(2) switch to a different engine (Apple Speech or FCP Native), "
                            "or (3) delete ~/Library/Application Support/FluidAudio/Models/ and retry."];
        return;
    }
    if (hadCoreMLWarning) [batch logUncachedFilesWithoutWords];

    // Finalize — sort, index, detect silences, build UI
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self.mutableWords) {
            [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
                if (a.startTime < b.startTime) return NSOrderedAscending;
                if (a.startTime > b.startTime) return NSOrderedDescending;
                return NSOrderedSame;
            }];
            for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                self.mutableWords[i].wordIndex = i;
            }
        }

        [self detectSilences];
        [self assignSpeakers];

        self.status = SpliceKitTranscriptStatusReady;
        [self rebuildTextView];
        [self startPlayheadTimer];

        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        self.progressBar.hidden = YES;
        self.refreshButton.enabled = YES;
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);

        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (Parakeet)",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];

        SpliceKit_log(@"[Transcript] Parakeet transcription complete: %lu words, %lu silences",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count);
        SpliceKitTranscriptDiag_logSummary(
            [NSString stringWithFormat:@"Parakeet %@", model],
            -[diagStartTime timeIntervalSinceNow],
            self.mutableWords.count,
            self.mutableSilences.count,
            transcribableClips.count,
            self.errorMessage);
        [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
    });
}

- (BOOL)transcribeParakeetBatch:(SpliceKitTranscriptionBatch *)batch binaryPath:(NSString *)binaryPath
                          model:(NSString *)model speakers:(BOOL)speakers hadCoreMLWarning:(BOOL *)hadCoreMLWarning {
    NSString *manifestPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_batch.json"];
    NSData *manifestData = [NSJSONSerialization dataWithJSONObject:batch.manifestEntries options:0 error:nil];
    if (![manifestData writeToFile:manifestPath atomically:YES]) {
        [self setErrorState:@"Could not write the Parakeet batch manifest."];
        return NO;
    }
    SpliceKitTranscriptDiag_logBatchManifest(batch.manifestEntries);

    // Build arguments for batch mode
    NSMutableArray *taskArgs = [NSMutableArray arrayWithObjects:@"--batch", manifestPath, @"--progress", nil];
    if (speakers) {
        [taskArgs addObject:@"--speakers"];
    }
    [taskArgs addObject:@"--model"];
    [taskArgs addObject:model];

    SpliceKitTranscriptDiag_logProcessLaunch(binaryPath, taskArgs);

    // Run the CLI tool with streaming stderr for progress
    NSDate *processStartTime = [NSDate date];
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
                        self.progressBar.indeterminate = NO;
                        self.progressBar.doubleValue = frac;
                        [self updateStatusUI:[NSString stringWithFormat:@"Parakeet: %@", msg]];
                    });
                }
            } else if ([line hasPrefix:@"ERROR:"]) {
                NSString *errMsg = [line substringFromIndex:6];
                SpliceKit_log(@"[Transcript] Parakeet: %@", errMsg);
                // Show actionable errors in the UI too
                if ([errMsg containsString:@"Network"] || [errMsg containsString:@"network"] ||
                    [errMsg containsString:@"connect"] || [errMsg containsString:@"internet"]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self updateStatusUI:@"Parakeet: Network error — check internet connection"];
                    });
                } else if ([errMsg containsString:@"rate-limited"] || [errMsg containsString:@"rate limit"]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self updateStatusUI:@"Parakeet: Download rate-limited — wait a few minutes and retry"];
                    });
                } else if ([errMsg containsString:@"disk"] || [errMsg containsString:@"space"]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self updateStatusUI:@"Parakeet: Not enough disk space (~475 MB needed)"];
                    });
                } else if ([errMsg containsString:@"INFO:"]) {
                    // Informational, just log
                } else if ([errMsg containsString:@"TIP:"]) {
                    SpliceKit_log(@"[Transcript] %@", errMsg);
                }
            }
        }
    };

    SpliceKit_log(@"[Transcript] Launching: %@ %@", binaryPath,
        [taskArgs componentsJoinedByString:@" "]);

    NSData *stdoutData = nil, *stderrData = nil;
    @try {
        stdoutData = [batch runTask:task standardError:&stderrData onDiagnostic:onDiagnostic];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] ERROR: Failed to launch parakeet-transcriber: %@", e.reason);
        NSString *hint = @"";
        if ([e.reason containsString:@"launch path"]) {
            hint = @"\n\nThe binary may be corrupted. Try re-running the SpliceKit patcher.";
        } else if ([e.reason containsString:@"Permission"]) {
            hint = @"\n\nTry: chmod +x ~/Applications/SpliceKit/tools/parakeet-transcriber";
        }
        [self setErrorState:[NSString stringWithFormat:@"Could not launch Parakeet transcriber: %@%@", e.reason, hint]];
        return NO;
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:manifestPath error:nil];
    }

    // -[NSTask terminationStatus] throws NSInvalidArgumentException if the task
    // is still running. waitUntilExit normally guarantees termination, but in
    // edge cases (e.g. arm64-only binary launched on x86, signal interruption,
    // pipe failures) the task can be in an inconsistent state. Read it once,
    // defensively, and treat a throw as a non-zero exit. See APPLE-MACOS-17.
    int exitCode = -1;
    @try {
        if (task.isRunning) {
            SpliceKit_log(@"[Transcript] WARNING: task still running after waitUntilExit; terminating");
            [task terminate];
            [task waitUntilExit];
        }
        exitCode = task.terminationStatus;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] ERROR: failed to read terminationStatus: %@", e.reason);
        exitCode = -1;
    }

    SpliceKitTranscriptDiag_logProcessExit(exitCode, stdoutData, stderrData, -[processStartTime timeIntervalSinceNow]);
    SpliceKitTranscriptDiag_inspectRawOutput(stdoutData);

    if (exitCode != 0) {
        SpliceKit_log(@"[Transcript] ─── Parakeet failed (exit code %d) ───", exitCode);

        NSString *stderrText = [[NSString alloc] initWithData:stderrData encoding:NSUTF8StringEncoding] ?: @"";
        NSString *stdoutText = [[NSString alloc] initWithData:stdoutData encoding:NSUTF8StringEncoding] ?: @"";

        // Log everything we have
        NSString *allOutput = [NSString stringWithFormat:@"%@%@", stderrText, stdoutText];
        if (allOutput.length > 0) {
            // Log full output line by line for readability
            for (NSString *line in [allOutput componentsSeparatedByString:@"\n"]) {
                if (line.length > 0) {
                    SpliceKit_log(@"[Transcript]   parakeet> %@", line);
                }
            }
        } else {
            SpliceKit_log(@"[Transcript]   (no output from parakeet-transcriber)");
        }

        // Build a user-friendly error with specific guidance
        NSString *userError = nil;
        NSString *allLower = [allOutput lowercaseString];

        if ([allLower containsString:@"invalid audio"] || [allLower containsString:@"at least 1 second"]) {
            userError = @"Audio clips are too short for transcription. Parakeet requires at least 1 second of audio per clip.";
        } else if ([allLower containsString:@"no such file"] || [allLower containsString:@"file not found"]) {
            userError = @"Source media file not found. The media may have been moved or is offline. Check File > Relink Files in FCP.";
        } else if ([allLower containsString:@"network"] || [allLower containsString:@"connect"] ||
                   [allLower containsString:@"urlsession"] || [allLower containsString:@"timed out"]) {
            userError = @"Could not download the Parakeet AI model. Check your internet connection and try again. "
                        @"The model (~475 MB) is downloaded once and cached locally.";
        } else if ([allLower containsString:@"rate-limited"] || [allLower containsString:@"rate limit"] ||
                   [allLower containsString:@"429"]) {
            userError = @"Model download was rate-limited. Wait a few minutes and try again.";
        } else if ([allLower containsString:@"disk"] || [allLower containsString:@"no space"] ||
                   [allLower containsString:@"not enough space"]) {
            userError = @"Not enough disk space for the Parakeet model (~475 MB required). Free up some space and try again.";
        } else if ([allLower containsString:@"memory"] || [allLower containsString:@"cannot allocate"] ||
                   [allLower containsString:@"out of memory"]) {
            userError = @"Not enough memory to run Parakeet. Close other apps and try again, or switch to Apple Speech engine.";
        } else if ([allLower containsString:@"intel"] || [allLower containsString:@"neural engine"] ||
                   [allLower containsString:@"coreml"] || [allLower containsString:@"not supported"]) {
            userError = @"Parakeet requires Apple Silicon (M1 or later). Switch to \"Apple Speech\" in the engine dropdown.";
        } else if ([allLower containsString:@"permission"] || [allLower containsString:@"denied"]) {
            userError = @"Permission denied reading media file. Check that FCP has Full Disk Access in System Settings > Privacy.";
        } else if ([allLower containsString:@"corrupt"] || [allLower containsString:@"invalid data"]) {
            userError = @"Media file appears to be corrupted or in an unsupported format.";
        } else if (exitCode == 9) {
            userError = @"Parakeet was killed (likely out of memory). Close other apps and try again with fewer clips.";
        } else if (exitCode == 6) {
            userError = @"Parakeet crashed (SIGABRT). This may be a compatibility issue. Try switching to Apple Speech engine.";
        } else {
            // Generic fallback with the actual output
            NSString *lastLine = @"";
            NSArray *lines = [allOutput componentsSeparatedByString:@"\n"];
            for (NSString *line in [lines reverseObjectEnumerator]) {
                if (line.length > 0 && ![line hasPrefix:@"PROGRESS:"]) {
                    lastLine = line;
                    break;
                }
            }
            if (lastLine.length > 0) {
                userError = [NSString stringWithFormat:@"Parakeet transcription failed: %@", lastLine];
            } else {
                userError = [NSString stringWithFormat:@"Parakeet transcription failed (exit code %d). "
                    @"Try switching to \"Apple Speech\" engine.", exitCode];
            }
        }

        SpliceKit_log(@"[Transcript] User-facing error: %@", userError);
        SpliceKit_log(@"[Transcript] ─── End of Parakeet error ───");
        [self setErrorState:userError];
        return NO;
    }

    SpliceKit_log(@"[Transcript] Parakeet finished successfully (exit code 0)");

    // Parse batch JSON output: [{"file":"path","words":[...]}, ...]
    NSData *jsonData = stdoutData;

    SpliceKit_log(@"[Transcript] Parsing output (%lu bytes)", (unsigned long)jsonData.length);

    if (jsonData.length == 0) {
        SpliceKit_log(@"[Transcript] ERROR: Parakeet produced no output (0 bytes on stdout)");
        [self setErrorState:@"Parakeet produced no output. The audio may be silent or too short. Try a longer clip."];
        return NO;
    }

    // CoreML's E5RT runtime can print error messages to stdout before the JSON.
    // Detect and strip any non-JSON prefix so parsing succeeds.
    NSString *rawOutput = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    if (rawOutput && [rawOutput hasPrefix:@"E5RT "]) {
        *hadCoreMLWarning = YES;
        // Find the JSON array start — CoreML error text precedes it
        NSRange bracketRange = [rawOutput rangeOfString:@"["];
        if (bracketRange.location != NSNotFound) {
            NSString *errPrefix = [rawOutput substringToIndex:bracketRange.location];
            SpliceKit_log(@"[Transcript] CoreML warning on stdout (stripped): %@", [errPrefix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
            rawOutput = [rawOutput substringFromIndex:bracketRange.location];
            jsonData = [rawOutput dataUsingEncoding:NSUTF8StringEncoding];
        }
    }

    NSError *jsonError = nil;
    NSArray *batchResults = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonError];

    if (![batchResults isKindOfClass:[NSArray class]]) {
        SpliceKit_log(@"[Transcript] ERROR: Parakeet returned invalid JSON: %@",
            jsonError ? jsonError.localizedDescription : @"not an array");
        // Log first 500 chars of what we got
        NSString *preview = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"(binary data)";
        if (preview.length > 500) preview = [preview substringToIndex:500];
        SpliceKit_log(@"[Transcript] Raw output preview: %@", preview);
        [self setErrorState:@"Parakeet returned unexpected output. Check the log for details."];
        return NO;
    }

    SpliceKit_log(@"[Transcript] Got results for %lu files", (unsigned long)batchResults.count);
    SpliceKitTranscriptDiag_logParsedResults(batchResults);
    [batch mergeResults:batchResults standardError:stderrData cacheEmptyWords:!*hadCoreMLWarning];
    return YES;
}

@end
