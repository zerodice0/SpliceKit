//
//  SpliceKitLogPanelInternal.h
//  Private log viewer state and declarations shared by the panel, log sources, and display.
//

#ifndef SpliceKitLogPanelInternal_h
#define SpliceKitLogPanelInternal_h

#import "SpliceKitLogPanel.h"
#import "SpliceKit.h"
#import <objc/runtime.h>

typedef NS_ENUM(NSInteger, SKLogPanelUnifiedMode) {
    SKLogPanelUnifiedModeImportant = 0,
    SKLogPanelUnifiedModeBalanced = 1,
    SKLogPanelUnifiedModeVerbose = 2,
    SKLogPanelUnifiedModeErrors = 3,
};

typedef NS_ENUM(NSInteger, SKLogPanelFilterScope) {
    SKLogPanelFilterScopeAll = 0,
    SKLogPanelFilterScopeProblems = 1,
    SKLogPanelFilterScopeSpliceKit = 2,
    SKLogPanelFilterScopeUnified = 3,
    SKLogPanelFilterScopeInteractions = 4,
};

typedef NS_ENUM(NSInteger, SKLogLineSource) {
    SKLogLineSourceSpliceKit = 0,
    SKLogLineSourceUnified = 1,
    SKLogLineSourceInteraction = 2,
};

typedef NS_ENUM(NSInteger, SKLogLineKind) {
    SKLogLineKindPlaceholder = 0,
    SKLogLineKindSpliceKit,
    SKLogLineKindTrace,
    SKLogLineKindUnifiedDebug,
    SKLogLineKindUnifiedInfo,
    SKLogLineKindUnifiedWarning,
    SKLogLineKindUnifiedError,
    SKLogLineKindUnifiedOther,
};

@interface SpliceKitLogPanel () <NSWindowDelegate, NSTextFieldDelegate, NSSearchFieldDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSTextView *textView;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) NSTask *unifiedLogTask;
@property (nonatomic, strong) NSPipe *unifiedLogPipe;
@property (nonatomic, strong) NSMutableData *unifiedLogBuffer;
@property (nonatomic, strong) NSMutableArray<NSString *> *unifiedLines;
@property (nonatomic, strong) NSMutableArray<NSString *> *interactionLines;
@property (nonatomic, strong) NSMutableArray *interactionObserverTokens;
@property (nonatomic, strong) NSButton *spliceKitCheckbox;
@property (nonatomic, strong) NSButton *unifiedCheckbox;
@property (nonatomic, strong) NSButton *interactionCheckbox;
@property (nonatomic, strong) NSButton *repeatLimitCheckbox;
@property (nonatomic, strong) NSPopUpButton *unifiedModePopup;
@property (nonatomic, strong) NSSearchField *filterField;
@property (nonatomic, strong) NSPopUpButton *filterScopePopup;
@property (nonatomic, strong) NSMutableString *pendingDisplayText;
@property (nonatomic, strong) NSTimer *flushTimer;
@property (nonatomic) BOOL pendingScrollToBottom;
@property (nonatomic) NSUInteger pendingDroppedLineCount;
@property (nonatomic, copy) NSString *lastRepeatKey;
@property (nonatomic) NSUInteger lastRepeatVisibleCount;
@property (nonatomic) unsigned long long readOffset;
@end

@interface SpliceKitLogPanel ()
- (instancetype)init;
- (BOOL)includeSpliceKitLogs;
- (BOOL)includeUnifiedLogs;
- (BOOL)includeInteractionLogs;
- (SKLogPanelUnifiedMode)unifiedMode;
- (SKLogPanelFilterScope)filterScope;
- (NSString *)filterText;
- (BOOL)repeatLimitEnabled;
- (NSString *)filterScopeTitle;
- (NSString *)unifiedModeTitle;
@end

@interface SpliceKitLogPanel (Sources)
- (BOOL)lineMatchesUnifiedMode:(NSString *)line;
- (NSString *)unifiedHistoryText;
- (NSString *)recentSpliceKitLogText;
- (void)startPolling;
- (void)stopPolling;
- (void)startUnifiedLogStream;
- (void)stopUnifiedLogStream;
@end

@interface SpliceKitLogPanel (Display)
- (BOOL)lineMatchesFilter:(NSString *)line source:(SKLogLineSource)source;
- (NSString *)filteredTextFromString:(NSString *)text source:(SKLogLineSource)source;
- (void)clearPendingDisplayedText;
- (void)enqueueDisplayedText:(NSString *)text wantsScroll:(BOOL)wantsScroll;
- (void)updateStatusLabel;
- (void)rebuildDisplayedContent;
@end

@interface SpliceKitLogPanel (Interaction)
- (NSString *)interactionHistoryText;
- (void)installActionTracingIfNeeded;
- (void)startInteractionTrace;
- (void)stopInteractionTrace;
@end

#pragma GCC visibility push(hidden)

// SpliceKitLogPanelDisplayFormatting.m
NSDictionary<NSAttributedStringKey, id> *SpliceKitLogPanel_textAttributes(void);
SKLogLineKind SpliceKitLogPanel_lineKind(NSString *line);
NSUInteger SpliceKitLogPanel_skipSpaces(NSString *text, NSUInteger index);
NSUInteger SpliceKitLogPanel_unifiedTimestampLength(NSString *line);
NSMutableAttributedString *SpliceKitLogPanel_attributedStringForLine(NSString *line);

// SpliceKitLogPanelSources.m
NSString *SpliceKitLogPanel_logPath(void);

// SpliceKitLogPanelInteraction.m
NSString *SpliceKitLogPanel_timestampString(void);

#pragma GCC visibility pop

#endif
