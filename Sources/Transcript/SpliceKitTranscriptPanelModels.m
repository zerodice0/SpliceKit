//
//  SpliceKitTranscriptPanelModels.m
//  Manages cached batch transcription results and the word and silence models used by the panel.
//

#import "SpliceKitTranscriptPanelInternal.h"

static NSData *SpliceKitTranscript_indexWordStarts(NSArray<NSDictionary *> *words) {
    NSMutableData *index = [NSMutableData dataWithLength:words.count * sizeof(double)];
    double *times = index.mutableBytes;
    double previous = -INFINITY;
    for (NSUInteger i = 0; i < words.count; i++) {
        double time = [words[i][@"startTime"] doubleValue];
        // Both tools normalize to sorted times. Keep the original traversal if given unsorted output.
        if (!(time >= previous)) return nil;
        times[i] = previous = time;
    }
    return index;
}

static NSUInteger SpliceKitTranscript_wordLowerBound(const double *times, NSUInteger count, double target) {
    NSUInteger lo = 0, hi = count;
    while (lo < hi) {
        NSUInteger mid = lo + (hi - lo) / 2;
        if (times[mid] < target) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

@implementation SpliceKitTranscriptionBatch {
    NSDictionary *_parameters;
    NSString *_toolPath;
    NSMutableDictionary<NSString *, NSString *> *_missKeys;
    NSMutableDictionary<NSString *, NSArray *> *_wordsByFile;
}

- (instancetype)initWithClips:(NSArray<NSDictionary *> *)clips engine:(NSString *)engine
                        model:(NSString *)model speakers:(BOOL)speakers toolPath:(NSString *)toolPath {
    self = [super init];
    if (!self) return nil;
    _parameters = @{@"engine": engine, @"model": model, @"speakers": @(speakers)};
    _toolPath = toolPath;
    _missKeys = [NSMutableDictionary dictionary];
    _wordsByFile = [NSMutableDictionary dictionary];

    NSMutableSet *seen = [NSMutableSet set];
    NSMutableArray *manifest = [NSMutableArray array];
    for (NSDictionary *clip in clips) {
        NSURL *url = clip[@"mediaURL"];
        NSString *file = url.path;
        if (!file.length || [seen containsObject:file]) continue;
        [seen addObject:file];
        NSString *key = [self cacheKeyForFile:file];
        NSArray *words = SpliceKitAnalysisCache_get(key);
        if ([words isKindOfClass:[NSArray class]]) {
            _wordsByFile[file] = words;
        } else {
            [manifest addObject:@{@"file": file}];
            if (key) _missKeys[file] = key;
        }
    }
    _manifestEntries = manifest;
    return self;
}

- (NSString *)cacheKeyForFile:(NSString *)file {
    return SpliceKitAnalysisCache_key(@"transcript", file, _parameters, _toolPath);
}

- (NSData *)runTask:(NSTask *)task standardError:(NSData **)standardError
       onDiagnostic:(void (^)(NSData *))onDiagnostic {
    NSPipe *output = [NSPipe pipe], *errors = [NSPipe pipe];
    task.standardOutput = output;
    task.standardError = errors;
    [task launch];

    NSMutableData *stderrData = [NSMutableData data];
    __block NSException *readerException = nil;
    dispatch_group_t readers = dispatch_group_create();
    dispatch_group_async(readers, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileHandle *handle = errors.fileHandleForReading;
        @try {
            for (;;) {
                @autoreleasepool {
                    NSData *chunk = handle.availableData;
                    if (chunk.length == 0) break;
                    [stderrData appendData:chunk];
                    // A diagnostic callback must not stop draining the pipe.
                    if (!readerException) {
                        @try {
                            onDiagnostic(chunk);
                        } @catch (NSException *e) {
                            readerException = e;
                        }
                    }
                }
            }
        } @catch (NSException *e) {
            readerException = e;
            [handle closeAndReturnError:nil];
        }
    });

    NSData *stdoutData = [output.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    dispatch_group_wait(readers, DISPATCH_TIME_FOREVER);
    if (readerException) @throw readerException;
    *standardError = stderrData;
    return stdoutData;
}

- (void)mergeResults:(NSArray<NSDictionary *> *)results standardError:(NSData *)standardError
      cacheEmptyWords:(BOOL)cacheEmptyWords {
    NSMutableArray<NSString *> *diarizationFailures = nil;
    BOOL diarizerAvailable = YES;
    if ([_parameters[@"speakers"] boolValue]) {
        // Parakeet reports diarization failures only on stderr, then emits words without speakers.
        NSString *diagnostics = [[NSString alloc] initWithData:standardError encoding:NSUTF8StringEncoding];
        diarizerAvailable = diagnostics != nil;
        for (NSString *line in [diagnostics componentsSeparatedByString:@"\n"]) {
            if ([line hasPrefix:@"ERROR:Speaker detection model failed to load:"]) {
                diarizerAvailable = NO;
                break;
            }
            if ([line hasPrefix:@"ERROR:Diarization failed for "]) {
                if (!diarizationFailures) diarizationFailures = [NSMutableArray array];
                [diarizationFailures addObject:line];
            }
        }
    }

    for (NSDictionary *result in results) {
        NSString *file = result[@"file"];
        NSArray *words = result[@"words"];
        if (!file || ![words isKindOfClass:[NSArray class]]) continue;
        _wordsByFile[file] = words;
        if (!diarizerAvailable || result[@"error"] || (!cacheEmptyWords && words.count == 0)) continue;

        if (diarizationFailures.count) {
            NSString *prefix = [NSString stringWithFormat:@"ERROR:Diarization failed for %@: ", file.lastPathComponent];
            BOOL failed = NO;
            for (NSString *line in diarizationFailures) {
                if ([line hasPrefix:prefix]) { failed = YES; break; }
            }
            // If another source has the same basename, a label proves this one succeeded.
            if (failed) {
                for (NSDictionary *word in words) {
                    if (word[@"speaker"]) { failed = NO; break; }
                }
                if (failed) continue;
            }
        }
        NSString *key = _missKeys[file];
        if (key && [key isEqualToString:[self cacheKeyForFile:file]]) {
            SpliceKitAnalysisCache_put(key, words);
        }
    }
}

- (void)appendWordsForClips:(NSArray<NSDictionary *> *)clips
                        to:(NSMutableArray<SpliceKitTranscriptWord *> *)words
             forTranscript:(BOOL)forTranscript {
    NSMutableDictionary<NSString *, NSData *> *startTimes = [NSMutableDictionary dictionary];
    for (NSDictionary *clip in clips) {
        NSURL *url = clip[@"mediaURL"];
        NSString *path = url.path, *fileName = url.lastPathComponent;
        double trimStart = [clip[@"trimStart"] doubleValue];
        double mediaOrigin = [clip[@"mediaOrigin"] doubleValue];
        double duration = [clip[@"duration"] doubleValue];
        NSArray *rawWords = _wordsByFile[path];
        if (!rawWords && forTranscript) {
            SpliceKit_log(@"[Transcript] No results for %@", fileName);
            continue;
        }

        // The transcriber returns file-relative times, while FCP's trim includes the media timecode.
        double lower = trimStart - mediaOrigin, upper = lower + duration;
        NSUInteger count = rawWords.count;
        if (forTranscript && count) {
            double first = [[rawWords[0] valueForKey:@"startTime"] doubleValue];
            double last = [[rawWords[count - 1] valueForKey:@"startTime"] doubleValue];
            SpliceKit_log(@"[Transcript] %@ — %lu raw words (%.2fs-%.2fs), filter window: %.2fs-%.2fs (mediaOrigin=%.2fs)",
                fileName, (unsigned long)count, first, last, lower, upper, mediaOrigin);
        }

        NSUInteger before = words.count;
        if (count && lower < upper) {
            NSData *index = startTimes[path];
            if (!index) startTimes[path] = index = SpliceKitTranscript_indexWordStarts(rawWords) ?: [NSData data];
            const double *times = index.length ? index.bytes : NULL;
            NSUInteger first = times ? SpliceKitTranscript_wordLowerBound(times, count, lower) : 0;
            double timelineStart = [clip[@"timelineStart"] doubleValue];
            NSString *handle = clip[@"handle"];
            for (NSUInteger i = first; i < count; i++) {
                NSDictionary *raw = rawWords[i];
                double start = times ? times[i] : [raw[@"startTime"] doubleValue];
                if (times && start >= upper) break;
                if (!(start >= lower && start < upper)) continue;

                SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                word.text = SpliceKit_jsonString(raw[@"word"]) ?: @"";
                word.startTime = timelineStart + (start - lower);
                word.duration = MIN([raw[@"endTime"] doubleValue] - start, upper - start);
                word.confidence = [raw[@"confidence"] doubleValue];
                word.clipHandle = handle;
                word.clipTimelineStart = timelineStart;
                word.sourceMediaOffset = trimStart;
                word.sourceMediaTime = start + mediaOrigin;
                word.sourceMediaPath = path;
                if (forTranscript) {
                    NSString *speaker = SpliceKit_jsonString(raw[@"speaker"]) ?: @"Unknown";
                    if (speaker.length <= 3 && [speaker hasPrefix:@"S"]) {
                        speaker = [NSString stringWithFormat:@"Speaker %@", [speaker substringFromIndex:1]];
                    }
                    word.speaker = speaker;
                } else {
                    word.endTime = word.startTime + word.duration;
                }
                [words addObject:word];
            }
        }

        NSUInteger added = words.count - before;
        if (forTranscript) {
            SpliceKit_log(@"[Transcript] Parakeet got %lu words from %@", (unsigned long)added, fileName);
        }
        SpliceKitTranscriptDiag_logWordFiltering(fileName, rawWords, trimStart, mediaOrigin, duration, added);
    }
}

- (void)logUncachedFilesWithoutWords {
    for (NSDictionary *entry in self.manifestEntries) {
        NSString *file = entry[@"file"];
        if (_wordsByFile[file].count == 0) {
            SpliceKit_log(@"[Transcript] CoreML warning; Parakeet returned no words for %@", file);
        }
    }
}

@end

#pragma mark - SpliceKitTranscriptWord

@implementation SpliceKitTranscriptWord

- (instancetype)init {
    self = [super init];
    if (self) {
        _speaker = @"Unknown";
    }
    return self;
}

- (double)endTime {
    return _startTime + _duration;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"Word[%lu]: \"%@\" %.2f-%.2f (conf:%.0f%% speaker:%@)",
            (unsigned long)_wordIndex, _text, _startTime, self.endTime, _confidence * 100, _speaker];
}

@end

#pragma mark - SpliceKitTranscriptSilence

@implementation SpliceKitTranscriptSilence

- (NSString *)description {
    return [NSString stringWithFormat:@"Silence: %.2f-%.2f (%.2fs) after word %lu",
            _startTime, _endTime, _duration, (unsigned long)_afterWordIndex];
}

@end

NSDictionary *SpliceKitTranscript_wordToDictionary(SpliceKitTranscriptWord *word) {
    if (!word) return @{};
    return @{
        @"index": @(word.wordIndex),
        @"text": word.text ?: @"",
        @"startTime": @(word.startTime),
        @"duration": @(word.duration),
        @"endTime": @(word.endTime),
        @"confidence": @(word.confidence),
        @"speaker": word.speaker ?: @"Unknown",
        @"clipHandle": word.clipHandle ?: @"",
        @"clipTimelineStart": @(word.clipTimelineStart),
        @"sourceMediaOffset": @(word.sourceMediaOffset),
        @"sourceMediaTime": @(word.sourceMediaTime),
        @"sourceMediaPath": word.sourceMediaPath ?: @"",
    };
}

SpliceKitTranscriptWord *SpliceKitTranscript_wordFromDictionary(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
    word.text = SpliceKit_jsonString(dict[@"text"]) ?: @"";
    word.startTime = [SpliceKit_jsonNumber(dict[@"startTime"]) doubleValue];
    word.duration = [SpliceKit_jsonNumber(dict[@"duration"]) doubleValue];
    word.confidence = [SpliceKit_jsonNumber(dict[@"confidence"]) doubleValue];
    word.wordIndex = [SpliceKit_jsonNumber(dict[@"index"]) unsignedIntegerValue];
    NSString *spk = SpliceKit_jsonString(dict[@"speaker"]) ?: @"Unknown";
    if (spk.length <= 3 && [spk hasPrefix:@"S"]) {
        spk = [NSString stringWithFormat:@"Speaker %@", [spk substringFromIndex:1]];
    }
    word.speaker = spk;
    word.clipHandle = SpliceKit_jsonString(dict[@"clipHandle"]);
    word.clipTimelineStart = [SpliceKit_jsonNumber(dict[@"clipTimelineStart"]) doubleValue];
    word.sourceMediaOffset = [SpliceKit_jsonNumber(dict[@"sourceMediaOffset"]) doubleValue];
    word.sourceMediaTime = [SpliceKit_jsonNumber(dict[@"sourceMediaTime"]) doubleValue];
    word.sourceMediaPath = SpliceKit_jsonString(dict[@"sourceMediaPath"]);
    return word;
}

NSDictionary *SpliceKitTranscript_silenceToDictionary(SpliceKitTranscriptSilence *silence) {
    if (!silence) return @{};
    return @{
        @"startTime": @(silence.startTime),
        @"endTime": @(silence.endTime),
        @"duration": @(silence.duration),
        @"afterWordIndex": @(silence.afterWordIndex),
    };
}

SpliceKitTranscriptSilence *SpliceKitTranscript_silenceFromDictionary(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
    silence.startTime = [SpliceKit_jsonNumber(dict[@"startTime"]) doubleValue];
    silence.endTime = [SpliceKit_jsonNumber(dict[@"endTime"]) doubleValue];
    silence.duration = [SpliceKit_jsonNumber(dict[@"duration"]) doubleValue];
    silence.afterWordIndex = [SpliceKit_jsonNumber(dict[@"afterWordIndex"]) unsignedIntegerValue];
    return silence;
}
