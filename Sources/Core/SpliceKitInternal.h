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
- (void)toggleEffectDragAsAdjustmentClip:(id)sender;
- (void)toggleViewerPinchZoom:(id)sender;
- (void)toggleVideoOnlyKeepsAudioDisabled:(id)sender;
- (void)toggleSuppressAutoImport:(id)sender;
- (void)toggleTimelinePerformanceMode:(id)sender;
- (void)editLLadder:(id)sender;
- (void)editJLadder:(id)sender;
- (void)setDefaultConformFit:(id)sender;
- (void)setDefaultConformFill:(id)sender;
- (void)setDefaultConformNone:(id)sender;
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

// SpliceKitMenu.m
void SpliceKit_installMenu(void);

// SpliceKitStartupFixes.m
BOOL returnNO_silent(id self, SEL _cmd);
void SpliceKit_fixShutdownHang(void);
void SpliceKit_swizzleCloudContentClasses(const char *phase);
void SpliceKit_disableCloudContent(void);

// SpliceKitReceipt.m
void SpliceKit_handleSubscriptionValidation(void);

#pragma GCC visibility pop

#endif
