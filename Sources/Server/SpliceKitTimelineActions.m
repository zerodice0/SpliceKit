//
//  SpliceKitTimelineActions.m
//  timeline.action: named editing commands sent to the active timeline.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Timeline Helpers
//
// The path to the timeline is: NSApp -> delegate (PEAppController) ->
// activeEditorContainer (PEEditorContainerModule) -> timelineModule
// (FFAnchoredTimelineModule). That last one has 1400+ methods and is
// where all the editing magic happens.
//
id SpliceKit_getActiveTimelineModule(void) {
    id editorContainer = nil;
    id delegate = nil;

    // Only walk the dual timeline focus chain if the feature is actually installed.
    // Without this check, the focus chain can dereference stale or invalid state
    // on platforms where the dual timeline swizzles failed to install.
    if (SpliceKit_isDualTimelineInstalled()) {
        editorContainer = SpliceKit_dualTimelineFocusedEditorContainer();
    }

    if (!editorContainer) {
        id app = ((id (*)(id, SEL))objc_msgSend)(
            objc_getClass("NSApplication"), @selector(sharedApplication));
        delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
        if (!delegate) return nil;

        SEL aecSel = @selector(activeEditorContainer);
        if (![delegate respondsToSelector:aecSel]) return nil;
        editorContainer = ((id (*)(id, SEL))objc_msgSend)(delegate, aecSel);
    }
    if (!editorContainer) return nil;

    // Get timeline module from editor container
    SEL tmSel = NSSelectorFromString(@"timelineModule");
    if ([editorContainer respondsToSelector:tmSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(editorContainer, tmSel);
    }

    // Fallback: try activeEditorModule
    SEL aemSel = @selector(activeEditorModule);
    if (!delegate) {
        id app = ((id (*)(id, SEL))objc_msgSend)(
            objc_getClass("NSApplication"), @selector(sharedApplication));
        delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
    }
    if ([delegate respondsToSelector:aemSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(delegate, aemSel);
    }

    return nil;
}

id SpliceKit_getEditorContainer(void) {
    id editorContainer = SpliceKit_dualTimelineFocusedEditorContainer();
    if (editorContainer) return editorContainer;

    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
    if (!delegate) return nil;

    SEL aecSel = @selector(activeEditorContainer);
    if (![delegate respondsToSelector:aecSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(delegate, aecSel);
}

// Fire an IBAction-style method on the timeline module.
// Most FCP editing commands are -(void)something:(id)sender methods
// on FFAnchoredTimelineModule. We just call them with sender=nil.
static NSDictionary *SpliceKit_sendTimelineAction(NSString *selectorName) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module. Is a project open?"};
                return;
            }

            SEL sel = NSSelectorFromString(selectorName);
            if (![timeline respondsToSelector:sel]) {
                result = @{@"error": [NSString stringWithFormat:
                    @"Timeline module does not respond to %@", selectorName]};
                return;
            }

            ((void (*)(id, SEL, id))objc_msgSend)(timeline, sel, nil);
            result = @{@"action": selectorName, @"status": @"ok"};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

// Send an IBAction to the editor container (for playback)
static NSDictionary *SpliceKit_sendEditorAction(NSString *selectorName) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id container = SpliceKit_getEditorContainer();
            if (!container) {
                result = @{@"error": @"No active editor container"};
                return;
            }

            SEL sel = NSSelectorFromString(selectorName);
            if (![container respondsToSelector:sel]) {
                result = @{@"error": [NSString stringWithFormat:
                    @"Editor container does not respond to %@", selectorName]};
                return;
            }

            ((void (*)(id, SEL, id))objc_msgSend)(container, sel, nil);
            result = @{@"action": selectorName, @"status": @"ok"};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

// The actionMap below is essentially a reverse-engineered API surface of
// FCP's editing engine. These were found by disassembling Flexo.framework
// and looking at IB action connections, responder chain handlers, and
// menu item targets.
// Check immediately, then let AppKit process events only while the state is pending.
BOOL SpliceKit_spinUntil(NSTimeInterval maxWait, BOOL (^condition)(void)) {
    NSProcessInfo *process = [NSProcessInfo processInfo];
    NSTimeInterval deadline = process.systemUptime + MAX(0.0, maxWait);
    for (;;) {
        @autoreleasepool {
            if (condition()) return YES;
            NSTimeInterval remaining = deadline - process.systemUptime;
            if (remaining <= 0.0) return NO;
            // Unrelated work runs here too. Its exceptions, such as the one Final Cut Pro raises
            // while showing a tip, say nothing about the state being waited for.
            @try {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, MIN(remaining, 0.005), true);
            } @catch (NSException *e) {
                SpliceKit_log(@"Exception while waiting for Final Cut Pro: %@", e.reason);
            }
        }
    }
}

NSString *SpliceKit_colorCorrectionSelectorName(NSString *action) {
    static NSDictionary<NSString *, NSString *> *selectors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        selectors = @{
            @"addColorBoard":           @"addColorBoardEffect:",
            @"addColorWheels":          @"addColorWheelsEffect:",
            @"addColorCurves":          @"addColorCurvesEffect:",
            @"addColorAdjustment":      @"addColorAdjustmentEffect:",
            @"addHueSaturation":        @"addHueSaturationEffect:",
            @"addEnhanceLightAndColor": @"addEnhanceLightAndColorEffect:",
        };
    });
    return action ? selectors[action] : nil;
}

NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params) {
    SpliceKit_installEffectDragSwizzlesNow();

    NSString *action = params[@"action"];
    if (!action) return @{@"error": @"action parameter required"};

    // dry_run=true: report what would fire without firing. Returns the resolved
    // selector, safety classification, and whether a project/selection is present.
    if ([params[@"dry_run"] boolValue]) {
        NSDictionary *dryMeta = SpliceKit_builtinMetadataForMethod(@"timeline.action");
        __block BOOL hasProject = NO;
        __block BOOL hasSelection = NO;
        SpliceKit_executeOnMainThread(^{
            id timeline = SpliceKit_getActiveTimelineModule();
            hasProject = (timeline != nil);
            if (timeline) {
                id sel = SpliceKit_getSelectedTimelineItem(timeline);
                hasSelection = (sel != nil);
            }
        });
        BOOL needsSelection = ([action hasPrefix:@"addColor"]
                               || [action hasPrefix:@"retime"]
                               || [action hasPrefix:@"detach"]
                               || [action hasPrefix:@"expand"]
                               || [action hasPrefix:@"freeze"]
                               || [action isEqualToString:@"solo"]
                               || [action isEqualToString:@"disable"]
                               || [action isEqualToString:@"favorite"]
                               || [action isEqualToString:@"reject"]);
        return @{
            @"dry_run": @YES,
            @"action": action,
            @"safety": dryMeta[@"safety"] ?: @"state_dependent",
            @"requires_project": @YES,
            @"requires_selection": @(needsSelection),
            @"project_loaded": @(hasProject),
            @"clip_selected": @(hasSelection),
            @"would_fire": @(hasProject && (!needsSelection || hasSelection)),
            @"note": @"No action was performed. Remove dry_run=true to execute.",
        };
    }

    NSDictionary *actionMap = @{
        // Blade/Split
        @"blade":            @"blade:",
        @"bladeAll":         @"bladeAll:",

        // Markers
        @"addMarker":        @"addMarker:",
        @"addTodoMarker":    @"addToDoMarker:",
        @"addChapterMarker": @"addChapterMarker:",
        @"deleteMarker":     @"deleteMarker:",
        @"nextMarker":       @"nextMarker:",
        @"previousMarker":   @"previousMarker:",

        // Transitions
        @"addTransition":    @"addTransition:",

        // Navigation
        @"nextEdit":         @"nextEdit:",
        @"previousEdit":     @"previousEdit:",
        @"selectClipAtPlayhead": @"selectClipAtPlayhead:",
        @"selectToPlayhead": @"selectToPlayhead:",

        // Selection
        @"selectAll":        @"selectAll:",
        @"deselectAll":      @"deselectAll:",

        // Edit operations
        @"delete":           @"delete:",
        @"cut":              @"cut:",
        @"copy":             @"copy:",
        @"paste":            @"paste:",

        // Trim
        @"trimToPlayhead":   @"trimToPlayhead:",
        @"extendEditToPlayhead": @"actionExtendEditToPlayhead",

        // Insert
        @"insertPlaceholder": @"insertPlaceholderStoryline:",
        @"insertGap":        @"insertGapAtPlayhead:",

        // Volume
        @"adjustVolumeUp":         @"adjustVolumeRelative:",
        @"adjustVolumeDown":       @"adjustVolumeAbsolute:",

        // Titles
        @"addBasicTitle":          @"addBasicTitle:",
        @"addBasicLowerThird":     @"addBasicLowerThird:",

        // Retiming/Speed presets
        @"retimeNormal":     @"retimeNormal:",
        @"retimeFast2x":     @"retimeFastx2:",
        @"retimeFast4x":     @"retimeFastx4:",
        @"retimeFast8x":     @"retimeFastx8:",
        @"retimeFast20x":    @"retimeFastx20:",
        @"retimeSlow50":     @"retimeSlowHalf:",
        @"retimeSlow25":     @"retimeSlowQuarter:",
        @"retimeSlow10":     @"retimeSlowTenth:",
        @"retimeReverse":    @"retimeReverse:",
        @"retimeHold":       @"retimeHold:",
        @"freezeFrame":      @"freezeFrame:",
        @"retimeBladeSpeed": @"retimeBladeSpeed:",
        @"retimeSpeedRampToZero": @"retimeSpeedRampToZero:",
        @"retimeSpeedRampFromZero": @"retimeSpeedRampFromZero:",

        // Generators
        @"addVideoGenerator": @"addVideoGenerator:",

        // Export/Share
        @"exportXML":        @"exportXML:",
        @"shareSelection":   @"shareSelection:",

        // Range selection (in/out points)
        @"setRangeStart":    @"setRangeStart:",
        @"setRangeEnd":      @"setRangeEnd:",
        @"clearRange":       @"clearRange:",

        // Keyframes
        @"addKeyframe":      @"addKeyframe:",
        @"deleteKeyframes":  @"deleteKeyframes:",
        @"nextKeyframe":     @"nextKeyframe:",
        @"previousKeyframe": @"previousKeyframe:",

        // Solo/Disable
        @"solo":             @"soloSelectedClips:",
        @"disable":          @"disableSelectedClips:",

        // Compound clips
        @"createCompoundClip": @"createCompoundClip:",

        // Auto-reframe
        @"autoReframe":      @"autoReframe:",

        // Clip operations
        @"detachAudio":      @"detachAudio:",
        @"breakApartClipItems": @"breakApartClipItems:",
        @"removeEffects":    @"removeEffects:",
        @"liftFromPrimaryStoryline": @"liftFromSpine:",
        @"overwriteToPrimaryStoryline": @"collapseToSpine:",
        @"createStoryline":  @"createStoryline:",
        @"collapseToConnectedStoryline": @"collapseToConnectedStoryline:",

        // Timeline view
        @"zoomToFit":        @"zoomToFit:",
        @"zoomIn":           @"zoomIn:",
        @"zoomOut":          @"zoomOut:",
        @"verticalZoomToFit": @"verticalZoomToFit:",
        @"zoomToSamples":    @"zoomToSamples:",
        @"toggleSnapping":   @"toggleSnapping:",
        @"toggleSkimming":   @"toggleSkimming:",
        @"toggleClipSkimming": @"toggleItemSkimming:",
        @"toggleAudioSkimming": @"toggleAudioScrubbingDown:",
        @"toggleInspector":  @"toggleInspector:",
        @"toggleTimeline":   @"toggleTimeline:",
        @"toggleTimelineIndex": @"toggleTimelineIndex:",
        @"toggleInspectorHeight": @"toggleInspectorHeight:",
        @"showPrecisionEditor": @"showPrecisionEditor:",
        @"showAudioLanes":   @"showAudioLanes:",
        @"expandSubroles":   @"expandSubroles:",
        @"timelineHistoryBack": @"timelineHistoryBack:",
        @"timelineHistoryForward": @"timelineHistoryForward:",
        @"beatDetectionGrid": @"toggleBeatDetectionGrid:",
        @"timelineScrolling": @"toggleTimelineScrolling:",
        @"enterFullScreen":  @"toggleFullScreen:",

        // Render
        @"renderSelection":  @"renderSelection:",
        @"renderAll":        @"renderAll:",

        // Markers
        @"deleteMarkersInSelection": @"deleteMarkersInSelection:",

        // Analysis
        @"analyzeAndFix":    @"analyzeAndFix:",

        // Edit modes (insert/append/overwrite/connect)
        @"connectToPrimaryStoryline": @"anchorWithSelectedMedia:",
        @"insertEdit":       @"insertWithSelectedMedia:",
        @"appendEdit":       @"appendWithSelectedMedia:",
        @"overwriteEdit":    @"overwriteWithSelectedMedia:",

        // Paste variants
        @"pasteAsConnected": @"pasteAnchored:",
        @"pasteEffects":     @"pasteEffects:",
        @"pasteAttributes":  @"pasteAttributes:",
        @"removeAttributes": @"removeAttributes:",
        @"copyAttributes":   @"copyAttributes:",

        // Replace/delete variants
        @"replaceWithGap":   @"shiftDelete:",
        @"deleteSelection":  @"deleteSelection:",

        // Trim operations
        @"trimStart":        @"trimStart:",
        @"trimEnd":          @"trimEnd:",
        @"joinClips":        @"joinSelection:",

        // Nudge
        @"nudgeLeft":        @"nudgeLeft:",
        @"nudgeRight":       @"nudgeRight:",
        @"nudgeUp":          @"nudgeUp:",
        @"nudgeDown":        @"nudgeDown:",

        // Rating
        @"favorite":         @"favorite:",
        @"reject":           @"reject:",
        @"unrate":           @"unfavorite:",

        // Mark/Range
        @"setClipRange":     @"selectClip:",
        @"copyTimecode":     @"copyTimecode:",

        // Project operations
        @"duplicateProject": @"duplicate:",
        @"snapshotProject":  @"snapshotProject:",

        // Audio operations
        @"expandAudio":      @"splitEdit:",
        @"expandAudioComponents": @"toggleAudioComponents:",
        @"addChannelEQ":     @"addChannelEQ:",
        @"enhanceAudio":     @"enhanceAudio:",
        @"matchAudio":       @"matchAudio:",

        // Show/hide editors
        @"showVideoAnimation": @"showTimelineCurveEditor:",
        @"showAudioAnimation": @"showTimelineCurveEditor:",
        @"soloAnimation":    @"collapseTimelineCurveEditor:",
        @"showTrackingEditor": @"showTrackingEditor:",
        @"showCinematicEditor": @"showCinematicEditor:",
        @"showMagneticMaskEditor": @"showMagneticMaskEditor:",
        @"enableBeatDetection": @"enableBeatDetection:",

        // Clip operations
        @"synchronizeClips": @"mergeClips:",
        @"openClip":         @"openInTimeline:",
        @"renameClip":       @"renameClip:",
        @"addToSoloedClips": @"addToSoloedClips:",
        @"referenceNewParentClip": @"referenceNewParentClip:",

        // Color correction extras
        @"balanceColor":     @"toggleBalanceColor:",
        @"matchColor":       @"matchColor:",
        @"addMagneticMask":  @"addObjectMaskEffect:",
        @"smartConform":     @"autoReframe:",
        @"enhanceLightAndColor": @"enhanceLightAndColor:",

        // Adjustment clip
        @"addAdjustmentClip": @"connectAdjustmentClip:",

        // Voiceover
        @"recordVoiceover":  @"toggleVoiceoverRecordView:",

        // Window/workspace
        @"backgroundTasks":  @"goToBackgroundTaskList:",
        @"showDuplicateRanges": @"showDuplicateRanges:",

        // Roles
        @"editRoles":        @"editRoles:",

        // Change duration
        @"changeDuration":   @"showTimecodeEntryDuration:",

        // Keywords
        @"showKeywordEditor": @"toggleKeywordEditor:",
        @"removeAllKeywords": @"removeAllKeywords:",
        @"removeAnalysisKeywords": @"removeAnalysisKeywords:",

        // Hide clip
        @"hideClip":         @"hideClip:",

        // Audition
        @"createAudition":   @"createAudition:",
        @"finalizeAudition": @"finalizeAudition:",
        @"nextAuditionPick": @"nextAuditionPick:",
        @"previousAuditionPick": @"previousAuditionPick:",

        // Captions
        @"addCaption":       @"addCaption:",
        @"splitCaption":     @"splitCaptions:",
        @"resolveOverlaps":  @"resolveCaptionOverlaps:",

        // Multicam
        @"createMulticamClip": @"createMulticamClip:",

        // Source media
        @"revealInBrowser":  @"revealSourceInBrowser:",
        @"revealProjectInBrowser": @"revealProjectInBrowser:",
        @"revealInFinder":   @"revealInFinder:",
        @"moveToTrash":      @"moveToTrash:",

        // Library
        @"closeLibrary":     @"closeLibrary:",
        @"libraryProperties": @"showLibraryProperties:",
        @"consolidateEventMedia": @"consolidateEventMedia:",
        @"mergeEvents":      @"mergeEvents:",
        @"deleteGeneratedFiles": @"deleteGeneratedFiles:",

        // Find
        @"find":             @"performFindPanelAction:",
        @"findAndReplaceTitle": @"findAndReplaceTitleText:",

        // Project properties
        @"projectProperties": @"showProjectProperties:",

        // Edit modes - audio/video only
        @"insertEditAudio":  @"insertWithSelectedMediaAudio:",
        @"insertEditVideo":  @"insertWithSelectedMediaVideo:",
        @"appendEditAudio":  @"appendWithSelectedMediaAudio:",
        @"appendEditVideo":  @"appendWithSelectedMediaVideo:",
        @"overwriteEditAudio": @"overwriteWithSelectedMediaAudio:",
        @"overwriteEditVideo": @"overwriteWithSelectedMediaVideo:",
        @"connectEditAudio": @"anchorWithSelectedMediaAudio:",
        @"connectEditVideo": @"anchorWithSelectedMediaVideo:",
        @"connectEditBacktimed": @"anchorWithSelectedMediaBacktimed:",

        // Replace edits
        @"replaceFromStart": @"replaceWithSelectedMediaFromStart:",
        @"replaceFromEnd":   @"replaceWithSelectedMediaFromEnd:",
        @"replaceWhole":     @"replaceWithSelectedMediaWhole:",

        // Retiming extras
        @"retimeCustomSpeed": @"retimeCustomSpeed:",
        @"retimeInstantReplayHalf": @"retimeInstantReplayHalf:",
        @"retimeInstantReplayQuarter": @"retimeInstantReplayQuarter:",
        @"retimeReset":      @"retimeReset:",
        @"retimeOpticalFlow": @"retimeTurnOnOpticalFlow:",
        @"retimeFrameBlending": @"retimeTurnOnSmoothTransition:",
        @"retimeFloorFrame": @"retimeTurnOnFloorFrameSampling:",

        // AV edit mode
        @"avEditModeAudio":  @"avEditModeAudio:",
        @"avEditModeVideo":  @"avEditModeVideo:",
        @"avEditModeBoth":   @"avEditModeBoth:",

        // Keyword groups
        @"addKeywordGroup1": @"addKeywordGroup1:",
        @"addKeywordGroup2": @"addKeywordGroup2:",
        @"addKeywordGroup3": @"addKeywordGroup3:",
        @"addKeywordGroup4": @"addKeywordGroup4:",
        @"addKeywordGroup5": @"addKeywordGroup5:",
        @"addKeywordGroup6": @"addKeywordGroup6:",
        @"addKeywordGroup7": @"addKeywordGroup7:",

        // Color correction navigation
        @"nextColorEffect":  @"nextColorEffect:",
        @"previousColorEffect": @"previousColorEffect:",
        @"resetColorBoard":  @"resetPucksOnCurrentBoard:",
        @"toggleAllColorOff": @"toggleAllColorCorrectionOff:",

        // Paste attribute variants
        @"pasteAllAttributes": @"pasteAllAttributes:",

        // Audio extras
        @"alignAudioToVideo": @"alignAudioToVideo:",
        @"volumeMute":       @"volumeMinusInfinity:",
        @"addDefaultAudioEffect": @"addDefaultAudioEffect:",
        @"addDefaultVideoEffect": @"addDefaultVideoEffect:",
        @"applyAudioFades":  @"applyAudioFades:",

        // Effects toggles
        @"toggleSelectedEffectsOff": @"toggleSelectedEffectsOff:",
        @"toggleDuplicateDetection": @"toggleDupeDetection:",

        // Clip extras
        @"makeClipsUnique":  @"makeClipsUnique:",
        @"enableDisable":    @"enableOrDisableEdit:",
        @"transcodeMedia":   @"transcodeMedia:",

        // Navigation extras
        @"selectNextItem":   @"selectNextItem:",
        @"selectUpperItem":  @"selectUpperItem:",

        // View extras
        @"togglePrecisionEditor": @"togglePrecisionEditor:",
        @"goToInspector":    @"goToInspector:",
        @"goToTimeline":     @"goToTimeline:",
        @"goToViewer":       @"goToViewer:",
        @"goToColorBoard":   @"goToColorBoard:",

        // Preferences
        @"showPreferences":  @"showPreferences:",

        // --- Drop menu actions (drag-and-drop edit modes) ---
        @"dropInsert":                  @"actionDropInsert:",
        @"dropMenuInsert":              @"actionDropMenuInsert:",
        @"dropMenuReplace":             @"actionDropMenuReplace:",
        @"dropMenuReplaceAndStack":     @"actionDropMenuReplaceAndStack:",
        @"dropMenuReplaceAtPlayhead":   @"actionDropMenuReplaceAtPlayhead:",
        @"dropMenuReplaceFromEnd":      @"actionDropMenuReplaceFromEnd:",
        @"dropMenuReplaceFromStart":    @"actionDropMenuReplaceFromStart:",
        @"dropMenuReplaceWithRetime":   @"actionDropMenuReplaceWithRetime:",
        @"dropMenuAddEditsToGroup":     @"actionDropMenuAddEditsToGroup:",
        @"dropMenuAddToStack":          @"actionDropMenuAddToStack:",
        @"dropMenuCancel":              @"actionDropMenuCancel:",

        // --- Retiming quality (direct Flexo methods) ---
        @"retimeTurnOnOpticalFlowHigh":    @"actionRetimeTurnOnOpticalFlowHigh:",
        @"retimeTurnOnOpticalFlowMedium":  @"actionRetimeTurnOnOpticalFlowMedium:",
        @"retimeTurnOnOpticalFlowFRC":     @"actionRetimeTurnOnOpticalFlowFRC:",
        @"retimeTurnOnNearestNeighbor":    @"actionRetimeTurnOnNearestNeighbor:",
        @"retimeRateConformOpticalFlowHigh": @"actionRateConformTurnOnOpticalFlowHigh:",

        // --- Cinematic / tracking ---
        @"resetCinematic":           @"actionResetCinematic:",
        @"addTrackerOnSource":       @"actionAddTrackerOnSource:",

        // --- Audio offset channels ---
        @"bakeAndRemoveOffsetChannels": @"actionBakeAndRemoveOffsetChannels",
        @"resetOffsetChannels":         @"actionResetOffsetChannels",

        // --- Caption playback ---
        @"setCaptionPlaybackEnabled":  @"actionSetCaptionPlaybackEnabled:",
        @"setCaptionPlaybackRoleUID":  @"actionSetCaptionPlaybackRoleUID:",

        // --- Trim extras ---
        @"trimEdgeAtPlayhead":         @"actionTrimEdgeAtPlayhead:",
        @"collapseToSpine":            @"actionCollapseToSpine",

        // --- Variant/audition extras ---
        @"deleteActiveVariant":        @"actionDeleteActiveVariantMakeNextActive:",
        @"removeCutawayEffects":       @"actionRemoveCutawayEffects:",
        @"toggleVerifyObjectAlignment": @"actionToggleVerifyObjectAlignment:",
    };

    // Undo/redo are special — they don't go through the timeline module's responder chain.
    // Instead we need to find the document's undo manager directly. The path is:
    // PEAppController -> _targetLibrary -> libraryDocument -> undoManager
    if ([action isEqualToString:@"undo"] || [action isEqualToString:@"redo"]) {
        __block NSDictionary *undoResult = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id app = ((id (*)(id, SEL))objc_msgSend)(
                    objc_getClass("NSApplication"), @selector(sharedApplication));
                id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
                // PEAppController -> _targetLibrary -> libraryDocument -> undoManager
                SEL libSel = NSSelectorFromString(@"_targetLibrary");
                id library = nil;
                if ([delegate respondsToSelector:libSel]) {
                    library = ((id (*)(id, SEL))objc_msgSend)(delegate, libSel);
                }
                if (!library) {
                    // Fallback: get first active library
                    id libs = SpliceKit_activeLibraries();
                    if ([libs respondsToSelector:@selector(firstObject)]) {
                        library = ((id (*)(id, SEL))objc_msgSend)(libs, @selector(firstObject));
                    }
                }
                if (!library) {
                    undoResult = @{@"error": @"No library found for undo"};
                    return;
                }
                id doc = ((id (*)(id, SEL))objc_msgSend)(library, @selector(libraryDocument));
                if (!doc) {
                    undoResult = @{@"error": @"No document found for undo"};
                    return;
                }
                id um = ((id (*)(id, SEL))objc_msgSend)(doc, @selector(undoManager));
                if (!um) {
                    undoResult = @{@"error": @"No undo manager"};
                    return;
                }

                SEL undoSel = [action isEqualToString:@"undo"] ? @selector(undo) : @selector(redo);
                SEL canSel = [action isEqualToString:@"undo"] ? @selector(canUndo) : @selector(canRedo);
                SEL nameSel = [action isEqualToString:@"undo"] ? @selector(undoActionName) : @selector(redoActionName);

                BOOL can = ((BOOL (*)(id, SEL))objc_msgSend)(um, canSel);
                if (!can) {
                    undoResult = @{@"error": [NSString stringWithFormat:@"Cannot %@ - nothing to %@", action, action]};
                    return;
                }

                NSString *actionName = ((id (*)(id, SEL))objc_msgSend)(um, nameSel);
                ((void (*)(id, SEL))objc_msgSend)(um, undoSel);
                undoResult = @{@"action": action, @"status": @"ok",
                              @"actionName": actionName ?: @""};
            } @catch (NSException *e) {
                undoResult = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        return undoResult;
    }

    // Add transition to ALL edit points: select all → addTransition
    // FCP natively adds transitions at every edit point when all clips are selected.
    if ([action isEqualToString:@"addTransitionToAll"]) {
        __block NSDictionary *allResult = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id timelineModule = SpliceKit_getActiveTimelineModule();
                if (!timelineModule) {
                    allResult = @{@"error": @"No active timeline module"};
                    return;
                }

                NSUInteger before = SpliceKit_transitionCount(timelineModule);

                // Select all clips
                SEL selectAllSel = @selector(selectAll:);
                if ([timelineModule respondsToSelector:selectAllSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, selectAllSel, nil);
                } else {
                    [[NSApplication sharedApplication] sendAction:selectAllSel to:nil from:nil];
                }

                // Add transition — FCP adds to all edit points when all clips selected
                SEL addSel = @selector(addTransition:);
                if ([timelineModule respondsToSelector:addSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, addSel, nil);
                } else {
                    [[NSApplication sharedApplication] sendAction:addSel to:nil from:nil];
                }

                __block NSUInteger after = SpliceKit_transitionCount(timelineModule);
                if (after == before) {
                    // FCP may be asking whether to overlap clips with no media handles.
                    SpliceKit_spinUntil(0.5, ^BOOL{
                        after = SpliceKit_transitionCount(timelineModule);
                        return after > before;
                    });
                }
                NSUInteger added = (after > before) ? (after - before) : 0;

                SpliceKit_log(@"[Transition] Added %lu transitions to all edit points (total: %lu)",
                              (unsigned long)added, (unsigned long)after);

                allResult = @{
                    @"action": @"addTransitionToAll",
                    @"status": @"ok",
                    @"transitionsAdded": @(added),
                    @"totalTransitions": @(after)
                };
            } @catch (NSException *e) {
                allResult = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        return allResult ?: @{@"error": @"Failed to add transitions to all clips"};
    }

    if ([action isEqualToString:@"removeAllKeyframesFromClip"]) {
        __block NSDictionary *clearResult = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id timelineModule = SpliceKit_getActiveTimelineModule();
                if (!timelineModule) {
                    clearResult = @{@"error": @"No active timeline module"};
                    return;
                }

                BOOL autoSelected = NO;
                id clip = SpliceKit_getSelectedTimelineItem(timelineModule);
                if (!clip) {
                    SEL selectAtPlayhead = NSSelectorFromString(@"selectClipAtPlayhead:");
                    if ([timelineModule respondsToSelector:selectAtPlayhead]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, selectAtPlayhead, nil);
                    } else {
                        [[NSApplication sharedApplication] sendAction:selectAtPlayhead to:nil from:nil];
                    }
                    autoSelected = YES;
                    clip = SpliceKit_getSelectedTimelineItem(timelineModule);
                }

                if (!clip) {
                    clearResult = @{@"error": @"No clip selected and none found at playhead"};
                    return;
                }

                NSUInteger channelsCleared = 0;
                NSUInteger keyframesRemoved = 0;
                NSMutableArray *targetResults = [NSMutableArray array];
                for (id target in SpliceKit_keyframeTargetsForClip(clip)) {
                    NSDictionary *targetResult = SpliceKit_removeAllKeyframesFromEffectStack(
                        target, @"Remove All Keyframes");
                    if (!targetResult) continue;
                    channelsCleared += [targetResult[@"channelsCleared"] unsignedIntegerValue];
                    keyframesRemoved += [targetResult[@"keyframesRemoved"] unsignedIntegerValue];
                    [targetResults addObject:targetResult];
                }

                NSMutableDictionary *payload = [@{
                    @"action": @"removeAllKeyframesFromClip",
                    @"status": @"ok",
                    @"channelsCleared": @(channelsCleared),
                    @"keyframesRemoved": @(keyframesRemoved),
                    @"autoSelected": @(autoSelected),
                } mutableCopy];

                if (targetResults.count > 0) payload[@"targets"] = targetResults;
                @try {
                    if ([clip respondsToSelector:@selector(displayName)]) {
                        id name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
                        if (name) payload[@"clipName"] = [name description];
                    }
                } @catch (NSException *e) {}
                payload[@"selectedClass"] = NSStringFromClass([clip class]);

                if (channelsCleared == 0) {
                    payload[@"note"] = @"No keyframed channels found on the selected clip";
                }
                SpliceKit_log(@"[Keyframes] removeAllKeyframesFromClip class=%@ channels=%lu keyframes=%lu",
                              NSStringFromClass([clip class]),
                              (unsigned long)channelsCleared,
                              (unsigned long)keyframesRemoved);
                clearResult = payload;
            } @catch (NSException *e) {
                clearResult = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        return clearResult ?: @{@"error": @"Failed to remove keyframes from clip"};
    }

    // === Toggle Mute Audio ===
    // Mutes or unmutes audio on selected clips (or clip at playhead if nothing selected).
    // Works like "Disable Clip" (V) but for the audio portion only.
    // Uses FFAnchoredTimelineModule's native doMute: which toggles audioPlayEnable.
    if ([action isEqualToString:@"toggleMuteAudio"]) {
        __block NSDictionary *muteResult = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id timelineModule = SpliceKit_getActiveTimelineModule();
                if (!timelineModule) {
                    muteResult = @{@"error": @"No active timeline module"};
                    return;
                }

                // Check for selected items
                SEL selectedSel = NSSelectorFromString(@"selectedItems");
                id selectedItems = nil;
                if ([timelineModule respondsToSelector:selectedSel]) {
                    selectedItems = ((id (*)(id, SEL))objc_msgSend)(timelineModule, selectedSel);
                }

                // If nothing selected, select clip at playhead first
                BOOL autoSelected = NO;
                if (!selectedItems || [selectedItems count] == 0) {
                    SEL selectAtPlayhead = NSSelectorFromString(@"selectClipAtPlayhead:");
                    if ([timelineModule respondsToSelector:selectAtPlayhead]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, selectAtPlayhead, nil);
                        autoSelected = YES;
                    } else {
                        [[NSApplication sharedApplication] sendAction:selectAtPlayhead to:nil from:nil];
                        autoSelected = YES;
                    }
                    // Re-read selection
                    if ([timelineModule respondsToSelector:selectedSel]) {
                        selectedItems = ((id (*)(id, SEL))objc_msgSend)(timelineModule, selectedSel);
                    }
                }

                if (!selectedItems || [selectedItems count] == 0) {
                    muteResult = @{@"error": @"No clip selected and none found at playhead"};
                    return;
                }

                // Use FCP's built-in adjustVolumeByAmount:isRelative:actionName: on the
                // timeline module. Mute sets -96 dB (silence), unmute restores to 0 dB.
                // This handles all clip types, undo, and connected storylines natively.
                //
                // Detect muted state by reading the audio volume channel from the
                // selected clip's effect stack.
                SEL adjustVolSel = NSSelectorFromString(@"adjustVolumeByAmount:isRelative:actionName:");
                if (![timelineModule respondsToSelector:adjustVolSel]) {
                    muteResult = @{@"error": @"Timeline module does not support volume adjustment"};
                    return;
                }

                // Detect muted state via newVolume.amount on the first selected clip.
                // FFAnchoredObject.newVolume returns an IXVolume; its amount is e.g. "0dB" or "-96dB".
                BOOL isMuted = NO;
                SEL newVolSel = NSSelectorFromString(@"newVolume");
                for (id item in selectedItems) {
                    if (![item respondsToSelector:newVolSel]) continue;
                    id vol = ((id (*)(id, SEL))objc_msgSend)(item, newVolSel);
                    if (!vol) continue;
                    id amountStr = ((id (*)(id, SEL))objc_msgSend)(vol, @selector(amount));
                    if (amountStr && [amountStr isKindOfClass:[NSString class]]) {
                        if ([amountStr hasPrefix:@"-96"]) isMuted = YES;
                    }
                    break;
                }

                BOOL shouldMute = !isMuted;
                NSString *actionName = shouldMute ? @"Mute Audio" : @"Unmute Audio";

                if (shouldMute) {
                    // Mute: set volume to -96 dB (silence)
                    ((void (*)(id, SEL, double, BOOL, id))objc_msgSend)(
                        timelineModule, adjustVolSel, -96.0, NO, actionName);
                } else {
                    // Unmute: undo the mute (restore previous volume via undo manager)
                    id um = SpliceKit_getUndoManager();
                    if (um && ((BOOL (*)(id, SEL))objc_msgSend)(um, @selector(canUndo))) {
                        NSString *undoName = ((id (*)(id, SEL))objc_msgSend)(um, @selector(undoActionName));
                        if ([undoName containsString:@"Mute"] || [undoName containsString:@"Volume"]) {
                            ((void (*)(id, SEL))objc_msgSend)(um, @selector(undo));
                        } else {
                            // No mute action to undo — set to 0 dB as fallback
                            ((void (*)(id, SEL, double, BOOL, id))objc_msgSend)(
                                timelineModule, adjustVolSel, 0.0, NO, actionName);
                        }
                    } else {
                        // No undo available — set to 0 dB as fallback
                        ((void (*)(id, SEL, double, BOOL, id))objc_msgSend)(
                            timelineModule, adjustVolSel, 0.0, NO, actionName);
                    }
                }

                NSUInteger count = [selectedItems count];
                SpliceKit_log(@"[Audio] %@ audio on %lu clip(s)%s",
                              actionName,
                              (unsigned long)count,
                              autoSelected ? " (auto-selected at playhead)" : "");
                muteResult = @{
                    @"action": @"toggleMuteAudio",
                    @"status": @"ok",
                    @"audioMuted": @(shouldMute),
                    @"clipCount": @(count),
                    @"autoSelected": @(autoSelected)
                };
            } @catch (NSException *e) {
                muteResult = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        return muteResult ?: @{@"error": @"Failed to toggle audio mute"};
    }

    NSString *selector = actionMap[action] ?: SpliceKit_colorCorrectionSelectorName(action);
    if (!selector) {
        // Allow passing raw selector names too
        selector = action;
        if (![selector hasSuffix:@":"]) {
            selector = [selector stringByAppendingString:@":"];
        }
    }

    // Paste gets special treatment: FCP's own paste: only knows about its native
    // pasteboard format (FFPasteboardItem). If someone put FCPXML on the clipboard
    // instead, we need to route it through our XML import path or it'll be silently ignored.
    if ([action isEqualToString:@"paste"]) {
        __block BOOL hasXML = NO;
        SpliceKit_executeOnMainThread(^{
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            SEL containsXMLSel = NSSelectorFromString(@"containsXML");
            if ([pb respondsToSelector:containsXMLSel]) {
                hasXML = ((BOOL (*)(id, SEL))objc_msgSend)(pb, containsXMLSel);
            }
            // Also check if it's NOT native (native takes priority)
            if (hasXML) {
                NSString *nativeType = @"com.apple.flexo.proFFPasteboardUTI";
                if ([[pb types] containsObject:nativeType]) {
                    hasXML = NO; // Native data present, use normal paste path
                }
            }
        });
        if (hasXML) {
            return SpliceKit_handlePasteboardImportXML(@{});
        }
    }

    // First try on the timeline module directly (fastest, most specific)
    NSDictionary *result = SpliceKit_sendTimelineAction(selector);
    if (result && !result[@"error"] && [action isEqualToString:@"addTodoMarker"]) {
        return @{@"action": action, @"status": @"ok"};
    }

    // If timeline module doesn't respond, fall back to responder chain
    if (result[@"error"]) {
        NSString *errMsg = result[@"error"];
        if ([errMsg containsString:@"does not respond"] || [errMsg containsString:@"No active"]) {
            return SpliceKit_sendAppAction(selector);
        }
    }

    return result;
}
