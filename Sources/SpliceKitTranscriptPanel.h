//
//  SpliceKitTranscriptPanel.h
//  SpliceKit - Text-based editing via speech transcription
//

#ifndef SpliceKitTranscriptPanel_h
#define SpliceKitTranscriptPanel_h

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>

@class SpliceKitTranscriptWord;

// Shared by the transcription panels. The manifest contains only uncached files.
@interface SpliceKitTranscriptionBatch : NSObject
- (instancetype)initWithClips:(NSArray<NSDictionary *> *)clips engine:(NSString *)engine
                        model:(NSString *)model speakers:(BOOL)speakers toolPath:(NSString *)toolPath;
@property (nonatomic, readonly) NSArray<NSDictionary *> *manifestEntries;
- (NSData *)runTask:(NSTask *)task standardError:(NSData **)standardError
       onDiagnostic:(void (^)(NSData *))onDiagnostic;
- (void)mergeResults:(NSArray<NSDictionary *> *)results standardError:(NSData *)standardError
      cacheEmptyWords:(BOOL)cacheEmptyWords;
- (void)appendWordsForClips:(NSArray<NSDictionary *> *)clips
                        to:(NSMutableArray<SpliceKitTranscriptWord *> *)words
             forTranscript:(BOOL)forTranscript;
- (void)logUncachedFilesWithoutWords;
@end

// The ranges are NSValue-wrapped CMTimeRanges in root-item time. Call on the main thread.
NSDictionary *SpliceKitTranscript_deleteTimelineSilenceRanges(id timeline, NSArray<NSValue *> *ranges);

#pragma mark - Data Model

@interface SpliceKitTranscriptWord : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic) double startTime;       // seconds on timeline
@property (nonatomic) double duration;         // seconds
@property (nonatomic) double endTime;          // startTime + duration
@property (nonatomic) double confidence;       // 0.0 - 1.0
@property (nonatomic) NSUInteger wordIndex;    // index in words array
@property (nonatomic) NSRange textRange;       // range in text view string
@property (nonatomic, copy) NSString *clipHandle; // handle to the FCP clip this word belongs to
@property (nonatomic) double clipTimelineStart;   // where the clip starts on timeline
@property (nonatomic) double sourceMediaOffset;   // offset in source media (trim start)
@property (nonatomic) double sourceMediaTime;     // absolute time in source media file (immutable after creation)
@property (nonatomic, copy) NSString *sourceMediaPath; // path to source media file (immutable)
@property (nonatomic, copy) NSString *speaker;    // detected or assigned speaker name
@end

@interface SpliceKitTranscriptSilence : NSObject
@property (nonatomic) double startTime;        // silence start (end of previous word)
@property (nonatomic) double endTime;          // silence end (start of next word)
@property (nonatomic) double duration;         // endTime - startTime
@property (nonatomic) NSUInteger afterWordIndex;  // index of word before this silence (-1 if before first word)
@property (nonatomic) NSRange textRange;       // range in text view string
@end

#pragma mark - Transcript Panel

typedef NS_ENUM(NSInteger, SpliceKitTranscriptStatus) {
    SpliceKitTranscriptStatusIdle = 0,
    SpliceKitTranscriptStatusTranscribing,
    SpliceKitTranscriptStatusReady,
    SpliceKitTranscriptStatusError
};

typedef NS_ENUM(NSInteger, SpliceKitTranscriptEngine) {
    SpliceKitTranscriptEngineFCPNative = 0,   // FCP's built-in AASpeechAnalyzer (fast, on-device)
    SpliceKitTranscriptEngineAppleSpeech,     // SFSpeechRecognizer (slower, network-capable)
    SpliceKitTranscriptEngineParakeet,        // NVIDIA Parakeet TDT 0.6B via FluidAudio (on-device, auto-downloads)
};

@interface SpliceKitTranscriptPanel : NSObject

+ (instancetype)sharedPanel;

// Panel visibility
- (void)showPanel;
- (void)hidePanel;
- (BOOL)isVisible;

// State
@property (nonatomic, readonly) SpliceKitTranscriptStatus status;
@property (nonatomic, readonly) NSArray<SpliceKitTranscriptWord *> *words;
@property (nonatomic, readonly) NSArray<SpliceKitTranscriptSilence *> *silences;
@property (nonatomic, readonly, copy) NSString *fullText;
@property (nonatomic, readonly, copy) NSString *errorMessage;

// Engine selection
@property (nonatomic) SpliceKitTranscriptEngine engine; // default: SpliceKitTranscriptEngineFCPNative
@property (nonatomic, copy) NSString *parakeetModelVersion; // @"v3" (multilingual) or @"v2" (English)

// Silence operations
@property (nonatomic) double silenceThreshold;  // seconds, default 0.3

@end

@interface SpliceKitTranscriptPanel (State)
- (NSDictionary *)getState;
- (void)restorePersistedStateForCurrentSequenceIfNeeded;
- (void)ensurePersistedStateLoaded;  // restore if needed, handles project switches
- (void)clearTranscript;  // clear all words/silences from memory and disk cache
@end

// Transcription
@interface SpliceKitTranscriptPanel (Timeline)
- (void)transcribeTimeline;                    // auto-detect clips from current timeline
@end

@interface SpliceKitTranscriptPanel (SpeechEngines)
- (void)transcribeFromURL:(NSURL *)audioURL;   // transcribe a specific audio/video file
- (void)transcribeFromURL:(NSURL *)audioURL
       timelineStart:(double)timelineStart
       trimStart:(double)trimStart
       trimDuration:(double)trimDuration;
@end

@interface SpliceKitTranscriptPanel (SilencesAndSpeakers)
- (void)detectSilences;                          // recompute silences from word timings
- (void)redetectSilencesAndRefreshUI;            // detectSilences + rebuild text view

// Speaker assignment
- (void)setSpeaker:(NSString *)speaker forWordsFrom:(NSUInteger)startIndex count:(NSUInteger)count;
@end

@interface SpliceKitTranscriptPanel (Editing)
// Editing operations - return result dictionaries
- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count;

- (NSDictionary *)deleteAllSilences;
- (NSDictionary *)deleteSilencesLongerThan:(double)minDuration;
@end

@interface SpliceKitTranscriptPanel (TimelineEdits)
- (NSDictionary *)moveWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count toIndex:(NSUInteger)destIndex;
@end

@interface SpliceKitTranscriptPanel (Search)
// Search
- (NSDictionary *)searchTranscript:(NSString *)query;
@end

@interface SpliceKitTranscriptPanel (Sync)
// Playhead sync
- (void)updatePlayheadHighlight:(double)timeInSeconds;
@end

#endif /* SpliceKitTranscriptPanel_h */
