//
//  SpliceKitTranscriptDiagnostics.m
//  Logs the environment, timeline clips, word filtering, speech engine state,
//  and transcription summaries. Structured [TranscriptDiag] entries reach
//  ~/Library/Logs/SpliceKit/splicekit.log through SpliceKit_log.
//

#import "SpliceKitTranscriptDiagnosticsInternal.h"
#import <sys/sysctl.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - System & Environment
void SpliceKitTranscriptDiag_logSystemInfo(void) {
    SpliceKit_log(@"[TranscriptDiag] ═══════════════════════════════════════════");
    SpliceKit_log(@"[TranscriptDiag] System Information");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");

    // macOS version
    NSOperatingSystemVersion ver = [[NSProcessInfo processInfo] operatingSystemVersion];
    SpliceKit_log(@"[TranscriptDiag]   macOS: %ld.%ld.%ld",
                  (long)ver.majorVersion, (long)ver.minorVersion, (long)ver.patchVersion);

    // Chip / CPU
    char cpuBrand[256] = {0};
    size_t len = sizeof(cpuBrand);
    if (sysctlbyname("machdep.cpu.brand_string", cpuBrand, &len, NULL, 0) == 0) {
        SpliceKit_log(@"[TranscriptDiag]   CPU: %s", cpuBrand);
    }

    // Apple Silicon check
    int isTranslated = 0;
    size_t tLen = sizeof(isTranslated);
    if (sysctlbyname("sysctl.proc_translated", &isTranslated, &tLen, NULL, 0) == 0) {
        SpliceKit_log(@"[TranscriptDiag]   Rosetta: %@", isTranslated ? @"YES (running under translation)" : @"NO (native)");
    }

    // RAM
    uint64_t memSize = [[NSProcessInfo processInfo] physicalMemory];
    SpliceKit_log(@"[TranscriptDiag]   RAM: %.1f GB", memSize / 1073741824.0);

    // Available disk space
    NSError *err = nil;
    NSDictionary *attrs = [[NSFileManager defaultManager]
        attributesOfFileSystemForPath:NSTemporaryDirectory() error:&err];
    if (attrs) {
        uint64_t freeSpace = [attrs[NSFileSystemFreeSize] unsignedLongLongValue];
        SpliceKit_log(@"[TranscriptDiag]   Disk free: %.1f GB", freeSpace / 1073741824.0);
    }

    // Neural Engine availability (via CoreML model config — heuristic)
    // On Apple Silicon, ANE is always present; on Intel, it's absent.
    #if __arm64__
    SpliceKit_log(@"[TranscriptDiag]   Neural Engine: likely available (arm64)");
    #else
    SpliceKit_log(@"[TranscriptDiag]   Neural Engine: not available (x86_64)");
    #endif

    // FluidAudio model cache
    NSString *modelDir = [NSHomeDirectory() stringByAppendingPathComponent:
                          @"Library/Application Support/FluidAudio/Models"];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:modelDir isDirectory:&isDir] && isDir) {
        NSArray *contents = [fm contentsOfDirectoryAtPath:modelDir error:nil];
        uint64_t totalSize = 0;
        for (NSString *name in contents) {
            NSDictionary *fAttrs = [fm attributesOfItemAtPath:
                [modelDir stringByAppendingPathComponent:name] error:nil];
            totalSize += [fAttrs[NSFileSize] unsignedLongLongValue];
        }
        SpliceKit_log(@"[TranscriptDiag]   FluidAudio models: %lu items, %.1f MB total at %@",
                      (unsigned long)contents.count, totalSize / 1048576.0, modelDir);
        for (NSString *name in contents) {
            NSDictionary *fAttrs = [fm attributesOfItemAtPath:
                [modelDir stringByAppendingPathComponent:name] error:nil];
            SpliceKit_log(@"[TranscriptDiag]     %@ (%.1f MB)",
                          name, [fAttrs[NSFileSize] unsignedLongLongValue] / 1048576.0);
        }
    } else {
        SpliceKit_log(@"[TranscriptDiag]   FluidAudio models: NOT FOUND at %@", modelDir);
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}

#pragma mark - Timeline & Clip Collection
void SpliceKitTranscriptDiag_logClipInfos(NSArray *clipInfos, NSString *engineName) {
    SpliceKit_log(@"[TranscriptDiag] Clip Collection (%@)", engineName);
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");

    if (!clipInfos || clipInfos.count == 0) {
        SpliceKit_log(@"[TranscriptDiag]   ✗ No clips collected");
        return;
    }

    SpliceKit_log(@"[TranscriptDiag]   Total clips: %lu", (unsigned long)clipInfos.count);

    // Count clips with/without media URLs
    NSUInteger withURL = 0, withoutURL = 0;
    double totalDuration = 0;
    for (NSDictionary *info in clipInfos) {
        if (info[@"mediaURL"]) withURL++; else withoutURL++;
        totalDuration += [info[@"duration"] doubleValue];
    }
    SpliceKit_log(@"[TranscriptDiag]   With media URL: %lu, Without: %lu",
                  (unsigned long)withURL, (unsigned long)withoutURL);
    SpliceKit_log(@"[TranscriptDiag]   Total timeline duration: %.2fs (%.1f min)",
                  totalDuration, totalDuration / 60.0);

    // Detailed per-clip info
    for (NSUInteger i = 0; i < clipInfos.count; i++) {
        NSDictionary *info = clipInfos[i];
        double timelineStart = [info[@"timelineStart"] doubleValue];
        double duration = [info[@"duration"] doubleValue];
        double trimStart = [info[@"trimStart"] doubleValue];
        double mediaOrigin = [info[@"mediaOrigin"] doubleValue];
        NSString *className = info[@"className"] ?: @"unknown";
        NSURL *mediaURL = info[@"mediaURL"];
        NSString *name = info[@"name"] ?: @"(unnamed)";

        SpliceKit_log(@"[TranscriptDiag]   Clip %lu: %@", (unsigned long)(i + 1), name);
        SpliceKit_log(@"[TranscriptDiag]     class=%@, timeline=%.2fs, dur=%.2fs",
                      className, timelineStart, duration);
        SpliceKit_log(@"[TranscriptDiag]     trimStart=%.2fs, mediaOrigin=%.2fs, fileRelativeTrim=%.2fs",
                      trimStart, mediaOrigin, trimStart - mediaOrigin);

        if (mediaURL) {
            SpliceKit_log(@"[TranscriptDiag]     media=%@", mediaURL.path);
            // Check if media file exists and is readable
            BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:mediaURL.path];
            if (!exists) {
                SpliceKit_log(@"[TranscriptDiag]     ✗ MEDIA FILE NOT FOUND");
            } else {
                NSDictionary *fAttrs = [[NSFileManager defaultManager]
                    attributesOfItemAtPath:mediaURL.path error:nil];
                SpliceKit_log(@"[TranscriptDiag]     media size=%.1f MB",
                              [fAttrs[NSFileSize] unsignedLongLongValue] / 1048576.0);
            }
        } else {
            SpliceKit_log(@"[TranscriptDiag]     ✗ No media URL resolved");
        }

        // Flag potential coordinate issues
        if (trimStart > 3600 && mediaOrigin == 0) {
            SpliceKit_log(@"[TranscriptDiag]     ⚠ trimStart > 1hr but mediaOrigin=0 — "
                           "possible embedded timecode not detected");
        }
        if (trimStart > 0 && trimStart == mediaOrigin) {
            SpliceKit_log(@"[TranscriptDiag]     note: trimStart == mediaOrigin (untrimmed clip from timecoded source)");
        }
    }

    // Check for duplicate source files
    NSMutableDictionary *fileCounts = [NSMutableDictionary dictionary];
    for (NSDictionary *info in clipInfos) {
        NSURL *url = info[@"mediaURL"];
        if (url) {
            NSString *path = url.path;
            fileCounts[path] = @([fileCounts[path] integerValue] + 1);
        }
    }
    NSUInteger uniqueFiles = fileCounts.count;
    SpliceKit_log(@"[TranscriptDiag]   Unique source files: %lu", (unsigned long)uniqueFiles);
    for (NSString *path in fileCounts) {
        NSInteger count = [fileCounts[path] integerValue];
        if (count > 1) {
            SpliceKit_log(@"[TranscriptDiag]     %@ appears %ld times (blade splits?)",
                          [path lastPathComponent], (long)count);
        }
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}

#pragma mark - Word Filtering
void SpliceKitTranscriptDiag_logWordFiltering(NSString *fileName,
                                               NSArray *rawWords,
                                               double trimStart,
                                               double mediaOrigin,
                                               double clipDuration,
                                               NSUInteger wordsAccepted) {
    NSUInteger rawCount = rawWords.count;

    // Skip verbose output when Parakeet returned no words (nothing to filter)
    if (rawCount == 0) {
        SpliceKit_log(@"[TranscriptDiag] Word Filter: %@ — 0 raw words (no speech detected)", fileName);
        return;
    }

    double fileRelativeTrimStart = trimStart - mediaOrigin;
    double filterEnd = fileRelativeTrimStart + clipDuration;

    SpliceKit_log(@"[TranscriptDiag] Word Filter: %@", fileName);
    SpliceKit_log(@"[TranscriptDiag]   FCP trimStart=%.2fs, mediaOrigin=%.2fs, clipDuration=%.2fs",
                  trimStart, mediaOrigin, clipDuration);
    SpliceKit_log(@"[TranscriptDiag]   File-relative filter window: %.2fs – %.2fs",
                  fileRelativeTrimStart, filterEnd);
    SpliceKit_log(@"[TranscriptDiag]   Raw words from Parakeet: %lu", (unsigned long)rawCount);
    SpliceKit_log(@"[TranscriptDiag]   Words accepted by filter: %lu", (unsigned long)wordsAccepted);
    SpliceKit_log(@"[TranscriptDiag]   Words rejected: %lu", (unsigned long)(rawCount - wordsAccepted));

    double minTime = [[rawWords[0] valueForKey:@"startTime"] doubleValue];
    double maxTime = [[rawWords[rawCount - 1] valueForKey:@"startTime"] doubleValue];
    SpliceKit_log(@"[TranscriptDiag]   Word time range: %.2fs – %.2fs", minTime, maxTime);

    // Detect coordinate mismatch
    if (wordsAccepted == 0) {
        if (maxTime < fileRelativeTrimStart) {
            SpliceKit_log(@"[TranscriptDiag]   ✗ ALL %lu words are before filter window "
                           "(max word time %.2fs < filter start %.2fs) — coordinate space mismatch",
                          (unsigned long)rawCount, maxTime, fileRelativeTrimStart);
        } else if (minTime > filterEnd) {
            SpliceKit_log(@"[TranscriptDiag]   ✗ ALL %lu words are after filter window "
                           "(min word time %.2fs > filter end %.2fs)",
                          (unsigned long)rawCount, minTime, filterEnd);
        }
    }

    // Check for suspiciously low acceptance rate
    if (rawCount > 10 && wordsAccepted > 0 && wordsAccepted < rawCount / 10) {
        SpliceKit_log(@"[TranscriptDiag]   ⚠ Very low acceptance rate (%.1f%%) — "
                       "trim window may be too narrow",
                      100.0 * wordsAccepted / rawCount);
    }
}

#pragma mark - Apple Speech
void SpliceKitTranscriptDiag_logAppleSpeechState(void) {
    SpliceKit_log(@"[TranscriptDiag] Apple Speech State");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");

    // Check if Speech framework classes are loaded
    Class recognizerClass = objc_getClass("SFSpeechRecognizer");
    Class requestClass = objc_getClass("SFSpeechURLRecognitionRequest");

    SpliceKit_log(@"[TranscriptDiag]   SFSpeechRecognizer: %@",
                  recognizerClass ? @"loaded" : @"NOT LOADED");
    SpliceKit_log(@"[TranscriptDiag]   SFSpeechURLRecognitionRequest: %@",
                  requestClass ? @"loaded" : @"NOT LOADED");

    if (!recognizerClass) {
        SpliceKit_log(@"[TranscriptDiag]   ✗ Speech.framework not available");
        return;
    }

    // Authorization status
    SEL statusSel = NSSelectorFromString(@"authorizationStatus");
    if ([recognizerClass respondsToSelector:statusSel]) {
        NSInteger status = ((NSInteger (*)(Class, SEL))objc_msgSend)(recognizerClass, statusSel);
        NSString *statusName;
        switch (status) {
            case 0: statusName = @"notDetermined"; break;
            case 1: statusName = @"denied"; break;
            case 2: statusName = @"restricted"; break;
            case 3: statusName = @"authorized"; break;
            default: statusName = [NSString stringWithFormat:@"unknown(%ld)", (long)status]; break;
        }
        SpliceKit_log(@"[TranscriptDiag]   Authorization: %@ (%ld)", statusName, (long)status);

        if (status != 3) {
            SpliceKit_log(@"[TranscriptDiag]   ⚠ Not authorized — FCP has no NSSpeechRecognitionUsageDescription, "
                           "so macOS can't show the permission dialog. On-device recognition may still work.");
        }
    }

    // Check recognizer availability
    id recognizer = ((id (*)(id, SEL, id))objc_msgSend)(
        [recognizerClass alloc],
        NSSelectorFromString(@"initWithLocale:"),
        [NSLocale localeWithLocaleIdentifier:@"en-US"]);

    if (recognizer) {
        SEL avail = NSSelectorFromString(@"isAvailable");
        if ([recognizer respondsToSelector:avail]) {
            BOOL isAvailable = ((BOOL (*)(id, SEL))objc_msgSend)(recognizer, avail);
            SpliceKit_log(@"[TranscriptDiag]   Recognizer available (en-US): %@",
                          isAvailable ? @"YES" : @"NO");
        }

        SEL onDevSel = NSSelectorFromString(@"supportsOnDeviceRecognition");
        if ([recognizer respondsToSelector:onDevSel]) {
            BOOL supportsOnDevice = ((BOOL (*)(id, SEL))objc_msgSend)(recognizer, onDevSel);
            SpliceKit_log(@"[TranscriptDiag]   On-device recognition: %@",
                          supportsOnDevice ? @"supported" : @"NOT supported");
        }
    }

    // Check speaker diarization availability (macOS 26+)
    SEL diarSel = NSSelectorFromString(@"setAddsSpeakerAttribution:");
    if (requestClass) {
        id testReq = [[requestClass alloc] init];
        if (testReq && [testReq respondsToSelector:diarSel]) {
            SpliceKit_log(@"[TranscriptDiag]   Speaker diarization: available (macOS 26+)");
        } else {
            SpliceKit_log(@"[TranscriptDiag]   Speaker diarization: not available");
        }
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}

#pragma mark - FCP Native
void SpliceKitTranscriptDiag_logFCPNativeState(NSArray *clipInfos) {
    SpliceKit_log(@"[TranscriptDiag] FCP Native Transcription State");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");

    // Check for FFTranscriptionCoordinator
    Class coordClass = objc_getClass("FFTranscriptionCoordinator");
    SpliceKit_log(@"[TranscriptDiag]   FFTranscriptionCoordinator: %@",
                  coordClass ? @"loaded" : @"NOT LOADED");

    if (coordClass) {
        SEL sharedSel = NSSelectorFromString(@"sharedCoordinator");
        if ([coordClass respondsToSelector:sharedSel]) {
            id coordinator = ((id (*)(Class, SEL))objc_msgSend)(coordClass, sharedSel);
            SpliceKit_log(@"[TranscriptDiag]   Shared coordinator: %@",
                          coordinator ? @"available" : @"nil");
        }
    }

    // Check for AASpeechAnalyzer (FCP's internal ASR engine)
    Class analyzerClass = objc_getClass("AASpeechAnalyzer");
    SpliceKit_log(@"[TranscriptDiag]   AASpeechAnalyzer: %@",
                  analyzerClass ? @"loaded" : @"NOT LOADED");

    // Summarize clips that have .assets (transcription source)
    if (clipInfos) {
        NSUInteger withAssets = 0;
        for (NSDictionary *info in clipInfos) {
            id mediaObj = info[@"mediaObject"];
            if (mediaObj && [mediaObj respondsToSelector:NSSelectorFromString(@"assets")]) {
                withAssets++;
            }
        }
        SpliceKit_log(@"[TranscriptDiag]   Clips with .assets selector: %lu / %lu",
                      (unsigned long)withAssets, (unsigned long)clipInfos.count);
        if (withAssets == 0) {
            SpliceKit_log(@"[TranscriptDiag]   ⚠ No clips have .assets — FCP Native transcription "
                           "may not find any speech analysis data");
        }
    }

    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
}

#pragma mark - Summary
void SpliceKitTranscriptDiag_logSummary(NSString *engineName,
                                         NSTimeInterval totalElapsed,
                                         NSUInteger wordCount,
                                         NSUInteger silenceCount,
                                         NSUInteger clipCount,
                                         NSString *errorMessage) {
    SpliceKit_log(@"[TranscriptDiag] ═══════════════════════════════════════════");
    SpliceKit_log(@"[TranscriptDiag] Transcription Summary");
    SpliceKit_log(@"[TranscriptDiag] ───────────────────────────────────────────");
    SpliceKit_log(@"[TranscriptDiag]   Engine: %@", engineName);
    SpliceKit_log(@"[TranscriptDiag]   Duration: %.2fs", totalElapsed);
    SpliceKit_log(@"[TranscriptDiag]   Clips: %lu", (unsigned long)clipCount);
    SpliceKit_log(@"[TranscriptDiag]   Words: %lu", (unsigned long)wordCount);
    SpliceKit_log(@"[TranscriptDiag]   Silences: %lu", (unsigned long)silenceCount);

    if (errorMessage) {
        SpliceKit_log(@"[TranscriptDiag]   Error: %@", errorMessage);
    }

    // Flag anomalies
    if (wordCount == 0 && !errorMessage) {
        SpliceKit_log(@"[TranscriptDiag]   note: 0 words with no error. "
                       "This is normal for instrumental/music-only audio. "
                       "If speech was expected, check the Word Filter and Parsed Results "
                       "sections above for coordinate mismatches or empty model output.");
    }

    if (wordCount > 0 && silenceCount == 0) {
        SpliceKit_log(@"[TranscriptDiag]   note: No silences detected (continuous speech or "
                       "silence threshold too high)");
    }

    if (totalElapsed > 300) {
        SpliceKit_log(@"[TranscriptDiag]   ⚠ Transcription took >5 minutes — large file or slow model");
    }

    NSString *result = errorMessage ? @"FAILED" : (wordCount > 0 ? @"OK" : @"EMPTY");
    SpliceKit_log(@"[TranscriptDiag]   Result: %@", result);
    SpliceKit_log(@"[TranscriptDiag] ═══════════════════════════════════════════");
}
