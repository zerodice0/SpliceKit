//
//  SpliceKitTranscriptPanelParakeetBatch.m
//  Runs Parakeet batches and handles their output and diagnostics.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (ParakeetBatch)

- (BOOL)transcribeParakeetBatch:(SpliceKitTranscriptionBatch *)batch binaryPath:(NSString *)binaryPath
                         model:(NSString *)model speakers:(BOOL)speakers job:(NSObject *)job
              hadCoreMLWarning:(BOOL *)hadCoreMLWarning {
    NSString *name = [NSString stringWithFormat:@"splicekit_batch_%@.json", NSUUID.UUID.UUIDString];
    NSString *manifestPath = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    NSData *manifestData = [NSJSONSerialization dataWithJSONObject:batch.manifestEntries options:0 error:nil];
    if (![manifestData writeToFile:manifestPath atomically:YES]) {
        [self failTranscriptionForJob:job error:@"Could not write the Parakeet batch manifest."];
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
                    [self enqueueTranscriptionUpdateForJob:job update:^{
                        self.progressBar.indeterminate = NO;
                        self.progressBar.doubleValue = frac;
                        [self updateStatusUI:[NSString stringWithFormat:@"Parakeet: %@", msg]];
                    }];
                }
            } else if ([line hasPrefix:@"ERROR:"]) {
                NSString *errMsg = [line substringFromIndex:6];
                SpliceKit_log(@"[Transcript] Parakeet: %@", errMsg);
                // Show actionable errors in the UI too
                if ([errMsg containsString:@"Network"] || [errMsg containsString:@"network"] ||
                    [errMsg containsString:@"connect"] || [errMsg containsString:@"internet"]) {
                    [self enqueueTranscriptionUpdateForJob:job update:^{
                        [self updateStatusUI:@"Parakeet: Network error — check internet connection"];
                    }];
                } else if ([errMsg containsString:@"rate-limited"] || [errMsg containsString:@"rate limit"]) {
                    [self enqueueTranscriptionUpdateForJob:job update:^{
                        [self updateStatusUI:@"Parakeet: Download rate-limited — wait a few minutes and retry"];
                    }];
                } else if ([errMsg containsString:@"disk"] || [errMsg containsString:@"space"]) {
                    [self enqueueTranscriptionUpdateForJob:job update:^{
                        [self updateStatusUI:@"Parakeet: Not enough disk space (~475 MB needed)"];
                    }];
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
        [self failTranscriptionForJob:job error:[NSString stringWithFormat:@"Could not launch Parakeet transcriber: %@%@", e.reason, hint]];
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
        [self failTranscriptionForJob:job error:userError];
        return NO;
    }

    SpliceKit_log(@"[Transcript] Parakeet finished successfully (exit code 0)");

    // Parse batch JSON output: [{"file":"path","words":[...]}, ...]
    NSData *jsonData = stdoutData;

    SpliceKit_log(@"[Transcript] Parsing output (%lu bytes)", (unsigned long)jsonData.length);

    if (jsonData.length == 0) {
        SpliceKit_log(@"[Transcript] ERROR: Parakeet produced no output (0 bytes on stdout)");
        [self failTranscriptionForJob:job error:@"Parakeet produced no output. The audio may be silent or too short. Try a longer clip."];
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
        [self failTranscriptionForJob:job error:@"Parakeet returned unexpected output. Check the log for details."];
        return NO;
    }

    SpliceKit_log(@"[Transcript] Got results for %lu files", (unsigned long)batchResults.count);
    SpliceKitTranscriptDiag_logParsedResults(batchResults);
    [batch mergeResults:batchResults standardError:stderrData cacheEmptyWords:!*hadCoreMLWarning];
    return YES;
}

@end
