//
//  SpliceKitServerInternal.h
//  Types and helpers shared by the RPC handler files. SpliceKitServer.m routes each
//  method to a handler declared here. Private to those files.
//

#ifndef SpliceKitServerInternal_h
#define SpliceKitServerInternal_h

#import "SpliceKit.h"
#import "SpliceKitPluginRegistry.h"
#import "SpliceKitSentry.h"
#import "SpliceKitLogPanel.h"
#import "SpliceKitTranscriptPanel.h"
#import "SpliceKitCaptionPanel.h"
#import "SpliceKitCommandPalette.h"
#import "SpliceKitDebugUI.h"
#import "SpliceKitLua.h"
#import "SpliceKitURLImport.h"
#import "SpliceKitBRAWExports.h"
#import "SpliceKitImmersivePreviewPanel.h"
#import "SpliceKitPluginV2.h"
#import "SpliceKitTimelineEdit.h"
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <os/lock.h>
#import <arpa/inet.h>
#import <fcntl.h>
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import "SpliceKitSceneDetection.h"
#import <Security/Security.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach/mach.h>
#include <mach/thread_info.h>
#include <mach/thread_act.h>
#include <signal.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <objc/message.h>

// On x86_64, returning a struct larger than 16 bytes from objc_msgSend requires
// the _stret variant. ARM64 doesn't have this distinction — all structs go
// through the regular objc_msgSend. We build universal, so handle both.
#if defined(__x86_64__)
#define STRET_MSG objc_msgSend_stret
#else
#define STRET_MSG objc_msgSend
#endif

#pragma mark - Type Helpers
//
// We define our own CMTime/CMTimeRange structs so we can read them from
// objc_msgSend return values without importing CoreMedia headers (which
// would create a link dependency we don't want in a dylib).
// The layout matches Apple's — we just need the fields for serialization.
//
typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } SpliceKit_CMTime;

typedef struct { SpliceKit_CMTime start; SpliceKit_CMTime duration; } SpliceKit_CMTimeRange;

typedef id (*SpliceKitRetainedSend)(id, SEL) NS_RETURNS_RETAINED;

typedef id (*SpliceKitInitSend)(id NS_RELEASES_ARGUMENT target, SEL selector) NS_RETURNS_RETAINED;

typedef id (*SpliceKitInitSend1)(id NS_RELEASES_ARGUMENT target, SEL selector, id argument) NS_RETURNS_RETAINED;

typedef enum {
    SpliceKitReturnUnretained,
    SpliceKitReturnRetained,
    SpliceKitReturnFromInit
} SpliceKitReturnOwnership;

#pragma mark - timeline.getDetailedState
//
// Returns everything about the current timeline: sequence name, playhead position,
// duration, frame rate, and all contained items with their types, positions,
// durations, and handles. This is the main way clients understand what's in
// the timeline before performing edits.
//
// FCP's data model: sequence -> primaryObject (FFAnchoredCollection) -> containedItems.
// Each item is an FFAnchoredMediaComponent (clip), FFAnchoredTransition, or gap.
//
typedef NS_OPTIONS(NSUInteger, SpliceKit_QueryFields) {
    QueryIndex           = 1 << 0,
    QueryClass           = 1 << 1,
    QueryName            = 1 << 2,
    QueryDuration        = 1 << 3,
    QueryHandle          = 1 << 4,
    QueryEvent           = 1 << 5,
    QueryLane            = 1 << 6,
    QueryMediaType       = 1 << 7,
    QuerySelected        = 1 << 8,
    QueryTrimmedOffset   = 1 << 9,
    QueryStartTime       = 1 << 10,
    QueryEndTime         = 1 << 11,
    QueryIsCompound      = 1 << 12,
    QueryNestedItemCount = 1 << 13,
    QueryNestedItems     = 1 << 14,
};

typedef struct {
    SpliceKit_QueryFields fields;
    NSUInteger offset;
    NSUInteger limit;
    double start;
    double end;
    BOOL filterTime;
    BOOL compact;
} SpliceKit_QueryPage;

typedef NS_ENUM(NSUInteger, SpliceKitEffectScope) {
    SpliceKitEffectScopeClip,
    SpliceKitEffectScopeTransition,
    SpliceKitEffectScopeAudioBus,
};

typedef NS_ENUM(NSInteger, SpliceKit_MediaPlacement) {
    SpliceKit_MediaPlacementAppend,
    SpliceKit_MediaPlacementInsert,
    SpliceKit_MediaPlacementConnect,
};

#pragma mark - Runtime Metadata Export (for IDA Pro)
//
// Extracts rich ObjC runtime metadata from the live FCP process as JSON.
// This data feeds into IDA Pro scripts that rename sub_XXXX functions to
// ObjC selectors, declare struct types from ivars, and add protocol comments.
//
typedef char *(*SpliceKitSwiftDemangler)(const char *, size_t, char *, size_t *, uint32_t);

@interface SpliceKitRuntimeImage : NSObject {
@public
    NSString *path;
    NSString *name;
    uint32_t index;
    NSArray<NSString *> *classNames;
}
@end

@interface SpliceKitRuntimeSymbol : NSObject {
@public
    NSString *address;
    NSString *image;
    NSString *name;
    NSString *symbolAddress;
    SpliceKitSwiftDemangler demangler;
    NSString *demangled;
}
@end

@interface SpliceKitRuntimeSnapshot : NSObject {
@public
    uint64_t generation;
    uint32_t imageCount;
    NSArray<SpliceKitRuntimeImage *> *images;
    CFMutableDictionaryRef symbols;
}
@end

NSDictionary *SpliceKit_handleTimelineGetDetailedState(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineGetItems(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineReorder(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineRemoveItem(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineInsertItem(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineBeginEdit(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineEndEdit(NSDictionary *params);
NSDictionary *SpliceKit_handleFCPXMLImport(NSDictionary *params);
NSDictionary *SpliceKit_handlePasteboardImportXML(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params);
NSDictionary *SpliceKit_handleDirectTimelineAction(NSDictionary *params);
id SpliceKit_getMasterAudioDest(void);
NSDictionary *SpliceKit_handlePlayback(NSDictionary *params);
NSDictionary *SpliceKit_handlePlaybackSeek(NSDictionary *params);
NSDictionary *SpliceKit_handlePlaybackGetPosition(NSDictionary *params);
NSDictionary *SpliceKit_handlePlaybackSetRate(NSDictionary *params);
NSDictionary *SpliceKit_handlePlaybackShuttle(NSDictionary *params);
NSDictionary *SpliceKit_handleBatchExport(NSDictionary *params);
NSDictionary *SpliceKit_handleDetectSceneChanges(NSDictionary *params);
NSDictionary *SpliceKit_handleEffectsListAvailable(NSDictionary *params);
NSDictionary *SpliceKit_handleEffectsApply(NSDictionary *params);
NSDictionary *SpliceKit_handleTitleInsert(NSDictionary *params);
NSDictionary *SpliceKit_handleSubjectStabilize(NSDictionary *params);
void SpliceKit_installEffectDragSwizzlesNow(void);
NSDictionary *SpliceKit_handleTransitionsList(NSDictionary *params);
NSDictionary *SpliceKit_handleTransitionsApply(NSDictionary *params);
NSDictionary *SpliceKit_handleMenuExecute(NSDictionary *params);
BOOL SpliceKit_removeChannelKeyframes(id channel);
BOOL SpliceKit_mixerSetStaticChannelValue(id channel, double value);
NSDictionary *SpliceKit_handleMixerGetState(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerSetSolo(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerSetMute(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerApplyBusEffect(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerSetBusEffectEnabled(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerRemoveBusEffect(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerOpenBusEffect(NSDictionary *params);
NSDictionary *SpliceKit_handleProjectOpen(NSDictionary *params);
NSDictionary *SpliceKit_handleFCPXMLExport(NSDictionary *params);
NSDictionary *SpliceKit_handleFlexMusicListSongs(NSDictionary *params);
NSDictionary *SpliceKit_handleMontageAnalyze(NSDictionary *params);

#pragma GCC visibility push(hidden)

// SpliceKitHandles.m
NSString *SpliceKit_handlePointerKey(id object);
BOOL SpliceKit_removeHandle(NSString *handleId);
NSUInteger SpliceKit_clearHandles(void);
NSUInteger SpliceKit_handleCount(void);
NSDictionary *SpliceKit_serializeCMTime(SpliceKit_CMTime t);
SpliceKitReturnOwnership SpliceKit_returnOwnership(id target, SEL selector);
id SpliceKit_serializeReturnValue(NSInvocation *invocation, BOOL returnHandle,
    SpliceKitReturnOwnership ownership);

// SpliceKitRuntimeRPC.m
NSDictionary *SpliceKit_handleSystemGetClasses(NSDictionary *params);
NSDictionary *SpliceKit_handleSystemGetMethods(NSDictionary *params);
NSDictionary *SpliceKit_handleSystemCallMethod(NSDictionary *params);
NSDictionary *SpliceKit_handleSystemVersion(NSDictionary *params);
NSDictionary *SpliceKit_handleSystemSwizzle(NSDictionary *params);
NSDictionary *SpliceKit_handleSystemGetProperties(NSDictionary *params);
NSDictionary *SpliceKit_handleSystemGetProtocols(NSDictionary *params);
NSDictionary *SpliceKit_handleSystemGetSuperchain(NSDictionary *params);
NSDictionary *SpliceKit_handleSystemGetIvars(NSDictionary *params);
id SpliceKit_resolveTarget(NSDictionary *params);
NSDictionary *SpliceKit_handleCallMethodWithArgs(NSDictionary *params);
NSDictionary *SpliceKit_handleObjectGet(NSDictionary *params);
NSDictionary *SpliceKit_handleObjectRelease(NSDictionary *params);
NSDictionary *SpliceKit_handleObjectList(NSDictionary *params);
NSDictionary *SpliceKit_handleGetProperty(NSDictionary *params);
NSDictionary *SpliceKit_handleSetProperty(NSDictionary *params);

// SpliceKitRuntimeExport.m
BOOL SpliceKit_runtimeSnapshotIsCurrent(SpliceKitRuntimeSnapshot *snapshot);
NSArray<NSString *> *SpliceKit_runtimeImageClasses(SpliceKitRuntimeSnapshot *snapshot,
    SpliceKitRuntimeImage *image);
BOOL SpliceKit_runtimeImageMatches(SpliceKitRuntimeImage *image, NSString *filter);
SpliceKitRuntimeSymbol *SpliceKit_runtimeSymbol(SpliceKitRuntimeSnapshot *snapshot, IMP imp);
NSString *SpliceKit_runtimeDemangledSymbol(SpliceKitRuntimeSnapshot *snapshot,
    SpliceKitRuntimeSymbol *symbol,
    SpliceKitSwiftDemangler demangler);
NSDictionary *SpliceKit_withRuntimeSnapshot(
    NSDictionary *params, NSDictionary *(*handler)(NSDictionary *, SpliceKitRuntimeSnapshot *));
NSDictionary *SpliceKit_handleDumpRuntimeMetadata(NSDictionary *params);
NSDictionary *SpliceKit_handleListLoadedImages(NSDictionary *params);

// SpliceKitMachOExport.m
NSDictionary *SpliceKit_handleGetImageSections(NSDictionary *params);
NSDictionary *SpliceKit_handleGetImageSymbols(NSDictionary *params);
NSDictionary *SpliceKit_handleGetNotificationNames(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugGetConfig(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugSetConfig(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugResetConfig(NSDictionary *params);
NSDictionary *SpliceKit_changeDebugDefaults(NSDictionary *(*handler)(NSDictionary *),
    NSDictionary *params);
NSDictionary *SpliceKit_handleDebugStartFramerateMonitor(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugStopFramerateMonitor(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugEnablePreset(NSDictionary *params);

// SpliceKitDebugRPC.m
NSArray *SpliceKit_tlkDebugKeys(void);
NSDictionary *SpliceKit_cfprefsDebugKeys(void);
NSArray *SpliceKit_logLevelNames(void);
NSArray *SpliceKit_logCategoryNames(void);
NSDictionary *SpliceKit_handleDebugTraceMethod(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugWatch(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugCrashHandler(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugThreads(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugEval(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugLoadPlugin(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugObserveNotification(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugShowSettingsPanel(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugInstallMenuBar(NSDictionary *params);

// SpliceKitBreakpoints.m
NSDictionary *SpliceKit_handleDebugBreakpoint(NSDictionary *params);

// SpliceKitTimelineQuery.m
NSString *SpliceKit_parseQueryPage(NSDictionary *params, SpliceKit_QueryFields allowed,
    BOOL allowTime, NSUInteger defaultLimit, SpliceKit_QueryPage *page);
id SpliceKit_queryTime(SpliceKit_CMTime time, BOOL compact);
BOOL SpliceKit_queryItemRange(id container, SEL selector, id item, SpliceKit_CMTimeRange *range);
BOOL SpliceKit_queryRangeOverlaps(SpliceKit_CMTimeRange range, SpliceKit_QueryPage page);
void SpliceKit_queryMediaFields(NSMutableDictionary *info, id item, SpliceKit_QueryPage page);
NSDictionary *SpliceKit_handleTimelineGetState(NSDictionary *params);

// SpliceKitSpine.m
id SpliceKit_getUndoManager(void);

// SpliceKitTimelineActions.m
id SpliceKit_getEditorContainer(void);
BOOL SpliceKit_spinUntil(NSTimeInterval maxWait, BOOL (^condition)(void));
NSString *SpliceKit_colorCorrectionSelectorName(NSString *action);

// SpliceKitDirectActions.m
NSString *SpliceKit_renameMarker(id sequence, id marker, NSString *name);

// SpliceKitPlaybackRPC.m
id SpliceKit_getPlayerModule(void);
NSDictionary *SpliceKit_sendAppAction(NSString *selectorName);
CMTime SpliceKit_readEditTime(id object, SEL selector);
BOOL SpliceKit_setEditPlayhead(id timeline, CMTime time);
BOOL SpliceKit_waitForEditPlayhead(id timeline, CMTime target, NSTimeInterval maxWait);
id SpliceKit_editModelLock(id object);
BOOL SpliceKit_tryStepFrames(NSString *action, NSInteger repeat);

// SpliceKitTimelineEdits.m
SpliceKit_CMTime SpliceKit_buildCMTime(double seconds, id timeline);
BOOL SpliceKit_seekAndMark(id timeline, SpliceKit_CMTime time, NSString *actionSelector);
NSSet *SpliceKit_itemsAtTime(id root, CMTime time, int iterationFlags);
CMTime SpliceKit_markerTimelineStart(id root);
CMTimeRange SpliceKit_projectMarkerRange(id root, CMTime time, CMTime frame, id __strong *clip);
NSDictionary *SpliceKit_handleBatchAddMarkers(NSDictionary *params);
BOOL SpliceKit_editTimelineIsPaused(id timeline);
NSDictionary *SpliceKit_handleBladeAtTimes(NSDictionary *params);
NSDictionary *SpliceKit_handleBatchActions(NSDictionary *params);
NSDictionary *SpliceKit_handleBatchClipEdit(NSDictionary *params);

// SpliceKitBeatEdit.m
double SpliceKit_secondsFromTime(SpliceKit_CMTime t);
NSArray<NSNumber *> *SpliceKit_sortedUniqueSeconds(NSArray<NSNumber *> *values, double epsilon);
NSArray<NSNumber *> *SpliceKit_translateTimingMetadataToTimeline(id clip,
    id primaryObj,
    NSString *gridMode,
    double *outStartSec,
    double *outEndSec,
    double *outTempo);
BOOL SpliceKit_boolForSelector(id item, NSString *selectorName);
NSString *SpliceKit_displayNameForItem(id item);
void SpliceKit_collectVisibleTimelineEntries(id item,
    id primaryObj,
    NSMutableArray<NSDictionary *> *out,
    NSMutableSet<NSString *> *visited);
uint64_t SpliceKit_nextRandom(uint64_t *state);
NSInteger SpliceKit_chooseRandomAssemblyStep(NSInteger segmentMinStep,
    NSInteger segmentMaxStep,
    NSDictionary<NSNumber *, NSNumber *> *stepWeights,
    uint64_t *rngState);
NSDictionary *SpliceKit_findVisibleEntryContextNamed(NSString *projectName);
NSDictionary *SpliceKit_handleTrimClipsToBeats(NSDictionary *params);

// SpliceKitBatchExport.m
NSDictionary *SpliceKit_handleSetRange(NSDictionary *params);

// SpliceKitFCPXML.m
NSDictionary *SpliceKit_handleOTIOToFCPXML(NSDictionary *params);

// SpliceKitCaptionRPC.m
NSDictionary *SpliceKit_handleTranscriptOpen(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptClose(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptGetState(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptDeleteWords(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptMoveWords(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptSearch(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptDeleteSilences(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptSetSilenceThreshold(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptSetEngine(NSDictionary *params);
NSDictionary *SpliceKit_handleTranscriptSetSpeaker(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsOpen(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsClose(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsGetState(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsGetStyles(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsSetStyle(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsSetGrouping(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsGenerate(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsExportSRT(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsExportTXT(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsSetWords(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsSetXML(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsVerify(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptionsCleanup(NSDictionary *params);
NSDictionary *SpliceKit_handleNativeCaptionsGenerate(NSDictionary *params);
NSDictionary *SpliceKit_handleNativeCaptionsVerify(NSDictionary *params);

// SpliceKitEffects.m
NSDictionary *SpliceKit_handleEffectList(NSDictionary *params);
NSDictionary *SpliceKit_handleGetClipEffects(NSDictionary *params);
NSDictionary *SpliceKit_resolveEffectDescriptor(NSString *effectID,
    NSString *name,
    SpliceKitEffectScope scope);
BOOL SpliceKit_executeAddEffectCommand(NSString *effectID, NSArray *items, NSString **error);

// SpliceKitEffectBrowserUI.m
id SpliceKit_effectDragVideoEffectsTarget(id clip);

// SpliceKitInspector.m
id SpliceKit_getSelectedTimelineItem(id timeline);
NSArray<id> *SpliceKit_keyframeTargetsForClip(id clip);
NSDictionary *SpliceKit_removeAllKeyframesFromEffectStack(id effectStack, NSString *actionName);
double SpliceKit_channelValue(id channel);
double SpliceKit_channelValueAtTime(id channel, SpliceKit_CMTime time);
BOOL SpliceKit_setChannelValueAtTimeWithOptions(id channel, double value, SpliceKit_CMTime time, unsigned int options);
NSDictionary *SpliceKit_handleInspectorGet(NSDictionary *params);
NSDictionary *SpliceKit_handleInspectorSet(NSDictionary *params);
void SpliceKit_collectTitleText(id folder, NSMutableArray *results, int depth);
NSDictionary *SpliceKit_handleInspectorGetTitle(NSDictionary *params);

// SpliceKitViewer.m
NSDictionary *SpliceKit_handleViewerGetZoom(NSDictionary *params);
NSDictionary *SpliceKit_handleViewerSetZoom(NSDictionary *params);
NSDictionary *SpliceKit_handleBackgroundRenderStatus(__unused NSDictionary *params);
NSDictionary *SpliceKit_handleBackgroundRenderControl(NSDictionary *params);
NSDictionary *SpliceKit_handleOptionsGet(NSDictionary *params);
NSDictionary *SpliceKit_handleOptionsSet(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptureViewer(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptureTimeline(NSDictionary *params);
NSDictionary *SpliceKit_handleCaptureInspector(NSDictionary *params);

// SpliceKitTransitions.m
double SpliceKit_transitionFrameDurationSeconds(id timeline);
double SpliceKit_transitionCurrentTimeSeconds(id timeline);
BOOL SpliceKit_transitionSeekToSeconds(id timeline, double seconds);
BOOL SpliceKit_sendTimelineSimpleAction(id timeline, NSString *selectorName);
BOOL SpliceKit_transitionGetItemBounds(id item, double *outStart, double *outEnd);
BOOL SpliceKit_transitionGetItemBoundsInContext(id context, id item,
    double *outStart, double *outEnd);
BOOL SpliceKit_transitionSelectItem(id timeline, id item);
NSArray *SpliceKit_transitionContainedItems(id timeline);
id SpliceKit_transitionFindRightClipInItems(NSArray *items, double timeSeconds, double frame);
id SpliceKit_transitionFindRightClipNearTime(id timeline, double timeSeconds, double frame);
id SpliceKit_transitionFindLeftClipNearTime(id timeline, double timeSeconds, double frame);
NSArray *SpliceKit_transitionCandidateItems(id objects);
NSUInteger SpliceKit_transitionCount(id timeline);
BOOL SpliceKit_transitionExistsNearTime(id timeline, double timeSeconds, double tolerance);

// SpliceKitFreezeExtend.m
extern BOOL sFreezeExtendPendingAutoAccept;
extern BOOL sFreezeExtendDidApply;
void SpliceKit_clearFreezeExtendTransientState(void);
BOOL SpliceKit_waitForTransitionInsertion(id timeline, NSUInteger previousCount,
    NSTimeInterval timeoutSeconds);
double SpliceKit_defaultTransitionDurationSeconds(id timeline);

// SpliceKitMediaBrowser.m
NSDictionary *SpliceKit_handleBrowserListClips(NSDictionary *params);
id SpliceKit_mediaRangeObject(id clip, SpliceKit_CMTimeRange range);
NSString *SpliceKit_placeMediaRanges(id timeline, NSArray *ranges,
    SpliceKit_MediaPlacement placement, NSString *trackType);
NSDictionary *SpliceKit_handleBrowserAppendClip(NSDictionary *params);
NSDictionary *SpliceKit_handleBrowserInsertClip(NSDictionary *params);
NSDictionary *SpliceKit_handleMediaImportFile(NSDictionary *params);
NSDictionary *SpliceKit_handleBrowserConnectClip(NSDictionary *params);

// SpliceKitProjects.m
NSDictionary *SpliceKit_handleShareExport(NSDictionary *params);
NSDictionary *SpliceKit_handleProjectCreate(NSDictionary *params);
NSDictionary *SpliceKit_handleEventCreate(NSDictionary *params);
NSDictionary *SpliceKit_handleLibraryCreate(NSDictionary *params);
NSDictionary *SpliceKit_handleSelectClipAtPlayheadLane(NSDictionary *params);

// SpliceKitAppUI.m
NSDictionary *SpliceKit_handleCommandShow(NSDictionary *params);
NSDictionary *SpliceKit_handleCommandHide(NSDictionary *params);
NSDictionary *SpliceKit_handleCommandSearch(NSDictionary *params);
NSDictionary *SpliceKit_handleCommandExecute(NSDictionary *params);
NSDictionary *SpliceKit_handleDualTimelineStatus(NSDictionary *params);
NSDictionary *SpliceKit_handleDualTimelineOpen(NSDictionary *params);
NSDictionary *SpliceKit_handleDualTimelineSyncRoot(NSDictionary *params);
NSDictionary *SpliceKit_handleDualTimelineOpenSelectedInSecondary(NSDictionary *params);
NSDictionary *SpliceKit_handleDualTimelineFocus(NSDictionary *params);
NSDictionary *SpliceKit_handleDualTimelineClose(NSDictionary *params);
NSDictionary *SpliceKit_handleDualTimelineTogglePanel(NSDictionary *params);
NSDictionary *SpliceKit_handleCommandAI(NSDictionary *params);
NSDictionary *SpliceKit_handleCommandAIGemma(NSDictionary *params);
NSDictionary *SpliceKit_handleCommandAIAppleAgentic(NSDictionary *params);
NSDictionary *SpliceKit_handleMenuList(NSDictionary *params);
NSDictionary *SpliceKit_handleViewToggle(NSDictionary *params);
NSDictionary *SpliceKit_handleWorkspace(NSDictionary *params);
NSDictionary *SpliceKit_handleRolesAssign(NSDictionary *params);
NSDictionary *SpliceKit_handleToolSelect(NSDictionary *params);

// SpliceKitDialogs.m
void SpliceKit_autoDismissBlockingDialogs(void);
NSDictionary *SpliceKit_handleDialogDetect(NSDictionary *params);
NSDictionary *SpliceKit_handleDialogClick(NSDictionary *params);
NSDictionary *SpliceKit_handleDialogFill(NSDictionary *params);
NSDictionary *SpliceKit_handleDialogCheckbox(NSDictionary *params);
NSDictionary *SpliceKit_handleDialogPopup(NSDictionary *params);
NSDictionary *SpliceKit_handleDialogDismiss(NSDictionary *params);

// SpliceKitMixerRPC.m
NSDictionary *SpliceKit_handleMixerSetVolume(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerSetMasterVolume(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerVolumeBegin(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerVolumeEnd(NSDictionary *params);
NSDictionary *SpliceKit_handleMixerSetAllVolumes(NSDictionary *params);

// SpliceKitMixerClips.m
id SpliceKit_getClipEffectStack(id clip);
extern SpliceKit_CMTime sMixerPlayheadTime;
extern id sMixerContainer;
extern BOOL sMixerSkimmingLatched;
extern CFAbsoluteTime sMixerLastSkimBeginTime;
extern CFAbsoluteTime sMixerLastSkimEndTime;
extern CFAbsoluteTime sMixerLastSkimUpdateTime;
void SpliceKit_readVolume(id clip, id effectStack, NSMutableDictionary *out);
NSNumber *SpliceKit_mixerJSONDBNumberFromLinear(double linear, double floorDB);
NSArray<NSDictionary *> *SpliceKit_mixerRecordDebugState(NSDictionary *state);
NSString *SpliceKit_readClipRole(id clip);
NSString *SpliceKit_rawClipRoleUID(id clip);
NSArray *SpliceKit_mixerArrayFromContainer(id value);
BOOL SpliceKit_mixerIsCollectionLike(id item);
BOOL SpliceKit_mixerIsSkippableItem(id item);
void SpliceKit_mixerCollectClipEntries(id item,
    id primaryObj,
    SEL erSel,
    BOOL canGetRange,
    NSInteger inheritedLane,
    double inheritedStartSec,
    double inheritedEndSec,
    NSMutableArray *out,
    NSMutableSet<NSString *> *visited);
NSMutableOrderedSet *SpliceKit_mixerRoleOrderFromClips(NSArray<NSDictionary *> *allClips);
NSArray *SpliceKit_mixerObjectsForRole(NSArray<NSDictionary *> *allClips, NSString *role);
id SpliceKit_mixerBusEffectStackForObject(id object);
NSArray *SpliceKit_mixerEffectsInStack(id effectStack);
NSArray<NSString *> *SpliceKit_mixerRoleUIDsForRole(NSArray<NSDictionary *> *allClips, NSString *role);
BOOL SpliceKit_mixerSetIntersectsObjects(NSSet *set, NSArray *objects);
BOOL SpliceKit_mixerBuildRoleSnapshot(id timeline,
    id *outSequence,
    id *outRootObject,
    NSMutableArray **outAllClips,
    NSMutableOrderedSet **outRoleOrder,
    NSString **outError);
NSString *SpliceKit_mixerRoleFromParams(NSDictionary *params,
    NSMutableOrderedSet *roleOrder,
    NSInteger *outIndex);
NSSet *SpliceKit_mixerSoloedObjects(id sequence);
NSSet *SpliceKit_mixerDisabledAudioRoleUIDsForRootObject(id rootObject, id sequence);
NSUInteger SpliceKit_mixerCountDisabledRoleUIDs(NSArray<NSString *> *roleUIDs, NSSet *disabledRoleUIDs);
BOOL SpliceKit_mixerSetAudioRolesEnabled(id rootObject,
    id sequence,
    NSSet<NSString *> *roleUIDs,
    BOOL enabled,
    NSString **outError);

// SpliceKitMixerBusEffects.m
NSDictionary *SpliceKit_mixerEffectSummary(id effect, NSUInteger index);
NSDictionary *SpliceKit_mixerBusTargetSummary(id object, id effectStack);
NSArray<NSDictionary *> *SpliceKit_mixerBusTargetsForRoleObjects(NSArray *roleObjects,
    BOOL allowObjectFallback);
NSString *SpliceKit_mixerManagedBusScopeKey(id sequence, id rootObject);
NSMutableArray<NSMutableDictionary *> *SpliceKit_mixerManagedBusEntriesForRole(NSString *role, BOOL create);
void SpliceKit_mixerAddManagedBusRolesToRoleOrder(NSMutableOrderedSet *roleOrder, NSString *scopeKey);
void SpliceKit_mixerPruneManagedBusRole(NSString *role);
NSMutableDictionary *SpliceKit_mixerNewManagedBusEntry(NSString *role,
    NSString *scopeKey,
    NSDictionary *effect);
NSDictionary *SpliceKit_mixerCaptureManagedInstanceAfterApply(NSMutableDictionary *entry,
    id object,
    NSUInteger beforeCount);
BOOL SpliceKit_mixerApplyAudioEffectIDToObjects(NSString *effectID,
    NSArray *targetObjects,
    NSString **outError);
BOOL SpliceKit_mixerSetEffectEnabledInStack(id effect, id effectStack, BOOL enabled);
BOOL SpliceKit_mixerRemoveEffectFromStackAtIndex(id effectStack, NSInteger effectIndex);
void SpliceKit_mixerUpdateObjectAfterBusEffectMutation(id object);
id SpliceKit_mixerTrackedEffectForObject(NSMutableDictionary *entry,
    id object,
    id *outStack,
    NSInteger *outEffectIndex);
BOOL SpliceKit_mixerManagedBusNeedsReconcile(NSArray<NSDictionary *> *allClips, NSString *scopeKey);
NSMutableDictionary *SpliceKit_mixerManagedBusEntryForID(NSString *busEffectID,
    NSString **outRole,
    NSUInteger *outEntryIndex);
NSMutableDictionary *SpliceKit_mixerManagedBusEntryForRoleDisplayIndex(NSString *role,
    NSInteger displayIndex,
    NSUInteger *outEntryIndex);
NSArray<NSDictionary *> *SpliceKit_mixerManagedBusEffectSummariesForRole(NSString *role, NSString *scopeKey);
void SpliceKit_mixerReconcileManagedBusEffects(NSArray<NSDictionary *> *allClips, NSString *scopeKey);

// SpliceKitMixerBusRPC.m
NSInteger SpliceKit_mixerIndexOfEffectInStack(id effectStack, id effect);

// SpliceKitBeatDetection.m
NSDictionary *SpliceKit_handleBeatsDetect(NSDictionary *params);
NSString *SpliceKit_getMediaURLForClipWithTimeoutStatus(id clip, BOOL *timedOut);
NSString *SpliceKit_getMediaURLForClip(id clip);

// SpliceKitAssembly.m
SpliceKit_CMTime SpliceKit_cmtimeFromSeconds(double seconds);
double SpliceKit_cmtimeToSeconds(SpliceKit_CMTime t);
double SpliceKit_quantizeSecondsToFrameGrid(double seconds, double frameSeconds);
SpliceKit_CMTimeRange SpliceKit_clipRangeForItem(id item);
id SpliceKit_findSequenceNamedInActiveLibraries(NSString *projectName);
SpliceKit_CMTime SpliceKit_makeCMTimeWithTimescale(double seconds, int32_t timescale);
SpliceKit_CMTime SpliceKit_addSecondsToCMTime(SpliceKit_CMTime base, double seconds);
NSDictionary *SpliceKit_handleAssembleRandomClipsToBeats(NSDictionary *params);

// SpliceKitFlexMusic.m
id SpliceKit_getFlexMusicLibrary(void);
NSString *SpliceKit_flexMusicConstant(const char *symbolName);
NSDictionary *SpliceKit_handleFlexMusicGetSong(NSDictionary *params);
NSDictionary *SpliceKit_handleFlexMusicGetTiming(NSDictionary *params);
NSDictionary *SpliceKit_handleFlexMusicRender(NSDictionary *params);
NSDictionary *SpliceKit_handleFlexMusicAddToTimeline(NSDictionary *params);

// SpliceKitMontage.m
NSDictionary *SpliceKit_handleMontagePlan(NSDictionary *params);
NSDictionary *SpliceKit_handleMontageAssemble(NSDictionary *params);
NSDictionary *SpliceKit_handleMontageAuto(NSDictionary *params);

#pragma GCC visibility pop

#endif
