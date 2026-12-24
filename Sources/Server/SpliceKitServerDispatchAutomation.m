//
//  SpliceKitServerDispatchAutomation.m
//  Routes project, capture, export, automation, debug, and Lua RPCs.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitServerRequestInternal.h"

static BOOL SpliceKit_dispatchShare(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // share.* namespace
    if ([method isEqualToString:@"share.export"]) {
        *result = SpliceKit_handleShareExport(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchProject(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // project.* namespace
    if ([method isEqualToString:@"project.create"]) {
        *result = SpliceKit_handleProjectCreate(params);
    } else if ([method isEqualToString:@"project.createEvent"]) {
        *result = SpliceKit_handleEventCreate(params);
    } else if ([method isEqualToString:@"project.createLibrary"]) {
        *result = SpliceKit_handleLibraryCreate(params);
    } else if ([method isEqualToString:@"project.open"]) {
        *result = SpliceKit_handleProjectOpen(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchURLImport(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // urlImport.* namespace
    if ([method isEqualToString:@"urlImport.start"]) {
        *result = SpliceKitURLImport_start(params);
    } else if ([method isEqualToString:@"urlImport.import"]) {
        *result = SpliceKitURLImport_importSync(params);
    } else if ([method isEqualToString:@"urlImport.status"]) {
        *result = SpliceKitURLImport_status(params);
    } else if ([method isEqualToString:@"urlImport.cancel"]) {
        *result = SpliceKitURLImport_cancel(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchTimelineLane(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // timeline lane selection
    if ([method isEqualToString:@"timeline.selectClipInLane"]) {
        *result = SpliceKit_handleSelectClipAtPlayheadLane(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchViewerCapture(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // viewer capture
    if ([method isEqualToString:@"viewer.capture"]) {
        *result = SpliceKit_handleCaptureViewer(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchTimelineCapture(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // timeline capture
    if ([method isEqualToString:@"timeline.capture"]) {
        *result = SpliceKit_handleCaptureTimeline(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchInspectorCapture(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // inspector capture
    if ([method isEqualToString:@"inspector.capture"]) {
        *result = SpliceKit_handleCaptureInspector(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchFCPXMLExport(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // fcpxml export (programmatic, no dialog)
    if ([method isEqualToString:@"fcpxml.export"]) {
        *result = SpliceKit_handleFCPXMLExport(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchTool(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // tool.* namespace
    if ([method isEqualToString:@"tool.select"]) {
        *result = SpliceKit_handleToolSelect(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchDialog(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // dialog.* namespace
    if ([method isEqualToString:@"dialog.detect"]) {
        *result = SpliceKit_handleDialogDetect(params);
    } else if ([method isEqualToString:@"dialog.click"]) {
        *result = SpliceKit_handleDialogClick(params);
    } else if ([method isEqualToString:@"dialog.fill"]) {
        *result = SpliceKit_handleDialogFill(params);
    } else if ([method isEqualToString:@"dialog.checkbox"]) {
        *result = SpliceKit_handleDialogCheckbox(params);
    } else if ([method isEqualToString:@"dialog.popup"]) {
        *result = SpliceKit_handleDialogPopup(params);
    } else if ([method isEqualToString:@"dialog.dismiss"]) {
        *result = SpliceKit_handleDialogDismiss(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchViewerZoom(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // viewer.* namespace
    if ([method isEqualToString:@"viewer.getZoom"]) {
        *result = SpliceKit_handleViewerGetZoom(params);
    } else if ([method isEqualToString:@"viewer.setZoom"]) {
        *result = SpliceKit_handleViewerSetZoom(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchBackgroundRender(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // backgroundRender.* namespace
    if ([method isEqualToString:@"backgroundRender.status"]) {
        *result = SpliceKit_handleBackgroundRenderStatus(params);
    } else if ([method isEqualToString:@"backgroundRender.control"]) {
        *result = SpliceKit_handleBackgroundRenderControl(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchOptions(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // options.* namespace
    if ([method isEqualToString:@"options.get"]) {
        *result = SpliceKit_handleOptionsGet(params);
    } else if ([method isEqualToString:@"options.set"]) {
        *result = SpliceKit_handleOptionsSet(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchBeats(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // beats.* namespace
    if ([method isEqualToString:@"beats.detect"]) {
        *result = SpliceKit_handleBeatsDetect(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchFlexMusic(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // flexmusic.* namespace
    if ([method isEqualToString:@"flexmusic.listSongs"]) {
        *result = SpliceKit_handleFlexMusicListSongs(params);
    } else if ([method isEqualToString:@"flexmusic.getSong"]) {
        *result = SpliceKit_handleFlexMusicGetSong(params);
    } else if ([method isEqualToString:@"flexmusic.getTiming"]) {
        *result = SpliceKit_handleFlexMusicGetTiming(params);
    } else if ([method isEqualToString:@"flexmusic.renderToFile"]) {
        *result = SpliceKit_handleFlexMusicRender(params);
    } else if ([method isEqualToString:@"flexmusic.addToTimeline"]) {
        *result = SpliceKit_handleFlexMusicAddToTimeline(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchMontage(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // montage.* namespace
    if ([method isEqualToString:@"montage.analyzeClips"]) {
        *result = SpliceKit_handleMontageAnalyze(params);
    } else if ([method isEqualToString:@"montage.planEdit"]) {
        *result = SpliceKit_handleMontagePlan(params);
    } else if ([method isEqualToString:@"montage.assemble"]) {
        *result = SpliceKit_handleMontageAssemble(params);
    } else if ([method isEqualToString:@"montage.auto"]) {
        *result = SpliceKit_handleMontageAuto(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchSections(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // sections.* namespace (custom timeline bar)
    if ([method isEqualToString:@"sections.show"]) {
        *result = SpliceKit_handleSectionsShow(params);
    } else if ([method isEqualToString:@"sections.hide"]) {
        *result = SpliceKit_handleSectionsHide(params);
    } else if ([method isEqualToString:@"sections.add"]) {
        *result = SpliceKit_handleSectionsAdd(params);
    } else if ([method isEqualToString:@"sections.remove"]) {
        *result = SpliceKit_handleSectionsRemove(params);
    } else if ([method isEqualToString:@"sections.setColor"]) {
        *result = SpliceKit_handleSectionsSetColor(params);
    } else if ([method isEqualToString:@"sections.get"]) {
        *result = SpliceKit_handleSectionsGet(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchStructure(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // structure.* namespace
    if ([method isEqualToString:@"structure.generateBlocks"]) {
        *result = SpliceKit_handleStructureGenerateBlocks(params);
    } else if ([method isEqualToString:@"structure.generateCaptions"]) {
        *result = SpliceKit_handleStructureGenerateCaptions(params);
    } else if ([method isEqualToString:@"structure.remove"]) {
        *result = SpliceKit_handleStructureRemove(params);
    } else if ([method isEqualToString:@"structure.toggle"]) {
        *result = SpliceKit_handleStructureToggle(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchDebug(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // debug.* namespace
    if ([method isEqualToString:@"debug.getConfig"]) {
        *result = SpliceKit_handleDebugGetConfig(params);
    } else if ([method isEqualToString:@"debug.setConfig"]) {
        *result = SpliceKit_changeDebugDefaults(SpliceKit_handleDebugSetConfig, params);
    } else if ([method isEqualToString:@"debug.resetConfig"]) {
        *result = SpliceKit_changeDebugDefaults(SpliceKit_handleDebugResetConfig, params);
    } else if ([method isEqualToString:@"debug.enablePreset"]) {
        *result = SpliceKit_changeDebugDefaults(SpliceKit_handleDebugEnablePreset, params);
    } else if ([method isEqualToString:@"debug.startFramerateMonitor"]) {
        *result = SpliceKit_handleDebugStartFramerateMonitor(params);
    } else if ([method isEqualToString:@"debug.stopFramerateMonitor"]) {
        *result = SpliceKit_handleDebugStopFramerateMonitor(params);
    } else if ([method isEqualToString:@"debug.dumpRuntimeMetadata"]) {
        *result = SpliceKit_handleDumpRuntimeMetadata(params);
    } else if ([method isEqualToString:@"debug.listLoadedImages"]) {
        *result = SpliceKit_handleListLoadedImages(params);
    } else if ([method isEqualToString:@"debug.getImageSections"]) {
        *result = SpliceKit_handleGetImageSections(params);
    } else if ([method isEqualToString:@"debug.getImageSymbols"]) {
        *result = SpliceKit_handleGetImageSymbols(params);
    } else if ([method isEqualToString:@"debug.getNotificationNames"]) {
        *result = SpliceKit_handleGetNotificationNames(params);
    }
    // debug tools: tracing, watching, crash handling, threads, eval, plugins, notifications
    else if ([method isEqualToString:@"debug.traceMethod"]) {
        *result = SpliceKit_handleDebugTraceMethod(params);
    } else if ([method isEqualToString:@"debug.watch"]) {
        *result = SpliceKit_handleDebugWatch(params);
    } else if ([method isEqualToString:@"debug.crashHandler"]) {
        *result = SpliceKit_handleDebugCrashHandler(params);
    } else if ([method isEqualToString:@"debug.threads"]) {
        *result = SpliceKit_handleDebugThreads(params);
    } else if ([method isEqualToString:@"debug.eval"]) {
        *result = SpliceKit_handleDebugEval(params);
    } else if ([method isEqualToString:@"debug.loadPlugin"]) {
        *result = SpliceKit_handleDebugLoadPlugin(params);
    } else if ([method isEqualToString:@"debug.observeNotification"]) {
        *result = SpliceKit_handleDebugObserveNotification(params);
    } else if ([method isEqualToString:@"debug.showSettingsPanel"]) {
        *result = SpliceKit_handleDebugShowSettingsPanel(params);
    } else if ([method isEqualToString:@"debug.installMenuBar"]) {
        *result = SpliceKit_handleDebugInstallMenuBar(params);
    } else if ([method isEqualToString:@"debug.breakpoint"]) {
        *result = SpliceKit_handleDebugBreakpoint(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchLua(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // lua.* namespace — embedded Lua scripting engine
    if ([method isEqualToString:@"lua.execute"]) {
        *result = SpliceKit_handleLuaExecute(params);
    } else if ([method isEqualToString:@"lua.executeFile"]) {
        *result = SpliceKit_handleLuaExecuteFile(params);
    } else if ([method isEqualToString:@"lua.reset"]) {
        *result = SpliceKit_handleLuaReset(params);
    } else if ([method isEqualToString:@"lua.getState"]) {
        *result = SpliceKit_handleLuaGetState(params);
    } else if ([method isEqualToString:@"lua.watch"]) {
        *result = SpliceKit_handleLuaWatch(params);
    } else {
        return NO;
    }
    return YES;
}

BOOL SpliceKit_dispatchAutomationMethods(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    return SpliceKit_dispatchShare(method, params, result) ||
           SpliceKit_dispatchProject(method, params, result) ||
           SpliceKit_dispatchURLImport(method, params, result) ||
           SpliceKit_dispatchTimelineLane(method, params, result) ||
           SpliceKit_dispatchViewerCapture(method, params, result) ||
           SpliceKit_dispatchTimelineCapture(method, params, result) ||
           SpliceKit_dispatchInspectorCapture(method, params, result) ||
           SpliceKit_dispatchFCPXMLExport(method, params, result) ||
           SpliceKit_dispatchTool(method, params, result) ||
           SpliceKit_dispatchDialog(method, params, result) ||
           SpliceKit_dispatchViewerZoom(method, params, result) ||
           SpliceKit_dispatchBackgroundRender(method, params, result) ||
           SpliceKit_dispatchOptions(method, params, result) ||
           SpliceKit_dispatchBeats(method, params, result) ||
           SpliceKit_dispatchFlexMusic(method, params, result) ||
           SpliceKit_dispatchMontage(method, params, result) ||
           SpliceKit_dispatchSections(method, params, result) ||
           SpliceKit_dispatchStructure(method, params, result) ||
           SpliceKit_dispatchDebug(method, params, result) ||
           SpliceKit_dispatchLua(method, params, result);
}
