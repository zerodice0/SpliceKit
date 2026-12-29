//
//  SpliceKitServerHandlers.h
//  Declares RPC handlers for SpliceKitServerInternal.h.
//

#ifndef SpliceKitServerHandlers_h
#define SpliceKitServerHandlers_h

NSDictionary *SpliceKit_handleTimelineGetDetailedState(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineGetItems(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineReorder(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineRemoveItem(NSDictionary *params);
NSDictionary *SpliceKit_handleSpineInsertItem(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineOpenEdit(NSDictionary *params);
NSDictionary *SpliceKit_handleFCPXMLImport(NSDictionary *params);
NSDictionary *SpliceKit_handlePasteboardImportXML(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params);
NSDictionary *SpliceKit_handleDirectTimelineAction(NSDictionary *params);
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
NSDictionary *SpliceKit_handleTransitionsList(NSDictionary *params);
NSDictionary *SpliceKit_handleTransitionsApply(NSDictionary *params);
NSDictionary *SpliceKit_handleMenuExecute(NSDictionary *params);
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
NSDictionary *SpliceKit_handleCallMethodWithArgs(NSDictionary *params);
NSDictionary *SpliceKit_handleObjectGet(NSDictionary *params);
NSDictionary *SpliceKit_handleObjectRelease(NSDictionary *params);
NSDictionary *SpliceKit_handleObjectList(NSDictionary *params);
NSDictionary *SpliceKit_handleGetProperty(NSDictionary *params);
NSDictionary *SpliceKit_handleSetProperty(NSDictionary *params);

// SpliceKitAppCommands.m
NSDictionary *SpliceKit_handleCommandsList(NSDictionary *params);
NSDictionary *SpliceKit_handleCommandsRun(NSDictionary *params);

// SpliceKitParameters.m
NSDictionary *SpliceKit_handleTimelineListItems(NSDictionary *params);
NSDictionary *SpliceKit_handleTimelineSelectItems(NSDictionary *params);
NSDictionary *SpliceKit_handleParamsGet(NSDictionary *params);
NSDictionary *SpliceKit_handleParamsSet(NSDictionary *params);
NSDictionary *SpliceKit_handleParamsKeyframes(NSDictionary *params);
NSDictionary *SpliceKit_handleParamsReset(NSDictionary *params);
NSDictionary *SpliceKit_handleParamsPress(NSDictionary *params);

// SpliceKitEffectControls.m
NSDictionary *SpliceKit_handleEffectsInspect(NSDictionary *params);
NSDictionary *SpliceKit_handleEffectsSchema(NSDictionary *params);
NSDictionary *SpliceKit_handleEffectsChange(NSDictionary *params);
NSDictionary *SpliceKit_handleEffectsPresets(NSDictionary *params);

// SpliceKitInterfaceControls.m
NSDictionary *SpliceKit_handleUIList(NSDictionary *params);
NSDictionary *SpliceKit_handleUIAct(NSDictionary *params);

// SpliceKitRuntimeExport.m
NSDictionary *SpliceKit_handleDumpRuntimeMetadata(NSDictionary *params);
NSDictionary *SpliceKit_handleListLoadedImages(NSDictionary *params);

// SpliceKitMachOExport.m
NSDictionary *SpliceKit_handleGetImageSections(NSDictionary *params);
NSDictionary *SpliceKit_handleGetImageSymbols(NSDictionary *params);
NSDictionary *SpliceKit_handleGetNotificationNames(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugGetConfig(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugSetConfig(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugResetConfig(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugStartFramerateMonitor(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugStopFramerateMonitor(NSDictionary *params);
NSDictionary *SpliceKit_handleDebugEnablePreset(NSDictionary *params);

// SpliceKitDebugRPC.m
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
NSDictionary *SpliceKit_handleTimelineGetState(NSDictionary *params);

// SpliceKitTimelineEdits.m
NSDictionary *SpliceKit_handleBatchAddMarkers(NSDictionary *params);
NSDictionary *SpliceKit_handleBladeAtTimes(NSDictionary *params);
NSDictionary *SpliceKit_handleBatchActions(NSDictionary *params);
NSDictionary *SpliceKit_handleBatchClipEdit(NSDictionary *params);

// SpliceKitBeatEdit.m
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

// SpliceKitInspector.m
NSDictionary *SpliceKit_handleInspectorGet(NSDictionary *params);
NSDictionary *SpliceKit_handleInspectorSet(NSDictionary *params);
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

// SpliceKitMediaBrowser.m
NSDictionary *SpliceKit_handleBrowserListClips(NSDictionary *params);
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

// SpliceKitBeatDetection.m
NSDictionary *SpliceKit_handleBeatsDetect(NSDictionary *params);

// SpliceKitAssembly.m
NSDictionary *SpliceKit_handleAssembleRandomClipsToBeats(NSDictionary *params);

// SpliceKitFlexMusic.m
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
