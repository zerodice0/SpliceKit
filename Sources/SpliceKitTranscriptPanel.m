//
//  SpliceKitTranscriptPanel.m
//  Text-based video editing — think Premiere Pro's text panel but inside FCP.
//
//  This creates a floating panel that transcribes all clips on the timeline,
//  then lets you edit the video by editing the text. Delete a word and the
//  corresponding video segment gets blade'd and removed. Drag words to reorder
//  clips. Click a word to jump the playhead there.
//
//  Supports multiple transcription engines:
//  - Parakeet v3: NVIDIA's TDT 0.6B model via FluidAudio, 25 languages, runs on-device
//  - Parakeet v2: English-optimized variant
//  - Apple Speech: SFSpeechRecognizer, slower but handles some edge cases better
//  - FCP Native: FCP's built-in AASpeechAnalyzer
//
//  The panel also detects silences between words and shows them as [...] markers.
//  You can batch-delete all silences to tighten up the edit.
//

#import "SpliceKitTranscriptPanel.h"
#import "SpliceKitAnalysisCache.h"
#import "SpliceKitTranscriptDiagnostics.h"
#import "SpliceKitTimelineEdit.h"
#import "SpliceKit.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

// x86_64 ABI requires objc_msgSend_stret for struct returns > 16 bytes.
// ARM64 returns all structs through objc_msgSend (no _stret variant exists).
#if defined(__x86_64__)
#define STRET_MSG objc_msgSend_stret
#else
#define STRET_MSG objc_msgSend
#endif

// FCP doesn't link against Speech.framework, so we load it at runtime.
// This avoids a hard dependency — if the framework isn't available (unlikely
// on macOS, but still), we just fall back to other engines.
static Class SFSpeechRecognizerClass = nil;
static Class SFSpeechURLRecognitionRequestClass = nil;

static void SpliceKitTranscript_loadSpeechFramework(void) {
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
static BOOL SpliceKitTranscript_isSpeakerDiarizationAvailable(void) {
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    // macOS 26 (Darwin 25.x) added SFSpeechRecognitionRequest.addsSpeakerAttribution
    return v.majorVersion >= 26;
}

#pragma mark - Timecode Formatting

static NSString *SpliceKitTranscript_timecodeFromSeconds(double seconds, double fps) {
    if (fps <= 0) fps = 24;
    if (seconds < 0) seconds = 0;
    int totalFrames = (int)(seconds * fps + 0.5);
    int fpsInt = (int)(fps + 0.5);
    if (fpsInt <= 0) fpsInt = 24;
    int frames = totalFrames % fpsInt;
    int totalSecs = totalFrames / fpsInt;
    int secs = totalSecs % 60;
    int mins = (totalSecs / 60) % 60;
    int hours = totalSecs / 3600;
    return [NSString stringWithFormat:@"%02d:%02d:%02d:%02d", hours, mins, secs, frames];
}

static void SpliceKitTranscript_appendText(NSMutableAttributedString *target, NSString *text, NSDictionary *attrs) {
    NSRange range = NSMakeRange(target.length, text.length);
    if (range.length == 0) return;
    [target.mutableString appendString:text];
    [target setAttributes:attrs range:range];
}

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
    dispatch_group_t readers = dispatch_group_create();
    dispatch_group_async(readers, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileHandle *handle = errors.fileHandleForReading;
        for (;;) {
            @autoreleasepool {
                NSData *chunk = handle.availableData;
                if (chunk.length == 0) break;
                [stderrData appendData:chunk];
                onDiagnostic(chunk);
            }
        }
    });

    NSData *stdoutData = [output.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    dispatch_group_wait(readers, DISPATCH_TIME_FOREVER);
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
                word.text = raw[@"word"];
                word.startTime = timelineStart + (start - lower);
                word.duration = MIN([raw[@"endTime"] doubleValue] - start, upper - start);
                word.confidence = [raw[@"confidence"] doubleValue];
                word.clipHandle = handle;
                word.clipTimelineStart = timelineStart;
                word.sourceMediaOffset = trimStart;
                word.sourceMediaTime = start + mediaOrigin;
                word.sourceMediaPath = path;
                if (forTranscript) {
                    NSString *speaker = raw[@"speaker"] ?: @"Unknown";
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

static NSDictionary *SpliceKitTranscript_wordToDictionary(SpliceKitTranscriptWord *word) {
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

static SpliceKitTranscriptWord *SpliceKitTranscript_wordFromDictionary(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
    word.text = dict[@"text"] ?: @"";
    word.startTime = [dict[@"startTime"] doubleValue];
    word.duration = [dict[@"duration"] doubleValue];
    word.endTime = [dict[@"endTime"] doubleValue];
    if (word.endTime <= word.startTime) word.endTime = word.startTime + word.duration;
    word.confidence = [dict[@"confidence"] doubleValue];
    word.wordIndex = [dict[@"index"] unsignedIntegerValue];
    NSString *spk = dict[@"speaker"] ?: @"Unknown";
    if (spk.length <= 3 && [spk hasPrefix:@"S"]) {
        spk = [NSString stringWithFormat:@"Speaker %@", [spk substringFromIndex:1]];
    }
    word.speaker = spk;
    word.clipHandle = dict[@"clipHandle"];
    word.clipTimelineStart = [dict[@"clipTimelineStart"] doubleValue];
    word.sourceMediaOffset = [dict[@"sourceMediaOffset"] doubleValue];
    word.sourceMediaTime = [dict[@"sourceMediaTime"] doubleValue];
    word.sourceMediaPath = dict[@"sourceMediaPath"];
    return word;
}

static NSDictionary *SpliceKitTranscript_silenceToDictionary(SpliceKitTranscriptSilence *silence) {
    if (!silence) return @{};
    return @{
        @"startTime": @(silence.startTime),
        @"endTime": @(silence.endTime),
        @"duration": @(silence.duration),
        @"afterWordIndex": @(silence.afterWordIndex),
    };
}

static SpliceKitTranscriptSilence *SpliceKitTranscript_silenceFromDictionary(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
    silence.startTime = [dict[@"startTime"] doubleValue];
    silence.endTime = [dict[@"endTime"] doubleValue];
    silence.duration = [dict[@"duration"] doubleValue];
    silence.afterWordIndex = [dict[@"afterWordIndex"] unsignedIntegerValue];
    return silence;
}

#pragma mark - Forward Declarations

@interface SpliceKitTranscriptPanel (TextViewCallbacks)
- (void)handleClickAtCharIndex:(NSUInteger)charIdx;
- (void)handleDeleteKeyInTextView;
- (void)handleDropOfWordStart:(NSUInteger)srcStart count:(NSUInteger)srcCount atCharIndex:(NSUInteger)charIdx;
- (NSUInteger)wordIndexAtCharIndex:(NSUInteger)charIdx;
- (NSRange)selectedWordRange;
- (void)focusSearchField;
@end

static NSPasteboardType const SpliceKitTranscriptWordDragType = @"com.splicekit.transcript.words";

// We attach custom attributes to spans of text in the NSTextView so we can
// figure out what the user clicked on or selected. Each word, silence marker,
// and speaker label gets tagged with its index into our data model.
static NSString *const FCPAttrItemType = @"FCPItemType";
static NSString *const FCPAttrWordIndex = @"FCPWordIndex";
static NSString *const FCPAttrSilenceIndex = @"FCPSilenceIndex";
static NSString *const FCPAttrSpeakerName = @"FCPSpeakerName";
static NSString *const FCPAttrSegmentStartIndex = @"FCPSegmentStartIndex";
static NSString *const FCPAttrSegmentEndIndex = @"FCPSegmentEndIndex";

#pragma mark - Custom Text View for Transcript
//
// We subclass NSTextView to intercept mouse and keyboard events.
// Clicks jump the playhead. Drags reorder clips. Delete key removes
// video segments. Spacebar and J/K/L get forwarded to FCP for transport control.
//

@interface SpliceKitTranscriptTextView : NSTextView <NSDraggingSource>
@property (nonatomic, weak) SpliceKitTranscriptPanel *transcriptPanel;
@property (nonatomic) BOOL isDragging;
@property (nonatomic) NSPoint dragOrigin;
@end

@implementation SpliceKitTranscriptTextView

- (void)awakeFromNib {
    [super awakeFromNib];
    [self registerForDraggedTypes:@[SpliceKitTranscriptWordDragType]];
}

- (void)setupDragTypes {
    [self registerForDraggedTypes:@[SpliceKitTranscriptWordDragType]];
}

- (void)mouseDown:(NSEvent *)event {
    self.dragOrigin = [self convertPoint:event.locationInWindow fromView:nil];
    self.isDragging = NO;

    // If clicking inside an existing selection, prepare for potential drag
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSUInteger charIdx = [self characterIndexForInsertionAtPoint:point];
    NSRange sel = self.selectedRange;
    if (sel.length > 0 && charIdx >= sel.location && charIdx < NSMaxRange(sel)) {
        return;
    }

    // Normal click — let NSTextView handle selection, then jump playhead
    [super mouseDown:event];
    charIdx = [self characterIndexForInsertionAtPoint:point];
    [self.transcriptPanel handleClickAtCharIndex:charIdx];
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat dx = point.x - self.dragOrigin.x;
    CGFloat dy = point.y - self.dragOrigin.y;

    // Check drag threshold (5px)
    if (!self.isDragging && (dx*dx + dy*dy) > 25) {
        NSRange sel = self.selectedRange;
        if (sel.length > 0) {
            self.isDragging = YES;
            [self startDragFromSelection:event];
            return;
        }
    }

    if (!self.isDragging) {
        [super mouseDragged:event];
    }
}

- (void)mouseUp:(NSEvent *)event {
    if (!self.isDragging) {
        NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
        NSUInteger charIdx = [self characterIndexForInsertionAtPoint:point];
        NSRange sel = self.selectedRange;
        if (sel.length > 0 && charIdx >= sel.location && charIdx < NSMaxRange(sel)) {
            [self.transcriptPanel handleClickAtCharIndex:charIdx];
        }
    }
    self.isDragging = NO;
    [super mouseUp:event];
}

- (void)startDragFromSelection:(NSEvent *)event {
    NSRange sel = self.selectedRange;
    if (sel.length == 0) return;

    NSRange wordRange = [self.transcriptPanel selectedWordRange];
    if (wordRange.length == 0) return;

    NSString *data = [NSString stringWithFormat:@"%lu,%lu",
        (unsigned long)wordRange.location, (unsigned long)wordRange.length];
    NSPasteboardItem *pbItem = [[NSPasteboardItem alloc] init];
    [pbItem setString:data forType:SpliceKitTranscriptWordDragType];

    NSString *dragText = [[self.textStorage string] substringWithRange:sel];

    NSDraggingItem *dragItem = [[NSDraggingItem alloc] initWithPasteboardWriter:pbItem];

    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:16],
        NSForegroundColorAttributeName: [NSColor labelColor],
        NSBackgroundColorAttributeName: [NSColor colorWithCalibratedRed:0.2 green:0.5 blue:1.0 alpha:0.3],
    };
    NSAttributedString *dragAttr = [[NSAttributedString alloc] initWithString:dragText attributes:attrs];
    NSSize textSize = [dragAttr size];
    textSize.width = MIN(textSize.width, 300);
    textSize.height = MAX(textSize.height, 20);
    NSImage *dragImage = [[NSImage alloc] initWithSize:textSize];
    [dragImage lockFocus];
    [dragAttr drawInRect:NSMakeRect(0, 0, textSize.width, textSize.height)];
    [dragImage unlockFocus];

    NSPoint dragPoint = [self convertPoint:event.locationInWindow fromView:nil];
    [dragItem setDraggingFrame:NSMakeRect(dragPoint.x, dragPoint.y - textSize.height,
                                           textSize.width, textSize.height)
                      contents:dragImage];

    [self beginDraggingSessionWithItems:@[dragItem] event:event source:self];
}

// NSDraggingSource
- (NSDragOperation)draggingSession:(NSDraggingSession *)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    return NSDragOperationMove;
}

- (void)draggingSession:(NSDraggingSession *)session
           endedAtPoint:(NSPoint)screenPoint
              operation:(NSDragOperation)operation {
    self.isDragging = NO;
}

// NSDraggingDestination
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    if ([pb availableTypeFromArray:@[SpliceKitTranscriptWordDragType]]) {
        return NSDragOperationMove;
    }
    return NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    if ([pb availableTypeFromArray:@[SpliceKitTranscriptWordDragType]]) {
        NSPoint point = [self convertPoint:[sender draggingLocation] fromView:nil];
        NSUInteger charIdx = [self characterIndexForInsertionAtPoint:point];
        [self setSelectedRange:NSMakeRange(charIdx, 0)];
        return NSDragOperationMove;
    }
    return NSDragOperationNone;
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    return YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    NSString *data = [pb stringForType:SpliceKitTranscriptWordDragType];
    if (!data) return NO;

    NSArray *parts = [data componentsSeparatedByString:@","];
    if (parts.count != 2) return NO;

    NSUInteger srcStart = [parts[0] integerValue];
    NSUInteger srcCount = [parts[1] integerValue];

    NSPoint point = [self convertPoint:[sender draggingLocation] fromView:nil];
    NSUInteger charIdx = [self characterIndexForInsertionAtPoint:point];

    [self.transcriptPanel handleDropOfWordStart:srcStart count:srcCount atCharIndex:charIdx];
    return YES;
}

- (void)keyDown:(NSEvent *)event {
    // Backspace / forward-delete → word deletion
    if (event.keyCode == 51 || event.keyCode == 117) {
        [self.transcriptPanel handleDeleteKeyInTextView];
        return;
    }

    // Spacebar and transport keys (J/K/L) → forward to FCP via responder chain
    NSString *chars = event.charactersIgnoringModifiers;
    if ([chars isEqualToString:@" "] ||
        [chars isEqualToString:@"j"] || [chars isEqualToString:@"k"] || [chars isEqualToString:@"l"]) {
        if ([chars isEqualToString:@" "]) {
            [[NSApp mainWindow] makeKeyWindow];
            ((BOOL (*)(id, SEL, SEL, id, id))objc_msgSend)(
                [NSApp class] == nil ? nil : NSApp,
                @selector(sendAction:to:from:),
                NSSelectorFromString(@"playPause:"), nil, nil);
        } else {
            [[NSApp mainWindow] makeKeyWindow];
            [NSApp sendEvent:event];
        }
        return;
    }

    // Arrow keys → let NSTextView handle for cursor/selection
    if (event.keyCode >= 123 && event.keyCode <= 126) {
        [super keyDown:event];
        return;
    }

    // Cmd+A (select all), Cmd+Z (undo), Cmd+F (find) → pass through
    if (event.modifierFlags & NSEventModifierFlagCommand) {
        // Cmd+F → focus search field
        if ([chars isEqualToString:@"f"]) {
            [self.transcriptPanel focusSearchField];
            return;
        }
        [super keyDown:event];
        return;
    }

    // Block all other typing
    NSBeep();
}

@end

#pragma mark - SpliceKitTranscriptPanel Private
//
// Same CMTime struct trick as in SpliceKitServer.m — we define our own copy
// so we can read struct return values from objc_msgSend without linking CoreMedia.
//

typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } SpliceKitTranscript_CMTime;
typedef struct { SpliceKitTranscript_CMTime start; SpliceKitTranscript_CMTime duration; } SpliceKitTranscript_CMTimeRange;

static double CMTimeToSeconds(SpliceKitTranscript_CMTime t) {
    return (t.timescale > 0) ? (double)t.value / t.timescale : 0;
}

static NSUInteger SpliceKitTranscript_wordIndexAtTime(NSArray<SpliceKitTranscriptWord *> *words,
                                                       double time, BOOL searchable) {
    if (searchable) {
        // Find the first word whose end is after time, including overlapping words.
        NSUInteger lo = 0, hi = words.count;
        while (lo < hi) {
            NSUInteger mid = lo + (hi - lo) / 2;
            if (words[mid].endTime <= time) lo = mid + 1;
            else hi = mid;
        }
        if (lo < words.count && words[lo].startTime <= time && time < words[lo].endTime) return lo;
    } else {
        // Nested timings can have out-of-order ends even with sorted starts.
        for (NSUInteger i = 0; i < words.count; i++) {
            SpliceKitTranscriptWord *word = words[i];
            if (word.startTime <= time && time < word.endTime) return i;
        }
    }
    return NSNotFound;
}

static NSUInteger SpliceKitTranscript_lowerBoundChar(NSArray<SpliceKitTranscriptWord *> *words,
                                                     NSUInteger index, BOOL insertion) {
    NSUInteger lo = 0, hi = words.count;
    while (lo < hi) {
        NSUInteger mid = lo + (hi - lo) / 2;
        NSRange range = words[mid].textRange;
        if (NSMaxRange(range) <= index && (!insertion || range.location < index)) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

@interface SpliceKitTranscriptPanel () <NSTextViewDelegate, NSWindowDelegate, NSSearchFieldDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) SpliceKitTranscriptTextView *textView;
@property (nonatomic, strong) NSTextStorage *transcriptStorage;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, strong) NSButton *refreshButton;
@property (nonatomic, strong) NSTimer *playheadTimer;

// Search & Filter UI
@property (nonatomic, strong) NSSearchField *searchField;
@property (nonatomic, strong) NSPopUpButton *filterPopup;
@property (nonatomic, strong) NSButton *deleteResultsButton;
@property (nonatomic, strong) NSButton *deleteSilencesButton;
@property (nonatomic, strong) NSTextField *resultCountLabel;
@property (nonatomic, strong) NSButton *prevResultButton;
@property (nonatomic, strong) NSButton *nextResultButton;

// Data
@property (nonatomic, readwrite) SpliceKitTranscriptStatus status;
@property (nonatomic, readwrite, strong) NSMutableArray<SpliceKitTranscriptWord *> *mutableWords;
@property (nonatomic, readwrite, strong) NSMutableArray<SpliceKitTranscriptSilence *> *mutableSilences;
@property (nonatomic, readwrite, copy) NSString *fullText;
@property (nonatomic, readwrite, copy) NSString *errorMessage;

// Transcription tracking
@property (nonatomic, strong) NSMutableArray *pendingTranscriptions;
@property (nonatomic) NSUInteger completedTranscriptions;
@property (nonatomic) NSUInteger totalTranscriptions;
@property (nonatomic) BOOL suppressTextViewCallbacks;

// Search state
@property (nonatomic, strong) NSMutableArray<NSValue *> *searchResultRanges; // NSRange values
@property (nonatomic) NSInteger currentSearchIndex;
@property (nonatomic, copy) NSString *currentSearchQuery;
@property (nonatomic, copy) NSString *currentFilter; // "all", "pauses", "lowConfidence"

// Progress bar
@property (nonatomic, strong) NSProgressIndicator *progressBar;

// Playhead tracking — stores the last highlighted word range to avoid clearing the whole document
@property (nonatomic) NSRange lastPlayheadHighlightRange;
@property (nonatomic) BOOL wordTimesSearchable;

// Options menu
@property (nonatomic, strong) NSPopUpButton *enginePopup;
// parakeetModelVersion is declared in the public header so the transcript.setEngine RPC can set it.

// Speaker diarization (macOS 26+)
@property (nonatomic, strong) NSButton *speakerDetectionCheckbox;
@property (nonatomic) BOOL speakerDetectionEnabled;

// Frame rate for timecodes
@property (nonatomic) double frameRate;
@property (nonatomic) BOOL suppressPersistenceWrites;
@property (nonatomic, copy) NSString *lastRestoredSequenceKey;
@end

@implementation SpliceKitTranscriptPanel

#pragma mark - Singleton

+ (instancetype)sharedPanel {
    static SpliceKitTranscriptPanel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SpliceKitTranscriptPanel alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _status = SpliceKitTranscriptStatusIdle;
        _mutableWords = [NSMutableArray array];
        _mutableSilences = [NSMutableArray array];
        _pendingTranscriptions = [NSMutableArray array];
        _searchResultRanges = [NSMutableArray array];
        _currentSearchIndex = -1;
        _currentFilter = @"all";
        _silenceThreshold = 0.3; // 300ms default
        _frameRate = 24.0;
        _engine = SpliceKitTranscriptEngineParakeet; // Default to Parakeet (fastest, most accurate)
        _parakeetModelVersion = @"v3"; // v3 = multilingual, v2 = English-optimized
        _lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);

        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationWillTerminateNotification
            object:nil queue:nil usingBlock:^(NSNotification *note) {
                [self stopPlayheadTimer];
                [self.panel orderOut:nil];
            }];
    }
    return self;
}

#pragma mark - Panel UI Setup

- (void)setupPanelIfNeeded {
    if (self.panel) return;

    SpliceKit_log(@"[Transcript] Setting up panel UI");

    // Create floating panel — wider for segment layout
    NSRect frame = NSMakeRect(100, 150, 620, 700);
    NSUInteger styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                           NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;

    self.panel = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:styleMask
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"Transcript Editor";
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = NO;
    self.panel.hidesOnDeactivate = NO;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.minSize = NSMakeSize(420, 350);
    self.panel.delegate = self;
    self.panel.releasedWhenClosed = NO;

    // Dark appearance to match FCP
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    NSView *content = self.panel.contentView;
    content.wantsLayer = YES;

    // ──── Row 1: Search + Filter + Transcribe ────
    NSView *row1 = [[NSView alloc] init];
    row1.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:row1];

    // Search field
    self.searchField = [[NSSearchField alloc] init];
    self.searchField.translatesAutoresizingMaskIntoConstraints = NO;
    self.searchField.placeholderString = @"Search transcript...";
    self.searchField.delegate = self;
    self.searchField.sendsSearchStringImmediately = YES;
    self.searchField.sendsWholeSearchString = NO;
    [row1 addSubview:self.searchField];

    // Filter popup
    self.filterPopup = [[NSPopUpButton alloc] init];
    self.filterPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.filterPopup addItemsWithTitles:@[@"All", @"Pauses", @"Low Confidence"]];
    self.filterPopup.target = self;
    self.filterPopup.action = @selector(filterChanged:);
    [self.filterPopup setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.filterPopup];

    // Engine selector
    self.enginePopup = [[NSPopUpButton alloc] init];
    self.enginePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.enginePopup addItemsWithTitles:@[@"FCP Native", @"Apple Speech", @"Parakeet v3", @"Parakeet v2"]];
    self.enginePopup.target = self;
    self.enginePopup.action = @selector(engineChanged:);
    self.enginePopup.font = [NSFont systemFontOfSize:11];
    self.enginePopup.controlSize = NSControlSizeSmall;
    [self.enginePopup setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.enginePopup selectItemAtIndex:2]; // Default to Parakeet v3
    [row1 addSubview:self.enginePopup];

    // Speaker detection checkbox
    self.speakerDetectionCheckbox = [NSButton checkboxWithTitle:@"Speakers"
                                                        target:self
                                                        action:@selector(speakerDetectionToggled:)];
    self.speakerDetectionCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    self.speakerDetectionCheckbox.font = [NSFont systemFontOfSize:11];
    self.speakerDetectionCheckbox.controlSize = NSControlSizeSmall;
    [self.speakerDetectionCheckbox setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.speakerDetectionCheckbox];
    // Initial state: disabled when FCP Native is default engine
    [self updateSpeakerCheckboxState];

    // Transcribe button
    self.refreshButton = [NSButton buttonWithTitle:@"Transcribe"
                                            target:self
                                            action:@selector(refreshClicked:)];
    self.refreshButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.refreshButton.bezelStyle = NSBezelStyleRounded;
    [self.refreshButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row1 addSubview:self.refreshButton];

    // ──── Row 2: Delete buttons + Status/Spinner + Result nav ────
    NSView *row2 = [[NSView alloc] init];
    row2.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:row2];

    // Delete results button
    self.deleteResultsButton = [NSButton buttonWithTitle:@"Delete"
                                                  target:self
                                                  action:@selector(deleteResultsClicked:)];
    self.deleteResultsButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.deleteResultsButton.bezelStyle = NSBezelStyleRounded;
    self.deleteResultsButton.image = [NSImage imageWithSystemSymbolName:@"trash" accessibilityDescription:@"Delete"];
    self.deleteResultsButton.imagePosition = NSImageLeading;
    self.deleteResultsButton.enabled = NO;
    [self.deleteResultsButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.deleteResultsButton];

    // Delete silences button
    self.deleteSilencesButton = [NSButton buttonWithTitle:@"Delete Silences"
                                                   target:self
                                                   action:@selector(deleteSilencesClicked:)];
    self.deleteSilencesButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.deleteSilencesButton.bezelStyle = NSBezelStyleRounded;
    self.deleteSilencesButton.enabled = NO;
    [self.deleteSilencesButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.deleteSilencesButton];

    // Status label + spinner
    self.statusLabel = [NSTextField labelWithString:@"Ready"];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [NSFont systemFontOfSize:11];
    self.statusLabel.textColor = [NSColor secondaryLabelColor];
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.statusLabel];

    self.spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.hidden = YES;
    [row2 addSubview:self.spinner];

    // Result count
    self.resultCountLabel = [NSTextField labelWithString:@""];
    self.resultCountLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.resultCountLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.resultCountLabel.textColor = [NSColor secondaryLabelColor];
    self.resultCountLabel.alignment = NSTextAlignmentRight;
    [self.resultCountLabel setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row2 addSubview:self.resultCountLabel];

    // Prev/Next buttons
    self.prevResultButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"chevron.up" accessibilityDescription:@"Previous"]
                                               target:self
                                               action:@selector(prevResultClicked:)];
    self.prevResultButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.prevResultButton.bezelStyle = NSBezelStyleRounded;
    self.prevResultButton.bordered = NO;
    self.prevResultButton.enabled = NO;
    [row2 addSubview:self.prevResultButton];

    self.nextResultButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"chevron.down" accessibilityDescription:@"Next"]
                                               target:self
                                               action:@selector(nextResultClicked:)];
    self.nextResultButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.nextResultButton.bezelStyle = NSBezelStyleRounded;
    self.nextResultButton.bordered = NO;
    self.nextResultButton.enabled = NO;
    [row2 addSubview:self.nextResultButton];

    // ──── Progress bar (hidden by default, shown during transcription) ────
    self.progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progressBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressBar.style = NSProgressIndicatorStyleBar;
    self.progressBar.controlSize = NSControlSizeSmall;
    self.progressBar.indeterminate = NO;
    self.progressBar.minValue = 0;
    self.progressBar.maxValue = 1.0;
    self.progressBar.doubleValue = 0;
    self.progressBar.hidden = YES;
    [content addSubview:self.progressBar];

    // ──── Scroll view with text view ────
    // Create scroll view with a real initial frame so NSTextView can read contentSize.
    // Auto Layout will override the frame later, but the initial size lets the text view
    // configure its autoresizing geometry correctly.
    self.scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 600, 500)];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.hasHorizontalScroller = NO;
    self.scrollView.borderType = NSNoBorder;
    self.scrollView.drawsBackground = YES;
    self.scrollView.backgroundColor = [NSColor colorWithCalibratedWhite:0.15 alpha:1.0];
    [content addSubview:self.scrollView];

    // Text view — created using scrollView.contentSize so the initial frame matches
    // the clip view. lineFragmentPadding provides left/right text padding within the
    // text container; textContainerInset provides top/bottom only.
    NSSize cs = self.scrollView.contentSize;
    self.textView = [[SpliceKitTranscriptTextView alloc] initWithFrame:
        NSMakeRect(0, 0, cs.width, cs.height)];
    self.textView.transcriptPanel = self;
    self.textView.minSize = NSMakeSize(0, cs.height);
    self.textView.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    self.textView.verticallyResizable = YES;
    self.textView.horizontallyResizable = NO;
    self.textView.autoresizingMask = NSViewWidthSizable;
    self.textView.textContainer.containerSize = NSMakeSize(cs.width, FLT_MAX);
    self.textView.textContainer.widthTracksTextView = YES;
    self.textView.textContainer.lineFragmentPadding = 16;
    self.textView.font = [NSFont systemFontOfSize:15];
    self.textView.textColor = [NSColor labelColor];
    self.textView.backgroundColor = [NSColor colorWithCalibratedWhite:0.15 alpha:1.0];
    self.textView.insertionPointColor = [NSColor whiteColor];
    self.textView.editable = YES;
    self.textView.selectable = YES;
    self.textView.richText = YES;
    self.textView.allowsUndo = NO;
    self.textView.delegate = self;
    self.textView.textContainerInset = NSMakeSize(0, 12);
    self.scrollView.documentView = self.textView;

    [self.textView setupDragTypes];

    // Instructions text
    NSMutableAttributedString *instructions = [[NSMutableAttributedString alloc]
        initWithString:@"Transcript Editor\n\nClick \"Transcribe\" to transcribe audio from your timeline clips.\n\nOnce transcribed:\n  \u2022 Click a word to jump the playhead\n  \u2022 Select words and press Delete to remove those segments\n  \u2022 Drag words to reorder clips\n  \u2022 Use Search to find text or filter Pauses\n  \u2022 Click \"Delete Silences\" to batch-remove pauses\n\nSilences are shown as [\u22ef] markers between words."
        attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:14],
            NSForegroundColorAttributeName: [NSColor secondaryLabelColor]
        }];
    [self.textView.textStorage setAttributedString:instructions];

    // ──── Auto Layout ────

    // Row 1
    [NSLayoutConstraint activateConstraints:@[
        [row1.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [row1.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [row1.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [row1.heightAnchor constraintEqualToConstant:28],

        [self.searchField.leadingAnchor constraintEqualToAnchor:row1.leadingAnchor],
        [self.searchField.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.filterPopup.leadingAnchor constraintEqualToAnchor:self.searchField.trailingAnchor constant:8],
        [self.filterPopup.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],
        [self.filterPopup.widthAnchor constraintGreaterThanOrEqualToConstant:100],

        [self.enginePopup.leadingAnchor constraintEqualToAnchor:self.filterPopup.trailingAnchor constant:6],
        [self.enginePopup.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.speakerDetectionCheckbox.leadingAnchor constraintEqualToAnchor:self.enginePopup.trailingAnchor constant:6],
        [self.speakerDetectionCheckbox.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.refreshButton.leadingAnchor constraintEqualToAnchor:self.speakerDetectionCheckbox.trailingAnchor constant:6],
        [self.refreshButton.trailingAnchor constraintEqualToAnchor:row1.trailingAnchor],
        [self.refreshButton.centerYAnchor constraintEqualToAnchor:row1.centerYAnchor],

        [self.searchField.trailingAnchor constraintEqualToAnchor:self.filterPopup.leadingAnchor constant:-8],
    ]];

    // Row 2
    [NSLayoutConstraint activateConstraints:@[
        [row2.topAnchor constraintEqualToAnchor:row1.bottomAnchor constant:6],
        [row2.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [row2.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [row2.heightAnchor constraintEqualToConstant:24],

        [self.deleteResultsButton.leadingAnchor constraintEqualToAnchor:row2.leadingAnchor],
        [self.deleteResultsButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.deleteSilencesButton.leadingAnchor constraintEqualToAnchor:self.deleteResultsButton.trailingAnchor constant:6],
        [self.deleteSilencesButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.deleteSilencesButton.trailingAnchor constant:8],
        [self.statusLabel.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.spinner.leadingAnchor constraintEqualToAnchor:self.statusLabel.trailingAnchor constant:4],
        [self.spinner.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.nextResultButton.trailingAnchor constraintEqualToAnchor:row2.trailingAnchor],
        [self.nextResultButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],
        [self.nextResultButton.widthAnchor constraintEqualToConstant:24],

        [self.prevResultButton.trailingAnchor constraintEqualToAnchor:self.nextResultButton.leadingAnchor constant:-2],
        [self.prevResultButton.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],
        [self.prevResultButton.widthAnchor constraintEqualToConstant:24],

        [self.resultCountLabel.trailingAnchor constraintEqualToAnchor:self.prevResultButton.leadingAnchor constant:-6],
        [self.resultCountLabel.centerYAnchor constraintEqualToAnchor:row2.centerYAnchor],

        [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.resultCountLabel.leadingAnchor constant:-8],
    ]];

    // Progress bar (full width, thin, between toolbar and scroll view)
    [NSLayoutConstraint activateConstraints:@[
        [self.progressBar.topAnchor constraintEqualToAnchor:row2.bottomAnchor constant:6],
        [self.progressBar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [self.progressBar.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [self.progressBar.heightAnchor constraintEqualToConstant:4],
    ]];

    // Scroll view
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.progressBar.bottomAnchor constant:4],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
    ]];
}

#pragma mark - Panel Visibility

- (void)showPanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self showPanel];
        });
        return;
    }

    [self setupPanelIfNeeded];
    [self restorePersistedStateForCurrentSequenceIfNeeded];
    [self.panel makeKeyAndOrderFront:nil];
    if (self.status == SpliceKitTranscriptStatusReady && self.mutableWords.count > 0) {
        [self startPlayheadTimer];
    }
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self hidePanel];
        });
        return;
    }

    [self.panel orderOut:nil];
}

- (BOOL)isVisible {
    return self.panel.isVisible;
}

- (void)windowWillClose:(NSNotification *)notification {
    // Don't stop timer — user may reopen and expect sync
}

- (void)focusSearchField {
    [self.panel makeKeyAndOrderFront:nil];
    [self.searchField becomeFirstResponder];
}

- (id)currentSequence {
    __block id sequence = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = [self getActiveTimelineModule];
        if ([timeline respondsToSelector:@selector(sequence)]) {
            sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
        }
    });
    return sequence;
}

- (void)ensurePersistedStateLoaded {
    if (self.status == SpliceKitTranscriptStatusTranscribing) return;

    // Check if the current sequence matches what we have in memory.
    // If the sequence changed (project switch), we need to restore/clear even if words exist.
    id sequence = [self currentSequence];

    // No sequence (empty timeline or no project) — clear stale data
    if (!sequence && self.mutableWords.count > 0) {
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.lastRestoredSequenceKey = nil;
        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"No project open. Open a project and tap Transcribe."];
        }
        return;
    }

    if (sequence) {
        NSDictionary *state = SpliceKit_loadSequenceState(sequence);
        NSString *currentKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
            ? state[@"sequenceIdentity"][@"cacheKey"] : nil;

        // If we have words in memory, check they belong to the current sequence.
        // After restart lastRestoredSequenceKey is nil — always validate in that case.
        if (self.mutableWords.count > 0) {
            BOOL keyMismatch = NO;
            if (self.lastRestoredSequenceKey.length == 0) {
                // After restart: we have words but don't know which sequence they're from.
                // Trigger a restore which will load the correct data for this sequence.
                keyMismatch = YES;
            } else if (currentKey.length > 0 && ![self.lastRestoredSequenceKey isEqualToString:currentKey]) {
                keyMismatch = YES;
            }
            if (keyMismatch) {
                [self restorePersistedStateForCurrentSequenceIfNeeded];
                return;
            }
            return; // Words are loaded and match current sequence
        }
    }

    // No words in memory — try to restore from persistence
    [self restorePersistedStateForCurrentSequenceIfNeeded];
}

- (NSDictionary *)transcriptPersistenceSection {
    NSMutableArray *wordDicts = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [wordDicts addObject:SpliceKitTranscript_wordToDictionary(word)];
        }
    }

    NSMutableArray *silenceDicts = [NSMutableArray array];
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        [silenceDicts addObject:SpliceKitTranscript_silenceToDictionary(silence)];
    }

    NSMutableDictionary *section = [@{
        @"status": @"ready",
        @"formatVersion": @2,
        @"frameRate": @(self.frameRate),
        @"silenceThreshold": @(self.silenceThreshold),
        @"speakerDetectionEnabled": @(self.speakerDetectionEnabled),
        @"words": wordDicts,
        @"silences": silenceDicts,
    } mutableCopy];

    NSString *engineName = (self.engine == SpliceKitTranscriptEngineFCPNative) ? @"fcpNative" :
                           (self.engine == SpliceKitTranscriptEngineParakeet) ? @"parakeet" : @"appleSpeech";
    section[@"engine"] = engineName;
    if (self.engine == SpliceKitTranscriptEngineParakeet) {
        section[@"parakeetModel"] = self.parakeetModelVersion ?: @"v3";
    }
    if (self.fullText.length > 0) {
        section[@"text"] = self.fullText;
    }
    return section;
}

- (void)persistTranscriptStateForCurrentSequence {
    if (self.suppressPersistenceWrites || self.mutableWords.count == 0) return;

    id sequence = [self currentSequence];
    if (!sequence) return;

    NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    state[@"transcript"] = [self transcriptPersistenceSection];

    NSError *error = nil;
    if (!SpliceKit_saveSequenceState(sequence, state, &error) && error) {
        SpliceKit_log(@"[Transcript] Failed to persist transcript state: %@", error.localizedDescription);
    }
}

- (void)restorePersistedStateForCurrentSequenceIfNeeded {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self restorePersistedStateForCurrentSequenceIfNeeded];
        });
        return;
    }

    id sequence = [self currentSequence];
    if (!sequence) return;

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *transcript = [state[@"transcript"] isKindOfClass:[NSDictionary class]] ? state[@"transcript"] : nil;
    NSArray *wordDicts = [transcript[@"words"] isKindOfClass:[NSArray class]] ? transcript[@"words"] : nil;
    NSString *engineName = [transcript[@"engine"] isKindOfClass:[NSString class]] ? transcript[@"engine"] : nil;
    NSInteger formatVersion = [transcript[@"formatVersion"] respondsToSelector:@selector(integerValue)]
        ? [transcript[@"formatVersion"] integerValue] : 0;

    // Check if the sequence changed — if so, clear stale transcript from previous project
    NSString *sequenceKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
        ? state[@"sequenceIdentity"][@"cacheKey"] : nil;
    if (sequenceKey.length > 0 &&
        self.lastRestoredSequenceKey.length > 0 &&
        ![self.lastRestoredSequenceKey isEqualToString:sequenceKey]) {
        // Sequence changed — clear old transcript data
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.lastRestoredSequenceKey = sequenceKey;
        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"Project changed. Tap Refresh to transcribe."];
        }
    }

    if (!transcript || wordDicts.count == 0) return;

    // Older FCP Native transcripts stored source-relative word times, which causes
    // playback highlighting to jump between clips after restoring cached state.
    if ([engineName isEqualToString:@"fcpNative"] && formatVersion < 2) {
        NSMutableDictionary *mutableState = [state mutableCopy] ?: [NSMutableDictionary dictionary];
        [mutableState removeObjectForKey:@"transcript"];
        SpliceKit_saveSequenceState(sequence, mutableState, nil);

        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.errorMessage = nil;
        self.lastRestoredSequenceKey = sequenceKey;

        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"Transcript needs refresh after update. Tap Refresh to rebuild."];
        }
        return;
    }

    if (sequenceKey.length > 0 &&
        [self.lastRestoredSequenceKey isEqualToString:sequenceKey] &&
        self.mutableWords.count > 0) {
        return;
    }

    self.suppressPersistenceWrites = YES;
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        for (NSDictionary *wordDict in wordDicts) {
            SpliceKitTranscriptWord *word = SpliceKitTranscript_wordFromDictionary(wordDict);
            if (word) [self.mutableWords addObject:word];
        }
        [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
            if (a.startTime < b.startTime) return NSOrderedAscending;
            if (a.startTime > b.startTime) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
    }

    [self.mutableSilences removeAllObjects];
    NSArray *silenceDicts = [transcript[@"silences"] isKindOfClass:[NSArray class]] ? transcript[@"silences"] : nil;
    for (NSDictionary *silenceDict in silenceDicts) {
        SpliceKitTranscriptSilence *silence = SpliceKitTranscript_silenceFromDictionary(silenceDict);
        if (silence) [self.mutableSilences addObject:silence];
    }
    if (self.mutableSilences.count == 0) {
        [self detectSilences];
    }

    if ([engineName isEqualToString:@"fcpNative"]) {
        self.engine = SpliceKitTranscriptEngineFCPNative;
    } else if ([engineName isEqualToString:@"appleSpeech"]) {
        self.engine = SpliceKitTranscriptEngineAppleSpeech;
    } else {
        self.engine = SpliceKitTranscriptEngineParakeet;
    }
    if ([transcript[@"parakeetModel"] isKindOfClass:[NSString class]]) {
        self.parakeetModelVersion = transcript[@"parakeetModel"];
    }
    if (transcript[@"frameRate"]) self.frameRate = [transcript[@"frameRate"] doubleValue];
    if (transcript[@"silenceThreshold"]) self.silenceThreshold = [transcript[@"silenceThreshold"] doubleValue];
    self.speakerDetectionEnabled = [transcript[@"speakerDetectionEnabled"] boolValue];
    self.fullText = [transcript[@"text"] isKindOfClass:[NSString class]] ? transcript[@"text"] : nil;
    self.status = SpliceKitTranscriptStatusReady;
    self.errorMessage = nil;
    self.lastRestoredSequenceKey = sequenceKey;

    if (self.panel) {
        [self updateSpeakerCheckboxState];
        if (self.engine == SpliceKitTranscriptEngineAppleSpeech) {
            [self.enginePopup selectItemWithTitle:@"Apple Speech"];
        } else if (self.engine == SpliceKitTranscriptEngineParakeet) {
            NSString *title = [self.parakeetModelVersion isEqualToString:@"v2"] ? @"Parakeet v2" : @"Parakeet v3";
            [self.enginePopup selectItemWithTitle:title];
        } else {
            [self.enginePopup selectItemWithTitle:@"FCP Native"];
        }
        self.speakerDetectionCheckbox.state = self.speakerDetectionEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (restored)",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    }

    self.suppressPersistenceWrites = NO;
}

- (void)clearTranscript {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self clearTranscript]; });
        return;
    }

    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
    }
    [self.mutableSilences removeAllObjects];
    self.fullText = nil;
    self.status = SpliceKitTranscriptStatusIdle;
    self.errorMessage = nil;
    self.lastRestoredSequenceKey = nil;

    // Remove persisted transcript for current sequence
    id sequence = [self currentSequence];
    if (sequence) {
        NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
        [state removeObjectForKey:@"transcript"];
        NSError *error = nil;
        SpliceKit_saveSequenceState(sequence, state, &error);
    }

    if (self.panel) {
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = NO;
        [self updateStatusUI:@"Transcript cleared."];
    }

    SpliceKit_log(@"[Transcript] Transcript cleared");
}

#pragma mark - Button Actions

- (void)refreshClicked:(id)sender {
    [self transcribeTimeline];
}

- (void)engineChanged:(id)sender {
    NSString *selected = self.enginePopup.titleOfSelectedItem;
    if ([selected isEqualToString:@"Apple Speech"]) {
        self.engine = SpliceKitTranscriptEngineAppleSpeech;
        SpliceKit_log(@"[Transcript] Engine switched to Apple Speech (SFSpeechRecognizer)");
    } else if ([selected hasPrefix:@"Parakeet"]) {
        self.engine = SpliceKitTranscriptEngineParakeet;
        if ([selected isEqualToString:@"Parakeet v2"]) {
            self.parakeetModelVersion = @"v2";
            SpliceKit_log(@"[Transcript] Engine switched to Parakeet v2 (English-optimized)");
        } else {
            self.parakeetModelVersion = @"v3";
            SpliceKit_log(@"[Transcript] Engine switched to Parakeet v3 (Multilingual)");
        }
    } else {
        self.engine = SpliceKitTranscriptEngineFCPNative;
        SpliceKit_log(@"[Transcript] Engine switched to FCP Native (AASpeechAnalyzer)");
    }
    [self updateSpeakerCheckboxState];
}

- (void)speakerDetectionToggled:(id)sender {
    self.speakerDetectionEnabled = (self.speakerDetectionCheckbox.state == NSControlStateValueOn);
    SpliceKit_log(@"[Transcript] Speaker detection %@", self.speakerDetectionEnabled ? @"enabled" : @"disabled");
}

- (void)updateSpeakerCheckboxState {
    BOOL macOS26 = SpliceKitTranscript_isSpeakerDiarizationAvailable();
    BOOL isAppleSpeech = (self.engine == SpliceKitTranscriptEngineAppleSpeech);
    BOOL isParakeet = (self.engine == SpliceKitTranscriptEngineParakeet);

    if (isParakeet) {
        // Parakeet has built-in diarization via FluidAudio — always available
        self.speakerDetectionCheckbox.enabled = YES;
        self.speakerDetectionCheckbox.state = NSControlStateValueOn;
        self.speakerDetectionEnabled = YES;
        self.speakerDetectionCheckbox.toolTip = @"Detect different speakers (FluidAudio diarization)";
    } else if (isAppleSpeech && macOS26) {
        self.speakerDetectionCheckbox.enabled = YES;
        self.speakerDetectionCheckbox.state = NSControlStateValueOn;
        self.speakerDetectionEnabled = YES;
        self.speakerDetectionCheckbox.toolTip = @"Detect different speakers (macOS 26+)";
    } else if (isAppleSpeech) {
        self.speakerDetectionCheckbox.enabled = NO;
        self.speakerDetectionCheckbox.state = NSControlStateValueOff;
        self.speakerDetectionEnabled = NO;
        self.speakerDetectionCheckbox.toolTip = @"Speaker detection requires macOS 26 or later";
    } else {
        // FCP Native: no diarization
        self.speakerDetectionCheckbox.enabled = NO;
        self.speakerDetectionCheckbox.state = NSControlStateValueOff;
        self.speakerDetectionEnabled = NO;
        self.speakerDetectionCheckbox.toolTip = @"Speaker detection not available with FCP Native engine";
    }
}

- (void)filterChanged:(id)sender {
    NSString *selected = self.filterPopup.titleOfSelectedItem;
    if ([selected isEqualToString:@"Pauses"]) {
        self.currentFilter = @"pauses";
        self.searchField.stringValue = @"";
        self.currentSearchQuery = @"";
    } else if ([selected isEqualToString:@"Low Confidence"]) {
        self.currentFilter = @"lowConfidence";
        self.searchField.stringValue = @"";
        self.currentSearchQuery = @"";
    } else {
        self.currentFilter = @"all";
    }
    [self performSearchHighlighting];
}

- (void)deleteResultsClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;

    // If filter is pauses, delete all silences
    if ([self.currentFilter isEqualToString:@"pauses"]) {
        [self deleteSilencesClicked:sender];
        return;
    }

    NSMutableArray<NSValue *> *wordRuns = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        NSMutableIndexSet *indices = [NSMutableIndexSet indexSet];
        for (NSValue *value in self.searchResultRanges) {
            NSRange match = value.rangeValue;
            NSUInteger i = SpliceKitTranscript_lowerBoundChar(self.mutableWords, match.location, NO);
            for (; i < self.mutableWords.count; i++) {
                NSRange range = self.mutableWords[i].textRange;
                if (range.location >= NSMaxRange(match)) break;
                if (range.length) [indices addIndex:i];
            }
        }
        [indices enumerateRangesUsingBlock:^(NSRange range, BOOL *stop) {
            [wordRuns addObject:[NSValue valueWithRange:range]];
        }];
    }
    if (wordRuns.count == 0) return;

    NSDictionary *result = [self deleteWordRuns:wordRuns];
    if (result[@"error"] || result[@"lastError"]) {
        [self updateStatusUI:result[@"error"] ?: result[@"lastError"]];
    }
}

- (void)deleteSilencesClicked:(id)sender {
    [self deleteAllSilences];
}

- (void)prevResultClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;
    NSInteger previous = self.currentSearchIndex--;
    if (self.currentSearchIndex < 0) {
        self.currentSearchIndex = (NSInteger)self.searchResultRanges.count - 1;
    }
    [self scrollToCurrentSearchResultFromIndex:previous];
}

- (void)nextResultClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;
    NSInteger previous = self.currentSearchIndex++;
    if (self.currentSearchIndex >= (NSInteger)self.searchResultRanges.count) {
        self.currentSearchIndex = 0;
    }
    [self scrollToCurrentSearchResultFromIndex:previous];
}

#pragma mark - Search

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.searchField) {
        self.currentSearchQuery = self.searchField.stringValue;
        // Reset filter to All when typing in search
        if (self.currentSearchQuery.length > 0 && ![self.currentFilter isEqualToString:@"all"]) {
            self.currentFilter = @"all";
            [self.filterPopup selectItemWithTitle:@"All"];
        }
        [self performSearchHighlighting];
    }
}

- (void)performSearchHighlighting {
    NSTextStorage *storage = self.textView.textStorage;
    NSLayoutManager *layout = self.textView.layoutManager;
    NSUInteger length = storage.length;
    if (self.searchResultRanges.count && length) {
        [layout removeTemporaryAttribute:NSBackgroundColorAttributeName forCharacterRange:NSMakeRange(0, length)];
    }
    [self.searchResultRanges removeAllObjects];
    self.currentSearchIndex = -1;
    if (length == 0) {
        [self updateSearchResultsUI];
        return;
    }

    NSString *query = self.currentSearchQuery;
    BOOL filterPauses = [self.currentFilter isEqualToString:@"pauses"];
    BOOL filterLowConf = [self.currentFilter isEqualToString:@"lowConfidence"];

    if (filterPauses) {
        // Highlight all silence markers
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            if (silence.textRange.length && NSMaxRange(silence.textRange) <= length) {
                [self.searchResultRanges addObject:[NSValue valueWithRange:silence.textRange]];
            }
        }
    } else if (filterLowConf) {
        // Highlight low confidence words
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if (word.confidence < 0.5 && word.textRange.length && NSMaxRange(word.textRange) <= length) {
                    [self.searchResultRanges addObject:[NSValue valueWithRange:word.textRange]];
                }
            }
        }
    } else if (query.length > 0) {
        // Text search
        NSString *text = [storage string];
        NSRange searchRange = NSMakeRange(0, text.length);
        NSStringCompareOptions options = NSCaseInsensitiveSearch;

        while (searchRange.location < text.length) {
            NSRange foundRange = [text rangeOfString:query options:options range:searchRange];
            if (foundRange.location == NSNotFound) break;

            [self.searchResultRanges addObject:[NSValue valueWithRange:foundRange]];
            searchRange.location = NSMaxRange(foundRange);
            searchRange.length = text.length - searchRange.location;
        }
    }

    if (self.searchResultRanges.count == 0) {
        [self updateSearchResultsUI];
        return;
    }

    NSRange playhead = self.lastPlayheadHighlightRange;
    if (playhead.location != NSNotFound && NSMaxRange(playhead) <= length) {
        self.suppressTextViewCallbacks = YES;
        [storage removeAttribute:NSBackgroundColorAttributeName range:playhead];
        self.suppressTextViewCallbacks = NO;
        self.lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);
    }

    NSColor *color = [NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.4];
    for (NSUInteger i = 1; i < self.searchResultRanges.count; i++) {
        [layout addTemporaryAttribute:NSBackgroundColorAttributeName value:color
                     forCharacterRange:self.searchResultRanges[i].rangeValue];
    }
    self.currentSearchIndex = 0;
    [self scrollToCurrentSearchResultFromIndex:-1];
}

- (void)scrollToCurrentSearchResultFromIndex:(NSInteger)previous {
    if (self.currentSearchIndex < 0 || self.currentSearchIndex >= (NSInteger)self.searchResultRanges.count) return;
    NSUInteger length = self.textView.textStorage.length;
    NSRange range = self.searchResultRanges[self.currentSearchIndex].rangeValue;
    NSLayoutManager *layout = self.textView.layoutManager;
    if (previous >= 0 && previous != self.currentSearchIndex) {
        NSRange previousRange = self.searchResultRanges[previous].rangeValue;
        if (NSMaxRange(previousRange) <= length) {
            [layout addTemporaryAttribute:NSBackgroundColorAttributeName
                                    value:[NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.4]
                        forCharacterRange:previousRange];
        }
    }
    if (NSMaxRange(range) <= length) {
        [layout addTemporaryAttribute:NSBackgroundColorAttributeName
                                value:[NSColor colorWithCalibratedRed:1.0 green:0.8 blue:0.2 alpha:0.7]
                    forCharacterRange:range];
        [self.textView scrollRangeToVisible:range];
    }
    [self updateSearchResultsUI];
}

- (void)updateSearchResultsUI {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger total = self.searchResultRanges.count;
        if (total > 0) {
            self.resultCountLabel.stringValue = [NSString stringWithFormat:@"%ld/%lu",
                (long)(self.currentSearchIndex + 1), (unsigned long)total];
            self.prevResultButton.enabled = YES;
            self.nextResultButton.enabled = YES;
            self.deleteResultsButton.enabled = YES;
        } else {
            self.resultCountLabel.stringValue = @"";
            self.prevResultButton.enabled = NO;
            self.nextResultButton.enabled = NO;
            self.deleteResultsButton.enabled = (self.currentSearchQuery.length > 0 ||
                                                ![self.currentFilter isEqualToString:@"all"]);
        }
    });
}

- (NSDictionary *)searchTranscript:(NSString *)query {
    [self ensurePersistedStateLoaded];

    if (!query || query.length == 0) {
        return @{@"error": @"Query cannot be empty"};
    }

    NSMutableArray *results = [NSMutableArray array];

    // Check for special keywords
    if ([[query lowercaseString] isEqualToString:@"pauses"] ||
        [[query lowercaseString] isEqualToString:@"silences"]) {
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            [results addObject:@{
                @"type": @"silence",
                @"startTime": @(silence.startTime),
                @"endTime": @(silence.endTime),
                @"duration": @(silence.duration),
                @"afterWordIndex": @(silence.afterWordIndex)
            }];
        }
        return @{@"query": query, @"resultCount": @(results.count), @"results": results};
    }

    // Text search through words
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if ([word.text rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [results addObject:@{
                    @"type": @"word",
                    @"index": @(word.wordIndex),
                    @"text": word.text,
                    @"startTime": @(word.startTime),
                    @"endTime": @(word.endTime),
                    @"confidence": @(word.confidence),
                    @"speaker": word.speaker ?: @"Unknown"
                }];
            }
        }
    }

    // Also update the UI search
    dispatch_async(dispatch_get_main_queue(), ^{
        self.searchField.stringValue = query;
        self.currentSearchQuery = query;
        [self performSearchHighlighting];
    });

    return @{@"query": query, @"resultCount": @(results.count), @"results": results};
}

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

#pragma mark - Transcribe Timeline
//
// Main entry point for transcription. Walks the primary storyline plus any
// anchored (connected) clips, extracts the source media URL, and feeds it to
// the selected engine. All clips are processed in a single batch so the model
// only loads once.
//

- (void)transcribeTimeline {
    SpliceKit_log(@"[Transcript] Starting timeline transcription");

    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusTranscribing;
        self.errorMessage = nil;
        [self updateStatusUI:@"Analyzing timeline..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        self.refreshButton.enabled = NO;
        self.deleteSilencesButton.enabled = NO;
    });

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (self.engine == SpliceKitTranscriptEngineFCPNative || self.engine == SpliceKitTranscriptEngineParakeet) {
            // FCP Native and Parakeet don't need Apple speech authorization
            [self performTimelineTranscription];
        } else {
            [self requestSpeechAuthorizationWithCompletion:^(BOOL authorized) {
                if (!authorized) {
                    // Framework not loaded vs. permission denied are different problems
                    Class srClass = objc_getClass("SFSpeechRecognizer");
                    if (!srClass) {
                        [self setErrorState:@"Apple Speech framework not available. "
                                            "Use Parakeet or FCP Native engine instead."];
                    } else {
                        [self setErrorState:@"Apple Speech not authorized. "
                                            "Use Parakeet or FCP Native engine instead."];
                    }
                    return;
                }
                [self performTimelineTranscription];
            }];
        }
    });
}

// Walks the spine (primary storyline) and also pulls in anchoredItems from each
// spine item so connected clips on higher/lower lanes are transcribable.
// Primary storyline timing still advances sequentially, but connected clips use
// absolute positions via effectiveRangeOfObject: so they do not perturb spine time.
- (void)collectClipsFrom:(NSArray *)items
            primaryObject:(id)primaryObject
               atTimeline:(double *)timelinePos
                     into:(NSMutableArray *)clipInfos {
    for (id item in items) {
        NSString *className = NSStringFromClass([item class]);
        double itemTimelineStart = *timelinePos;

        double clipDuration = 0;
        if ([item respondsToSelector:@selector(duration)]) {
            SpliceKitTranscript_CMTime d = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
            clipDuration = CMTimeToSeconds(d);
        }

        BOOL isMedia = [className containsString:@"MediaComponent"];
        BOOL isCollection = [className containsString:@"Collection"] || [className containsString:@"AnchoredClip"];
        BOOL isTransition = [className containsString:@"Transition"];

        if (isMedia && clipDuration > 0) {
            [self addTimelineObject:item
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];

        } else if (isCollection && clipDuration > 0) {
            [self addTimelineObject:item
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];
        }

        for (id anchoredItem in [self anchoredItemsForTimelineItem:item]) {
            [self addTimelineObject:anchoredItem
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];
        }

        if (!isTransition) {
            *timelinePos += clipDuration;
        }
    }
}

- (NSArray *)anchoredItemsForTimelineItem:(id)item {
    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    if (![item respondsToSelector:anchoredSel]) return @[];

    id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
    if ([anchoredRaw isKindOfClass:[NSArray class]]) return anchoredRaw;
    if ([anchoredRaw isKindOfClass:[NSSet class]]) return [(NSSet *)anchoredRaw allObjects];
    return @[];
}

- (BOOL)effectiveRangeForTimelineObject:(id)item
                          primaryObject:(id)primaryObject
                                  start:(double *)startOut
                               duration:(double *)durationOut {
    if (startOut) *startOut = 0;
    if (durationOut) *durationOut = 0;
    if (!item || !primaryObject) return NO;

    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primaryObject respondsToSelector:erSel]) return NO;

    @try {
        SpliceKitTranscript_CMTimeRange range =
            ((SpliceKitTranscript_CMTimeRange (*)(id, SEL, id))STRET_MSG)(primaryObject, erSel, item);
        double start = CMTimeToSeconds(range.start);
        double duration = CMTimeToSeconds(range.duration);
        if (duration <= 0) return NO;
        if (startOut) *startOut = start;
        if (durationOut) *durationOut = duration;
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

- (double)anchoredOffsetForTimelineObject:(id)item {
    SEL offsetSel = NSSelectorFromString(@"anchoredOffset");
    if (![item respondsToSelector:offsetSel]) return -1;

    @try {
        SpliceKitTranscript_CMTime offset =
            ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, offsetSel);
        return CMTimeToSeconds(offset);
    } @catch (__unused NSException *e) {
        return -1;
    }
}

- (void)addTimelineObject:(id)item
          defaultTimeline:(double)defaultTimelinePos
             primaryObject:(id)primaryObject
                      into:(NSMutableArray *)clipInfos {
    if (!item) return;

    NSString *className = NSStringFromClass([item class]) ?: @"";
    BOOL isMedia = [className containsString:@"MediaComponent"];
    BOOL isCollection = [className containsString:@"Collection"];
    // FFAnchoredClip is an FFAnchoredMediaRef (has media/clipRef directly) — not a
    // container. Treat it as a media clip, not a collection to dig into.
    BOOL isMediaRef = [className containsString:@"AnchoredClip"] || [className containsString:@"MediaRef"];
    if (!isMedia && !isCollection && !isMediaRef) return;

    double clipDuration = 0;
    if ([item respondsToSelector:@selector(duration)]) {
        SpliceKitTranscript_CMTime d = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
        clipDuration = CMTimeToSeconds(d);
    }
    if (clipDuration <= 0) return;

    double timelineStart = defaultTimelinePos;
    double effectiveDuration = clipDuration;
    if (![self effectiveRangeForTimelineObject:item
                                  primaryObject:primaryObject
                                          start:&timelineStart
                                       duration:&effectiveDuration]) {
        double anchoredOffset = [self anchoredOffsetForTimelineObject:item];
        if (anchoredOffset >= 0) timelineStart = anchoredOffset;
    }

    if (isMedia || isMediaRef) {
        [self addMediaClip:item
              timelineObject:item
                   duration:effectiveDuration
                 atTimeline:timelineStart
                       into:clipInfos];
        return;
    }

    SpliceKit_log(@"[Transcript] Collection: %@ (%.2fs) at %.2fs", className, effectiveDuration, timelineStart);

    id innerMedia = [self findFirstMediaInContainer:item];
    if (!innerMedia) return;

    double collTrimStart = 0;
    SEL crSel = NSSelectorFromString(@"clippedRange");
    if ([item respondsToSelector:crSel]) {
        NSMethodSignature *sig = [item methodSignatureForSelector:crSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:item];
            [inv setSelector:crSel];
            [inv invoke];
            [inv getReturnValue:&range];
            collTrimStart = CMTimeToSeconds(range.start);
            SpliceKit_log(@"[Transcript]   collection clippedRange: start=%.2fs dur=%.2fs",
                          collTrimStart, CMTimeToSeconds(range.duration));
        }
    }

    [self addMediaClip:innerMedia
          timelineObject:item
               duration:effectiveDuration
              trimStart:collTrimStart
             atTimeline:timelineStart
                   into:clipInfos];
}

- (id)findFirstMediaInContainer:(id)container {
    id subItems = nil;
    if ([container respondsToSelector:@selector(containedItems)]) {
        subItems = ((id (*)(id, SEL))objc_msgSend)(container, @selector(containedItems));
    }
    if ((!subItems || ![subItems isKindOfClass:[NSArray class]] || [(NSArray *)subItems count] == 0) &&
        [container respondsToSelector:@selector(primaryObject)]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(container, @selector(primaryObject));
        if (primary && [primary respondsToSelector:@selector(containedItems)]) {
            subItems = ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems));
        }
    }
    if (!subItems || ![subItems isKindOfClass:[NSArray class]]) return nil;

    for (id sub in (NSArray *)subItems) {
        NSString *cls = NSStringFromClass([sub class]);
        if ([cls containsString:@"MediaComponent"]) return sub;
        if ([cls containsString:@"Collection"] || [cls containsString:@"AnchoredClip"]) {
            id found = [self findFirstMediaInContainer:sub];
            if (found) return found;
        }
    }
    return nil;
}

- (void)addMediaClip:(id)clip duration:(double)clipDuration atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    [self addMediaClip:clip timelineObject:clip duration:clipDuration atTimeline:timelinePos into:clipInfos];
}

- (void)addMediaClip:(id)clip timelineObject:(id)timelineObject duration:(double)clipDuration atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    double trimStart = 0;
    SEL unclippedSel = NSSelectorFromString(@"unclippedRange");
    if ([clip respondsToSelector:unclippedSel]) {
        NSMethodSignature *sig = [clip methodSignatureForSelector:unclippedSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:clip];
            [inv setSelector:unclippedSel];
            [inv invoke];
            [inv getReturnValue:&range];
            trimStart = CMTimeToSeconds(range.start);
        }
    }
    [self addMediaClip:clip
          timelineObject:timelineObject
               duration:clipDuration
              trimStart:trimStart
             atTimeline:timelinePos
                   into:clipInfos];
}

- (void)addMediaClip:(id)clip duration:(double)clipDuration trimStart:(double)trimStart
          atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    [self addMediaClip:clip
          timelineObject:clip
               duration:clipDuration
              trimStart:trimStart
             atTimeline:timelinePos
                   into:clipInfos];
}

- (void)addMediaClip:(id)clip timelineObject:(id)timelineObject duration:(double)clipDuration trimStart:(double)trimStart
          atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"timelineStart"] = @(timelinePos);
    info[@"duration"] = @(clipDuration);
    info[@"handle"] = SpliceKit_storeHandle(clip);
    info[@"className"] = NSStringFromClass([clip class]);
    info[@"trimStart"] = @(trimStart);
    if (timelineObject) info[@"timelineObject"] = timelineObject;
    if (clip) info[@"mediaObject"] = clip;

    // Get the media's timecode origin (unclippedRange.start) for coordinate conversion.
    // FCP stores times in the source media's timecode space, but external ASR tools
    // like Parakeet return file-relative timestamps starting from 0.
    double mediaOrigin = 0;
    SEL ucSel = NSSelectorFromString(@"unclippedRange");
    if ([clip respondsToSelector:ucSel]) {
        NSMethodSignature *sig = [clip methodSignatureForSelector:ucSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:clip];
            [inv setSelector:ucSel];
            [inv invoke];
            [inv getReturnValue:&range];
            mediaOrigin = CMTimeToSeconds(range.start);
        }
    }
    info[@"mediaOrigin"] = @(mediaOrigin);

    if ([clip respondsToSelector:@selector(displayName)]) {
        id name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
        info[@"name"] = name ?: @"Untitled";
    }

    NSURL *mediaURL = [self getMediaURLForClip:clip];
    if (mediaURL) {
        info[@"mediaURL"] = mediaURL;
    }

    SpliceKit_log(@"[Transcript] Clip at %.2fs (dur=%.2fs, trim=%.2fs, mediaOrigin=%.2fs): %@ -> %@",
                  timelinePos, clipDuration, trimStart, mediaOrigin, info[@"name"],
                  mediaURL ? [mediaURL path] : @"(no URL)");

    [clipInfos addObject:info];
}

- (NSArray *)collectClipInfosForSequence:(id)sequence primaryObject:(id)primaryObject errorMessage:(NSString **)errorMessageOut {
    if (errorMessageOut) *errorMessageOut = nil;
    if (!sequence) {
        if (errorMessageOut) *errorMessageOut = @"No sequence in timeline.";
        return nil;
    }
    if (!primaryObject) {
        if (errorMessageOut) *errorMessageOut = @"No primary object in sequence.";
        return nil;
    }

    id items = nil;
    if ([primaryObject respondsToSelector:@selector(containedItems)]) {
        items = ((id (*)(id, SEL))objc_msgSend)(primaryObject, @selector(containedItems));
    }
    if (!items || ![items isKindOfClass:[NSArray class]]) {
        if (errorMessageOut) *errorMessageOut = @"No items on timeline.";
        return nil;
    }

    NSMutableArray *clipInfos = [NSMutableArray array];
    double timelinePos = 0;
    [self collectClipsFrom:(NSArray *)items primaryObject:primaryObject atTimeline:&timelinePos into:clipInfos];
    return [clipInfos copy];
}

- (void)performTimelineTranscription {
    if (self.engine == SpliceKitTranscriptEngineFCPNative) {
        [self performFCPNativeTranscription];
    } else if (self.engine == SpliceKitTranscriptEngineParakeet) {
        [self performParakeetTranscription];
    } else {
        [self performAppleSpeechTranscription];
    }
}

- (id)transcriptAssetCandidateForClipInfo:(NSDictionary *)clipInfo assetsSelector:(SEL)assetsSel {
    id candidate = clipInfo[@"timelineObject"] ?: clipInfo[@"mediaObject"];
    if (![candidate respondsToSelector:assetsSel]) {
        candidate = clipInfo[@"mediaObject"];
    }
    return [candidate respondsToSelector:assetsSel] ? candidate : nil;
}

- (NSString *)mediaPathForTranscriptAsset:(id)asset {
    if (!asset) return nil;

    NSArray<NSString *> *pathsToTry = @[
        @"resolvedURL",
        @"originalMediaURL",
        @"URL",
        @"assetMediaReference.resolvedURL",
        @"media.originalMediaURL",
        @"originalMediaRep.URL",
    ];

    for (NSString *keyPath in pathsToTry) {
        @try {
            id value = [asset valueForKeyPath:keyPath];
            if ([value isKindOfClass:[NSURL class]]) {
                return [(NSURL *)value path];
            }
        } @catch (__unused NSException *e) {
        }
    }

    return nil;
}

#pragma mark - FCP Native Transcription (AASpeechAnalyzer via FFTranscriptionCoordinator)

- (void)performFCPNativeTranscription {
    SpliceKit_log(@"[Transcript] Using FCP Native engine (FFTranscriptionCoordinator)");
    NSDate *diagStartTime = [NSDate date];

    // Gather assets from timeline clips on the main thread.
    // FCP's own startBackgroundTranscriptionForClips: iterates clips and calls
    // [clip assets] (an NSSet of FFAsset) then unions them all together.
    // We replicate that exact pattern here.
    __block NSArray *assetArray = nil;
    __block NSMapTable *clipInfosByAsset = nil;
    __block NSDictionary<NSString *, NSArray<NSDictionary *> *> *clipInfosByPath = nil;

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
            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;

            NSString *collectError = nil;
            NSArray *clipInfos = [self collectClipInfosForSequence:sequence
                                                      primaryObject:primaryObj
                                                       errorMessage:&collectError];
            if (!clipInfos) {
                [self setErrorState:collectError ?: @"No items on timeline."];
                return;
            }
            SpliceKitTranscriptDiag_logClipInfos(clipInfos, @"FCP Native");
            SpliceKitTranscriptDiag_logFCPNativeState(clipInfos);

            // modalTranscriptsForClips expects objects that respond to `assets`
            // (like FFAnchoredObject subclasses). It internally calls [clip assets]
            // to get FFAsset objects. We pass the containedItems directly.
            // Also include the sequence itself as a fallback.
            NSMutableOrderedSet *clipObjects = [NSMutableOrderedSet orderedSet];
            SEL assetsSel = NSSelectorFromString(@"assets");
            clipInfosByAsset = [NSMapTable strongToStrongObjectsMapTable];
            NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *mutableClipInfosByPath = [NSMutableDictionary dictionary];

            // Track which FFAsset objects we've already seen so we don't send
            // the same source file to modalTranscriptsForClips twice (v1 + a1
            // components share the same FFAsset but are different objects).
            NSMutableSet *seenAssets = [NSMutableSet set];

            for (NSDictionary *clipInfo in clipInfos) {
                NSURL *mediaURL = clipInfo[@"mediaURL"];
                if (mediaURL.path.length > 0) {
                    NSMutableArray *clipsForPath = mutableClipInfosByPath[mediaURL.path];
                    if (!clipsForPath) {
                        clipsForPath = [NSMutableArray array];
                        mutableClipInfosByPath[mediaURL.path] = clipsForPath;
                    }
                    [clipsForPath addObject:clipInfo];
                }

                id candidate = [self transcriptAssetCandidateForClipInfo:clipInfo assetsSelector:assetsSel];
                if (candidate) {
                    id itemAssets = ((id (*)(id, SEL))objc_msgSend)(candidate, assetsSel);
                    if ([itemAssets isKindOfClass:[NSSet class]] && [(NSSet *)itemAssets count] > 0) {
                        // Check if we've already seen these assets (v1/a1 dedup)
                        BOOL allSeen = YES;
                        for (id asset in (NSSet *)itemAssets) {
                            if (![seenAssets containsObject:asset]) {
                                allSeen = NO;
                                break;
                            }
                        }
                        if (allSeen) {
                            SpliceKit_log(@"[Transcript] Dedup: skipping %@ (assets already covered)",
                                NSStringFromClass([candidate class]));
                            // Still add to path mapping for word lookup
                            continue;
                        }

                        [clipObjects addObject:candidate];
                        SpliceKit_log(@"[Transcript] Item %@ has %lu assets",
                            NSStringFromClass([candidate class]), (unsigned long)[(NSSet *)itemAssets count]);

                        // Map by FFAsset objects (what we expect as result keys)
                        for (id asset in (NSSet *)itemAssets) {
                            [seenAssets addObject:asset];
                            NSMutableArray *clipsForAsset = [clipInfosByAsset objectForKey:asset];
                            if (!clipsForAsset) {
                                clipsForAsset = [NSMutableArray array];
                                [clipInfosByAsset setObject:clipsForAsset forKey:asset];
                            }
                            [clipsForAsset addObject:clipInfo];
                        }

                        // Also map by candidate object itself — modalTranscriptsForClips
                        // may return the candidate (e.g. FFAnchoredCollection) as the key
                        // rather than the FFAsset, depending on FCP version.
                        NSMutableArray *clipsForCandidate = [clipInfosByAsset objectForKey:candidate];
                        if (!clipsForCandidate) {
                            clipsForCandidate = [NSMutableArray array];
                            [clipInfosByAsset setObject:clipsForCandidate forKey:candidate];
                        }
                        [clipsForCandidate addObject:clipInfo];
                    }
                }
            }

            // If no items had assets, try the sequence itself
            if (clipObjects.count == 0 && [sequence respondsToSelector:assetsSel]) {
                [clipObjects addObject:sequence];
                SpliceKit_log(@"[Transcript] Using sequence as clip source");
            }

            assetArray = [clipObjects array];
            clipInfosByPath = [mutableClipInfosByPath copy];
            SpliceKit_log(@"[Transcript] Collected %lu clip objects for transcription",
                          (unsigned long)assetArray.count);

        } @catch (NSException *e) {
            [self setErrorState:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!assetArray || assetArray.count == 0) {
        if (self.status != SpliceKitTranscriptStatusError) {
            [self setErrorState:@"No assets found on timeline. Try Apple Speech engine instead."];
        }
        return;
    }

    SpliceKit_log(@"[Transcript] Found %lu assets for FCP native transcription", (unsigned long)assetArray.count);

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing %lu asset(s) via FCP engine...",
            (unsigned long)assetArray.count]];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
    });

    [self.mutableWords removeAllObjects];
    [self.mutableSilences removeAllObjects];

    // Call FFTranscriptionCoordinator.modalTranscriptsForClips:locale:
    // This must run off the main thread (the decompiled code asserts this)
    @try {
        Class coordClass = objc_getClass("FFTranscriptionCoordinator");
        if (!coordClass) {
            [self setErrorState:@"FFTranscriptionCoordinator not found. FCP Native engine unavailable."];
            return;
        }

        // Check if platform supports transcription
        BOOL supported = ((BOOL (*)(id, SEL))objc_msgSend)(coordClass,
            NSSelectorFromString(@"platformSupportsTranscription"));
        if (!supported) {
            [self setErrorState:@"Transcription not supported on this platform. Try Apple Speech engine."];
            return;
        }

        id coordinator = ((id (*)(id, SEL))objc_msgSend)(coordClass,
            NSSelectorFromString(@"sharedCoordinator"));
        if (!coordinator) {
            [self setErrorState:@"Could not get FFTranscriptionCoordinator. Try Apple Speech engine."];
            return;
        }

        // Get the system language or default to en-US
        NSString *locale = [[NSLocale currentLocale] languageCode] ?: @"en";
        NSString *localeID = [[NSLocale currentLocale] localeIdentifier] ?: @"en-US";

        SpliceKit_log(@"[Transcript] Calling modalTranscriptsForClips with %lu assets, locale=%@",
                      (unsigned long)assetArray.count, localeID);

        // modalTranscriptsForClips:locale: — synchronous, must be called off main thread
        // It internally calls [clip assets] on each item, so we pass the assets array
        SEL modalSel = NSSelectorFromString(@"modalTranscriptsForClips:locale:");
        id resultMap = ((id (*)(id, SEL, id, id))objc_msgSend)(coordinator, modalSel, assetArray, localeID);

        if (!resultMap) {
            [self setErrorState:@"FCP transcription returned no results. Try Apple Speech engine."];
            return;
        }

        SpliceKit_log(@"[Transcript] FCP transcription complete, processing results...");

        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateStatusUI:@"Processing transcript..."];
            self.progressBar.indeterminate = NO;
            self.progressBar.doubleValue = 0.5;
        });

        // Extract words from the FFTranscript objects in the result map
        // resultMap is an NSMapTable: FFAsset -> FFTranscript
        NSUInteger totalWords = 0;

        @try {
            // NSMapTable enumeration
            id keyEnumerator = ((id (*)(id, SEL))objc_msgSend)(resultMap,
                NSSelectorFromString(@"keyEnumerator"));

            id asset;
            while ((asset = ((id (*)(id, SEL))objc_msgSend)(keyEnumerator, @selector(nextObject)))) {
                id transcript = ((id (*)(id, SEL, id))objc_msgSend)(resultMap,
                    NSSelectorFromString(@"objectForKey:"), asset);
                if (!transcript) continue;

                NSArray<NSDictionary *> *matchingClipInfos = [clipInfosByAsset objectForKey:asset];

                // FCP may return clip objects (FFAnchoredCollection) as keys, not FFAsset.
                // Try resolving the clip's .assets and matching each one.
                if (matchingClipInfos.count == 0 && [asset respondsToSelector:NSSelectorFromString(@"assets")]) {
                    id innerAssets = ((id (*)(id, SEL))objc_msgSend)(asset, NSSelectorFromString(@"assets"));
                    if ([innerAssets isKindOfClass:[NSSet class]]) {
                        for (id innerAsset in (NSSet *)innerAssets) {
                            matchingClipInfos = [clipInfosByAsset objectForKey:innerAsset];
                            if (matchingClipInfos.count > 0) break;
                        }
                    }
                }

                // Fallback: match by media file path
                if (matchingClipInfos.count == 0) {
                    NSString *assetPath = [self mediaPathForTranscriptAsset:asset];
                    if (assetPath.length > 0) {
                        matchingClipInfos = clipInfosByPath[assetPath];
                    }
                }
                if (matchingClipInfos.count == 0) {
                    SpliceKit_log(@"[Transcript] No clip mapping found for FCP transcript asset %@ — "
                                  "tried direct lookup, .assets lookup, and media path fallback",
                                  NSStringFromClass([asset class]));
                    continue;
                }

                // Get phrases from transcript
                id phrases = ((id (*)(id, SEL))objc_msgSend)(transcript,
                    NSSelectorFromString(@"phrases"));
                if (!phrases || ![phrases isKindOfClass:[NSArray class]]) continue;

                NSMutableArray<NSDictionary *> *assetWords = [NSMutableArray array];

                for (id phrase in (NSArray *)phrases) {
                    // Get words from phrase
                    id phraseWords = ((id (*)(id, SEL))objc_msgSend)(phrase,
                        NSSelectorFromString(@"words"));
                    if (!phraseWords || ![phraseWords isKindOfClass:[NSArray class]]) continue;

                    for (id fcpWord in (NSArray *)phraseWords) {
                        NSString *text = ((id (*)(id, SEL))objc_msgSend)(fcpWord,
                            NSSelectorFromString(@"text"));
                        if (!text || text.length == 0) continue;

                        // Get timeRange (CMTimeRange struct)
                        SEL trSel = NSSelectorFromString(@"timeRange");
                        NSMethodSignature *sig = [fcpWord methodSignatureForSelector:trSel];
                        if (!sig || [sig methodReturnLength] != sizeof(SpliceKitTranscript_CMTimeRange)) continue;

                        SpliceKitTranscript_CMTimeRange timeRange;
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:fcpWord];
                        [inv setSelector:trSel];
                        [inv invoke];
                        [inv getReturnValue:&timeRange];

                        double startTime = CMTimeToSeconds(timeRange.start);
                        double duration = CMTimeToSeconds(timeRange.duration);

                        if (duration <= 0) continue;
                        [assetWords addObject:@{
                            @"text": text,
                            @"startTime": @(startTime),
                            @"duration": @(duration),
                        }];
                    }
                }

                for (NSDictionary *clipInfo in matchingClipInfos) {
                    double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
                    double trimStart = [clipInfo[@"trimStart"] doubleValue];
                    double clipDuration = [clipInfo[@"duration"] doubleValue];
                    NSString *clipHandle = clipInfo[@"handle"];
                    NSURL *mediaURL = clipInfo[@"mediaURL"];
                    NSString *sourcePath = mediaURL.path ?: [self mediaPathForTranscriptAsset:asset];

                    for (NSDictionary *assetWord in assetWords) {
                        double startTime = [assetWord[@"startTime"] doubleValue];
                        double duration = [assetWord[@"duration"] doubleValue];
                        if (startTime < trimStart || startTime >= trimStart + clipDuration) {
                            continue;
                        }

                        double timelineDuration = MIN(duration, (trimStart + clipDuration) - startTime);
                        if (timelineDuration <= 0) continue;

                        SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                        word.text = assetWord[@"text"] ?: @"";
                        word.startTime = timelineStart + (startTime - trimStart);
                        word.duration = timelineDuration;
                        word.confidence = 1.0; // FCP native doesn't provide per-word confidence
                        word.clipHandle = clipHandle;
                        word.clipTimelineStart = timelineStart;
                        word.sourceMediaOffset = trimStart;
                        word.sourceMediaTime = startTime; // FCP native times are source-relative
                        word.sourceMediaPath = sourcePath;
                        word.speaker = @"Unknown";

                        @synchronized (self.mutableWords) {
                            [self.mutableWords addObject:word];
                        }
                        totalWords++;
                    }
                }
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[Transcript] Exception extracting results: %@", e.reason);
        }

        SpliceKit_log(@"[Transcript] Extracted %lu words from FCP native transcription", (unsigned long)totalWords);

        // Finalize on main thread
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

            NSUInteger silenceCount = self.mutableSilences.count;
            [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (FCP Native)",
                (unsigned long)self.mutableWords.count, (unsigned long)silenceCount]];

            SpliceKit_log(@"[Transcript] FCP Native complete: %lu words, %lu silences",
                          (unsigned long)self.mutableWords.count, (unsigned long)silenceCount);
            SpliceKitTranscriptDiag_logSummary(@"FCP Native",
                -[diagStartTime timeIntervalSinceNow],
                self.mutableWords.count, silenceCount, 0,
                self.errorMessage);
            [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
        });

    } @catch (NSException *e) {
        [self setErrorState:[NSString stringWithFormat:@"FCP Native error: %@. Try Apple Speech engine.", e.reason]];
    }
}

#pragma mark - Apple Speech Transcription (SFSpeechRecognizer fallback)

- (void)performAppleSpeechTranscription {
    SpliceKit_log(@"[Transcript] Using Apple Speech engine (SFSpeechRecognizer)");
    SpliceKitTranscript_loadSpeechFramework();
    NSDate *diagStartTime = [NSDate date];
    SpliceKitTranscriptDiag_logAppleSpeechState();

    __block NSArray *clips = nil;
    __block double totalDuration = 0;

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

            for (NSDictionary *clipInfo in clips) {
                double clipEnd = [clipInfo[@"timelineStart"] doubleValue] + [clipInfo[@"duration"] doubleValue];
                if (clipEnd > totalDuration) totalDuration = clipEnd;
            }

        } @catch (NSException *e) {
            [self setErrorState:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!clips || clips.count == 0) {
        if (self.status != SpliceKitTranscriptStatusError) {
            [self setErrorState:@"No media clips found on timeline."];
        }
        return;
    }

    SpliceKit_log(@"[Transcript] Found %lu clips, total duration: %.2fs", (unsigned long)clips.count, totalDuration);
    SpliceKitTranscriptDiag_logClipInfos(clips, @"Apple Speech");

    [self.mutableWords removeAllObjects];
    [self.mutableSilences removeAllObjects];
    self.completedTranscriptions = 0;
    self.totalTranscriptions = 0;

    NSMutableArray *transcribableClips = [NSMutableArray array];
    for (NSDictionary *clipInfo in clips) {
        if (clipInfo[@"mediaURL"]) {
            [transcribableClips addObject:clipInfo];
        }
    }

    if (transcribableClips.count == 0) {
        [self setErrorState:@"Could not find source media files for any clips. Try providing a file path directly."];
        return;
    }

    self.totalTranscriptions = transcribableClips.count;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing clip 1/%lu...",
            (unsigned long)self.totalTranscriptions]];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = NO;
        self.progressBar.doubleValue = 0;
    });

    [self transcribeClipsSequentially:transcribableClips index:0 completion:^{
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

            // Detect silences and assign speakers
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

            NSUInteger silenceCount = self.mutableSilences.count;
            [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
                (unsigned long)self.mutableWords.count, (unsigned long)silenceCount]];

            SpliceKit_log(@"[Transcript] Complete: %lu words, %lu silences",
                          (unsigned long)self.mutableWords.count, (unsigned long)silenceCount);
            SpliceKitTranscriptDiag_logSummary(@"Apple Speech",
                -[diagStartTime timeIntervalSinceNow],
                self.mutableWords.count, silenceCount, transcribableClips.count,
                self.errorMessage);
            [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
        });
    }];
}

- (void)transcribeClipsSequentially:(NSArray *)clips index:(NSUInteger)idx completion:(void(^)(void))completion {
    if (idx >= clips.count) {
        completion();
        return;
    }

    NSDictionary *clipInfo = clips[idx];
    NSURL *mediaURL = clipInfo[@"mediaURL"];
    double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
    double trimStart = [clipInfo[@"trimStart"] doubleValue];
    double mediaOrigin = [clipInfo[@"mediaOrigin"] doubleValue];
    double clipDuration = [clipInfo[@"duration"] doubleValue];
    NSString *clipHandle = clipInfo[@"handle"];

    // Convert trimStart from FCP timecode space to file-relative for Apple Speech
    double fileRelativeTrimStart = trimStart - mediaOrigin;

    [self transcribeAudioFile:mediaURL
                timelineStart:timelineStart
                    trimStart:fileRelativeTrimStart
                 trimDuration:clipDuration
                   clipHandle:clipHandle
                   completion:^(NSArray<SpliceKitTranscriptWord *> *words, NSError *error) {
        if (error) {
            SpliceKit_log(@"[Transcript] Transcription error for %@: %@", mediaURL.lastPathComponent, error);
            // Surface permission errors — FCP's process can't get speech authorization
            // since it has no NSSpeechRecognitionUsageDescription in its Info.plist
            NSString *errDesc = error.localizedDescription ?: @"";
            if ([errDesc containsString:@"permission"] || [errDesc containsString:@"denied"] ||
                [errDesc containsString:@"not authorized"] || error.code == 4 /* kAFAssistantErrorDomain denied */) {
                [self setErrorState:@"Apple Speech denied — FCP can't request speech permission. "
                                    "Use Parakeet or FCP Native engine instead."];
                return;
            }
        } else {
            // Apple Speech returns file-relative timestamps, but sourceMediaTime and
            // sourceMediaOffset must be in FCP's timecode coordinate space for
            // resyncTimestampsFromTimeline to match words back to clips after edits.
            if (mediaOrigin != 0) {
                for (SpliceKitTranscriptWord *word in words) {
                    word.sourceMediaTime += mediaOrigin;
                    word.sourceMediaOffset = trimStart; // original FCP trimStart
                }
            }
            @synchronized (self.mutableWords) {
                [self.mutableWords addObjectsFromArray:words];
            }
            SpliceKit_log(@"[Transcript] Transcribed %lu words from %@",
                          (unsigned long)words.count, mediaURL.lastPathComponent);
        }
        self.completedTranscriptions++;

        dispatch_async(dispatch_get_main_queue(), ^{
            double progress = (double)self.completedTranscriptions / MAX(self.totalTranscriptions, 1);
            self.progressBar.doubleValue = progress;

            if (self.completedTranscriptions < self.totalTranscriptions) {
                [self updateStatusUI:[NSString stringWithFormat:@"Transcribing clip %lu/%lu (%lu words so far)...",
                    (unsigned long)(self.completedTranscriptions + 1),
                    (unsigned long)self.totalTranscriptions,
                    (unsigned long)self.mutableWords.count]];
            } else {
                [self updateStatusUI:[NSString stringWithFormat:@"Processing %lu words...",
                    (unsigned long)self.mutableWords.count]];
            }
        });

        [self transcribeClipsSequentially:clips index:idx + 1 completion:completion];
    }];
}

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

#pragma mark - Silence Detection

- (void)detectSilences {
    [self.mutableSilences removeAllObjects];

    @synchronized (self.mutableWords) {
        if (self.mutableWords.count < 2) return;

        // Compute median word duration to detect silence absorption.
        // Some engines (especially Parakeet) extend a word's endTime through trailing
        // silence instead of leaving a gap, making pauses invisible to gap-only detection.
        NSMutableArray<NSNumber *> *durations = [NSMutableArray arrayWithCapacity:self.mutableWords.count];
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [durations addObject:@(word.duration)];
        }
        [durations sortUsingSelector:@selector(compare:)];
        double medianDuration = [durations[durations.count / 2] doubleValue];
        // Use 75th percentile as a more robust estimate of "normal" word length
        double p75Duration = [durations[(NSUInteger)(durations.count * 0.75)] doubleValue];

        // Words longer than 2x the 75th percentile are suspicious — likely contain
        // absorbed silence. Previous threshold of MAX(3x median, 1.0) was too aggressive
        // and missed pauses absorbed into 0.5-0.9s words.
        double suspectThreshold = MAX(p75Duration * 2.0, self.silenceThreshold * 2.0);

        // Phase 1: Also compute start-to-start intervals to detect silence in engines
        // that produce contiguous timestamps (endTime[i] == startTime[i+1]) with no gaps.
        // A large start-to-start interval relative to typical speech rate implies a pause.
        NSMutableArray<NSNumber *> *intervals = [NSMutableArray arrayWithCapacity:self.mutableWords.count - 1];
        for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
            double interval = self.mutableWords[i + 1].startTime - self.mutableWords[i].startTime;
            if (interval > 0) [intervals addObject:@(interval)];
        }
        [intervals sortUsingSelector:@selector(compare:)];
        double medianInterval = intervals.count > 0 ? [intervals[intervals.count / 2] doubleValue] : 0;

        for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
            SpliceKitTranscriptWord *current = self.mutableWords[i];
            SpliceKitTranscriptWord *next = self.mutableWords[i + 1];
            BOOL silenceAdded = NO;

            // Standard inter-word gap detection
            double gap = next.startTime - current.endTime;
            if (gap >= self.silenceThreshold) {
                SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                silence.startTime = current.endTime;
                silence.endTime = next.startTime;
                silence.duration = gap;
                silence.afterWordIndex = i;
                [self.mutableSilences addObject:silence];
                silenceAdded = YES;
            }

            // Intra-word silence detection: if a word is suspiciously long, the tail
            // portion beyond a typical word duration is likely absorbed silence.
            if (!silenceAdded && current.duration >= suspectThreshold) {
                double estimatedSpeechEnd = current.startTime + medianDuration;
                double intraGap = current.endTime - estimatedSpeechEnd;
                if (intraGap >= self.silenceThreshold) {
                    SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                    silence.startTime = estimatedSpeechEnd;
                    silence.endTime = current.endTime;
                    silence.duration = intraGap;
                    silence.afterWordIndex = i;
                    [self.mutableSilences addObject:silence];
                    silenceAdded = YES;
                }
            }

            // Phase 2: Start-to-start interval detection for contiguous-timestamp engines.
            // If gap was 0 (no inter-word gap) and no intra-word silence was found,
            // check if the interval between word starts is abnormally long.
            if (!silenceAdded && medianInterval > 0) {
                double interval = next.startTime - current.startTime;
                // An interval > 2.5x median with duration >= threshold indicates a pause
                // absorbed into contiguous timing
                if (interval > medianInterval * 2.5 && interval - medianDuration >= self.silenceThreshold) {
                    double silenceStart = current.startTime + medianDuration;
                    double silenceDuration = next.startTime - silenceStart;
                    if (silenceDuration >= self.silenceThreshold) {
                        SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                        silence.startTime = silenceStart;
                        silence.endTime = next.startTime;
                        silence.duration = silenceDuration;
                        silence.afterWordIndex = i;
                        [self.mutableSilences addObject:silence];
                    }
                }
            }
        }

        // Check last word too
        SpliceKitTranscriptWord *lastWord = self.mutableWords.lastObject;
        if (lastWord.duration >= suspectThreshold) {
            double estimatedSpeechEnd = lastWord.startTime + medianDuration;
            double intraGap = lastWord.endTime - estimatedSpeechEnd;
            if (intraGap >= self.silenceThreshold) {
                SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                silence.startTime = estimatedSpeechEnd;
                silence.endTime = lastWord.endTime;
                silence.duration = intraGap;
                silence.afterWordIndex = self.mutableWords.count - 1;
                [self.mutableSilences addObject:silence];
            }
        }

        // Sort by start time since intra-word silences may interleave with gap silences
        [self.mutableSilences sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptSilence *a, SpliceKitTranscriptSilence *b) {
            return [@(a.startTime) compare:@(b.startTime)];
        }];
    }

    SpliceKit_log(@"[Transcript] Detected %lu silences (threshold: %.2fs, suspectThreshold: %.2fs)",
                  (unsigned long)self.mutableSilences.count, self.silenceThreshold,
                  self.silenceThreshold * 2.0);
}

- (void)redetectSilencesAndRefreshUI {
    if (self.status != SpliceKitTranscriptStatusReady) return;
    [self detectSilences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    });
}

#pragma mark - Speaker Assignment

- (void)assignSpeakers {
    // If speaker diarization provided real labels, keep them.
    // Fill gaps: short runs of "Unknown" between the same speaker inherit that speaker.
    // This is standard diarization cleanup — the diarizer often drops confidence on
    // 1-2 word fragments at sentence boundaries, creating noise in the display.
    // Users can always manually override via setSpeaker:forWordsFrom:count:.
    @synchronized (self.mutableWords) {
        NSUInteger count = self.mutableWords.count;
        if (count == 0) return;

        // Pass 1: fill empty/nil speakers with "Unknown"
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if (!word.speaker || word.speaker.length == 0) {
                word.speaker = @"Unknown";
            }
        }

        // Pass 2: propagate known speakers to neighboring "Unknown" runs.
        // For each run of Unknown words, if the speakers before and after the run
        // are the same, assign that speaker to the entire run. If only one side
        // has a known speaker, use that. This merges fragments like:
        //   Speaker 1 | Unknown | Speaker 1  →  Speaker 1 | Speaker 1 | Speaker 1
        NSUInteger i = 0;
        while (i < count) {
            if ([self.mutableWords[i].speaker isEqualToString:@"Unknown"]) {
                // Find the end of this Unknown run
                NSUInteger runStart = i;
                while (i < count && [self.mutableWords[i].speaker isEqualToString:@"Unknown"]) {
                    i++;
                }
                NSUInteger runEnd = i; // exclusive
                NSUInteger runLen = runEnd - runStart;

                // Get speakers before and after the run
                NSString *before = (runStart > 0) ? self.mutableWords[runStart - 1].speaker : nil;
                NSString *after = (runEnd < count) ? self.mutableWords[runEnd].speaker : nil;
                BOOL beforeKnown = before && ![before isEqualToString:@"Unknown"];
                BOOL afterKnown = after && ![after isEqualToString:@"Unknown"];

                NSString *assign = nil;
                if (beforeKnown && afterKnown && [before isEqualToString:after]) {
                    // Same speaker on both sides — merge
                    assign = before;
                } else if (runLen <= 3) {
                    // Short run (1-3 words) — assign from whichever side is known
                    if (beforeKnown) assign = before;
                    else if (afterKnown) assign = after;
                }

                if (assign) {
                    for (NSUInteger j = runStart; j < runEnd; j++) {
                        self.mutableWords[j].speaker = assign;
                    }
                }
            } else {
                i++;
            }
        }
    }
}

- (void)setSpeaker:(NSString *)speaker forWordsFrom:(NSUInteger)startIndex count:(NSUInteger)count {
    [self ensurePersistedStateLoaded];

    @synchronized (self.mutableWords) {
        NSUInteger end = MIN(startIndex + count, self.mutableWords.count);
        for (NSUInteger i = startIndex; i < end; i++) {
            self.mutableWords[i].speaker = speaker;
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildTextView];
    });
}

#pragma mark - Media URL Discovery

- (NSURL *)getMediaURLForClip:(id)clip {
    // Chain 1: clip.media.originalMediaURL
    @try {
        if ([clip respondsToSelector:NSSelectorFromString(@"media")]) {
            id media = ((id (*)(id, SEL))objc_msgSend)(clip, NSSelectorFromString(@"media"));
            if (media) {
                SEL omSel = NSSelectorFromString(@"originalMediaURL");
                if ([media respondsToSelector:omSel]) {
                    id url = ((id (*)(id, SEL))objc_msgSend)(media, omSel);
                    if (url && [url isKindOfClass:[NSURL class]]) return url;
                }

                SEL omrSel = NSSelectorFromString(@"originalMediaRep");
                if ([media respondsToSelector:omrSel]) {
                    id rep = ((id (*)(id, SEL))objc_msgSend)(media, omrSel);
                    if (rep) {
                        SEL fuSel = NSSelectorFromString(@"fileURLs");
                        if ([rep respondsToSelector:fuSel]) {
                            id urls = ((id (*)(id, SEL))objc_msgSend)(rep, fuSel);
                            if ([urls isKindOfClass:[NSArray class]] && [(NSArray *)urls count] > 0) {
                                id url = [(NSArray *)urls firstObject];
                                if ([url isKindOfClass:[NSURL class]]) return url;
                            }
                        }
                        SEL urlSel = NSSelectorFromString(@"URL");
                        if ([rep respondsToSelector:urlSel]) {
                            id url = ((id (*)(id, SEL))objc_msgSend)(rep, urlSel);
                            if ([url isKindOfClass:[NSURL class]]) return url;
                        }
                    }
                }

                SEL crSel = NSSelectorFromString(@"currentRep");
                if ([media respondsToSelector:crSel]) {
                    id rep = ((id (*)(id, SEL))objc_msgSend)(media, crSel);
                    if (rep) {
                        SEL fuSel = NSSelectorFromString(@"fileURLs");
                        if ([rep respondsToSelector:fuSel]) {
                            id urls = ((id (*)(id, SEL))objc_msgSend)(rep, fuSel);
                            if ([urls isKindOfClass:[NSArray class]] && [(NSArray *)urls count] > 0) {
                                id url = [(NSArray *)urls firstObject];
                                if ([url isKindOfClass:[NSURL class]]) return url;
                            }
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 1): %@", e.reason);
    }

    // Chain 1b: FFAnchoredClip -> clipRef (FFClipRef) -> assets -> FFAsset -> originalMediaURL
    // FFAnchoredClip is a media reference, not a container. Its .media returns FFClipRef
    // which doesn't have file URLs directly, but its .assets set contains FFAsset objects.
    @try {
        SEL clipRefSel = NSSelectorFromString(@"clipRef");
        if ([clip respondsToSelector:clipRefSel]) {
            id clipRef = ((id (*)(id, SEL))objc_msgSend)(clip, clipRefSel);
            if (clipRef) {
                SEL assetsSel = NSSelectorFromString(@"assets");
                if ([clipRef respondsToSelector:assetsSel]) {
                    id assets = ((id (*)(id, SEL))objc_msgSend)(clipRef, assetsSel);
                    NSArray *assetArray = nil;
                    if ([assets isKindOfClass:[NSSet class]]) assetArray = [(NSSet *)assets allObjects];
                    else if ([assets isKindOfClass:[NSArray class]]) assetArray = assets;
                    for (id asset in assetArray) {
                        SEL omSel = NSSelectorFromString(@"originalMediaURL");
                        if ([asset respondsToSelector:omSel]) {
                            id url = ((id (*)(id, SEL))objc_msgSend)(asset, omSel);
                            if ([url isKindOfClass:[NSURL class]]) return url;
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 1b clipRef): %@", e.reason);
    }

    // Chain 2: clip.assetMediaReference -> resolvedURL
    @try {
        SEL amrSel = NSSelectorFromString(@"assetMediaReference");
        if ([clip respondsToSelector:amrSel]) {
            id ref = ((id (*)(id, SEL))objc_msgSend)(clip, amrSel);
            if (ref) {
                SEL ruSel = NSSelectorFromString(@"resolvedURL");
                if ([ref respondsToSelector:ruSel]) {
                    id url = ((id (*)(id, SEL))objc_msgSend)(ref, ruSel);
                    if ([url isKindOfClass:[NSURL class]]) return url;
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 2): %@", e.reason);
    }

    // Chain 3: KVC path clip.media.fileURL
    @try {
        id url = [clip valueForKeyPath:@"media.fileURL"];
        if ([url isKindOfClass:[NSURL class]]) return url;
    } @catch (NSException *e) {}

    // Chain 4: KVC path clip.clipInPlace.asset.originalMediaURL
    @try {
        id url = [clip valueForKeyPath:@"clipInPlace.asset.originalMediaURL"];
        if ([url isKindOfClass:[NSURL class]]) return url;
    } @catch (NSException *e) {}

    // Chain 5: iterate properties looking for NSURL
    @try {
        if ([clip respondsToSelector:NSSelectorFromString(@"media")]) {
            id media = ((id (*)(id, SEL))objc_msgSend)(clip, NSSelectorFromString(@"media"));
            if (media) {
                unsigned int propCount = 0;
                Class cls = [media class];
                while (cls && cls != [NSObject class]) {
                    objc_property_t *props = class_copyPropertyList(cls, &propCount);
                    for (unsigned int i = 0; i < propCount; i++) {
                        NSString *propName = @(property_getName(props[i]));
                        if ([propName.lowercaseString containsString:@"url"] ||
                            [propName.lowercaseString containsString:@"path"] ||
                            [propName.lowercaseString containsString:@"file"]) {
                            @try {
                                id val = [media valueForKey:propName];
                                if ([val isKindOfClass:[NSURL class]]) {
                                    free(props);
                                    return val;
                                }
                                if ([val isKindOfClass:[NSString class]] &&
                                    [(NSString *)val hasPrefix:@"/"]) {
                                    NSURL *url = [NSURL fileURLWithPath:val];
                                    if ([[NSFileManager defaultManager] fileExistsAtPath:val]) {
                                        free(props);
                                        return url;
                                    }
                                }
                            } @catch (NSException *e) {}
                        }
                    }
                    free(props);
                    cls = class_getSuperclass(cls);
                }
            }
        }
    } @catch (NSException *e) {}

    return nil;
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

#pragma mark - Text View Display

- (void)rebuildTextView {
    self.suppressTextViewCallbacks = YES;
    self.lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);

    NSTextStorage *attrStr = [[NSTextStorage alloc] init];
    NSUInteger textPos = 0;

    // Color definitions
    NSColor *normalColor = [NSColor colorWithCalibratedWhite:0.9 alpha:1.0];
    NSColor *lowConfColor = [NSColor systemOrangeColor];
    NSColor *headerSpeakerColor = [NSColor colorWithCalibratedRed:0.6 green:0.75 blue:1.0 alpha:1.0];
    NSColor *headerTimeColor = [NSColor colorWithCalibratedWhite:0.5 alpha:1.0];
    NSColor *silenceBgColor = [NSColor colorWithCalibratedWhite:0.3 alpha:1.0];
    NSColor *silenceFgColor = [NSColor colorWithCalibratedWhite:0.55 alpha:1.0];

    NSFont *normalFont = [NSFont systemFontOfSize:15];
    NSFont *headerSpeakerFont = [NSFont boldSystemFontOfSize:13];
    NSFont *headerTimeFont = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    NSFont *silenceFont = [NSFont boldSystemFontOfSize:13];

    NSDictionary *normalAttrs = @{
        NSFontAttributeName: normalFont,
        NSForegroundColorAttributeName: normalColor,
        NSCursorAttributeName: [NSCursor IBeamCursor],
        FCPAttrItemType: @"word",
    };

    NSDictionary *lowConfAttrs = @{
        NSFontAttributeName: normalFont,
        NSForegroundColorAttributeName: lowConfColor,
        NSCursorAttributeName: [NSCursor IBeamCursor],
        FCPAttrItemType: @"word",
    };

    // Keep the original array index for click handling without scanning for each marker.
    NSMutableDictionary<NSNumber *, NSNumber *> *silenceMap = [NSMutableDictionary dictionary];
    [self.mutableSilences enumerateObjectsUsingBlock:^(SpliceKitTranscriptSilence *s, NSUInteger index, BOOL *stop) {
        s.textRange = NSMakeRange(0, 0);
        silenceMap[@(s.afterWordIndex)] = @(index);
    }];

    [attrStr beginEditing];
    @synchronized (self.mutableWords) {
        self.wordTimesSearchable = YES;
        double previousStart = -INFINITY, previousEnd = -INFINITY;

        // Compute segments: group by speaker + large time gaps
        NSMutableArray *segments = [NSMutableArray array];
        NSMutableDictionary *currentSegment = nil;
        NSString *currentSpeaker = nil;

        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            SpliceKitTranscriptWord *word = self.mutableWords[i];
            if (!(word.startTime >= previousStart && word.endTime >= previousEnd)) {
                self.wordTimesSearchable = NO;
            }
            previousStart = word.startTime;
            previousEnd = word.endTime;
            BOOL newSegment = NO;

            if (i == 0) {
                newSegment = YES;
            } else if (![word.speaker isEqualToString:currentSpeaker]) {
                // Break on speaker change
                newSegment = YES;
            }

            if (newSegment) {
                currentSegment = [NSMutableDictionary dictionaryWithDictionary:@{
                    @"speaker": word.speaker ?: @"Unknown",
                    @"startWordIndex": @(i),
                    @"startTime": @(word.startTime),
                }];
                [segments addObject:currentSegment];
                currentSpeaker = word.speaker;
            }

            currentSegment[@"endWordIndex"] = @(i);
            currentSegment[@"endTime"] = @(word.endTime);
        }

        // Build the attributed string segment by segment
        for (NSDictionary *segment in segments) {
            NSUInteger segStart = [segment[@"startWordIndex"] unsignedIntegerValue];
            NSUInteger segEnd = [segment[@"endWordIndex"] unsignedIntegerValue];
            NSString *speaker = segment[@"speaker"];
            double segStartTime = [segment[@"startTime"] doubleValue];
            double segEndTime = [segment[@"endTime"] doubleValue];

            // Add spacing before segment (except first)
            if (segStart > 0) {
                SpliceKitTranscript_appendText(attrStr, @"\n\n", @{
                    NSFontAttributeName: [NSFont systemFontOfSize:8],
                    FCPAttrItemType: @"spacer",
                });
                textPos += 2;
            }

            // ── Segment Header: "Speaker 1        00:00:00:00 - 00:00:15:19" ──
            NSString *startTC = SpliceKitTranscript_timecodeFromSeconds(segStartTime, self.frameRate);
            NSString *endTC = SpliceKitTranscript_timecodeFromSeconds(segEndTime, self.frameRate);

            // Speaker name (clickable to rename)
            SpliceKitTranscript_appendText(attrStr, speaker, @{
                NSFontAttributeName: headerSpeakerFont,
                NSForegroundColorAttributeName: headerSpeakerColor,
                NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                NSCursorAttributeName: [NSCursor pointingHandCursor],
                FCPAttrItemType: @"speakerLabel",
                FCPAttrSpeakerName: speaker,
                FCPAttrSegmentStartIndex: @(segStart),
                FCPAttrSegmentEndIndex: @(segEnd),
            });
            textPos += speaker.length;

            // Spacer between speaker and timecode
            NSString *spacer = @"        ";
            SpliceKitTranscript_appendText(attrStr, spacer, @{
                NSFontAttributeName: headerTimeFont,
                FCPAttrItemType: @"header",
            });
            textPos += spacer.length;

            // Timecode range
            NSString *timeStr = [NSString stringWithFormat:@"%@ - %@", startTC, endTC];
            SpliceKitTranscript_appendText(attrStr, timeStr, @{
                NSFontAttributeName: headerTimeFont,
                NSForegroundColorAttributeName: headerTimeColor,
                FCPAttrItemType: @"header",
            });
            textPos += timeStr.length;

            // Newline after header
            SpliceKitTranscript_appendText(attrStr, @"\n", @{
                NSFontAttributeName: normalFont,
                FCPAttrItemType: @"header",
            });
            textPos += 1;

            // ── Words in this segment ──
            for (NSUInteger i = segStart; i <= segEnd; i++) {
                SpliceKitTranscriptWord *word = self.mutableWords[i];

                // Check for silence before this word
                if (i > 0) {
                    NSNumber *silenceIndex = silenceMap[@(i - 1)];
                    if (silenceIndex) {
                        SpliceKitTranscriptSilence *silence = self.mutableSilences[silenceIndex.unsignedIntegerValue];
                        // Insert silence marker: " [···] "
                        NSString *silenceStr = @" [\u22EF] ";

                        NSMutableDictionary *silenceAttrs = [NSMutableDictionary dictionaryWithDictionary:@{
                            NSFontAttributeName: silenceFont,
                            NSForegroundColorAttributeName: silenceFgColor,
                            NSBackgroundColorAttributeName: silenceBgColor,
                            FCPAttrItemType: @"silence",
                            FCPAttrSilenceIndex: silenceIndex,
                            NSToolTipAttributeName: [NSString stringWithFormat:@"Pause: %.1fs (%@ - %@)",
                                silence.duration,
                                SpliceKitTranscript_timecodeFromSeconds(silence.startTime, self.frameRate),
                                SpliceKitTranscript_timecodeFromSeconds(silence.endTime, self.frameRate)],
                        }];

                        silence.textRange = NSMakeRange(textPos, silenceStr.length);

                        SpliceKitTranscript_appendText(attrStr, silenceStr, silenceAttrs);
                        textPos += silenceStr.length;
                    } else if (i > segStart) {
                        // Regular space between words within the same segment
                        SpliceKitTranscript_appendText(attrStr, @" ", normalAttrs);
                        textPos += 1;
                    }
                } else if (i > segStart) {
                    SpliceKitTranscript_appendText(attrStr, @" ", normalAttrs);
                    textPos += 1;
                }

                // Word
                NSDictionary *attrs = (word.confidence < 0.5) ? lowConfAttrs : normalAttrs;
                word.textRange = NSMakeRange(textPos, word.text.length);

                NSMutableDictionary *wordAttrs = [attrs mutableCopy];
                wordAttrs[NSToolTipAttributeName] = [NSString stringWithFormat:@"%@ - %@ (%.0f%%)",
                    SpliceKitTranscript_timecodeFromSeconds(word.startTime, self.frameRate),
                    SpliceKitTranscript_timecodeFromSeconds(word.endTime, self.frameRate),
                    word.confidence * 100];
                wordAttrs[FCPAttrWordIndex] = @(i);

                SpliceKitTranscript_appendText(attrStr, word.text, wordAttrs);
                textPos += word.text.length;
            }
        }
    }

    [attrStr endEditing];
    if (self.textView) {
        NSLayoutManager *layout = self.textView.layoutManager;
        NSUInteger oldLength = self.textView.textStorage.length;
        if (self.searchResultRanges.count && oldLength) {
            [layout removeTemporaryAttribute:NSBackgroundColorAttributeName
                          forCharacterRange:NSMakeRange(0, oldLength)];
        }
        // Adopt the finished storage without copying all of its attribute runs into the live view.
        [layout replaceTextStorage:attrStr];
        self.transcriptStorage = attrStr;
        NSRange selection = self.textView.selectedRange;
        if (NSMaxRange(selection) > textPos) {
            self.textView.selectedRange = NSIntersectionRange(selection, NSMakeRange(0, textPos));
        }
    }
    self.fullText = [attrStr string];

    if (!self.suppressPersistenceWrites && self.status == SpliceKitTranscriptStatusReady) {
        [self persistTranscriptStateForCurrentSequence];
    }

    self.suppressTextViewCallbacks = NO;

    // Re-apply search highlighting if active
    if (self.searchResultRanges.count || self.currentSearchQuery.length || ![self.currentFilter isEqualToString:@"all"]) {
        [self performSearchHighlighting];
    }
}

#pragma mark - Click Handling (Jump Playhead)

- (void)handleClickAtCharIndex:(NSUInteger)charIdx {
    if (charIdx >= self.textView.textStorage.length) return;

    // Check what type of item was clicked
    NSDictionary *attrs = [self.textView.textStorage attributesAtIndex:charIdx effectiveRange:nil];
    NSString *itemType = attrs[FCPAttrItemType];

    if ([itemType isEqualToString:@"word"]) {
        if (self.status != SpliceKitTranscriptStatusReady) return;
        SpliceKitTranscriptWord *word = [self wordAtCharIndex:charIdx];
        if (!word) return;

        SpliceKit_log(@"[Transcript] Clicked word %lu: \"%@\" at %.2fs",
                      (unsigned long)word.wordIndex, word.text, word.startTime);

        [self setPlayheadToTime:word.startTime];
        [self highlightWordRange:NSMakeRange(word.wordIndex, 1)
                           color:[NSColor selectedTextBackgroundColor]];

    } else if ([itemType isEqualToString:@"speakerLabel"]) {
        NSString *currentName = attrs[FCPAttrSpeakerName];
        NSUInteger segStart = [attrs[FCPAttrSegmentStartIndex] unsignedIntegerValue];
        NSUInteger segEnd = [attrs[FCPAttrSegmentEndIndex] unsignedIntegerValue];
        if (currentName) {
            [self showSpeakerRenamePopoverForSpeaker:currentName
                                        segmentStart:segStart
                                          segmentEnd:segEnd
                                         atCharIndex:charIdx];
        }

    } else if ([itemType isEqualToString:@"silence"]) {
        NSNumber *silenceIdx = attrs[FCPAttrSilenceIndex];
        if (silenceIdx && silenceIdx.unsignedIntegerValue < self.mutableSilences.count) {
            SpliceKitTranscriptSilence *silence = self.mutableSilences[silenceIdx.unsignedIntegerValue];
            SpliceKit_log(@"[Transcript] Clicked silence at %.2fs (%.1fs duration)",
                          silence.startTime, silence.duration);
            [self setPlayheadToTime:silence.startTime];
        }
    }
}

- (SpliceKitTranscriptWord *)wordAtCharIndex:(NSUInteger)charIdx {
    @synchronized (self.mutableWords) {
        NSUInteger i = SpliceKitTranscript_lowerBoundChar(self.mutableWords, charIdx, NO);
        if (i < self.mutableWords.count) {
            SpliceKitTranscriptWord *word = self.mutableWords[i];
            if (NSLocationInRange(charIdx, word.textRange)) return word;
        }
    }
    return nil;
}

#pragma mark - Speaker Rename Popover

- (void)showSpeakerRenamePopoverForSpeaker:(NSString *)currentName
                              segmentStart:(NSUInteger)segStart
                                segmentEnd:(NSUInteger)segEnd
                               atCharIndex:(NSUInteger)charIdx {

    // Build the popover content view
    NSView *contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 280, 80)];

    // Text field for new name
    NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSMakeRect(12, 44, 256, 24)];
    nameField.stringValue = currentName;
    nameField.placeholderString = @"Enter speaker name...";
    nameField.font = [NSFont systemFontOfSize:13];
    nameField.bezelStyle = NSTextFieldRoundedBezel;
    [nameField selectText:nil];
    [contentView addSubview:nameField];

    // "Rename all" checkbox
    NSButton *renameAllCheckbox = [NSButton checkboxWithTitle:
        [NSString stringWithFormat:@"Rename all \"%@\" instances", currentName]
                                                      target:nil action:nil];
    renameAllCheckbox.frame = NSMakeRect(12, 12, 200, 20);
    renameAllCheckbox.font = [NSFont systemFontOfSize:11];
    renameAllCheckbox.state = NSControlStateValueOn;
    [contentView addSubview:renameAllCheckbox];

    // Apply button
    NSButton *applyButton = [NSButton buttonWithTitle:@"Rename" target:nil action:nil];
    applyButton.frame = NSMakeRect(214, 8, 56, 28);
    applyButton.bezelStyle = NSBezelStyleRounded;
    applyButton.keyEquivalent = @"\r"; // Enter key
    [contentView addSubview:applyButton];

    // Create popover
    NSPopover *popover = [[NSPopover alloc] init];
    popover.behavior = NSPopoverBehaviorTransient;
    popover.contentSize = NSMakeSize(280, 80);

    NSViewController *vc = [[NSViewController alloc] init];
    vc.view = contentView;
    popover.contentViewController = vc;

    // Wire up the apply action
    __weak typeof(self) weakSelf = self;
    __weak NSPopover *weakPopover = popover;
    applyButton.target = self;
    applyButton.action = @selector(_speakerRenameApply:);

    // Store context for the action via objc_setAssociatedObject
    objc_setAssociatedObject(applyButton, "nameField", nameField, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "renameAll", renameAllCheckbox, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "oldName", currentName, OBJC_ASSOCIATION_COPY);
    objc_setAssociatedObject(applyButton, "segStart", @(segStart), OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "segEnd", @(segEnd), OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "popover", popover, OBJC_ASSOCIATION_RETAIN);

    // Show popover relative to the clicked text
    NSRange glyphRange = [self.textView.layoutManager glyphRangeForCharacterRange:NSMakeRange(charIdx, 1) actualCharacterRange:nil];
    NSRect rect = [self.textView.layoutManager boundingRectForGlyphRange:glyphRange inTextContainer:self.textView.textContainer];
    rect.origin.x += self.textView.textContainerOrigin.x;
    rect.origin.y += self.textView.textContainerOrigin.y;

    [popover showRelativeToRect:rect ofView:self.textView preferredEdge:NSMaxYEdge];

    // Focus the text field
    dispatch_async(dispatch_get_main_queue(), ^{
        [nameField selectText:nil];
        [nameField.window makeFirstResponder:nameField];
    });
}

- (void)_speakerRenameApply:(NSButton *)sender {
    NSTextField *nameField = objc_getAssociatedObject(sender, "nameField");
    NSButton *renameAllCheckbox = objc_getAssociatedObject(sender, "renameAll");
    NSString *oldName = objc_getAssociatedObject(sender, "oldName");
    NSNumber *segStartNum = objc_getAssociatedObject(sender, "segStart");
    NSNumber *segEndNum = objc_getAssociatedObject(sender, "segEnd");
    NSPopover *popover = objc_getAssociatedObject(sender, "popover");

    NSString *newName = nameField.stringValue;
    if (newName.length == 0 || [newName isEqualToString:oldName]) {
        [popover close];
        return;
    }

    BOOL renameAll = (renameAllCheckbox.state == NSControlStateValueOn);

    @synchronized (self.mutableWords) {
        if (renameAll) {
            // Rename all words with this speaker name
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if ([word.speaker isEqualToString:oldName]) {
                    word.speaker = newName;
                }
            }
            SpliceKit_log(@"[Transcript] Renamed all \"%@\" -> \"%@\"", oldName, newName);
        } else {
            // Rename only this segment
            NSUInteger start = segStartNum.unsignedIntegerValue;
            NSUInteger end = segEndNum.unsignedIntegerValue;
            for (NSUInteger i = start; i <= end && i < self.mutableWords.count; i++) {
                self.mutableWords[i].speaker = newName;
            }
            SpliceKit_log(@"[Transcript] Renamed segment %lu-%lu \"%@\" -> \"%@\"",
                (unsigned long)start, (unsigned long)end, oldName, newName);
        }
    }

    [popover close];
    [self rebuildTextView];
}

#pragma mark - Delete Words (Text-Based Editing)

- (void)handleDeleteKeyInTextView {
    NSRange selectedRange = self.textView.selectedRange;
    if (selectedRange.length == 0) {
        NSBeep();
        return;
    }

    // Find all words that overlap with the selection
    NSMutableIndexSet *wordIndices = [NSMutableIndexSet indexSet];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSRange intersection = NSIntersectionRange(selectedRange, word.textRange);
            if (intersection.length > 0) {
                [wordIndices addIndex:word.wordIndex];
            }
        }
    }

    // Also check if any silences are fully selected (for deleting pauses)
    NSMutableArray<SpliceKitTranscriptSilence *> *selectedSilences = [NSMutableArray array];
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        NSRange intersection = NSIntersectionRange(selectedRange, silence.textRange);
        if (intersection.length > 0) {
            [selectedSilences addObject:silence];
        }
    }

    if (wordIndices.count == 0 && selectedSilences.count == 0) {
        NSBeep();
        return;
    }

    // A selection containing only pause markers uses the same batch path.
    if (wordIndices.count == 0) {
        [self deleteSilences:selectedSilences];
        return;
    }

    NSUInteger startIdx = wordIndices.firstIndex;
    NSUInteger count = wordIndices.lastIndex - wordIndices.firstIndex + 1;

    SpliceKit_log(@"[Transcript] Deleting %lu words starting at index %lu",
                  (unsigned long)count, (unsigned long)startIdx);

    NSDictionary *result = [self deleteWordsFromIndex:startIdx count:count];
    SpliceKit_log(@"[Transcript] Delete result: %@", result);
}

#pragma mark - Drag & Drop Word Reordering

- (NSRange)selectedWordRange {
    NSRange sel = self.textView.selectedRange;
    if (sel.length == 0) return NSMakeRange(0, 0);

    NSMutableIndexSet *wordIndices = [NSMutableIndexSet indexSet];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSRange intersection = NSIntersectionRange(sel, word.textRange);
            if (intersection.length > 0) {
                [wordIndices addIndex:word.wordIndex];
            }
        }
    }

    if (wordIndices.count == 0) return NSMakeRange(0, 0);

    NSUInteger first = wordIndices.firstIndex;
    NSUInteger last = wordIndices.lastIndex;
    return NSMakeRange(first, last - first + 1);
}

- (NSUInteger)wordIndexAtCharIndex:(NSUInteger)charIdx {
    @synchronized (self.mutableWords) {
        NSUInteger i = SpliceKitTranscript_lowerBoundChar(self.mutableWords, charIdx, YES);
        if (i == self.mutableWords.count) return i;
        SpliceKitTranscriptWord *word = self.mutableWords[i];
        NSUInteger midpoint = word.textRange.location + word.textRange.length / 2;
        return word.wordIndex + (charIdx > midpoint);
    }
}

- (void)handleDropOfWordStart:(NSUInteger)srcStart count:(NSUInteger)srcCount atCharIndex:(NSUInteger)charIdx {
    NSUInteger destWordIdx = [self wordIndexAtCharIndex:charIdx];

    if (destWordIdx >= srcStart && destWordIdx <= srcStart + srcCount) {
        SpliceKit_log(@"[Transcript] Drop at same position — no-op");
        return;
    }

    SpliceKit_log(@"[Transcript] Drag-drop: words %lu-%lu -> before word %lu",
                  (unsigned long)srcStart, (unsigned long)(srcStart + srcCount - 1),
                  (unsigned long)destWordIdx);

    [self updateStatusUI:@"Moving clips on timeline..."];

    dispatch_async(dispatch_get_main_queue(), ^{
        NSDictionary *result = [self moveWordsFromIndex:srcStart count:srcCount toIndex:destWordIdx];
        if (result[@"error"]) {
            [self updateStatusUI:[NSString stringWithFormat:@"Move failed: %@", result[@"error"]]];
            SpliceKit_log(@"[Transcript] Move error: %@", result[@"error"]);
        }
    });
}

#pragma mark - Timeline Editing Operations

typedef struct {
    CMTimeRange range;
    NSUInteger request;
} SpliceKitTranscriptEditRange;

static NSValue *SpliceKitTranscript_timeRange(double start, double end) {
    return [NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(
        CMTimeMakeWithSeconds(start, 1000000000), CMTimeMakeWithSeconds(end, 1000000000))];
}

static CMTime SpliceKitTranscript_snapTime(CMTime time, CMTime origin, CMTime frame, int inward) {
    double frames = CMTimeGetSeconds(CMTimeSubtract(time, origin)) / CMTimeGetSeconds(frame);
    double ticks = round(frames) * frame.value;
    if (!(ticks >= -0x1p63 && ticks < 0x1p63)) return kCMTimeInvalid;
    CMTime snapped = CMTimeAdd(origin, CMTimeMake((int64_t)ticks, frame.timescale));
    // Seconds cannot represent most frame boundaries exactly; do not trim a frame for that rounding.
    // Stay below the word placement tolerance so a word on the boundary still matches its clip.
    double offset = CMTimeGetSeconds(CMTimeSubtract(snapped, time));
    if (inward > 0 && offset < -0.0000005) return CMTimeAdd(snapped, frame);
    if (inward < 0 && offset > 0.0000005) return CMTimeSubtract(snapped, frame);
    return snapped;
}

static CMTimeRange SpliceKitTranscript_alignRange(CMTimeRange range, CMTimeRange bounds, CMTime frame,
                                                  BOOL preserveSpeech) {
    CMTime end = CMTimeRangeGetEnd(range), limit = CMTimeRangeGetEnd(bounds);
    if (!CMTIMERANGE_IS_VALID(range) || CMTIMERANGE_IS_EMPTY(range) ||
        !CMTIME_IS_NUMERIC(range.start) || !CMTIME_IS_NUMERIC(end) ||
        CMTimeCompare(end, bounds.start) <= 0 || CMTimeCompare(range.start, limit) >= 0) {
        return kCMTimeRangeInvalid;
    }
    CMTime start = SpliceKitTranscript_snapTime(range.start, bounds.start, frame, preserveSpeech ? 1 : 0);
    end = SpliceKitTranscript_snapTime(end, bounds.start, frame, preserveSpeech ? -1 : 0);
    if (!CMTIME_IS_NUMERIC(start) || !CMTIME_IS_NUMERIC(end)) return kCMTimeRangeInvalid;
    return CMTimeRangeFromTimeToTime(CMTimeMaximum(start, bounds.start), CMTimeMinimum(end, limit));
}

static int SpliceKitTranscript_compareEditRanges(const void *a, const void *b) {
    const SpliceKitTranscriptEditRange *left = a, *right = b;
    return (int)CMTimeCompare(CMTimeRangeGetEnd(left->range), CMTimeRangeGetEnd(right->range));
}

static NSUInteger SpliceKitTranscript_mergeEditRanges(const SpliceKitTranscriptEditRange *ranges,
                                                       NSUInteger end, CMTimeRange *merged) {
    NSUInteger i = end - 1;
    *merged = ranges[i].range;
    CMTime start = merged->start, limit = CMTimeRangeGetEnd(*merged);
    while (i > 0 && CMTimeCompare(CMTimeRangeGetEnd(ranges[i - 1].range), start) >= 0) {
        start = CMTimeMinimum(start, ranges[--i].range.start);
    }
    *merged = CMTimeRangeFromTimeToTime(start, limit);
    return i;
}

static CMTimeRange SpliceKitTranscript_rangeOfItem(id root, id item, SEL rangeForClip) {
    SEL selector = ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isTransition))
        ? @selector(effectiveRangeOfObject:) : rangeForClip;
    return ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, selector, item);
}

static NSRange SpliceKitTranscript_itemsForRange(id root, NSArray *items, CMTimeRange range, SEL rangeForClip) {
    NSUInteger lo = 0, hi = items.count;
    while (lo < hi) {
        NSUInteger mid = lo + (hi - lo) / 2;
        CMTimeRange extent = SpliceKitTranscript_rangeOfItem(root, items[mid], rangeForClip);
        if (!CMTIMERANGE_IS_VALID(extent)) return NSMakeRange(NSNotFound, 0);
        if (CMTimeCompare(CMTimeRangeGetEnd(extent), range.start) <= 0) lo = mid + 1;
        else hi = mid;
    }
    NSUInteger first = lo;
    CMTime cursor = range.start, end = CMTimeRangeGetEnd(range);
    while (lo < items.count) {
        CMTimeRange extent = SpliceKitTranscript_rangeOfItem(root, items[lo++], rangeForClip);
        CMTimeRange piece = CMTimeRangeGetIntersection(range, extent);
        if (!CMTIMERANGE_IS_VALID(piece) || CMTIMERANGE_IS_EMPTY(piece) ||
            CMTimeCompare(piece.start, cursor) != 0) break;
        cursor = CMTimeRangeGetEnd(piece);
        if (CMTimeCompare(cursor, end) == 0) return NSMakeRange(first, lo - first);
    }
    return NSMakeRange(NSNotFound, 0);
}

static BOOL SpliceKitTranscript_appendRangeSelection(id root, NSArray *items, NSRange itemRange, CMTimeRange range,
                                                      SEL rangeForClip, Class rangeClass, NSMutableArray *selection) {
    SEL toLocal = @selector(containerToLocalTimeRange:container:);
    SEL wrap = @selector(rangeAndObjectWithRange:andObject:);
    for (NSUInteger i = NSMaxRange(itemRange); i > itemRange.location;) {
        id item = items[--i];
        CMTimeRange extent = SpliceKitTranscript_rangeOfItem(root, item, rangeForClip);
        CMTimeRange piece = CMTimeRangeGetIntersection(range, extent);
        CMTimeRange local = ((CMTimeRange (*)(id, SEL, CMTimeRange, id))STRET_MSG)(item, toLocal, piece, root);
        if (!CMTIMERANGE_IS_VALID(local) || CMTIMERANGE_IS_EMPTY(local)) return NO;
        id entry = ((id (*)(id, SEL, CMTimeRange, id))objc_msgSend)(rangeClass, wrap, local, item);
        if (!entry) return NO;
        [selection addObject:entry];
    }
    return YES;
}

/// Deletes ranges on the primary storyline so Flexo handles connected clips through its native ripple rules.
static NSString *SpliceKitTranscript_rippleDeleteRanges(id timeline, NSArray<NSValue *> *requested,
        BOOL preserveSpeech, NSMutableIndexSet *deletedRequests, NSMutableArray<NSValue *> *appliedRanges,
        CMTime *timeRemoved) {
    if (!timeline) return @"No active timeline";
    SEL frameSel = @selector(sequenceFrameDuration);
    SEL rangeForClip = @selector(effectiveRangeOfObjectClippedByTransitions:);
    SEL wrap = @selector(rangeAndObjectWithRange:andObject:);
    SEL remove = @selector(actionRemoveEditsForRanges:replaceWithGap:removeOperation:rootItem:error:);
    Class rangeClass = objc_getClass("FigTimeRangeAndObject");
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id root = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem));
    if (!root || root != ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) ||
        ((BOOL (*)(id, SEL))objc_msgSend)(root, @selector(isMultiAngle))) {
        return @"Open a project’s primary storyline to delete transcript ranges";
    }
    if (![timeline respondsToSelector:frameSel] || ![root respondsToSelector:rangeForClip] ||
        ![rangeClass respondsToSelector:wrap] || ![sequence respondsToSelector:remove]) {
        return @"Timeline range deletion is unavailable";
    }
    id undoHandler = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(undoHandler));
    NSUndoManager *undo = ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager));
    if (!undo.isUndoRegistrationEnabled) return @"The timeline is not ready for undoable editing";

    // Transcript times and these bounds are in root-item space, not display timecode.
    CMTimeRange bounds = ((CMTimeRange (*)(id, SEL))STRET_MSG)(root, @selector(clippedRange));
    CMTime frame = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, frameSel);
    if (!CMTIMERANGE_IS_VALID(bounds) || !CMTIME_IS_NUMERIC(bounds.start) ||
        !CMTIME_IS_NUMERIC(CMTimeRangeGetEnd(bounds)) || !CMTIME_IS_NUMERIC(frame) || frame.value <= 0) {
        return @"Cannot read the storyline bounds or frame duration";
    }

    NSString *lastError = nil;
    NSMutableData *storage = [NSMutableData dataWithLength:requested.count * sizeof(SpliceKitTranscriptEditRange)];
    SpliceKitTranscriptEditRange *ranges = storage.mutableBytes;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < requested.count; i++) {
        CMTimeRange range = SpliceKitTranscript_alignRange(requested[i].CMTimeRangeValue, bounds, frame, preserveSpeech);
        if (!CMTIMERANGE_IS_VALID(range) || CMTimeCompare(range.duration, frame) < 0) {
            lastError = @"A range is outside the timeline or contains no complete frame";
            continue;
        }
        ranges[count++] = (SpliceKitTranscriptEditRange){range, i};
    }
    if (count == 0) return lastError;
    qsort(ranges, count, sizeof(*ranges), SpliceKitTranscript_compareEditRanges);

    NSMutableArray *selection = [NSMutableArray array];
    NSMutableIndexSet *batchRequests = [NSMutableIndexSet indexSet];
    NSMutableArray<NSValue *> *batchRanges = appliedRanges ? [NSMutableArray array] : nil;
    __block CMTime expected = kCMTimeZero, duration = bounds.duration;
    NSString *(^commitBatch)(void) = ^NSString *{
        if (selection.count == 0) return nil;
        NSError *error = nil;
        // Operation 0 and replaceWithGap=NO match the timeline Delete command.
        // The native action owns actionBegin:/actionEnd: and transition cleanup.
        BOOL saved = ((BOOL (*)(id, SEL, id, BOOL, int, id, NSError **))objc_msgSend)(
            sequence, remove, selection, NO, 0, root, &error);
        CMTimeRange after = ((CMTimeRange (*)(id, SEL))STRET_MSG)(root, @selector(clippedRange));
        CMTime delta = CMTimeSubtract(duration, after.duration);
        duration = after.duration;
        if (CMTIME_IS_NUMERIC(delta) && delta.value > 0) *timeRemoved = CMTimeAdd(*timeRemoved, delta);
        if (!saved) return error.localizedDescription ?: @"Final Cut Pro could not commit the range deletion";
        if (!CMTIME_IS_NUMERIC(delta) || CMTimeCompare(delta, expected) != 0) {
            return @"Timeline duration changed by a different amount than planned; undo and inspect the edit";
        }
        [deletedRequests addIndexes:batchRequests];
        [appliedRanges addObjectsFromArray:batchRanges];
        [batchRequests removeAllIndexes];
        [batchRanges removeAllObjects];
        [selection removeAllObjects];
        expected = kCMTimeZero;
        return nil;
    };

    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems));
    NSUInteger next = count, batchLeft = items.count;
    BOOL open = NO;
    @try {
        while (next > 0) {
            CMTimeRange merged;
            NSUInteger i = SpliceKitTranscript_mergeEditRanges(ranges, next, &merged);
            NSRange itemRange = SpliceKitTranscript_itemsForRange(root, items, merged, rangeForClip);
            if (itemRange.location == NSNotFound) {
                lastError = @"A range does not map continuously to the primary storyline";
                next = i;
                continue;
            }

            BOOL nearTransition = NO;
            NSUInteger first = itemRange.location, last = NSMaxRange(itemRange) - 1;
            for (NSUInteger j = first > 0 ? first - 1 : 0; j <= MIN(last + 1, items.count - 1); j++) {
                if (((BOOL (*)(id, SEL))objc_msgSend)(items[j], @selector(isTransition))) {
                    nearTransition = YES;
                    break;
                }
            }
            if (selection.count && (last >= batchLeft || nearTransition)) {
                // A native range edit can replace its clip or an adjacent transition.
                // Finish the later batch and resolve the earlier range against live items.
                NSString *error = commitBatch();
                if (error) { lastError = error; break; }
                items = ((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems));
                batchLeft = items.count;
                continue;
            }

            NSUInteger savedCount = selection.count;
            if (!SpliceKitTranscript_appendRangeSelection(root, items, itemRange, merged, rangeForClip, rangeClass, selection)) {
                [selection removeObjectsInRange:NSMakeRange(savedCount, selection.count - savedCount)];
                lastError = @"A range could not be converted to local clip coordinates";
                next = i;
                continue;
            }
            if (!open) {
                [undo beginUndoGrouping];
                open = YES;
            }
            batchLeft = first;
            expected = CMTimeAdd(expected, merged.duration);
            if (batchRanges) [batchRanges addObject:[NSValue valueWithCMTimeRange:merged]];
            for (NSUInteger j = i; j < next; j++) [batchRequests addIndex:ranges[j].request];
            next = i;
            if (nearTransition && next > 0) {
                NSString *error = commitBatch();
                if (error) { lastError = error; break; }
                items = ((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems));
                batchLeft = items.count;
            }
        }
        if (next == 0 && selection.count && batchRequests.count) {
            NSString *error = commitBatch();
            if (error) lastError = error;
        }
    } @finally {
        if (open) [undo endUndoGrouping];
    }
    if (timeRemoved->value > 0 && [timeline respondsToSelector:@selector(reloadTimelineView:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(timeline, @selector(reloadTimelineView:), nil);
    }
    return lastError;
}

static NSString *SpliceKitTranscript_moveStorylineItems(id sequence, id root, CMTimeRange source, CMTime destination) {
    SEL splitSel = @selector(operationSplitItem:atTime:forContainer:shouldBladeSplitAudio:newObjectsCreated:error:);
    SEL removeSel = @selector(removeObjectFromContainedItems:);
    SEL insertSel = @selector(insertObject:inContainedItemsAtIndex:);
    if (![sequence respondsToSelector:splitSel] || ![root respondsToSelector:removeSel] ||
        ![root respondsToSelector:insertSel]) return @"Direct storyline moves are unavailable";

    CMTime sourceEnd = CMTimeRangeGetEnd(source);
    CMTime cuts[] = {source.start, sourceEnd, destination};
    SEL itemsSel = @selector(containedItems);
    SEL rangeSel = @selector(effectiveRangeOfObject:);
    // A transition cannot be split. Remove one at a cut; others move with their clips.
    for (id item in [((id (*)(id, SEL))objc_msgSend)(root, itemsSel) copy]) {
        if (!((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isTransition))) continue;
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, rangeSel, item);
        for (NSUInteger i = 0; i < 3; i++) {
            if (CMTimeCompare(range.start, cuts[i]) > 0 ||
                CMTimeCompare(cuts[i], CMTimeRangeGetEnd(range)) > 0) continue;
            ((BOOL (*)(id, SEL, id))objc_msgSend)(root, removeSel, item);
            break;
        }
    }
    for (NSUInteger i = 0; i < 3; i++) {
        for (id item in ((id (*)(id, SEL))objc_msgSend)(root, itemsSel)) {
            CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, rangeSel, item);
            if (CMTimeCompare(range.start, cuts[i]) >= 0 ||
                CMTimeCompare(cuts[i], CMTimeRangeGetEnd(range)) >= 0) continue;
            NSError *error = nil;
            if (!((BOOL (*)(id, SEL, id, CMTime, id, BOOL, id, NSError **))objc_msgSend)(
                    sequence, splitSel, item, cuts[i], root, YES, [NSMutableArray array], &error)) {
                return error.localizedDescription ?: @"Final Cut Pro could not split a storyline item";
            }
            break;
        }
    }

    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(root, itemsSel);
    NSMutableArray *moved = [NSMutableArray array];
    NSUInteger itemCount = items.count, destinationIndex = itemCount;
    CMTime covered = source.start;
    for (NSUInteger i = 0; i < itemCount; i++) {
        id item = items[i];
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, rangeSel, item);
        if (destinationIndex == itemCount && CMTimeCompare(range.start, destination) >= 0) destinationIndex = i;
        if (CMTimeCompare(range.start, source.start) >= 0 && CMTimeCompare(range.start, sourceEnd) < 0) {
            CMTime end = CMTimeRangeGetEnd(range);
            if (!CMTIME_IS_NUMERIC(end) || CMTimeCompare(range.start, covered) > 0 || CMTimeCompare(end, sourceEnd) > 0) {
                return @"The source range does not map continuously to the primary storyline";
            }
            covered = CMTimeMaximum(covered, end);
            [moved addObject:item];
        }
    }
    if (CMTimeCompare(covered, sourceEnd) != 0) {
        return @"The source range does not map continuously to the primary storyline";
    }

    if (CMTimeCompare(destination, sourceEnd) > 0) destinationIndex -= moved.count;
    for (id item in moved) {
        ((BOOL (*)(id, SEL, id))objc_msgSend)(root, removeSel, item);
    }
    if ([((id (*)(id, SEL))objc_msgSend)(root, itemsSel) count] != itemCount - moved.count) {
        return @"Final Cut Pro could not remove the storyline items for the move";
    }
    for (id item in moved) {
        ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(root, insertSel, item, destinationIndex++);
    }
    return nil;
}

static NSString *SpliceKitTranscript_moveRange(id timeline, double start, double end, double destination, BOOL *moved) {
    if (!timeline) return @"No active timeline";
    SEL frameSel = @selector(sequenceFrameDuration);
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id root = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem));
    if (!root || root != ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) ||
        ((BOOL (*)(id, SEL))objc_msgSend)(root, @selector(isMultiAngle))) {
        return @"Open a project’s primary storyline to move transcript ranges";
    }
    if (![timeline respondsToSelector:frameSel] || ![root respondsToSelector:@selector(effectiveRangeOfObject:)] ||
        ![root respondsToSelector:@selector(containedItems)]) return @"Timeline range moves are unavailable";

    CMTimeRange bounds = ((CMTimeRange (*)(id, SEL))STRET_MSG)(root, @selector(clippedRange));
    CMTime frame = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, frameSel);
    CMTime limit = CMTimeRangeGetEnd(bounds);
    if (!CMTIMERANGE_IS_VALID(bounds) || !CMTIME_IS_NUMERIC(bounds.start) ||
        !CMTIME_IS_NUMERIC(limit) || !CMTIME_IS_NUMERIC(frame) || frame.value <= 0) {
        return @"Cannot read the storyline bounds or frame duration";
    }
    CMTimeRange source = SpliceKitTranscript_alignRange(SpliceKitTranscript_timeRange(start, end).CMTimeRangeValue,
                                                        bounds, frame, NO);
    if (!CMTIMERANGE_IS_VALID(source) || CMTimeCompare(source.duration, frame) < 0) {
        return @"The source range is outside the timeline or contains no complete frame";
    }
    CMTime target = SpliceKitTranscript_snapTime(CMTimeMakeWithSeconds(destination, 1000000000), bounds.start, frame, 0);
    if (!CMTIME_IS_NUMERIC(target)) return @"Cannot read the destination time";
    target = CMTimeMaximum(bounds.start, CMTimeMinimum(limit, target));
    if (CMTimeCompare(target, source.start) >= 0 && CMTimeCompare(target, CMTimeRangeGetEnd(source)) <= 0) return nil;

    if (timeline != SpliceKit_getActiveTimelineModule()) return @"Focus the transcript’s timeline before moving words";
    id undoHandler = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(undoHandler));
    NSUndoManager *undo = ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager));
    if (!undo.isUndoRegistrationEnabled) return @"The timeline is not ready for undoable editing";

    NSString *error = SpliceKit_performTimelineEdit(@"Move Words",
        ^NSString *(__unused id editTimeline, id editSequence, id editRoot) {
            return SpliceKitTranscript_moveStorylineItems(editSequence, editRoot, source, target);
        });
    if (!error) {
        *moved = YES;
        if ([timeline respondsToSelector:@selector(reloadTimelineView:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, @selector(reloadTimelineView:), nil);
        }
    }
    return error;
}

static NSString *SpliceKitTranscript_applyRangeDeletion(id timeline, NSArray<NSValue *> *ranges,
        BOOL preserveSpeech, NSMutableIndexSet *deletedRequests, NSMutableArray<NSValue *> *appliedRanges,
        CMTime *timeRemoved) {
    @try {
        return SpliceKitTranscript_rippleDeleteRanges(timeline, ranges, preserveSpeech, deletedRequests,
                                                       appliedRanges, timeRemoved);
    } @catch (NSException *e) {
        return [NSString stringWithFormat:@"Exception: %@", e.reason];
    }
}

NSDictionary *SpliceKitTranscript_deleteTimelineSilenceRanges(id timeline, NSArray<NSValue *> *ranges) {
    NSMutableIndexSet *deleted = [NSMutableIndexSet indexSet];
    CMTime removed = kCMTimeZero;
    NSString *error = SpliceKitTranscript_applyRangeDeletion(timeline, ranges, YES, deleted, nil, &removed);
    NSMutableDictionary *result = [@{@"deletedCount": @(deleted.count),
                                     @"timeRemoved": @(CMTimeGetSeconds(removed))} mutableCopy];
    if (error) result[@"error"] = error;
    return result;
}

- (NSString *)applyTimelineDeletion:(NSArray<NSValue *> *)ranges
                     preserveSpeech:(BOOL)preserveSpeech
                    deletedRequests:(NSMutableIndexSet *)deletedRequests
                      appliedRanges:(NSMutableArray<NSValue *> *)appliedRanges
                        timeRemoved:(CMTime *)timeRemoved {
    return SpliceKitTranscript_applyRangeDeletion([self getActiveTimelineModule], ranges, preserveSpeech,
                                                  deletedRequests, appliedRanges, timeRemoved);
}

- (NSString *)refreshAfterTimelineDeletion:(NSArray<NSValue *> *)appliedRanges
                              wordsDeleted:(BOOL)wordsDeleted timeRemoved:(CMTime)timeRemoved {
    CMTime planned = kCMTimeZero;
    for (NSValue *value in appliedRanges) planned = CMTimeAdd(planned, value.CMTimeRangeValue.duration);
    NSString *error = CMTimeCompare(planned, timeRemoved) == 0
        ? [self resyncTimestampsWithDeletedRanges:appliedRanges wordsDeleted:wordsDeleted]
        : @"Timeline changed by an unexpected amount. Refresh the transcript before editing again.";
    if (error) {
        self.status = SpliceKitTranscriptStatusError;
        self.errorMessage = error;
        [self.mutableSilences removeAllObjects];
    }
    if (self.mutableWords.count == 0 || error) {
        id sequence = [self currentSequence];
        NSDictionary *state = sequence ? SpliceKit_loadSequenceState(sequence) : nil;
        if (state[@"transcript"]) {
            NSMutableDictionary *updated = [state mutableCopy];
            [updated removeObjectForKey:@"transcript"];
            SpliceKit_saveSequenceState(sequence, updated, nil);
        }
    }
    [self rebuildTextView];
    self.deleteSilencesButton.enabled = self.mutableSilences.count > 0;
    return error;
}

- (NSDictionary *)deleteWordRuns:(NSArray<NSValue *> *)wordRuns {
    if (self.status != SpliceKitTranscriptStatusReady) {
        return @{@"error": self.errorMessage ?: @"No ready transcript"};
    }
    NSMutableArray<NSValue *> *ranges = [NSMutableArray arrayWithCapacity:wordRuns.count];
    @synchronized (self.mutableWords) {
        for (NSValue *value in wordRuns) {
            NSRange words = value.rangeValue;
            double start = self.mutableWords[words.location].startTime;
            double end = self.mutableWords[NSMaxRange(words) - 1].endTime;
            [ranges addObject:SpliceKitTranscript_timeRange(start, end)];
        }
    }
    NSMutableIndexSet *deletedRequests = [NSMutableIndexSet indexSet];
    NSMutableArray<NSValue *> *appliedRanges = [NSMutableArray array];
    CMTime removed = kCMTimeZero;
    NSString *lastError = [self applyTimelineDeletion:ranges preserveSpeech:NO deletedRequests:deletedRequests
                                         appliedRanges:appliedRanges timeRemoved:&removed];
    if (deletedRequests.count == 0) {
        if (removed.value > 0) [self refreshAfterTimelineDeletion:appliedRanges wordsDeleted:YES timeRemoved:removed];
        return @{@"error": lastError ?: @"No words deleted"};
    }

    __block NSUInteger deletedWords = 0;
    @synchronized (self.mutableWords) {
        [deletedRequests enumerateIndexesWithOptions:NSEnumerationReverse usingBlock:^(NSUInteger i, BOOL *stop) {
            NSRange range = wordRuns[i].rangeValue;
            [self.mutableWords removeObjectsInRange:range];
            deletedWords += range.length;
        }];
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) self.mutableWords[i].wordIndex = i;
    }
    NSString *syncError = [self refreshAfterTimelineDeletion:appliedRanges wordsDeleted:YES timeRemoved:removed];
    lastError = syncError ?: lastError;
    [self updateStatusUI:lastError ?: [NSString stringWithFormat:@"%lu words, %lu pauses",
        (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];

    if (wordRuns.count == 1) {
        CMTimeRange range = ranges.firstObject.CMTimeRangeValue;
        NSMutableDictionary *result = [@{@"status": lastError ? @"partial" : @"ok",
            @"deletedWords": @(deletedWords), @"duration": @(CMTimeGetSeconds(removed)),
            @"timeRange": @{@"start": @(CMTimeGetSeconds(range.start)),
                            @"end": @(CMTimeGetSeconds(CMTimeRangeGetEnd(range)))}} mutableCopy];
        if (lastError) result[@"lastError"] = lastError;
        return result;
    }
    if (lastError) return @{@"status": @"partial", @"deletedWords": @(deletedWords), @"lastError": lastError};
    return @{@"status": @"ok", @"deletedWords": @(deletedWords)};
}

- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count {
    return [self performTimelineEdit:^NSDictionary *{
        [self ensurePersistedStateLoaded];
        NSUInteger total = self.mutableWords.count;
        if (startIndex >= total) return @{@"error": @"startIndex out of range"};
        if (count == 0) return @{@"error": @"count must be > 0"};
        return [self deleteWordRuns:@[[NSValue valueWithRange:NSMakeRange(startIndex, MIN(count, total - startIndex))]]];
    }];
}

- (NSDictionary *)deleteAllSilences {
    return [self deleteSilencesLongerThan:0];
}

- (NSDictionary *)deleteSilencesLongerThan:(double)minDuration {
    return [self performTimelineEdit:^NSDictionary *{
        [self ensurePersistedStateLoaded];
        NSMutableArray *selected = [NSMutableArray array];
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            if (silence.duration >= minDuration) [selected addObject:silence];
        }
        return [self deleteSilences:selected];
    }];
}

- (NSDictionary *)performTimelineEdit:(NSDictionary *(^)(void))edit {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{ result = edit(); });
    return result ?: @{@"error": @"Timeline edit did not complete"};
}

- (NSDictionary *)deleteSilences:(NSArray<SpliceKitTranscriptSilence *> *)silences {
    if (self.status != SpliceKitTranscriptStatusReady &&
        (silences.count > 0 || self.status == SpliceKitTranscriptStatusError)) {
        return @{@"status": @"partial", @"deletedCount": @0, @"totalSilences": @(silences.count), @"timeRemoved": @0,
                 @"lastError": self.errorMessage ?: @"Transcript timing is unavailable"};
    }
    if (silences.count == 0) {
        return @{@"status": @"ok", @"deletedCount": @0, @"message": @"No silences to delete"};
    }
    NSMutableArray<NSValue *> *ranges = [NSMutableArray arrayWithCapacity:silences.count];
    for (SpliceKitTranscriptSilence *silence in silences) {
        [ranges addObject:SpliceKitTranscript_timeRange(silence.startTime, silence.endTime)];
    }
    NSMutableIndexSet *deleted = [NSMutableIndexSet indexSet];
    NSMutableArray<NSValue *> *appliedRanges = [NSMutableArray array];
    CMTime removed = kCMTimeZero;
    NSString *error = [self applyTimelineDeletion:ranges preserveSpeech:YES deletedRequests:deleted
                                      appliedRanges:appliedRanges timeRemoved:&removed];
    if (deleted.count || removed.value > 0) {
        error = [self refreshAfterTimelineDeletion:appliedRanges wordsDeleted:NO timeRemoved:removed] ?: error;
    }
    [self updateStatusUI:error ?: [NSString stringWithFormat:@"%lu words, %lu pauses — removed %lu silences",
        (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count, (unsigned long)deleted.count]];

    NSMutableDictionary *response = [@{@"status": error ? @"partial" : @"ok", @"deletedCount": @(deleted.count),
        @"totalSilences": @(silences.count), @"timeRemoved": @(CMTimeGetSeconds(removed))} mutableCopy];
    if (error) response[@"lastError"] = error;
    return response;
}

#pragma mark - Move Words (Drag to Reorder)

/// Moves a frame-aligned range on the primary storyline in a single undo step.
- (NSDictionary *)moveWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count toIndex:(NSUInteger)destIndex {
    [self ensurePersistedStateLoaded];
    if (self.status != SpliceKitTranscriptStatusReady) {
        return @{@"error": self.errorMessage ?: @"No ready transcript"};
    }

    @synchronized (self.mutableWords) {
        if (startIndex >= self.mutableWords.count || destIndex > self.mutableWords.count) {
            return @{@"error": @"Index out of range"};
        }
        if (count == 0) return @{@"error": @"count must be > 0"};
        count = MIN(count, self.mutableWords.count - startIndex);
        if (destIndex > startIndex && destIndex < startIndex + count) {
            return @{@"error": @"Cannot move to within source range"};
        }
    }

    SpliceKitTranscriptWord *firstWord = self.mutableWords[startIndex];
    SpliceKitTranscriptWord *lastWord = self.mutableWords[startIndex + count - 1];
    double sourceStart = firstWord.startTime;
    double sourceEnd = lastWord.endTime;

    double destTime;
    if (destIndex == 0) {
        destTime = 0;
    } else if (destIndex >= self.mutableWords.count) {
        SpliceKitTranscriptWord *lastW = self.mutableWords.lastObject;
        destTime = lastW.endTime;
    } else {
        destTime = self.mutableWords[destIndex].startTime;
    }

    SpliceKit_log(@"[Transcript] Moving words %lu-%lu (%.2fs-%.2fs) to index %lu (time %.2fs)",
                  (unsigned long)startIndex, (unsigned long)(startIndex + count - 1),
                  sourceStart, sourceEnd, (unsigned long)destIndex, destTime);

    __block NSString *error = nil;
    __block BOOL moved = NO;
    SpliceKit_executeOnMainThread(^{
        @try {
            error = SpliceKitTranscript_moveRange([self getActiveTimelineModule], sourceStart, sourceEnd, destTime, &moved);
        } @catch (NSException *e) {
            error = [NSString stringWithFormat:@"Exception: %@", e.reason];
        }
    });

    if (error) return @{@"error": error};
    NSDictionary *result = @{@"status": @"ok",
                             @"movedWords": @(moved ? count : 0),
                             @"from": @{@"start": @(sourceStart), @"end": @(sourceEnd)},
                             @"to": @(destTime)};
    if (!moved) {
        [self updateStatusUI:@"Words are already at the destination"];
        return result;
    }

    // Update data model locally: reorder words in the array
    @synchronized (self.mutableWords) {
        NSArray *movedWords = [self.mutableWords subarrayWithRange:NSMakeRange(startIndex, count)];
        [self.mutableWords removeObjectsInRange:NSMakeRange(startIndex, count)];

        NSUInteger adjustedDest = destIndex;
        if (destIndex > startIndex) {
            adjustedDest -= count;
        }
        adjustedDest = MIN(adjustedDest, self.mutableWords.count);

        NSIndexSet *insertIndices = [NSIndexSet indexSetWithIndexesInRange:
            NSMakeRange(adjustedDest, count)];
        [self.mutableWords insertObjects:movedWords atIndexes:insertIndices];

        // Re-index
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
    }

    // Resync timestamps from the actual FCP timeline state
    [self resyncTimestampsWithDeletedRanges:nil wordsDeleted:NO];
    [self rebuildTextView];
    self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
    [self updateStatusUI:[NSString stringWithFormat:@"Moved %lu words — %lu words, %lu pauses",
        (unsigned long)count, (unsigned long)self.mutableWords.count,
        (unsigned long)self.mutableSilences.count]];

    return result;
}

- (void)scheduleRetranscribe {
    SpliceKit_log(@"[Transcript] Scheduling re-transcribe after edit...");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:@"Refreshing transcript..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self performTimelineTranscription];
    });
}

#pragma mark - Resync Timestamps from Timeline
//
// After any edit (move, delete), the word timestamps in our data model may not
// match FCP's actual timeline anymore. This method re-reads the real clip positions
// from FCP and re-maps each word using its immutable sourceMediaTime (position in
// the original source file). This is the most reliable way to stay in sync —
// trying to track cumulative shifts manually is fragile with compound edits.
//

typedef struct {
    double trim, end, timelineStart, furthest;
    NSUInteger order;
} SpliceKitTranscriptSourceRange;

typedef NSDictionary<NSString *, NSMutableData *> SpliceKitTranscriptSourceIndex;

static int SpliceKitTranscript_compareSourceRanges(const void *a, const void *b) {
    double left = ((const SpliceKitTranscriptSourceRange *)a)->trim;
    double right = ((const SpliceKitTranscriptSourceRange *)b)->trim;
    return (left > right) - (left < right);
}

// The middle row is the root of each sorted slice. Cache the subtree's maximum end
// so a long overlapping clip does not force a scan of the short clips beside it.
static double SpliceKitTranscript_indexSourceEnds(SpliceKitTranscriptSourceRange *rows, NSUInteger lo, NSUInteger hi) {
    if (lo == hi) return -INFINITY;
    NSUInteger mid = lo + (hi - lo) / 2;
    double left = SpliceKitTranscript_indexSourceEnds(rows, lo, mid);
    double right = SpliceKitTranscript_indexSourceEnds(rows, mid + 1, hi);
    return rows[mid].furthest = MAX(rows[mid].end, MAX(left, right));
}

static SpliceKitTranscriptSourceIndex *SpliceKitTranscript_indexSources(NSArray<NSDictionary *> *clips) {
    NSMutableDictionary<NSString *, NSMutableData *> *index = [NSMutableDictionary dictionary];
    NSMutableData *all = [NSMutableData data];
    index[@""] = all; // A missing path on a word matches clips from any source.
    NSUInteger order = 0;
    for (NSDictionary *clip in clips) {
        NSURL *url = clip[@"mediaURL"];
        if (!url) continue;
        NSString *path = url.path;
        double trim = [clip[@"trimStart"] doubleValue];
        SpliceKitTranscriptSourceRange row = {
            trim, trim + [clip[@"duration"] doubleValue], [clip[@"timelineStart"] doubleValue], 0, order++
        };
        [all appendBytes:&row length:sizeof(row)];
        if (path.length) {
            NSMutableData *data = index[path];
            if (!data) index[path] = data = [NSMutableData data];
            [data appendBytes:&row length:sizeof(row)];
        }
    }
    [index enumerateKeysAndObjectsUsingBlock:^(NSString *path, NSMutableData *data, BOOL *stop) {
        NSUInteger count = data.length / sizeof(SpliceKitTranscriptSourceRange);
        if (!count) return;
        SpliceKitTranscriptSourceRange *rows = data.mutableBytes;
        qsort(rows, count, sizeof(*rows), SpliceKitTranscript_compareSourceRanges);
        SpliceKitTranscript_indexSourceEnds(rows, 0, count);
    }];
    return index;
}

typedef struct {
    double time, trimTolerance, endTolerance, headroom;
} SpliceKitTranscriptSourceQuery;

typedef void (^SpliceKitTranscriptSourceVisit)(const SpliceKitTranscriptSourceRange *);

static void SpliceKitTranscript_visitSourceRanges(const SpliceKitTranscriptSourceRange *rows, NSUInteger lo,
        NSUInteger hi, SpliceKitTranscriptSourceQuery query, SpliceKitTranscriptSourceVisit visit) {
    if (lo == hi) return;
    NSUInteger mid = lo + (hi - lo) / 2;
    const SpliceKitTranscriptSourceRange *row = &rows[mid];
    if (row->furthest + query.endTolerance <= query.time) return;

    SpliceKitTranscript_visitSourceRanges(rows, lo, mid, query, visit);
    if (query.time < row->trim - query.trimTolerance && row->trim - query.time > query.headroom) return;
    if (query.time < row->end + query.endTolerance) visit(row);
    SpliceKitTranscript_visitSourceRanges(rows, mid + 1, hi, query, visit);
}

static const double SpliceKitTranscript_sourceTolerance = 0.000001;

static void SpliceKitTranscript_resyncMovedWord(SpliceKitTranscriptWord *word, NSData *source) {
    const double fuzzy = 0.01, exact = SpliceKitTranscript_sourceTolerance;
    double time = word.sourceMediaTime;
    __block const SpliceKitTranscriptSourceRange *match = NULL, *fallback = NULL;
    SpliceKitTranscript_visitSourceRanges(source.bytes, 0, source.length / sizeof(SpliceKitTranscriptSourceRange),
        (SpliceKitTranscriptSourceQuery){time, fuzzy, fuzzy, 0}, ^(const SpliceKitTranscriptSourceRange *row) {
            if (time >= row->trim - exact && time < row->end - exact) {
                if (!match || row->order < match->order) match = row;
            } else if (!fallback || row->order < fallback->order) {
                fallback = row;
            }
        });
    if (!match) match = fallback;
    if (match) {
        word.startTime = match->timelineStart + (time - match->trim);
        word.clipTimelineStart = match->timelineStart;
        word.sourceMediaOffset = match->trim;
    }
}

typedef struct {
    double start, duration, clipStart, trimStart;
} SpliceKitTranscriptWordPlacement;

static BOOL SpliceKitTranscript_placeWord(SpliceKitTranscriptWord *word, NSData *source,
                                          double expectedTime, double frame, BOOL canTrimHead,
                                          SpliceKitTranscriptWordPlacement *placement) {
    const double tolerance = SpliceKitTranscript_sourceTolerance;
    double sourceStart = word.sourceMediaTime;
    // A previous edit may have already clipped the word's head, without changing its original anchor.
    if (fabs(word.startTime - word.clipTimelineStart) <= tolerance) {
        sourceStart = MAX(sourceStart, word.sourceMediaOffset);
    }
    double sourceEnd = sourceStart + word.duration;
    canTrimHead = canTrimHead && word.sourceMediaPath.length;
    double headroom = canTrimHead ? frame + tolerance : 0;
    __block double best = INFINITY, bestFollowing = INFINITY;
    __block NSUInteger bestOrder = NSNotFound, followingOrder = NSNotFound;
    __block SpliceKitTranscriptWordPlacement following = {0};
    SpliceKitTranscript_visitSourceRanges(source.bytes, 0, source.length / sizeof(SpliceKitTranscriptSourceRange),
        (SpliceKitTranscriptSourceQuery){sourceStart, tolerance, 0, headroom}, ^(const SpliceKitTranscriptSourceRange *row) {
            double trim = row->trim, end = row->end, clipStart = row->timelineStart;
            double start = clipStart + MAX(0, sourceStart - trim);
            double distance = fabs(start - expectedTime);
            if (sourceStart >= trim - tolerance) {
                // The original scan returned the first in-tolerance match immediately.
                BOOL better = distance <= tolerance && best <= tolerance ? row->order < bestOrder
                    : distance < best || (distance == best && row->order < bestOrder);
                if (!better) return;
                *placement = (SpliceKitTranscriptWordPlacement){
                    start, MAX(0, MIN(end, sourceEnd) - MAX(sourceStart, trim)), clipStart, trim
                };
                best = distance;
                bestOrder = row->order;
            } else if (canTrimHead && trim < sourceEnd && trim - sourceStart <= headroom && distance <= headroom &&
                       (distance < bestFollowing || (distance == bestFollowing && row->order < followingOrder))) {
                following = (SpliceKitTranscriptWordPlacement){clipStart, MIN(end, sourceEnd) - trim, clipStart, trim};
                bestFollowing = distance;
                followingOrder = row->order;
            }
        });
    if (best > tolerance && bestFollowing < best) *placement = following;
    return isfinite(best) || isfinite(bestFollowing);
}

static BOOL SpliceKitTranscript_resyncAfterDeletion(NSArray<SpliceKitTranscriptWord *> *words,
                                                    SpliceKitTranscriptSourceIndex *sources,
                                                    NSArray<NSValue *> *deletedRanges,
                                                    double frame, BOOL wordsDeleted) {
    if (words.count == 0) return YES;
    // Keep the old positions and order intact if even one remaining word cannot be resolved.
    NSMutableData *storage = [NSMutableData dataWithLength:words.count * sizeof(SpliceKitTranscriptWordPlacement)];
    SpliceKitTranscriptWordPlacement *placements = storage.mutableBytes;
    NSUInteger remaining = deletedRanges.count;
    double shift = 0;
    for (NSUInteger i = 0; i < words.count; i++) {
        SpliceKitTranscriptWord *word = words[i];
        double oldStart = word.startTime;
        if (i > 0 && oldStart < words[i - 1].startTime) return NO;
        double insideCut = 0;
        BOOL containsStart = NO;
        // Native batches record disjoint ranges from right to left; words are already time ordered.
        while (remaining > 0) {
            CMTimeRange range = deletedRanges[remaining - 1].CMTimeRangeValue;
            double start = CMTimeGetSeconds(range.start);
            double end = CMTimeGetSeconds(CMTimeRangeGetEnd(range));
            if (oldStart < end) {
                containsStart = oldStart >= start;
                if (containsStart) insideCut = oldStart - start;
                break;
            }
            shift += CMTimeGetSeconds(range.duration);
            remaining--;
        }
        if (!SpliceKitTranscript_placeWord(word, sources[word.sourceMediaPath ?: @""], oldStart - shift - insideCut, frame,
                                          wordsDeleted && containsStart, &placements[i])) return NO;
    }
    for (NSUInteger i = 0; i < words.count; i++) {
        SpliceKitTranscriptWord *word = words[i];
        SpliceKitTranscriptWordPlacement p = placements[i];
        word.startTime = p.start;
        word.duration = p.duration;
        word.clipTimelineStart = p.clipStart;
        word.sourceMediaOffset = p.trimStart;
    }
    return YES;
}

- (NSString *)resyncTimestampsWithDeletedRanges:(NSArray<NSValue *> *)deletedRanges wordsDeleted:(BOOL)wordsDeleted {
    if (self.mutableWords.count == 0) {
        [self.mutableSilences removeAllObjects];
        return nil;
    }
    BOOL isDeletion = deletedRanges != nil;
    SpliceKit_log(@"[Transcript] Resyncing timestamps from timeline...");

    __block NSArray *clipInfos = nil;
    __block double frame = 0;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) return;
            if (wordsDeleted) {
                CMTime duration = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(sequenceFrameDuration));
                frame = CMTimeGetSeconds(duration);
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) return;

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;
            clipInfos = [self collectClipInfosForSequence:sequence primaryObject:primaryObj errorMessage:nil];
        } @catch (NSException *e) {
            SpliceKit_log(@"[Transcript] Resync error: %@", e.reason);
        }
    });

    if (!isDeletion && clipInfos.count == 0) return nil;

    SpliceKitTranscriptSourceIndex *sources = SpliceKitTranscript_indexSources(clipInfos);
    SpliceKit_log(@"[Transcript] Resync: found %lu clips on timeline",
        (unsigned long)(sources[@""].length / sizeof(SpliceKitTranscriptSourceRange)));

    @synchronized (self.mutableWords) {
        if (isDeletion) {
            if (!SpliceKitTranscript_resyncAfterDeletion(self.mutableWords, sources, deletedRanges, frame, wordsDeleted)) {
                return @"Some remaining words could not be matched to the timeline. Refresh the transcript before editing again.";
            }
        } else {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                SpliceKitTranscript_resyncMovedWord(word, sources[word.sourceMediaPath ?: @""]);
            }
        }

        for (NSUInteger i = 1; i < self.mutableWords.count; i++) {
            if (self.mutableWords[i - 1].startTime <= self.mutableWords[i].startTime) continue;
            [self.mutableWords sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
                if (a.startTime < b.startTime) return NSOrderedAscending;
                if (a.startTime > b.startTime) return NSOrderedDescending;
                return NSOrderedSame;
            }];
            for (NSUInteger j = 0; j < self.mutableWords.count; j++) self.mutableWords[j].wordIndex = j;
            break;
        }

    }

    [self detectSilences];
    SpliceKit_log(@"[Transcript] Resync complete");
    return nil;
}

#pragma mark - Playhead Sync
// A 100ms timer that reads FCP's current playhead position and highlights the
// corresponding word in the transcript. Uses three different selector fallbacks
// (currentSequenceTime, playheadTime, playheadSequenceTime) because different
// FCP versions expose the playhead through different methods.
// We only update the highlight when the word changes (not every tick) and
// only clear/set the single affected range to avoid flickering the whole document.

- (void)startPlayheadTimer {
    [self stopPlayheadTimer];
    self.playheadTimer = [NSTimer scheduledTimerWithTimeInterval:0.1
                                                         target:self
                                                       selector:@selector(playheadTimerFired:)
                                                       userInfo:nil
                                                        repeats:YES];
}

- (void)stopPlayheadTimer {
    [self.playheadTimer invalidate];
    self.playheadTimer = nil;
}

- (void)playheadTimerFired:(NSTimer *)timer {
    if (self.status != SpliceKitTranscriptStatusReady) return;
    if (self.mutableWords.count == 0) return;
    if (!self.panel.isVisible) return;

    __block double playheadTime = -1;
    @try {
        id timeline = [self getActiveTimelineModule];
        if (!timeline) return;

        SEL currentTimeSel = NSSelectorFromString(@"currentSequenceTime");
        if ([timeline respondsToSelector:currentTimeSel]) {
            SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                timeline, currentTimeSel);
            double secs = CMTimeToSeconds(t);
            if (secs >= 0) playheadTime = secs;
        }

        if (playheadTime < 0 && [timeline respondsToSelector:@selector(playheadTime)]) {
            SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                timeline, @selector(playheadTime));
            playheadTime = CMTimeToSeconds(t);
        }

        if (playheadTime < 0) {
            id container = [self getEditorContainer];
            SEL pstSel = NSSelectorFromString(@"playheadSequenceTime");
            if (container && [container respondsToSelector:pstSel]) {
                SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    container, pstSel);
                playheadTime = CMTimeToSeconds(t);
            }
        }
    } @catch (NSException *e) {}

    if (playheadTime >= 0) {
        [self updatePlayheadHighlight:playheadTime];
    }
}

- (void)updatePlayheadHighlight:(double)timeInSeconds {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.suppressTextViewCallbacks) return;
        if (self.searchResultRanges.count > 0) return;

        NSTextStorage *storage = self.textView.textStorage;
        NSUInteger storageLen = storage.length;
        if (storageLen == 0) return;

        // Find which word the playhead is on
        NSRange newRange = NSMakeRange(NSNotFound, 0);
        @synchronized (self.mutableWords) {
            NSUInteger i = SpliceKitTranscript_wordIndexAtTime(self.mutableWords, timeInSeconds, self.wordTimesSearchable);
            if (i != NSNotFound) {
                NSRange range = self.mutableWords[i].textRange;
                if (NSMaxRange(range) <= storageLen) newRange = range;
            }
        }

        // Skip update if same word is already highlighted
        if (NSEqualRanges(newRange, self.lastPlayheadHighlightRange)) return;

        self.suppressTextViewCallbacks = YES;

        // Clear only the previous highlight (not the whole document)
        if (self.lastPlayheadHighlightRange.location != NSNotFound &&
            self.lastPlayheadHighlightRange.location + self.lastPlayheadHighlightRange.length <= storageLen) {
            [storage removeAttribute:NSBackgroundColorAttributeName
                               range:self.lastPlayheadHighlightRange];
        }

        // Apply new highlight
        if (newRange.location != NSNotFound) {
            [storage addAttribute:NSBackgroundColorAttributeName
                            value:[NSColor colorWithCalibratedRed:0.2 green:0.5 blue:1.0 alpha:0.3]
                            range:newRange];
        }

        self.lastPlayheadHighlightRange = newRange;
        self.suppressTextViewCallbacks = NO;
    });
}

- (void)highlightWordRange:(NSRange)wordRange color:(NSColor *)color {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.mutableWords.count == 0) return;
        self.suppressTextViewCallbacks = YES;

        NSTextStorage *storage = self.textView.textStorage;
        NSUInteger end = MIN(wordRange.location + wordRange.length, self.mutableWords.count);

        for (NSUInteger i = wordRange.location; i < end; i++) {
            SpliceKitTranscriptWord *word = self.mutableWords[i];
            if (word.textRange.location + word.textRange.length <= storage.length) {
                [storage addAttribute:NSBackgroundColorAttributeName
                                value:color
                                range:word.textRange];
            }
        }

        self.suppressTextViewCallbacks = NO;

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.suppressTextViewCallbacks = YES;
            [storage removeAttribute:NSBackgroundColorAttributeName
                               range:NSMakeRange(0, storage.length)];
            self.suppressTextViewCallbacks = NO;
        });
    });
}

#pragma mark - FCP Integration Helpers
// These reach into FCP's runtime to get the active timeline module and move the
// playhead. The chain is: NSApp -> delegate -> activeEditorContainer -> timelineModule.

- (id)getEditorContainer {
    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
    if (!delegate) return nil;

    SEL aecSel = @selector(activeEditorContainer);
    if (![delegate respondsToSelector:aecSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(delegate, aecSel);
}

- (id)getActiveTimelineModule {
    id container = [self getEditorContainer];
    if (!container) return nil;

    SEL tmSel = NSSelectorFromString(@"timelineModule");
    if ([container respondsToSelector:tmSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(container, tmSel);
    }
    return nil;
}

/// Moves the playhead to an exact time (in seconds) by constructing a CMTime and
/// calling setPlayheadTime: on the timeline module. The timescale is read from
/// the sequence's frame duration so we snap to exact frame boundaries.
- (void)setPlayheadToTime:(double)seconds {
    id timeline = [self getActiveTimelineModule];
    if (!timeline) return;

    int32_t timescale = 600;
    if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
        SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
            timeline, @selector(sequenceFrameDuration));
        if (fd.timescale > 0) timescale = fd.timescale;
    }

    SpliceKitTranscript_CMTime cmTime = {
        .value = (int64_t)(seconds * timescale),
        .timescale = timescale,
        .flags = 1,
        .epoch = 0
    };

    SEL setPlayheadSel = NSSelectorFromString(@"setPlayheadTime:");
    if ([timeline respondsToSelector:setPlayheadSel]) {
        ((void (*)(id, SEL, SpliceKitTranscript_CMTime))objc_msgSend)(timeline, setPlayheadSel, cmTime);
    }
}

#pragma mark - State
// Thread-safe accessors and the getState method used by the MCP API to
// return the full transcript state (words, silences, timecodes, progress).

- (NSArray<SpliceKitTranscriptWord *> *)words {
    @synchronized (self.mutableWords) {
        return [self.mutableWords copy];
    }
}

- (NSArray<SpliceKitTranscriptSilence *> *)silences {
    return [self.mutableSilences copy];
}

- (NSDictionary *)getState {
    [self ensurePersistedStateLoaded];

    NSMutableDictionary *state = [NSMutableDictionary dictionary];

    switch (self.status) {
        case SpliceKitTranscriptStatusIdle:        state[@"status"] = @"idle"; break;
        case SpliceKitTranscriptStatusTranscribing: state[@"status"] = @"transcribing"; break;
        case SpliceKitTranscriptStatusReady:       state[@"status"] = @"ready"; break;
        case SpliceKitTranscriptStatusError:       state[@"status"] = @"error"; break;
    }

    state[@"visible"] = @(self.isVisible);
    state[@"wordCount"] = @(self.mutableWords.count);
    state[@"silenceCount"] = @(self.mutableSilences.count);
    state[@"silenceThreshold"] = @(self.silenceThreshold);
    state[@"frameRate"] = @(self.frameRate);
    state[@"engine"] = (self.engine == SpliceKitTranscriptEngineFCPNative) ? @"fcpNative" :
                       (self.engine == SpliceKitTranscriptEngineParakeet) ? @"parakeet" : @"appleSpeech";
    if (self.engine == SpliceKitTranscriptEngineParakeet) {
        state[@"parakeetModel"] = self.parakeetModelVersion ?: @"v3";
    }
    state[@"speakerDetectionAvailable"] = @(SpliceKitTranscript_isSpeakerDiarizationAvailable());
    state[@"speakerDetectionEnabled"] = @(self.speakerDetectionEnabled);

    if (self.errorMessage) {
        state[@"errorMessage"] = self.errorMessage;
    }

    if (self.fullText) {
        state[@"text"] = self.fullText;
    }

    if (self.status == SpliceKitTranscriptStatusTranscribing) {
        state[@"progress"] = @{
            @"completed": @(self.completedTranscriptions),
            @"total": @(self.totalTranscriptions)
        };
    }

    if (self.mutableWords.count > 0) {
        NSMutableArray *wordList = [NSMutableArray array];
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                [wordList addObject:@{
                    @"index": @(word.wordIndex),
                    @"text": word.text ?: @"",
                    @"startTime": @(word.startTime),
                    @"endTime": @(word.endTime),
                    @"duration": @(word.duration),
                    @"confidence": @(word.confidence),
                    @"speaker": word.speaker ?: @"Unknown"
                }];
            }
        }
        state[@"words"] = wordList;
    }

    if (self.mutableSilences.count > 0) {
        NSMutableArray *silenceList = [NSMutableArray array];
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            [silenceList addObject:@{
                @"startTime": @(silence.startTime),
                @"endTime": @(silence.endTime),
                @"duration": @(silence.duration),
                @"afterWordIndex": @(silence.afterWordIndex),
                @"startTimecode": SpliceKitTranscript_timecodeFromSeconds(silence.startTime, self.frameRate),
                @"endTimecode": SpliceKitTranscript_timecodeFromSeconds(silence.endTime, self.frameRate),
            }];
        }
        state[@"silences"] = silenceList;
    }

    // Gap histogram — helps users pick a useful silence threshold
    if (self.mutableWords.count >= 2) {
        NSUInteger gaps01 = 0, gaps03 = 0, gaps05 = 0, gaps10 = 0, gaps20 = 0, gaps50 = 0;
        @synchronized (self.mutableWords) {
            for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
                SpliceKitTranscriptWord *current = self.mutableWords[i];
                SpliceKitTranscriptWord *next = self.mutableWords[i + 1];
                double gap = next.startTime - current.endTime;
                // Also count intra-word gaps from suspiciously long words
                double wordExcess = current.duration - 1.0;
                double effectiveGap = MAX(gap, wordExcess);
                if (effectiveGap >= 0.1) gaps01++;
                if (effectiveGap >= 0.3) gaps03++;
                if (effectiveGap >= 0.5) gaps05++;
                if (effectiveGap >= 1.0) gaps10++;
                if (effectiveGap >= 2.0) gaps20++;
                if (effectiveGap >= 5.0) gaps50++;
            }
        }
        state[@"gapBuckets"] = @{
            @"0.1+": @(gaps01),
            @"0.3+": @(gaps03),
            @"0.5+": @(gaps05),
            @"1.0+": @(gaps10),
            @"2.0+": @(gaps20),
            @"5.0+": @(gaps50),
        };
    }

    return state;
}

#pragma mark - UI Helpers

- (void)updateStatusUI:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.stringValue = message;
    });
}

- (void)openSpeechRecognitionSettings {
    dispatch_async(dispatch_get_main_queue(), ^{
        // macOS 13+ uses the new System Settings URL scheme
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"];
        [[NSWorkspace sharedWorkspace] openURL:url];
    });
}

- (void)setErrorState:(NSString *)error {
    SpliceKit_log(@"[Transcript] Error: %@", error);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusError;
        self.errorMessage = error;
        [self updateStatusUI:[NSString stringWithFormat:@"Error: %@", error]];
        self.spinner.hidden = YES;
        [self.spinner stopAnimation:nil];
        self.progressBar.hidden = YES;
        self.refreshButton.enabled = YES;
        self.deleteSilencesButton.enabled = NO;
    });
}

#pragma mark - NSTextView Delegate
// We block all direct text editing — the transcript is not a regular text document.
// Insertions are always rejected. Deletions are handled by keyDown: in the custom
// text view subclass, which calls handleDeleteKeyInTextView instead.

- (BOOL)textView:(NSTextView *)textView shouldChangeTextInRange:(NSRange)range
                                               replacementString:(NSString *)string {
    if (self.suppressTextViewCallbacks) return YES;
    if (string.length > 0) return NO;
    return NO; // Deletions handled by keyDown
}

@end
