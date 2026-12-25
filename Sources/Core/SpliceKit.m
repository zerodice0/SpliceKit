//
//  SpliceKit.m
//  Runs early logging and startup fixes before FCP's main() and registers launch observers.
//  Once FCP finishes launching, installs menus, toolbar buttons, and feature hooks,
//  and starts the control server.
//

#import "SpliceKitInternal.h"
#import "../SpliceKitTimelineRefresh.h"

extern NSDictionary *SpliceKit_handleProjectOpen(NSDictionary *params);
extern void SpliceKit_installMixerSkimHooks(void);
extern void SpliceKit_bootstrapBRAWAtLaunchPhase(NSString *phase);
extern BOOL SpliceKit_installBRAWRAWSettingsHooks(void);
extern void SpliceKitURLImport_bootstrapAtLaunchPhase(NSString *phase);
extern void SpliceKitVP9_Bootstrap(void);

// Measure and log startup timing for each phase
static CFAbsoluteTime sConstructorStart = 0;
static CFAbsoluteTime sWillLaunchTime = 0;
static CFAbsoluteTime sDidLaunchTime = 0;
static CFAbsoluteTime sServerReadyTime = 0;

void SpliceKit_markServerReady(void) {
    sServerReadyTime = CFAbsoluteTimeGetCurrent();
    SpliceKit_sentrySetLaunchPhase(@"server-ready");
    double total = sServerReadyTime - sConstructorStart;
    double toLaunch = sDidLaunchTime - sConstructorStart;
    double toServer = sServerReadyTime - sDidLaunchTime;
    SpliceKit_log(@"Startup timing: constructor->launch=%.2fs, launch->server=%.2fs, total=%.2fs",
                  toLaunch, toServer, total);
}

#pragma mark - Socket Path
//
// FCP runs in a partial sandbox. Our entitlements grant read-write to "/",
// so /tmp usually works. But on some setups it doesn't — the sandbox silently
// denies the write. We probe for it and fall back to the app's cache dir.
//
static char sSocketPath[1024] = {0};

const char *SpliceKit_getSocketPath(void) {
    if (sSocketPath[0] != '\0') return sSocketPath;

    NSString *path = @"/tmp/splicekit.sock";

    // Quick write test to see if the sandbox lets us use /tmp
    NSString *testPath = @"/tmp/splicekit_test";
    BOOL canWrite = [[NSFileManager defaultManager] createFileAtPath:testPath
                                                            contents:[@"test" dataUsingEncoding:NSUTF8StringEncoding]
                                                          attributes:nil];
    if (canWrite) {
        [[NSFileManager defaultManager] removeItemAtPath:testPath error:nil];
    } else {
        // /tmp blocked — use the container instead
        NSString *cacheDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/SpliceKit"];
        [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
        path = [cacheDir stringByAppendingPathComponent:@"splicekit.sock"];
        SpliceKit_log(@"Using fallback socket path: %@", path);
    }

    strncpy(sSocketPath, [path UTF8String], sizeof(sSocketPath) - 1);
    return sSocketPath;
}

#pragma mark - Cached Class References
//
// We look these up once and stash them globally. Most of these come from Flexo.framework
// (FCP's core editing engine). If Apple renames them in a future version, the compatibility
// check below will tell us exactly which ones are missing.
//
Class SpliceKit_FFAnchoredTimelineModule = nil;
Class SpliceKit_FFAnchoredSequence = nil;
Class SpliceKit_FFLibrary = nil;
Class SpliceKit_FFLibraryDocument = nil;
Class SpliceKit_FFEditActionMgr = nil;
Class SpliceKit_FFModelDocument = nil;
Class SpliceKit_FFPlayer = nil;
Class SpliceKit_FFActionContext = nil;
Class SpliceKit_PEAppController = nil;
Class SpliceKit_PEDocument = nil;

#pragma mark - Compatibility Check

// Runs after FCP finishes loading all its frameworks.
// Looks up each critical class by name and caches the reference.
// If something's missing, we log it but keep going — partial functionality
// is better than no functionality.
static void SpliceKit_checkCompatibility(void) {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *version = info[@"CFBundleShortVersionString"];
    NSString *build = info[@"CFBundleVersion"];
    SpliceKit_log(@"FCP version %@ (build %@)", version, build);

    struct { const char *name; Class *ref; } classes[] = {
        {"FFAnchoredTimelineModule", &SpliceKit_FFAnchoredTimelineModule},
        {"FFAnchoredSequence",       &SpliceKit_FFAnchoredSequence},
        {"FFLibrary",                &SpliceKit_FFLibrary},
        {"FFLibraryDocument",        &SpliceKit_FFLibraryDocument},
        {"FFEditActionMgr",          &SpliceKit_FFEditActionMgr},
        {"FFModelDocument",          &SpliceKit_FFModelDocument},
        {"FFPlayer",                 &SpliceKit_FFPlayer},
        {"FFActionContext",          &SpliceKit_FFActionContext},
        {"PEAppController",         &SpliceKit_PEAppController},
        {"PEDocument",              &SpliceKit_PEDocument},
    };

    int found = 0, total = sizeof(classes) / sizeof(classes[0]);
    for (int i = 0; i < total; i++) {
        *classes[i].ref = objc_getClass(classes[i].name);
        if (*classes[i].ref) {
            // Log the method count as a quick sanity check — if it's wildly
            // different from what we expect, the class might have been gutted
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(*classes[i].ref, &methodCount);
            free(methods);
            SpliceKit_log(@"  OK: %s (%u methods)", classes[i].name, methodCount);
            found++;
        } else {
            SpliceKit_log(@"  MISSING: %s", classes[i].name);
        }
    }
    SpliceKit_log(@"Class check: %d/%d found", found, total);
}

#pragma mark - App Launch Handler
//
// This fires once FCP is fully loaded and its UI is ready. We can't do most of
// our setup in the constructor because FCP's frameworks aren't loaded yet at that
// point — you'll get nil back from objc_getClass for anything in Flexo.framework.
//

static void SpliceKit_appDidLaunch(void) {
    SpliceKit_sentrySetLaunchPhase(@"did-finish-launching");
    SpliceKit_log(@"================================================");
    SpliceKit_log(@"App launched. Starting control server...");
    SpliceKit_log(@"================================================");

    // Run compatibility check now that all frameworks are loaded
    SpliceKit_checkCompatibility();

    // Guard against the VTCopyVideoDecoderExtensionProperties nil-property
    // crash before BRAW bootstrap runs — registering BRAW variant FourCCs
    // increases the surface area where a Media Extension with incomplete
    // CodecInfo (e.g. BRAW Toolbox advertises only 'braw') can be queried for
    // a codec it doesn't enumerate, and the resulting nil triggers
    // -[__NSDictionaryM __setObject:forKey:] inside VT.
    SpliceKit_safeInstall("MediaExtensionGuard", ^{
        SpliceKit_installMediaExtensionGuard();
    });

    SpliceKit_guardInstall("BRAWBootstrap", ^{ SpliceKit_bootstrapBRAWAtLaunchPhase(@"did-launch"); });

    SpliceKit_safeInstall("BRAWRAWSettings", ^{
        SpliceKit_installBRAWRAWSettingsHooks();
    });

    SpliceKit_safeInstall("VP9Bootstrap", ^{
        SpliceKitVP9_Bootstrap();
    });

    SpliceKit_safeInstall("MKVBootstrap", ^{
        extern void SpliceKitMKV_Bootstrap(void);
        SpliceKitMKV_Bootstrap();
    });

    SpliceKit_safeInstall("VP9ImportHook", ^{
        SpliceKitURLImport_bootstrapAtLaunchPhase(@"did-launch");
    });

    // Install focused editor routing before commands and menus start querying
    // activeEditorContainer, so the secondary timeline can participate in the
    // normal responder path.
    SpliceKit_safeInstall("DualTimeline", ^{
        SpliceKit_installDualTimeline();
        SpliceKit_installDualTimelineCrossWindowDrag();
    });

    // Count total loaded classes
    unsigned int classCount = 0;
    Class *allClasses = objc_copyClassList(&classCount);
    free(allClasses);
    SpliceKit_log(@"Total ObjC classes in process: %u", classCount);

    // Install Splices menu in the menu bar
    SpliceKit_guardInstall("Menu", ^{ SpliceKit_installMenu(); });

    // Install toolbar button in FCP's main window
    SpliceKit_guardInstall("ToolbarButton", ^{ [SpliceKitMenuController installToolbarButton]; });

    SpliceKit_log(@"[ImmersiveViewer] Built-in show360 bridge install skipped at launch; use SpliceKit immersive preview commands instead");

    SpliceKit_guardInstall("LiveCamToolbarObserver", ^{
        [[NSNotificationCenter defaultCenter] addObserverForName:SpliceKitLiveCamVisibilityDidChangeNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            SpliceKit_guardInstall("LiveCamToolbarUpdate", ^{
                BOOL visible = [note.userInfo[@"visible"] boolValue];
                [[SpliceKitMenuController shared] updateLiveCamToolbarButtonState:visible];
            });
        }];
    });

    // Install transition freeze-extend swizzle (adds "Use Freeze Frames" button
    // to the "not enough extra media" dialog)
    SpliceKit_guardInstall("TransitionFreezeExtend", ^{ SpliceKit_installTransitionFreezeExtendSwizzle(); });

    // Install effect-drag-as-adjustment-clip swizzle (allows dragging effects
    // to empty timeline space to create adjustment clips)
    SpliceKit_safeInstall("EffectDragAsAdjustmentClip", ^{
        SpliceKit_installEffectDragAsAdjustmentClip();
    });

    // Install viewer pinch-to-zoom if previously enabled
    SpliceKit_guardInstall("ViewerPinchZoom", ^{
        if (SpliceKit_isViewerPinchZoomEnabled()) SpliceKit_installViewerPinchZoom();
    });

    // Install video-only-keeps-audio-disabled swizzle if previously enabled
    SpliceKit_guardInstall("VideoOnlyKeepsAudioDisabled", ^{
        if (SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()) SpliceKit_installVideoOnlyKeepsAudioDisabled();
    });

    // Install suppress-auto-import swizzle if previously enabled. The mount-notification
    // observers were already set up at FCP launch before our dylib loaded, so we have
    // to intercept the handler methods themselves rather than the observer registration.
    SpliceKit_guardInstall("SuppressAutoImport", ^{
        if (SpliceKit_isSuppressAutoImportEnabled()) SpliceKit_installSuppressAutoImport();
    });

    // Option-key interception conflicts with Option+click and Option+drag.
    SpliceKit_guardInstall("SpringLoadedBladePreference", ^{
        if (SpliceKit_isSpringLoadedBladeEnabled()) {
            SpliceKit_setSpringLoadedBladeEnabled(NO);
            SpliceKit_log(@"  Spring-loaded blade auto-disabled (conflicts with Option+click editing)");
        }
    });

    // Install default spatial conform swizzle if set to non-default value
    SpliceKit_guardInstall("DefaultSpatialConformType", ^{
        if (![SpliceKit_getDefaultSpatialConformType() isEqualToString:@"fit"]) SpliceKit_installDefaultSpatialConformType();
    });

    SpliceKit_guardInstall("EffectFavorites", ^{ SpliceKit_installEffectFavoritesSwizzle(); });

    // Debounce FFSidebarModule KVO churn on the Effects sidebar's category
    // list during live scroll (fixes scrolling jerks with many effects).
    if (SpliceKit_isSidebarCoalesceLiveScrollEnabled()) {
        SpliceKit_safeInstall("SidebarCoalesceLiveScroll", ^{
            SpliceKit_installSidebarCoalesceLiveScroll();
        });
    }

    // Update only what an edit changed instead of the whole timeline view.
    SpliceKit_safeInstall("TimelineRefresh", ^{ SpliceKit_installTimelineRefresh(); });

    // Timeline Performance Mode — master toggle for the interaction-suspend,
    // 120Hz playhead overlay, and TLKOptimizedReload knob. Respects the user's
    // saved value; individual sub-toggles are applied independently if the
    // master is off.
    SpliceKit_safeInstall("TimelinePerformanceMode", ^{
        SpliceKit_installTimelinePerformanceMode();
    });

    // Latch skim state off the methods FCP actually calls so the mixer can
    // meter live skims even when isToolSkimming stays false.
    SpliceKit_guardInstall("MixerSkimHooks", ^{ SpliceKit_installMixerSkimHooks(); });

    // Restore persisted social caption text after relaunch once a real sequence is
    // active. Automatic repair is intentionally limited to the Motion effect text
    // field API so relaunch does not wake the heavier channel/document machinery.
    SpliceKit_guardInstall("CaptionAutomaticRestore", ^{
        Class captionPanelClass = objc_getClass("SpliceKitCaptionPanel");
        if (captionPanelClass) {
            id captionPanel = ((id (*)(id, SEL))objc_msgSend)((id)captionPanelClass, @selector(sharedPanel));
            SEL enableAutoRestoreSel = NSSelectorFromString(@"enableAutomaticRestore");
            if ([captionPanel respondsToSelector:enableAutoRestoreSel]) {
                ((void (*)(id, SEL))objc_msgSend)(captionPanel, enableAutoRestoreSel);
            }
        }
    });

    // Install FCPXML direct paste support (converts FCPXML on pasteboard
    // to native clipboard format so pasteAnchored: can handle it)
    SpliceKit_guardInstall("FCPXMLPaste", ^{ SpliceKit_installFCPXMLPasteSwizzle(); });

    // Swizzle J/L to use configurable speed ladders
    SpliceKit_guardInstall("PlaybackSpeed", ^{ SpliceKit_installPlaybackSpeedSwizzle(); });

    // Rebuild FCP's hidden Debug settings pane.
    SpliceKit_guardInstall("DebugSettingsPanel", ^{ SpliceKit_installDebugSettingsPanel(); });

    // Install right-click context menu for structure block color changes
    SpliceKit_safeInstall("StructureBlockContextMenu", ^{
        SpliceKit_installStructureBlockContextMenu();
    });

    // Inline miniature-timeline overview bar — install if user had it on
    if (SpliceKit_isTimelineOverviewBarEnabled()) {
        SpliceKit_safeInstall("TimelineOverviewBar", ^{
            SpliceKit_installTimelineOverviewBar();
        });
    }

    // Bridge metadata (bridge.describe / bridge.alive) and async/events
    // infrastructure must be registered before the control server starts
    // accepting requests, since they go through the plugin registry.
    SpliceKit_safeInstall("BridgeMetadata", ^{
        SpliceKit_installBridgeMetadata();
    });
    SpliceKit_safeInstall("AsyncEvents", ^{
        SpliceKit_installAsync();
    });

    // Mirror FCP haptics out over the event channel so external accessories
    // (Logi MX Master 4) can play matching feedback. Must run after
    // AsyncEvents so SpliceKit_broadcastEvent has a working subscriber path.
    SpliceKit_safeInstall("HapticBridge", ^{
        SpliceKit_installHapticBridge();
    });

    // Add tactile feedback for FCP timeline snap events that don't natively
    // fire a haptic — clip-body snap on the spine, playhead snap to edits/
    // markers, etc. Hooks the central snappingCalc:… delegate callback.
    SpliceKit_safeInstall("HapticSnapEmitters", ^{
        SpliceKit_installHapticSnapEmitters();
    });

    // Queue VM creation before the server can accept Lua requests.
    SpliceKit_guardInstall("LuaVM", ^{ SpliceKitLua_initialize(); });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SpliceKit_guardInstall("ControlServer", ^{ SpliceKit_startControlServer(); });
    });

    // Discovery and Lua startup do not block main; native entries still run there.
    SpliceKit_guardInstall("Plugins", ^{ SpliceKitPlugins_loadAll(); });

    SpliceKit_guardInstall("SoundIsolation", ^{ SpliceKit_scheduleSoundIsolationUnhideAttempt(0); });
}

#pragma mark - Constructor
//
// __attribute__((constructor)) means this runs automatically when the dylib is loaded,
// before FCP's main() function. At this point most of FCP's frameworks aren't loaded
// yet, so we can only do early setup: logging, crash prevention patches, and
// registering for the "app finished launching" notification where the real work happens.
//
__attribute__((constructor))
static void SpliceKit_init(void) {
    SpliceKit_initLogging();
    SpliceKit_sentrySetLaunchPhase(@"constructor");

    SpliceKit_log(@"================================================");
    SpliceKit_log(@"SpliceKit v%s initializing...", SPLICEKIT_VERSION);
    SpliceKit_log(@"PID: %d", getpid());
    SpliceKit_log(@"Home: %@", NSHomeDirectory());

    // Log OS + FCP version early (before any swizzles) so crash logs are diagnosable.
    // SpliceKit_checkCompatibility logs FCP version too, but runs at didFinishLaunching
    // which is too late if the app crashes during startup.
    NSOperatingSystemVersion osv = [[NSProcessInfo processInfo] operatingSystemVersion];
    SpliceKit_log(@"macOS: %ld.%ld.%ld", (long)osv.majorVersion, (long)osv.minorVersion, (long)osv.patchVersion);
    NSDictionary *fcpInfo = [[NSBundle mainBundle] infoDictionary];
    SpliceKit_log(@"FCP: %@ (build %@)",
                  fcpInfo[@"CFBundleShortVersionString"] ?: @"?",
                  fcpInfo[@"CFBundleVersion"] ?: @"?");

    // Log signing status — critical for diagnosing CloudKit/entitlement crashes
    SecStaticCodeRef staticCode = NULL;
    OSStatus codeErr = SecStaticCodeCreateWithPath(
        (__bridge CFURLRef)[[NSBundle mainBundle] bundleURL], kSecCSDefaultFlags, &staticCode);
    if (codeErr == errSecSuccess && staticCode) {
        CFDictionaryRef signingInfo = NULL;
        OSStatus infoErr = SecCodeCopySigningInformation(
            (SecCodeRef)staticCode, kSecCSSigningInformation, &signingInfo);
        if (infoErr == errSecSuccess && signingInfo) {
            NSString *teamID = ((__bridge NSDictionary *)signingInfo)[@"teamid"];
            NSNumber *flags  = ((__bridge NSDictionary *)signingInfo)[@"flags"];
            SpliceKit_log(@"Signing: team=%@, flags=%@",
                          teamID ?: @"(ad-hoc)", flags ?: @"?");
            CFRelease(signingInfo);
        } else {
            SpliceKit_log(@"Signing: could not read (err=%d)", (int)infoErr);
        }
        CFRelease(staticCode);
    } else {
        SpliceKit_log(@"Signing: no static code (err=%d)", (int)codeErr);
    }

    // Log entitlements applied to this binary
    SpliceKit_logEntitlements();

    SpliceKit_log(@"================================================");

    sConstructorStart = CFAbsoluteTimeGetCurrent();

    SpliceKit_guardInstall("TemplateScan", ^{ SpliceKit_installTemplateScanHooks(); });
    SpliceKit_guardInstall("Sentry", ^{ SpliceKit_sentryStartRuntime(); });
    if (SpliceKit_sentryRuntimeEnabled()) {
        SpliceKit_log(@"Sentry runtime crash handling enabled");
    } else {
        // Fall back to the legacy crash logger when Sentry isn't configured.
        SpliceKit_guardInstall("CrashHandlers", ^{ SpliceKit_installCrashHandlers(); });
        SpliceKit_log(@"Legacy crash handlers installed (NSException + SIGTRAP/SIGABRT/SIGSEGV/SIGBUS)");
    }

    // These patches need to land before FCP's own init code runs
    SpliceKit_guardInstall("CloudContent", ^{ SpliceKit_disableCloudContent(); });
    SpliceKit_guardInstall("SubscriptionValidation", ^{ SpliceKit_handleSubscriptionValidation(); });
    SpliceKit_guardInstall("ShutdownFix", ^{ SpliceKit_fixShutdownHang(); });

    // Retry CloudContent swizzles at WillFinishLaunching — Swift classes that were
    // lazily registered at constructor time should be available now. This fires BEFORE
    // DidFinishLaunching where the CloudContent first-launch flow runs.
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationWillFinishLaunchingNotification
        object:nil queue:nil usingBlock:^(NSNotification *note) {
            sWillLaunchTime = CFAbsoluteTimeGetCurrent();
            SpliceKit_sentrySetLaunchPhase(@"will-finish-launching");
            SpliceKit_log(@"WillFinishLaunching (%.2fs after constructor)",
                          sWillLaunchTime - sConstructorStart);
            SpliceKit_guardInstall("CloudContentWillLaunch", ^{ SpliceKit_swizzleCloudContentClasses("willLaunch"); });
            SpliceKit_logCloudContentGuardSummary(@"will-launch");
            SpliceKit_logLoadedFrameworks();
            SpliceKit_guardInstall("BRAW-WillLaunch", ^{ SpliceKit_bootstrapBRAWAtLaunchPhase(@"will-launch"); });
            SpliceKit_guardInstall("URLImportWillLaunch", ^{ SpliceKitURLImport_bootstrapAtLaunchPhase(@"will-launch"); });
            SpliceKit_safeInstall("MKVWillLaunchHooks", ^{
                extern void SpliceKitMKV_bootstrapAtLaunchPhase(NSString *phase);
                SpliceKitMKV_bootstrapAtLaunchPhase(@"will-launch");
            });
            SpliceKit_safeInstall("ImportScan", ^{ SpliceKit_installImportScanHooks(); });
        }];

    // Everything else waits for the app to finish launching
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidFinishLaunchingNotification
        object:nil queue:nil usingBlock:^(NSNotification *note) {
            sDidLaunchTime = CFAbsoluteTimeGetCurrent();
            SpliceKit_appDidLaunch();
        }];

    SpliceKit_log(@"Constructor complete. Waiting for app launch...");
}
