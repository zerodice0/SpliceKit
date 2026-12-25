//
//  SpliceKitInternal.h
//  Declares the menu controller and helpers shared by the core implementation files.
//

#ifndef SpliceKitInternal_h
#define SpliceKitInternal_h

#import "SpliceKit.h"
#import "SpliceKitLua.h"
#import "SpliceKitPlugins.h"
#import "SpliceKitCommandPalette.h"
#import "SpliceKitDebugUI.h"
#import "SpliceKitSentry.h"
#import "SpliceKitLiveCam.h"
#import "SpliceKitURLImport.h"
#import "SpliceKitImmersivePreviewPanel.h"
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Security/Security.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <math.h>
#import <errno.h>
#import <execinfo.h>
#import <fcntl.h>
#import <signal.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>
#import <time.h>
#import <unistd.h>
#import <setjmp.h>
#import <pthread.h>

extern NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params);

extern NSDictionary *SpliceKit_handleFCPXMLExport(NSDictionary *params);

extern NSDictionary *SpliceKit_handleFCPXMLImport(NSDictionary *params);

#pragma mark - SpliceKit Menu
//
// We add our own top-level "SpliceKit" menu to FCP's menu bar, right before Help.
// It has entries for the transcript editor, command palette, and a submenu of
// toggleable options (effect drag, pinch zoom, etc).
//
@interface SpliceKitMenuController : NSObject <NSMenuDelegate>
+ (instancetype)shared;
- (void)toggleTranscriptPanel:(id)sender;
- (void)toggleCaptionPanel:(id)sender;
- (void)toggleLiveCamPanel:(id)sender;
- (void)toggleImmersiveViewer:(id)sender;
- (void)toggleSections:(id)sender;
- (void)toggleOverviewBar:(id)sender;
- (void)toggleCommandPalette:(id)sender;
- (void)toggleLuaPanel:(id)sender;
- (void)runLuaScript:(id)sender;
- (void)openLuaScriptsFolder:(id)sender;
- (void)toggleTimelinePerformanceMode:(id)sender;
- (void)toggleMixerPanel:(id)sender;
- (void)toggleMuteAudio:(id)sender;
- (void)toggleLiveCamPanel:(id)sender;
- (void)updateLiveCamToolbarButtonState:(BOOL)active;
- (void)toggleVisionProPanel:(id)sender;
@property (nonatomic, weak) NSButton *toolbarButton;
@property (nonatomic, weak) NSButton *paletteToolbarButton;
@property (nonatomic, weak) NSButton *liveCamToolbarButton;
@property (nonatomic, strong) NSMenu *luaScriptsMenu;
@end

@interface SpliceKitMenuController (Options)
- (void)toggleEffectDragAsAdjustmentClip:(id)sender;
- (void)toggleViewerPinchZoom:(id)sender;
- (void)toggleVideoOnlyKeepsAudioDisabled:(id)sender;
- (void)toggleSuppressAutoImport:(id)sender;
- (void)editLLadder:(id)sender;
- (void)editJLadder:(id)sender;
- (void)setDefaultConformFit:(id)sender;
- (void)setDefaultConformFill:(id)sender;
- (void)setDefaultConformNone:(id)sender;
@end

@interface SpliceKitMenuController (SecondaryTimeline)
- (void)openSecondaryTimeline:(id)sender;
- (void)syncSecondaryTimelineRoot:(id)sender;
- (void)openSelectedInSecondaryTimeline:(id)sender;
- (void)focusPrimaryTimeline:(id)sender;
- (void)focusSecondaryTimeline:(id)sender;
- (void)closeSecondaryTimeline:(id)sender;
- (void)toggleSecondaryBrowser:(id)sender;
- (void)toggleSecondaryTimelineIndex:(id)sender;
- (void)toggleSecondaryAudioMeters:(id)sender;
- (void)toggleSecondaryEffectsBrowser:(id)sender;
- (void)toggleSecondaryTransitionsBrowser:(id)sender;
@end

@interface SpliceKitMenuController (OTIO)
- (void)exportOTIO:(id)sender;
- (void)importOTIO:(id)sender;
@end

@interface SpliceKitMenuController (Toolbar)
+ (void)installToolbarButton;
@end

NSString *SpliceKit_otioToFCPXML(NSString *otioPath);

#pragma GCC visibility push(hidden)

// SpliceKitLogging.m
void SpliceKit_initLogging(void);
void SpliceKit_trackSwizzle(NSString *name, BOOL success);
void SpliceKit_logCloudContentGuardSummary(NSString *phase);
void SpliceKit_installCrashHandlers(void);
void SpliceKit_logEntitlements(void);
void SpliceKit_logLoadedFrameworks(void);

// SpliceKitMenuInstall.m
void SpliceKit_installMenu(void);

// SpliceKitStartupFixes.m
BOOL returnNO_silent(id self, SEL _cmd);
void SpliceKit_fixShutdownHang(void);
void SpliceKit_swizzleCloudContentClasses(const char *phase);
void SpliceKit_disableCloudContent(void);

// SpliceKitReceipt.m
void SpliceKit_handleSubscriptionValidation(void);

#pragma GCC visibility pop

#pragma GCC visibility push(hidden)

// SpliceKitOTIOConversion.m
NSString *otio_esc(id value);
NSString *otio_time(NSDictionary *rt);
NSDictionary *otio_mediaRef(NSDictionary *clip);
BOOL otio_isExternal(NSDictionary *ref);

// SpliceKitOTIOConversionResources.m
void otio_collectResources(NSArray *tracks, NSMutableDictionary *assets, NSMutableString *assetXml,
    NSMutableDictionary *effectRefs, NSMutableString *effectXml);
NSDictionary *otio_fcpxMeta(NSDictionary *obj);
NSDictionary *otio_dict(id value);
NSString *otio_fcpxEffectRef(NSDictionary *meta);
NSString *otio_fcpxEffectName(NSDictionary *effect, NSDictionary *meta);
NSString *otio_fcpxEffectElement(NSDictionary *meta);
id otio_fcpxEffectParams(NSDictionary *meta);
void otio_appendParams(NSMutableString *xml, id params, NSString *indent);

// SpliceKitOTIOConversionTitles.m
BOOL otio_isTitleGenerator(NSDictionary *ref);
NSString *otio_buildTitleElement(NSDictionary *child, NSDictionary *ref,
    NSString *offsetStr, NSString *durationStr,
    int *tsCounter, NSString *titleEffectRef);

// SpliceKitOTIOConversionSpine.m
typedef struct {
    NSString *crossDissolveEffectId;
    NSString *audioCrossfadeEffectId;
    NSString *basicTitleEffectId;
} OTIOEffectIDs;

double otio_buildPrimarySpine(NSDictionary *primaryTrack, NSMutableArray *spineItems,
    double fps, NSDictionary *assets, NSDictionary *effectRefs, const OTIOEffectIDs *effects);
void otio_attachConnectedClips(NSArray *videoTracks, NSArray *audioTracks, NSArray *spineItems,
    double fps, NSDictionary *assets, NSString *basicTitleEffectId);

// SpliceKitMenuOptions.m
NSString *SpliceKit_ladderToString(NSArray<NSNumber *> *ladder);

// SpliceKitLaunchSupport.m
void SpliceKit_guardInstall(const char *featureName, dispatch_block_t block);
void SpliceKit_scheduleSoundIsolationUnhideAttempt(NSUInteger attempt);

void SpliceKit_installTemplateScanHooks(void);

#pragma GCC visibility pop

#endif
