//
//  SpliceKitCaptionPanelInternal.h
//  Declares private caption panel state, category methods, and shared helpers.
//

#ifndef SpliceKitCaptionPanelInternal_h
#define SpliceKitCaptionPanelInternal_h

#import "SpliceKitCaptionPanel.h"
#import "SpliceKit.h"
#import "SpliceKitTimelineEdit.h"
#import "SpliceKitTranscriptDiagnostics.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// ARM64 returns all structs via objc_msgSend; x86_64 needs _stret for structs >16 bytes.
#if defined(__x86_64__)
#define STRET_MSG objc_msgSend_stret
#else
#define STRET_MSG objc_msgSend
#endif

// Forward declare properties for panel UI
@interface SpliceKitCaptionPanel ()
@property (nonatomic, strong) NSTextField *statusLabel;
@end

typedef struct {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
} SpliceKitCaption_CMTime;

typedef struct {
    SpliceKitCaption_CMTime start;
    SpliceKitCaption_CMTime duration;
} SpliceKitCaption_CMTimeRange;

#pragma mark - SpliceKitCaptionPanel
@interface SpliceKitCaptionPanel () <NSWindowDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) SpliceKitCaptionStyle *style;
// Live caption state belongs to the main thread.
@property (nonatomic, strong) NSArray<SpliceKitTranscriptWord *> *captionWords;
@property (nonatomic, strong) NSArray<SpliceKitCaptionSegment *> *captionSegments;
@property (nonatomic) SpliceKitCaptionStatus status;
@property (nonatomic, copy) NSString *errorMessage;
@property (nonatomic, strong) NSDictionary *lastGenerateResult;

// UI
@property (nonatomic, strong) NSPopUpButton *presetPopup;
@property (nonatomic, strong) NSPopUpButton *enginePopup;
@property (nonatomic, strong) NSPopUpButton *fontPopup;
@property (nonatomic, strong) NSTextField *fontSizeField;
@property (nonatomic, strong) NSSlider *fontSizeSlider;
@property (nonatomic, strong) NSColorWell *textColorWell;
@property (nonatomic, strong) NSColorWell *highlightColorWell;
@property (nonatomic, strong) NSColorWell *outlineColorWell;
@property (nonatomic, strong) NSSlider *outlineWidthSlider;
@property (nonatomic, strong) NSColorWell *shadowColorWell;
@property (nonatomic, strong) NSSlider *shadowBlurSlider;
@property (nonatomic, strong) NSPopUpButton *positionPopup;
@property (nonatomic, strong) NSPopUpButton *animationPopup;
@property (nonatomic, strong) NSButton *allCapsCheckbox;
@property (nonatomic, strong) NSButton *wordHighlightCheckbox;
@property (nonatomic, strong) NSPopUpButton *groupingPopup;
@property (nonatomic, strong) NSTextField *groupingValueField;
@property (nonatomic, strong) NSView *previewView;
@property (nonatomic, strong) NSTextField *previewLabel;
@property (nonatomic, strong) NSButton *transcribeButton;
@property (nonatomic, strong) NSButton *generateButton;
@property (nonatomic, strong) NSButton *exportSRTButton;
@property (nonatomic, strong) NSButton *exportTXTButton;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, strong) NSProgressIndicator *progressBar;

// Frame rate info (detected from timeline)
@property (nonatomic) int fdNum;   // frame duration numerator
@property (nonatomic) int fdDen;   // frame duration denominator
@property (nonatomic) double frameRate;
@property (nonatomic) int videoWidth;
@property (nonatomic) int videoHeight;
@property (nonatomic) BOOL suppressPersistenceWrites;
@property (nonatomic, copy) NSString *lastRestoredSequenceKey;
@property (nonatomic, strong) NSMutableSet<NSString *> *legacyCaptionRepairsWithUnsavedState;
@property (nonatomic) NSUInteger captionTranscriptionGeneration;
@property (nonatomic, strong) id automaticRestoreObserver;
@property (nonatomic, strong) id automaticSequenceRestoreObserver;
@property (nonatomic) NSUInteger automaticRestoreGeneration;
@end

@interface SpliceKitCaptionPanel () {
    // Backing storage of properties that the categories read directly.
    SpliceKitCaptionStyle *_style;
}
- (instancetype)init;
- (void)setupPanelIfNeeded;
- (NSArray<SpliceKitCaptionSegment *> *)segments;
- (NSArray<SpliceKitTranscriptWord *> *)words;
@end

@interface SpliceKitCaptionPanel (VisibilityPrivate)
- (void)enableAutomaticRestore;
@end

@interface SpliceKitCaptionPanel (PersistencePrivate)
- (void)persistCaptionDraftStateForCurrentSequence;
- (void)persistGeneratedCaptionState;
@end

@interface SpliceKitCaptionPanel (TimelinePrivate)
- (CGFloat)yOffsetForStyle:(SpliceKitCaptionStyle *)style;
@end

@interface SpliceKitCaptionPanel (TranscriptionPrivate)
- (void)runCaptionTranscriptionForSequence:(id)sequence completion:(void (^)(NSString *error))completion;
- (void)transcriptionFailedWithError:(NSString *)error;
- (void)supersedeCaptionTranscription;
@end

@interface SpliceKitCaptionPanel (ExportPrivate)
- (void)detectTimelineProperties;
@end

// A generation owns its style and immutable segment snapshot until the worker returns.
@interface SpliceKitCaptionXML : NSObject
@property (nonatomic, strong) SpliceKitCaptionStyle *style;
@property (nonatomic, strong) NSArray<SpliceKitCaptionSegment *> *segments;
@property (nonatomic) int fdNum;
@property (nonatomic) int fdDen;
@property (nonatomic) int videoWidth;
@property (nonatomic) int videoHeight;
@property (nonatomic) double frameRate;
- (NSString *)buildSegmentFCPXML;
- (NSString *)buildWordLevelFCPXML;
@end

@interface SpliceKitCaptionXML (BasicTitles)
- (NSString *)segmentTitleXMLForSegment:(SpliceKitCaptionSegment *)segment styleIndex:(NSUInteger)index;
@end

extern NSNotificationName const SpliceKitCaptionDidGenerateNotification;

#pragma GCC visibility push(hidden)

// SpliceKitCaptionPanelModels.m
NSString *SpliceKitCaption_colorToFCPXML(NSColor *color);
NSNumber *SpliceKitCaption_number(id value);
NSString *SpliceKitCaption_escapeXML(NSString *str);
NSDictionary *SpliceKitCaption_transcriptWordToDictionary(SpliceKitTranscriptWord *word);
SpliceKitTranscriptWord *SpliceKitCaption_transcriptWordFromDictionary(NSDictionary *dict);

// SpliceKitCaptionPanelExport.m
long long SpliceKitCaption_durationFrames(double seconds, int fdNum, int fdDen);
NSString *SpliceKitCaption_durRational(double seconds, int fdNum, int fdDen);
long long SpliceKitCaption_frameCountForSeconds(double seconds, int fdNum, int fdDen, BOOL allowZero);

// SpliceKitCaptionPanelTimelineRuntimeTitles.m
extern NSString * const kSpliceKitCaptionStorylineName;
NSString *SpliceKitLegacyCaptionStorylineName(void);
BOOL SpliceKitCaption_usesWordHighlightRuntimeStyle(SpliceKitCaptionStyle *style);
NSAttributedString *SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(NSArray<NSString *> *displayWords,
    NSUInteger activeWordIndex,
    SpliceKitCaptionStyle *style);
NSAttributedString *SpliceKitCaption_effectFieldAttributedText(id effect);
NSAttributedString *SpliceKitCaption_mergeAttributedTextWithTemplate(NSAttributedString *desired,
    NSDictionary<NSAttributedStringKey, id> *templateAttrs);
NSAttributedString *SpliceKitCaption_normalizeEffectText(id effect, NSAttributedString *text);
id SpliceKitCaption_primaryObjectForSequence(id sequence);
BOOL SpliceKitCaption_isGeneratorTitleObject(id obj);
BOOL SpliceKitCaption_applyGeneratorPositionYOffset(id titleObject, CGFloat yOffset, BOOL saveToEffect);

// SpliceKitCaptionPanelPersistence.m
id SpliceKitCaption_currentSequence(void);
void SpliceKitCaption_removeLegacyGeneratedState(NSMutableDictionary *captions);

#pragma GCC visibility pop

@interface SpliceKitCaptionPanel (TranscriptionWordsPrivate)
- (double)captionFrameDurationSeconds;
- (NSArray<SpliceKitTranscriptWord *> *)normalizedCaptionWordsFromWords:(NSArray<SpliceKitTranscriptWord *> *)words
                                                                 context:(NSString *)context;
- (NSArray<SpliceKitTranscriptWord *> *)normalizedCaptionWordsFromWords:(NSArray<SpliceKitTranscriptWord *> *)words
                                                           frameDuration:(double)frameDuration context:(NSString *)context;
@end

@interface SpliceKitCaptionPanel (TranscriptionMedia)
- (NSArray<NSMutableDictionary *> *)collectClipInfosForSequence:(id)sequence
    primaryObject:(id)primaryObject errorMessage:(NSString **)errorMessageOut;
@end

@interface SpliceKitCaptionPanel (Layout)
- (void)buildUI:(NSView *)content;
@end

@interface SpliceKitCaptionPanel (Controls)
- (void)syncUIFromStyle;
- (NSString *)currentEngineID;
- (void)presetChanged:(id)sender;
- (void)engineChanged:(id)sender;
- (void)fontChanged:(id)sender;
- (void)fontSizeChanged:(id)sender;
- (void)colorChanged:(id)sender;
- (void)outlineWidthChanged:(id)sender;
- (void)shadowBlurChanged:(id)sender;
- (void)positionChanged:(id)sender;
- (void)animationChanged:(id)sender;
- (void)capsToggled:(id)sender;
- (void)highlightToggled:(id)sender;
- (void)groupingChanged:(id)sender;
- (void)transcribeClicked:(id)sender;
- (void)generateClicked:(id)sender;
- (void)exportSRTClicked:(id)sender;
- (void)exportTXTClicked:(id)sender;
@end

@interface SpliceKitCaptionPanel (TimelineRuntimeTitles)
- (NSDictionary *)addCaptionTitlesWithEntries:(NSArray<NSDictionary *> *)entries
                                       style:(SpliceKitCaptionStyle *)style frame:(CMTime)frame yOffset:(CGFloat)yOffset;
@end

#endif
