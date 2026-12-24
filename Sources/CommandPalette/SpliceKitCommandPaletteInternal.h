//
//  SpliceKitCommandPaletteInternal.h
//  Private view declarations, state, and helpers shared by the command palette files.
//

#ifndef SpliceKitCommandPaletteInternal_h
#define SpliceKitCommandPaletteInternal_h

#import "SpliceKitCommandPalette.h"
#import "SpliceKit.h"
#import "SpliceKitAnalysisCache.h"
#import "SpliceKitTranscriptPanel.h"
#import "SpliceKitURLImport.h"
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Speech/Speech.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <errno.h>
#import <fcntl.h>
#import <poll.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>

extern NSDictionary *SpliceKit_handleRequest(NSDictionary *request);

@interface SpliceKitCommandSearchField : NSTextField
@property (nonatomic, weak) NSTableView *targetTableView;
@end

#pragma mark - Siri Orb
@interface SpliceKitCommandPalettePanel : NSPanel
@end

@interface SpliceKitSiriOrbView : NSView
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic, strong) CAGradientLayer *fallbackLayer;
@end

#pragma mark - Glass Row Views
@interface SpliceKitPaletteRowView : NSTableRowView
@property (nonatomic, assign) BOOL separatorRow;
@end

#pragma mark - Command Row View
@interface SpliceKitCommandRowView : NSTableCellView
@property (nonatomic, strong) NSView *cardView;
@property (nonatomic, strong) NSView *iconPlate;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *starLabel;
@property (nonatomic, strong) NSTextField *nameLabel;
@property (nonatomic, strong) NSTextField *detailLabel;
@property (nonatomic, strong) NSTextField *categoryLabel;
@property (nonatomic, strong) NSTextField *shortcutLabel;
- (void)configureWithCommand:(SpliceKitCommand *)cmd isFavorited:(BOOL)favorited selected:(BOOL)selected;
@end

#pragma mark - AI Result Row
@interface FCPAIResultRowView : NSTableCellView
@property (nonatomic, strong) NSView *iconPlate;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *label;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@end

#pragma mark - Separator Row View
@interface FCPSeparatorRowView : NSTableCellView
@end

#pragma mark - Bubble Stage Views
@interface SpliceKitSuggestionBubbleView : NSVisualEffectView
@property (nonatomic, strong) NSView *iconPlate;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *titleLabel;
- (void)configureWithCommand:(SpliceKitCommand *)cmd emphasis:(BOOL)emphasis;
@end

@interface SpliceKitLatencyPillView : NSVisualEffectView
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) CAGradientLayer *shimmerLayer;
- (void)configureWithText:(NSString *)text;
@end

@interface SpliceKitResultPlatterView : NSVisualEffectView
@property (nonatomic, strong) NSView *iconPlate;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *badgeLabel;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subtitleLabel;
@property (nonatomic, strong) NSTextField *footnoteLabel;
- (void)configureWithTitle:(NSString *)title
                  subtitle:(NSString *)subtitle
                     badge:(NSString *)badge
                  footnote:(NSString *)footnote
                symbolName:(NSString *)symbolName
                    accent:(NSColor *)accent;
@end

typedef NS_ENUM(NSInteger, SpliceKitPalettePresentationState) {
    SpliceKitPalettePresentationStateHidden = 0,
    SpliceKitPalettePresentationStateStarterSuggestions,
    SpliceKitPalettePresentationStateTypingSuggestions,
    SpliceKitPalettePresentationStateLatencyPill,
    SpliceKitPalettePresentationStateResultPlatter,
};

@interface SpliceKitCommandPalette () <NSTableViewDelegate, NSTableViewDataSource,
                                  NSTextFieldDelegate, NSWindowDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSTextField *searchField;
@property (nonatomic, strong) NSTableView *tableView;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSView *backgroundView;
@property (nonatomic, strong) NSView *searchChromeView;
@property (nonatomic, strong) NSView *heroStageView;
@property (nonatomic, strong) NSStackView *heroSuggestionStackView;
@property (nonatomic, strong) NSStackView *heroContinuerStackView;
@property (nonatomic, strong) SpliceKitLatencyPillView *heroLatencyPillView;
@property (nonatomic, strong) SpliceKitResultPlatterView *heroResultPlatterView;
@property (nonatomic, strong) NSLayoutConstraint *heroStageHeightConstraint;
@property (nonatomic, strong) CAGradientLayer *shellTintLayer;
@property (nonatomic, strong) CAGradientLayer *searchBodyLayer;
@property (nonatomic, strong) CAGradientLayer *searchGlossLayer;
@property (nonatomic, strong) CAGradientLayer *searchEdgeLayer;
@property (nonatomic, strong) SpliceKitSiriOrbView *orbView;
@property (nonatomic, strong) NSButton *dictationButton;
@property (nonatomic, strong) NSTextField *statusLabel;

@property (nonatomic, strong) NSArray<SpliceKitCommand *> *allCommands;
@property (nonatomic, strong) NSArray<SpliceKitCommand *> *masterCommands; // original full list
@property (nonatomic, strong) NSArray<SpliceKitCommand *> *filteredCommands;
@property (nonatomic, assign) BOOL aiLoading;
@property (nonatomic, strong) NSString *aiQuery;
@property (nonatomic, strong) NSString *aiCompletedQuery; // query that already has results
@property (nonatomic, strong) NSArray<NSDictionary *> *aiResults;
@property (nonatomic, strong) NSString *aiError;
@property (nonatomic, assign) BOOL inBrowseMode;
@property (nonatomic, strong) NSTimer *aiDebounceTimer;

@property (nonatomic, strong) id localEventMonitor;

// Favorites
@property (nonatomic, strong) NSMutableSet<NSString *> *favoriteKeys; // "type::action" for O(1) lookup
@property (nonatomic, strong) NSArray<SpliceKitCommand *> *rawBrowseCommands; // pre-injection list

// Gemma 4 (MLX) AI engine
@property (nonatomic, strong) NSPopUpButton *aiEnginePopup;
@property (nonatomic, assign) NSInteger gemmaMaxIterations;
@property (atomic, strong) NSArray *gemmaToolSchema;
@property (atomic, assign) BOOL gemmaCancelled;
@property (nonatomic, strong) NSString *gemmaCurrentTask;

// Live voice dictation
@property (nonatomic, strong) SFSpeechRecognizer *dictationRecognizer;
@property (nonatomic, strong) SFSpeechAudioBufferRecognitionRequest *dictationRequest;
@property (nonatomic, strong) SFSpeechRecognitionTask *dictationTask;
@property (nonatomic, strong) AVAudioEngine *dictationAudioEngine;
@property (nonatomic, assign) BOOL dictationTapInstalled;
@property (nonatomic, assign) BOOL dictationActive;
@property (nonatomic, strong) NSString *dictationSeedQuery;
@property (nonatomic, assign) SpliceKitPalettePresentationState presentationState;
@property (nonatomic, assign) NSUInteger presentationGeneration;
@property (nonatomic, assign) BOOL commandCommitAnimating;
@property (nonatomic, copy) NSString *heroStageSignature;
@end

@interface SpliceKitCommandPalette () {
    // Backing storage of properties that the categories read directly.
    NSMutableSet<NSString *> *_favoriteKeys;
}
- (instancetype)init;
- (void)relinquishPaletteFocus;
- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row;
- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row;
- (CGFloat)tableView:(NSTableView *)tableView heightOfRow:(NSInteger)row;
- (BOOL)tableView:(NSTableView *)tableView shouldSelectRow:(NSInteger)row;
@end

@interface SpliceKitCommandPalette (Registry)
- (void)registerCommands;
@end

@interface SpliceKitCommandPalette (Panel)
- (void)buildPanelIfNeeded;
- (void)updateStatusLabel;
- (void)updatePaletteChromeAnimated:(BOOL)animated;
@end

@interface SpliceKitCommandPalette (Presentation)
- (void)updateHeroStageAnimated:(BOOL)animated;
- (void)performAnimatedExecutionForCommand:(SpliceKitCommand *)cmd;
- (void)animateResultsRefresh;
- (void)animatePaletteShow;
- (void)animatePaletteHideWithCompletion:(dispatch_block_t)completion;
@end

@interface SpliceKitCommandPalette (FuzzySearchInternal)
- (void)refreshSearchResultsForCurrentQuery;
- (NSArray<SpliceKitCommand *> *)searchCommandsInArray:(NSArray<SpliceKitCommand *> *)commands query:(NSString *)query;
@end

@interface SpliceKitCommandPalette (Dictation)
- (void)toggleDictation:(id)sender;
- (void)stopDictation;
@end

@interface SpliceKitCommandPalette (ExecutionInternal)
- (void)executeSelectedCommand:(id)sender;
@end

@interface SpliceKitCommandPalette (URLImport)
- (NSPanel *)showProcessingHUD:(NSString *)message;
- (void)dismissProcessingHUD:(NSPanel *)hud;
- (void)showSimpleAlertWithTitle:(NSString *)title message:(NSString *)message;
- (void)showURLImportPromptWithDefaultMode:(NSString *)defaultMode;
@end

@interface SpliceKitCommandPalette (Options)
- (void)showSceneDetectionOptionsPanel;
- (void)showBridgeOptionsPanel;
@end

@interface SpliceKitCommandPalette (SilenceOptions)
- (void)showSilenceOptionsPanel;
@end

@interface SpliceKitCommandPalette (Browse)
- (void)loadFavorites;
- (BOOL)isFavorite:(SpliceKitCommand *)cmd;
- (void)toggleFavoriteFromMenu:(NSMenuItem *)sender;
- (void)injectFavoritesIntoCurrentList;
- (void)exitBrowseMode;
- (void)enterTransitionBrowseMode;
- (void)enterEffectBrowseMode:(NSString *)effectType;
- (void)enterFavoritesBrowseMode;
- (NSString *)extractKeywordFromQuery:(NSString *)query;
- (void)showMatchingEffects:(NSString *)keyword type:(NSString *)effectType;
@end

@interface SpliceKitCommandPalette (AppleIntelligenceInternal)
- (void)triggerAI:(NSString *)query;
- (NSDictionary *)getTimelineContext;
@end

@interface SpliceKitCommandPalette (AIOutput)
- (NSArray<NSDictionary *> *)postProcessActions:(NSArray *)actions query:(NSString *)query;
@end

@interface SpliceKitCommandPalette (KeywordFallback)
- (NSArray<NSDictionary *> *)keywordFallback:(NSString *)query;
@end

@interface SpliceKitCommandPalette (MLXServer)
- (BOOL)isMLXServerAvailable;
- (NSString *)autoStartMLXServer;
- (NSDictionary *)gemmaCallMLX:(NSArray *)messages tools:(NSArray *)tools;
@end

@interface SpliceKitCommandPalette (GemmaInternal)
- (void)updateGemmaStatus:(NSString *)status;
@end

@interface SpliceKitCommandPalette (GemmaTools)
- (NSArray *)buildGemmaToolSchema;
- (NSDictionary *)gemmaExecuteTool:(NSString *)toolName arguments:(NSDictionary *)args;
@end

@interface SpliceKitCommandPalette (AppleAgenticInternal)
- (BOOL)handleRepeatPatternIfNeeded:(NSString *)query completion:(void(^)(NSString *summary, NSString *error))completion;
@end

#pragma GCC visibility push(hidden)

// SpliceKitCommandPaletteViews.m
NSColor *FCPPaletteColor(CGFloat r, CGFloat g, CGFloat b, CGFloat a);
NSString *FCPCommandSymbolName(SpliceKitCommand *cmd);
NSColor *FCPCommandAccentColor(SpliceKitCommand *cmd);

// SpliceKitCommandPaletteViewsRows.m
void FCPSelectSingleTableRow(NSTableView *tableView, NSInteger row);

// SpliceKitCommandPaletteKeywordFallbackAdvancedActions.m
void SpliceKitKeywordFallbackAppendAdvancedActions(NSString *q, NSMutableArray *actions);

// SpliceKitCommandPalette.m
void FCPPaletteRunAIWorker(dispatch_block_t work, void (^onError)(NSString *));
NSString *FCPPaletteReadTaskOutput(NSTask *task, NSPipe *outPipe, NSPipe *errPipe,
                                   NSData **output, NSData **diagnostics);

// SpliceKitCommandPaletteExecution.m
NSString *FCPPaletteEffectName(NSString *name);
BOOL FCPPaletteActionIsValid(NSDictionary *action);

#pragma GCC visibility pop

#endif
