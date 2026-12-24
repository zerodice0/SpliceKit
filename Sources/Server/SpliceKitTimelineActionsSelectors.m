//
//  SpliceKitTimelineActionsSelectors.m
//  Maps timeline action names to editing selectors.
//

#import "SpliceKitTimelineActionsInternal.h"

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

NSDictionary *SpliceKit_timelineActionMap(void) {
    return @{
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
}
