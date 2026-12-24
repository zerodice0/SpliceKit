//
//  SpliceKitTranscriptPanelInternal.h
//  Private panel state and declarations shared by the transcript editing files.
//

#ifndef SpliceKitTranscriptPanelInternal_h
#define SpliceKitTranscriptPanelInternal_h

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

#pragma mark - Forward Declarations
@interface SpliceKitTranscriptPanel (TextViewCallbacks)
- (void)handleClickAtCharIndex:(NSUInteger)charIdx;
- (void)handleDeleteKeyInTextView;
- (void)handleDropOfWordStart:(NSUInteger)srcStart count:(NSUInteger)srcCount atCharIndex:(NSUInteger)charIdx;
- (NSUInteger)wordIndexAtCharIndex:(NSUInteger)charIdx;
- (NSRange)selectedWordRange;
- (void)focusSearchField;
@end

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
- (void)setupDragTypes;
@end

#pragma mark - SpliceKitTranscriptPanel Private
//
// Same CMTime struct trick as in SpliceKitServerInternal.h — we define our own copy
// so we can read struct return values from objc_msgSend without linking CoreMedia.
//
typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } SpliceKitTranscript_CMTime;

typedef struct { SpliceKitTranscript_CMTime start; SpliceKitTranscript_CMTime duration; } SpliceKitTranscript_CMTimeRange;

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

// Transcription tracking (main thread)
@property (nonatomic, strong) NSObject *transcriptionJob;
@property (nonatomic, weak) id transcriptionSequence;
@property (nonatomic) BOOL transcriptionHadSequence;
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

- (void)updateStatusUI:(NSString *)message;
- (void)setErrorState:(NSString *)error;
- (void)stopTranscriptionProgress;
@end

@interface SpliceKitTranscriptPanel (TranscriptionJobs)
- (NSObject *)beginTranscriptionWithMessage:(NSString *)message;
- (void)runTranscriptionWorkForJob:(NSObject *)job work:(dispatch_block_t)work;
- (void)enqueueTranscriptionUpdateForJob:(NSObject *)job update:(dispatch_block_t)update;
- (void)failTranscriptionForJob:(NSObject *)job error:(NSString *)error;
- (void)finishTranscriptionForJob:(NSObject *)job
                           words:(NSArray<SpliceKitTranscriptWord *> *)words
                      engineName:(NSString *)engineName
                       startTime:(NSDate *)startTime
                       clipCount:(NSUInteger)clipCount;
@end

@interface SpliceKitTranscriptPanel (StateInternal)
- (id)currentSequence;
- (void)persistTranscriptStateForCurrentSequence;
@end

@interface SpliceKitTranscriptPanel (SearchInternal)
- (void)refreshClicked:(id)sender;
- (void)engineChanged:(id)sender;
- (void)speakerDetectionToggled:(id)sender;
- (void)updateSpeakerCheckboxState;
- (void)filterChanged:(id)sender;
- (void)deleteResultsClicked:(id)sender;
- (void)deleteSilencesClicked:(id)sender;
- (void)prevResultClicked:(id)sender;
- (void)nextResultClicked:(id)sender;
- (void)performSearchHighlighting;
@end

@interface SpliceKitTranscriptPanel (SpeechEnginesInternal)
- (void)requestSpeechAuthorizationForJob:(NSObject *)job completion:(void(^)(BOOL authorized))completion;
- (void)performFCPNativeTranscriptionForJob:(NSObject *)job;
- (void)performAppleSpeechTranscriptionForJob:(NSObject *)job speakers:(BOOL)speakers;
- (void)transcribeAudioFile:(NSURL *)audioURL
              timelineStart:(double)timelineStart
                  trimStart:(double)trimStart
               trimDuration:(double)trimDuration
                 clipHandle:(NSString *)clipHandle
                   speakers:(BOOL)speakers
                        job:(NSObject *)job
                 completion:(void(^)(NSArray<SpliceKitTranscriptWord *> *, NSError *))completion;
@end

@interface SpliceKitTranscriptPanel (TimelineInternal)
- (NSArray *)collectClipInfosForSequence:(id)sequence primaryObject:(id)primaryObject errorMessage:(NSString **)errorMessageOut;
- (id)transcriptAssetCandidateForClipInfo:(NSDictionary *)clipInfo assetsSelector:(SEL)assetsSel;
- (NSString *)mediaPathForTranscriptAsset:(id)asset;
@end

@interface SpliceKitTranscriptPanel (Parakeet)
- (void)performParakeetTranscriptionForJob:(NSObject *)job model:(NSString *)model speakers:(BOOL)speakers;
@end

@interface SpliceKitTranscriptPanel (SilencesAndSpeakersInternal)
- (void)assignSpeakers;
- (NSURL *)getMediaURLForClip:(id)clip;
@end

@interface SpliceKitTranscriptPanel (Display)
- (void)rebuildTextView;
@end

@interface SpliceKitTranscriptPanel (EditingInternal)
- (NSDictionary *)deleteWordRuns:(NSArray<NSValue *> *)wordRuns;
@end

@interface SpliceKitTranscriptPanel (SyncInternal)
- (NSString *)resyncTimestampsWithDeletedRanges:(NSArray<NSValue *> *)deletedRanges wordsDeleted:(BOOL)wordsDeleted;
- (void)startPlayheadTimer;
- (void)stopPlayheadTimer;
- (void)highlightWordRange:(NSRange)wordRange color:(NSColor *)color;
- (id)getActiveTimelineModule;
- (void)setPlayheadToTime:(double)seconds;
@end

#pragma GCC visibility push(hidden)

// SpliceKitTranscriptPanelModels.m
NSDictionary *SpliceKitTranscript_wordToDictionary(SpliceKitTranscriptWord *word);
SpliceKitTranscriptWord *SpliceKitTranscript_wordFromDictionary(NSDictionary *dict);
NSDictionary *SpliceKitTranscript_silenceToDictionary(SpliceKitTranscriptSilence *silence);
SpliceKitTranscriptSilence *SpliceKitTranscript_silenceFromDictionary(NSDictionary *dict);

// SpliceKitTranscriptPanelSpeechEngines.m
BOOL SpliceKitTranscript_isSpeakerDiarizationAvailable(void);

// SpliceKitTranscriptPanelEditingTimeline.m
NSValue *SpliceKitTranscript_timeRange(double start, double end);

// SpliceKitTranscriptPanelDisplay.m
NSString *SpliceKitTranscript_timecodeFromSeconds(double seconds, double fps);
NSUInteger SpliceKitTranscript_lowerBoundChar(NSArray<SpliceKitTranscriptWord *> *words,
    NSUInteger index, BOOL insertion);

// SpliceKitTranscriptPanelSync.m
double CMTimeToSeconds(SpliceKitTranscript_CMTime t);

#pragma GCC visibility pop

@interface SpliceKitTranscriptPanel (TimelineEditsPrivate)
- (NSString *)applyTimelineDeletion:(NSArray<NSValue *> *)ranges
                     preserveSpeech:(BOOL)preserveSpeech
                    deletedRequests:(NSMutableIndexSet *)deletedRequests
                      appliedRanges:(NSMutableArray<NSValue *> *)appliedRanges
                        timeRemoved:(CMTime *)timeRemoved;
@end

@interface SpliceKitTranscriptPanel (ParakeetBatch)
- (BOOL)transcribeParakeetBatch:(SpliceKitTranscriptionBatch *)batch binaryPath:(NSString *)binaryPath
                         model:(NSString *)model speakers:(BOOL)speakers job:(NSObject *)job
              hadCoreMLWarning:(BOOL *)hadCoreMLWarning;
@end

#endif
