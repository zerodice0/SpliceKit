//
//  SpliceKitTranscriptDiagnosticsParakeet.m
//  Logs Parakeet binary validation, process activity, and batch output.
//

#import "SpliceKitTranscriptDiagnosticsInternal.h"
#import <mach-o/loader.h>
#import <mach-o/fat.h>
#import <sys/stat.h>

#pragma mark - Binary Validation
void SpliceKitTranscriptDiag_logBinaryInfo(NSString *binaryPath) {
    SpliceKit_log(@"[TranscriptDiag] Binary Validation");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");

    if (!binaryPath) {
        SpliceKit_log(@"[TranscriptDiag]   ✗ Binary path is nil");
        return;
    }

    SpliceKit_log(@"[TranscriptDiag]   Path: %@", binaryPath);

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:binaryPath]) {
        SpliceKit_log(@"[TranscriptDiag]   ✗ File does not exist");
        return;
    }

    // File attributes
    NSError *err = nil;
    NSDictionary *attrs = [fm attributesOfItemAtPath:binaryPath error:&err];
    if (attrs) {
        SpliceKit_log(@"[TranscriptDiag]   Size: %.1f MB",
                      [attrs[NSFileSize] unsignedLongLongValue] / 1048576.0);
        SpliceKit_log(@"[TranscriptDiag]   Modified: %@", attrs[NSFileModificationDate]);
        NSUInteger perms = [attrs[NSFilePosixPermissions] unsignedIntegerValue];
        SpliceKit_log(@"[TranscriptDiag]   Permissions: %lo", (unsigned long)perms);
    }

    // Check executable
    if ([fm isExecutableFileAtPath:binaryPath]) {
        SpliceKit_log(@"[TranscriptDiag]   Executable: YES");
    } else {
        SpliceKit_log(@"[TranscriptDiag]   ✗ Executable: NO — chmod +x needed");
    }

    // Check architecture by reading Mach-O header
    NSData *headerData = [NSData dataWithContentsOfFile:binaryPath
                          options:NSDataReadingMappedIfSafe error:nil];
    if (headerData.length >= 4) {
        uint32_t magic = *(uint32_t *)headerData.bytes;
        if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
            SpliceKit_log(@"[TranscriptDiag]   Architecture: Universal binary (fat)");
        } else if (magic == MH_MAGIC_64) {
            const struct mach_header_64 *hdr = headerData.bytes;
            NSString *arch = (hdr->cputype == CPU_TYPE_ARM64) ? @"arm64" : @"x86_64";
            SpliceKit_log(@"[TranscriptDiag]   Architecture: %@ (single)", arch);
        } else {
            SpliceKit_log(@"[TranscriptDiag]   Architecture: unknown (magic: 0x%08x)", magic);
        }
    }

    // Codesign check
    NSTask *csTask = [[NSTask alloc] init];
    csTask.launchPath = @"/usr/bin/codesign";
    csTask.arguments = @[@"-vvv", binaryPath];
    NSPipe *csPipe = [NSPipe pipe];
    csTask.standardOutput = csPipe;
    csTask.standardError = csPipe;
    @try {
        [csTask launch];
        [csTask waitUntilExit];
        NSData *csOut = [csPipe.fileHandleForReading readDataToEndOfFile];
        NSString *csStr = [[NSString alloc] initWithData:csOut encoding:NSUTF8StringEncoding];
        if (csTask.terminationStatus == 0) {
            SpliceKit_log(@"[TranscriptDiag]   Codesign: valid");
        } else {
            SpliceKit_log(@"[TranscriptDiag]   Codesign: %@",
                          [csStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[TranscriptDiag]   Codesign check failed: %@", e.reason);
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}

#pragma mark - Parakeet Process
void SpliceKitTranscriptDiag_logBatchManifest(NSArray *manifestEntries) {
    SpliceKit_log(@"[TranscriptDiag] Batch Manifest");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
    SpliceKit_log(@"[TranscriptDiag]   Entries: %lu", (unsigned long)manifestEntries.count);

    for (NSUInteger i = 0; i < manifestEntries.count; i++) {
        NSDictionary *entry = manifestEntries[i];
        NSString *file = entry[@"file"] ?: @"(nil)";
        SpliceKit_log(@"[TranscriptDiag]   [%lu] %@", (unsigned long)(i + 1),
                      [file lastPathComponent]);

        // Check file accessibility
        if ([file hasPrefix:@"/"]) {
            BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:file];
            BOOL readable = [[NSFileManager defaultManager] isReadableFileAtPath:file];
            if (!exists) {
                SpliceKit_log(@"[TranscriptDiag]        ✗ FILE NOT FOUND: %@", file);
            } else if (!readable) {
                SpliceKit_log(@"[TranscriptDiag]        ✗ FILE NOT READABLE (permissions): %@", file);
            }
        }
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}

void SpliceKitTranscriptDiag_logProcessLaunch(NSString *binaryPath, NSArray *args) {
    SpliceKit_log(@"[TranscriptDiag] Process Launch");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
    SpliceKit_log(@"[TranscriptDiag]   Binary: %@", binaryPath);
    SpliceKit_log(@"[TranscriptDiag]   Args: %@", [args componentsJoinedByString:@" "]);

    // Log /tmp space (batch manifest is written there)
    NSDictionary *tmpAttrs = [[NSFileManager defaultManager]
        attributesOfFileSystemForPath:NSTemporaryDirectory() error:nil];
    if (tmpAttrs) {
        uint64_t freeSpace = [tmpAttrs[NSFileSystemFreeSize] unsignedLongLongValue];
        SpliceKit_log(@"[TranscriptDiag]   /tmp free: %.1f GB", freeSpace / 1073741824.0);
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}

void SpliceKitTranscriptDiag_logProcessExit(int exitCode, NSData *stdoutData,
                                             NSData *stderrData, NSTimeInterval elapsed) {
    SpliceKit_log(@"[TranscriptDiag] Process Exit");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
    SpliceKit_log(@"[TranscriptDiag]   Exit code: %d %@", exitCode,
                  exitCode == 0 ? @"(success)" : @"(FAILURE)");
    SpliceKit_log(@"[TranscriptDiag]   Elapsed: %.2fs", elapsed);
    SpliceKit_log(@"[TranscriptDiag]   Stdout: %lu bytes", (unsigned long)stdoutData.length);
    SpliceKit_log(@"[TranscriptDiag]   Stderr: %lu bytes", (unsigned long)stderrData.length);

    // Stdout analysis
    if (stdoutData.length > 0) {
        NSString *stdoutStr = [[NSString alloc] initWithData:stdoutData encoding:NSUTF8StringEncoding];
        if (!stdoutStr) {
            SpliceKit_log(@"[TranscriptDiag]   ✗ Stdout is not valid UTF-8");
        } else {
            // Check for known problematic prefixes
            if ([stdoutStr hasPrefix:@"E5RT "]) {
                SpliceKit_log(@"[TranscriptDiag]   ⚠ Stdout has E5RT CoreML error prefix");
            }
            if ([stdoutStr hasPrefix:@"{"]) {
                SpliceKit_log(@"[TranscriptDiag]   Stdout looks like JSON object (expected array)");
            } else if ([stdoutStr hasPrefix:@"["]) {
                SpliceKit_log(@"[TranscriptDiag]   Stdout looks like JSON array (expected)");
            }
            // First/last 200 chars for context
            if (stdoutStr.length <= 400) {
                SpliceKit_log(@"[TranscriptDiag]   Stdout full: %@", stdoutStr);
            } else {
                SpliceKit_log(@"[TranscriptDiag]   Stdout first 200: %@",
                              [stdoutStr substringToIndex:200]);
                SpliceKit_log(@"[TranscriptDiag]   Stdout last 200: %@",
                              [stdoutStr substringFromIndex:stdoutStr.length - 200]);
            }
        }
    }

    // Stderr analysis — look for error patterns
    if (stderrData.length > 0) {
        NSString *stderrStr = [[NSString alloc] initWithData:stderrData encoding:NSUTF8StringEncoding];
        if (stderrStr) {
            // Extract ERROR: lines
            NSArray *lines = [stderrStr componentsSeparatedByString:@"\n"];
            NSUInteger errorLines = 0, progressLines = 0;
            for (NSString *line in lines) {
                if ([line hasPrefix:@"ERROR:"]) {
                    SpliceKit_log(@"[TranscriptDiag]   Stderr error: %@", line);
                    errorLines++;
                } else if ([line hasPrefix:@"PROGRESS:"]) {
                    progressLines++;
                }
            }
            SpliceKit_log(@"[TranscriptDiag]   Stderr: %lu progress lines, %lu error lines, %lu total lines",
                          (unsigned long)progressLines, (unsigned long)errorLines,
                          (unsigned long)lines.count);

            // Look for known error patterns
            if ([stderrStr containsString:@"memory"]) {
                SpliceKit_log(@"[TranscriptDiag]   ⚠ Stderr mentions 'memory' — possible OOM");
            }
            if ([stderrStr containsString:@"CoreML"] || [stderrStr containsString:@"mlmodel"]) {
                SpliceKit_log(@"[TranscriptDiag]   ⚠ Stderr mentions CoreML/mlmodel");
            }
            if ([stderrStr containsString:@"ANE"] || [stderrStr containsString:@"Neural Engine"]) {
                SpliceKit_log(@"[TranscriptDiag]   ⚠ Stderr mentions ANE/Neural Engine");
            }
            if ([stderrStr containsString:@"FluidAudio"]) {
                SpliceKit_log(@"[TranscriptDiag]   Stderr mentions FluidAudio");
            }
        }
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}

#pragma mark - JSON Parsing
BOOL SpliceKitTranscriptDiag_inspectRawOutput(NSData *stdoutData) {
    BOOL issuesFound = NO;

    SpliceKit_log(@"[TranscriptDiag] Raw Output Inspection");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
    SpliceKit_log(@"[TranscriptDiag]   Size: %lu bytes", (unsigned long)stdoutData.length);

    if (stdoutData.length == 0) {
        SpliceKit_log(@"[TranscriptDiag]   ✗ Empty output (0 bytes)");
        issuesFound = YES;
        return issuesFound;
    }

    NSString *str = [[NSString alloc] initWithData:stdoutData encoding:NSUTF8StringEncoding];
    if (!str) {
        SpliceKit_log(@"[TranscriptDiag]   ✗ Output is not valid UTF-8 — binary garbage?");
        // Hex dump first 64 bytes
        NSUInteger dumpLen = MIN(64, stdoutData.length);
        const uint8_t *bytes = stdoutData.bytes;
        NSMutableString *hex = [NSMutableString string];
        for (NSUInteger i = 0; i < dumpLen; i++) {
            [hex appendFormat:@"%02x ", bytes[i]];
            if ((i + 1) % 16 == 0) [hex appendString:@"\n                              "];
        }
        SpliceKit_log(@"[TranscriptDiag]   Hex dump (first %lu bytes): %@",
                      (unsigned long)dumpLen, hex);
        issuesFound = YES;
        return issuesFound;
    }

    // Check for known prefixes
    if ([str hasPrefix:@"E5RT "]) {
        NSRange bracket = [str rangeOfString:@"["];
        if (bracket.location != NSNotFound) {
            SpliceKit_log(@"[TranscriptDiag]   ⚠ E5RT prefix detected (%lu chars before JSON)",
                          (unsigned long)bracket.location);
            SpliceKit_log(@"[TranscriptDiag]   E5RT message: %@",
                          [[str substringToIndex:bracket.location]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
        } else {
            SpliceKit_log(@"[TranscriptDiag]   ✗ E5RT prefix with no JSON array found in output");
        }
        issuesFound = YES;
    }

    // Check if output starts with expected JSON
    NSString *trimmed = [str stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed hasPrefix:@"["]) {
        SpliceKit_log(@"[TranscriptDiag]   JSON: starts with [ (expected batch array)");
    } else if ([trimmed hasPrefix:@"{"]) {
        SpliceKit_log(@"[TranscriptDiag]   ⚠ JSON: starts with { (expected [, got single object)");
        issuesFound = YES;
    } else if (!issuesFound) {
        NSString *preview = trimmed.length > 100 ? [trimmed substringToIndex:100] : trimmed;
        SpliceKit_log(@"[TranscriptDiag]   ✗ Output doesn't look like JSON: %@", preview);
        issuesFound = YES;
    }

    // Check for truncation
    if (![trimmed hasSuffix:@"]"]) {
        SpliceKit_log(@"[TranscriptDiag]   ⚠ Output may be truncated (doesn't end with ])");
        NSString *suffix = trimmed.length > 50 ? [trimmed substringFromIndex:trimmed.length - 50] : trimmed;
        SpliceKit_log(@"[TranscriptDiag]   Last 50 chars: %@", suffix);
        issuesFound = YES;
    }

    // Check for NUL bytes
    const char *cStr = stdoutData.bytes;
    for (NSUInteger i = 0; i < stdoutData.length; i++) {
        if (cStr[i] == '\0') {
            SpliceKit_log(@"[TranscriptDiag]   ✗ NUL byte at offset %lu — output may be corrupted",
                          (unsigned long)i);
            issuesFound = YES;
            break;
        }
    }

    if (!issuesFound) {
        SpliceKit_log(@"[TranscriptDiag]   Output looks clean");
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
    return issuesFound;
}

void SpliceKitTranscriptDiag_logParsedResults(NSArray *batchResults) {
    SpliceKit_log(@"[TranscriptDiag] Parsed Results");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");

    if (!batchResults) {
        SpliceKit_log(@"[TranscriptDiag]   ✗ batchResults is nil (JSON parse failed)");
        return;
    }

    SpliceKit_log(@"[TranscriptDiag]   Files in result: %lu", (unsigned long)batchResults.count);

    NSUInteger totalWords = 0;
    for (NSDictionary *result in batchResults) {
        if (![result isKindOfClass:[NSDictionary class]]) {
            SpliceKit_log(@"[TranscriptDiag]   ✗ Non-dictionary entry: %@",
                          NSStringFromClass([result class]));
            continue;
        }

        NSString *file = result[@"file"] ?: @"(no file key)";
        NSArray *words = result[@"words"];

        if (![words isKindOfClass:[NSArray class]]) {
            SpliceKit_log(@"[TranscriptDiag]   %@: ✗ words is %@ (expected array)",
                          [file lastPathComponent],
                          words ? NSStringFromClass([words class]) : @"nil");
            continue;
        }

        NSUInteger wordCount = words.count;
        totalWords += wordCount;

        if (wordCount == 0) {
            SpliceKit_log(@"[TranscriptDiag]   %@: 0 words (empty transcription)",
                          [file lastPathComponent]);
            continue;
        }

        // Time range of returned words
        double minTime = HUGE_VAL, maxTime = -HUGE_VAL;
        double minConf = 1.0, maxConf = 0.0;
        NSUInteger nullSpeakers = 0;
        for (NSDictionary *wd in words) {
            double st = [wd[@"startTime"] doubleValue];
            double conf = [wd[@"confidence"] doubleValue];
            if (st < minTime) minTime = st;
            if (st > maxTime) maxTime = st;
            if (conf < minConf) minConf = conf;
            if (conf > maxConf) maxConf = conf;
            if (!wd[@"speaker"]) nullSpeakers++;
        }

        SpliceKit_log(@"[TranscriptDiag]   %@: %lu words, time range %.2fs–%.2fs, "
                       "confidence %.2f–%.2f%@",
                      [file lastPathComponent], (unsigned long)wordCount,
                      minTime, maxTime, minConf, maxConf,
                      nullSpeakers > 0 ? [NSString stringWithFormat:@", %lu without speaker",
                                          (unsigned long)nullSpeakers] : @"");
    }

    SpliceKit_log(@"[TranscriptDiag]   Total words across all files: %lu", (unsigned long)totalWords);

    if (totalWords == 0 && batchResults.count > 0) {
        SpliceKit_log(@"[TranscriptDiag]   note: All files returned 0 words — "
                       "normal for instrumental/music-only audio, "
                       "otherwise may indicate a silent model failure");
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}
