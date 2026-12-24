//
//  SpliceKitMenuInstall.m
//  Installs the Splices menu and adds OpenTimelineIO items to the File menu.
//

#import "SpliceKitInternal.h"

void SpliceKit_installMenu(void) {
    NSMenu *mainMenu = [NSApp mainMenu];
    if (!mainMenu) {
        SpliceKit_log(@"No main menu found - skipping menu install");
        return;
    }

    // Create "Splices" top-level menu
    NSMenu *bridgeMenu = [[NSMenu alloc] initWithTitle:@"Splices"];

    NSMenuItem *transcriptItem = [[NSMenuItem alloc]
        initWithTitle:@"Transcript Editor"
               action:@selector(toggleTranscriptPanel:)
        keyEquivalent:@"t"];
    transcriptItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    transcriptItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:transcriptItem];

    NSMenuItem *captionItem = [[NSMenuItem alloc]
        initWithTitle:@"Social Captions"
               action:@selector(toggleCaptionPanel:)
        keyEquivalent:@"c"];
    captionItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    captionItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:captionItem];

    NSMenuItem *liveCamItem = [[NSMenuItem alloc]
        initWithTitle:@"LiveCam"
               action:@selector(toggleLiveCamPanel:)
        keyEquivalent:@""];
    liveCamItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:liveCamItem];

    NSMenuItem *immersiveViewerItem = [[NSMenuItem alloc]
        initWithTitle:@"FCP 360 Viewer"
               action:@selector(toggleImmersiveViewer:)
        keyEquivalent:@""];
    immersiveViewerItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:immersiveViewerItem];

    NSMenuItem *visionProItem = [[NSMenuItem alloc]
        initWithTitle:@"Vision Pro Preview"
               action:@selector(toggleVisionProPanel:)
        keyEquivalent:@""];
    visionProItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:visionProItem];

    NSMenuItem *paletteItem = [[NSMenuItem alloc]
        initWithTitle:@"Command Palette"
               action:@selector(toggleCommandPalette:)
        keyEquivalent:@"p"];
    paletteItem.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    paletteItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:paletteItem];

    NSMenuItem *luaItem = [[NSMenuItem alloc]
        initWithTitle:@"Lua REPL"
               action:@selector(toggleLuaPanel:)
        keyEquivalent:@"l"];
    luaItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    luaItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:luaItem];

    NSMenuItem *sectionsItem = [[NSMenuItem alloc]
        initWithTitle:@"Sections"
               action:@selector(toggleSections:)
        keyEquivalent:@"s"];
    sectionsItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    sectionsItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:sectionsItem];

    NSMenuItem *overviewItem = [[NSMenuItem alloc]
        initWithTitle:@"Overview"
               action:@selector(toggleOverviewBar:)
        keyEquivalent:@""];
    overviewItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:overviewItem];

    NSMenuItem *perfModeItem = [[NSMenuItem alloc]
        initWithTitle:@"Smooth Scroll"
               action:@selector(toggleTimelinePerformanceMode:)
        keyEquivalent:@""];
    perfModeItem.target = [SpliceKitMenuController shared];
    perfModeItem.toolTip = @"120Hz centered-scroll playback, suspended filmstrip "
                           @"updates during pinch/scroll, and Apple's hidden "
                           @"TLKOptimizedReload fast-path.";
    [bridgeMenu addItem:perfModeItem];

    NSMenuItem *mixerItem = [[NSMenuItem alloc]
        initWithTitle:@"Audio Mixer"
               action:@selector(toggleMixerPanel:)
        keyEquivalent:@"m"];
    mixerItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    mixerItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:mixerItem];

    [bridgeMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *muteAudioItem = [[NSMenuItem alloc]
        initWithTitle:@"Mute Audio"
               action:@selector(toggleMuteAudio:)
        keyEquivalent:@"m"];
    muteAudioItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    muteAudioItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:muteAudioItem];

    // --- Lua Scripts submenu (dynamically populated) ---
    NSMenu *luaScriptsMenu = [[NSMenu alloc] initWithTitle:@"Lua Scripts"];
    luaScriptsMenu.delegate = [SpliceKitMenuController shared];
    luaScriptsMenu.autoenablesItems = NO;
    [SpliceKitMenuController shared].luaScriptsMenu = luaScriptsMenu;
    NSMenuItem *luaScriptsMenuItem = [[NSMenuItem alloc]
        initWithTitle:@"Lua Scripts"
               action:nil
        keyEquivalent:@""];
    luaScriptsMenuItem.submenu = luaScriptsMenu;
    [bridgeMenu addItem:luaScriptsMenuItem];

    // --- Dual Timeline submenu ---
    [bridgeMenu addItem:[NSMenuItem separatorItem]];

    NSMenu *dualTimelineMenu = [[NSMenu alloc] initWithTitle:@"Dual Timeline"];
    SpliceKitMenuController *mc = [SpliceKitMenuController shared];

    NSMenuItem *openSecondaryItem = [[NSMenuItem alloc]
        initWithTitle:@"Open Secondary Timeline"
               action:@selector(openSecondaryTimeline:)
        keyEquivalent:@""];
    openSecondaryItem.target = mc;
    [dualTimelineMenu addItem:openSecondaryItem];

    NSMenuItem *syncRootItem = [[NSMenuItem alloc]
        initWithTitle:@"Clone Primary Root to Secondary"
               action:@selector(syncSecondaryTimelineRoot:)
        keyEquivalent:@""];
    syncRootItem.target = mc;
    [dualTimelineMenu addItem:syncRootItem];

    NSMenuItem *openSelectedItem = [[NSMenuItem alloc]
        initWithTitle:@"Open Selection in Secondary"
               action:@selector(openSelectedInSecondaryTimeline:)
        keyEquivalent:@""];
    openSelectedItem.target = mc;
    [dualTimelineMenu addItem:openSelectedItem];

    [dualTimelineMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *focusPrimaryItem = [[NSMenuItem alloc]
        initWithTitle:@"Focus Primary Timeline"
               action:@selector(focusPrimaryTimeline:)
        keyEquivalent:@""];
    focusPrimaryItem.target = mc;
    [dualTimelineMenu addItem:focusPrimaryItem];

    NSMenuItem *focusSecondaryItem = [[NSMenuItem alloc]
        initWithTitle:@"Focus Secondary Timeline"
               action:@selector(focusSecondaryTimeline:)
        keyEquivalent:@""];
    focusSecondaryItem.target = mc;
    [dualTimelineMenu addItem:focusSecondaryItem];

    NSMenuItem *closeSecondaryItem = [[NSMenuItem alloc]
        initWithTitle:@"Close Secondary Timeline"
               action:@selector(closeSecondaryTimeline:)
        keyEquivalent:@""];
    closeSecondaryItem.target = mc;
    [dualTimelineMenu addItem:closeSecondaryItem];

    [dualTimelineMenu addItem:[NSMenuItem separatorItem]];

    NSMenu *secondaryWindowMenu = [[NSMenu alloc] initWithTitle:@"Secondary Window"];

    NSMenuItem *secondaryBrowserItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Browser"
               action:@selector(toggleSecondaryBrowser:)
        keyEquivalent:@""];
    secondaryBrowserItem.target = mc;
    [secondaryWindowMenu addItem:secondaryBrowserItem];

    NSMenuItem *secondaryTimelineIndexItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Timeline Index"
               action:@selector(toggleSecondaryTimelineIndex:)
        keyEquivalent:@""];
    secondaryTimelineIndexItem.target = mc;
    [secondaryWindowMenu addItem:secondaryTimelineIndexItem];

    NSMenuItem *secondaryAudioMetersItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Audio Meters"
               action:@selector(toggleSecondaryAudioMeters:)
        keyEquivalent:@""];
    secondaryAudioMetersItem.target = mc;
    [secondaryWindowMenu addItem:secondaryAudioMetersItem];

    NSMenuItem *secondaryEffectsItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Effects Browser"
               action:@selector(toggleSecondaryEffectsBrowser:)
        keyEquivalent:@""];
    secondaryEffectsItem.target = mc;
    [secondaryWindowMenu addItem:secondaryEffectsItem];

    NSMenuItem *secondaryTransitionsItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Transitions Browser"
               action:@selector(toggleSecondaryTransitionsBrowser:)
        keyEquivalent:@""];
    secondaryTransitionsItem.target = mc;
    [secondaryWindowMenu addItem:secondaryTransitionsItem];

    NSMenuItem *secondaryWindowMenuItem = [[NSMenuItem alloc]
        initWithTitle:@"Secondary Window"
               action:nil
        keyEquivalent:@""];
    secondaryWindowMenuItem.submenu = secondaryWindowMenu;
    [dualTimelineMenu addItem:secondaryWindowMenuItem];

    NSMenuItem *dualTimelineMenuItem = [[NSMenuItem alloc]
        initWithTitle:@"Dual Timeline"
               action:nil
        keyEquivalent:@""];
    dualTimelineMenuItem.submenu = dualTimelineMenu;
    [bridgeMenu addItem:dualTimelineMenuItem];

    // --- Playback Speed submenu ---
    [bridgeMenu addItem:[NSMenuItem separatorItem]];

    NSMenu *speedMenu = [[NSMenu alloc] initWithTitle:@"Playback Speed"];

    NSMenuItem *lItem = [[NSMenuItem alloc]
        initWithTitle:[NSString stringWithFormat:@"L Speeds: %@",
                       SpliceKit_ladderToString(SpliceKit_getLLadder())]
               action:@selector(editLLadder:)
        keyEquivalent:@""];
    lItem.target = mc;
    [speedMenu addItem:lItem];

    NSMenuItem *jItem = [[NSMenuItem alloc]
        initWithTitle:[NSString stringWithFormat:@"J Speeds: %@",
                       SpliceKit_ladderToString(SpliceKit_getJLadder())]
               action:@selector(editJLadder:)
        keyEquivalent:@""];
    jItem.target = mc;
    [speedMenu addItem:jItem];

    NSMenuItem *speedMenuItem = [[NSMenuItem alloc] initWithTitle:@"Playback Speed" action:nil keyEquivalent:@""];
    speedMenuItem.submenu = speedMenu;
    [bridgeMenu addItem:speedMenuItem];

    // --- Options submenu ---
    [bridgeMenu addItem:[NSMenuItem separatorItem]];

    NSMenu *optionsMenu = [[NSMenu alloc] initWithTitle:@"Options"];

    NSMenuItem *effectDragItem = [[NSMenuItem alloc]
        initWithTitle:@"Effect Drag as Adjustment Clip"
               action:@selector(toggleEffectDragAsAdjustmentClip:)
        keyEquivalent:@""];
    effectDragItem.target = [SpliceKitMenuController shared];
    effectDragItem.state = SpliceKit_isEffectDragAsAdjustmentClipEnabled()
        ? NSControlStateValueOn : NSControlStateValueOff;
    [optionsMenu addItem:effectDragItem];

    NSMenuItem *pinchZoomItem = [[NSMenuItem alloc]
        initWithTitle:@"Viewer Pinch-to-Zoom"
               action:@selector(toggleViewerPinchZoom:)
        keyEquivalent:@""];
    pinchZoomItem.target = [SpliceKitMenuController shared];
    pinchZoomItem.state = SpliceKit_isViewerPinchZoomEnabled() ? NSControlStateValueOn : NSControlStateValueOff;
    [optionsMenu addItem:pinchZoomItem];

    NSMenuItem *videoOnlyKeepsAudioItem = [[NSMenuItem alloc]
        initWithTitle:@"Video-Only Edit Keeps Audio (Disabled)"
               action:@selector(toggleVideoOnlyKeepsAudioDisabled:)
        keyEquivalent:@""];
    videoOnlyKeepsAudioItem.target = [SpliceKitMenuController shared];
    videoOnlyKeepsAudioItem.state = SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()
        ? NSControlStateValueOn : NSControlStateValueOff;
    [optionsMenu addItem:videoOnlyKeepsAudioItem];

    NSMenuItem *suppressAutoImportItem = [[NSMenuItem alloc]
        initWithTitle:@"Suppress Auto Import Window on Device Connect"
               action:@selector(toggleSuppressAutoImport:)
        keyEquivalent:@""];
    suppressAutoImportItem.target = [SpliceKitMenuController shared];
    suppressAutoImportItem.state = SpliceKit_isSuppressAutoImportEnabled()
        ? NSControlStateValueOn : NSControlStateValueOff;
    [optionsMenu addItem:suppressAutoImportItem];

    // --- Default Spatial Conform submenu ---
    NSMenu *conformMenu = [[NSMenu alloc] initWithTitle:@"Default Spatial Conform"];
    NSString *currentConform = SpliceKit_getDefaultSpatialConformType();

    NSMenuItem *conformFitItem = [[NSMenuItem alloc]
        initWithTitle:@"Fit (Default)" action:@selector(setDefaultConformFit:) keyEquivalent:@""];
    conformFitItem.target = [SpliceKitMenuController shared];
    conformFitItem.state = [currentConform isEqualToString:@"fit"] ? NSControlStateValueOn : NSControlStateValueOff;
    [conformMenu addItem:conformFitItem];

    NSMenuItem *conformFillItem = [[NSMenuItem alloc]
        initWithTitle:@"Fill" action:@selector(setDefaultConformFill:) keyEquivalent:@""];
    conformFillItem.target = [SpliceKitMenuController shared];
    conformFillItem.state = [currentConform isEqualToString:@"fill"] ? NSControlStateValueOn : NSControlStateValueOff;
    [conformMenu addItem:conformFillItem];

    NSMenuItem *conformNoneItem = [[NSMenuItem alloc]
        initWithTitle:@"None" action:@selector(setDefaultConformNone:) keyEquivalent:@""];
    conformNoneItem.target = [SpliceKitMenuController shared];
    conformNoneItem.state = [currentConform isEqualToString:@"none"] ? NSControlStateValueOn : NSControlStateValueOff;
    [conformMenu addItem:conformNoneItem];

    NSMenuItem *conformMenuItem = [[NSMenuItem alloc]
        initWithTitle:@"Default Spatial Conform" action:nil keyEquivalent:@""];
    conformMenuItem.submenu = conformMenu;
    [optionsMenu addItem:conformMenuItem];

    NSMenuItem *optionsMenuItem = [[NSMenuItem alloc] initWithTitle:@"Options" action:nil keyEquivalent:@""];
    optionsMenuItem.submenu = optionsMenu;
    [bridgeMenu addItem:optionsMenuItem];

    // Add the menu to the menu bar (before the last item which is usually "Help")
    NSMenuItem *bridgeMenuItem = [[NSMenuItem alloc] initWithTitle:@"Splices" action:nil keyEquivalent:@""];
    bridgeMenuItem.submenu = bridgeMenu;

    NSInteger helpIndex = [mainMenu indexOfItemWithTitle:@"Help"];
    if (helpIndex >= 0) {
        [mainMenu insertItem:bridgeMenuItem atIndex:helpIndex];
    } else {
        [mainMenu addItem:bridgeMenuItem];
    }

    // --- Add OTIO Import/Export items to FCP's File menu ---
    // FCP's File menu structure:
    //   File > Import (submenu) > Media..., XML..., Captions...
    //   File > Export XML...
    // We add "OpenTimelineIO..." into the Import submenu (after XML...)
    // and "Export to OpenTimelineIO..." after "Export XML..."
    NSMenu *fileMenu = nil;
    for (NSMenuItem *item in mainMenu.itemArray) {
        if ([item.title isEqualToString:@"File"] && item.submenu) {
            fileMenu = item.submenu;
            break;
        }
    }
    if (fileMenu) {
        NSMenuItem *importOTIOItem = [[NSMenuItem alloc]
            initWithTitle:@"OpenTimelineIO..."
                   action:@selector(importOTIO:)
            keyEquivalent:@""];
        importOTIOItem.target = [SpliceKitMenuController shared];

        NSMenuItem *exportOTIOItem = [[NSMenuItem alloc]
            initWithTitle:@"Export OpenTimelineIO..."
                   action:@selector(exportOTIO:)
            keyEquivalent:@""];
        exportOTIOItem.target = [SpliceKitMenuController shared];

        // Find the "Import" submenu and add our item after "XML..."
        for (NSInteger i = 0; i < fileMenu.numberOfItems; i++) {
            NSMenuItem *item = [fileMenu itemAtIndex:i];
            if ([item.title isEqualToString:@"Import"] && item.submenu) {
                NSMenu *importSubmenu = item.submenu;
                // Find "XML..." to insert after it
                NSInteger xmlIndex = -1;
                for (NSInteger j = 0; j < importSubmenu.numberOfItems; j++) {
                    if ([[importSubmenu itemAtIndex:j].title containsString:@"XML"]) {
                        xmlIndex = j;
                        break;
                    }
                }
                if (xmlIndex >= 0) {
                    [importSubmenu insertItem:importOTIOItem atIndex:xmlIndex + 1];
                } else {
                    [importSubmenu addItem:importOTIOItem];
                }
                break;
            }
        }

        // Find "Export XML..." and add our export after it
        for (NSInteger i = 0; i < fileMenu.numberOfItems; i++) {
            NSString *title = [fileMenu itemAtIndex:i].title;
            if ([title containsString:@"Export XML"]) {
                [fileMenu insertItem:exportOTIOItem atIndex:i + 1];
                break;
            }
        }

        SpliceKit_log(@"OTIO import/export added to File menu");
    }

    SpliceKit_log(@"SpliceKit menu installed (Ctrl+Option+T Transcript, Ctrl+Option+C Captions, Cmd+Shift+P Palette, Ctrl+Option+L Lua REPL)");
}
