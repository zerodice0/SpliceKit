//
//  SpliceKitServerDispatchEditing.m
//  Routes runtime, timeline, playback, captions, effects, and command RPCs.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitServerRequestInternal.h"

static BOOL SpliceKit_dispatchSystem(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // system.* namespace
    if ([method isEqualToString:@"system.version"]) {
        *result = SpliceKit_handleSystemVersion(params);
    } else if ([method isEqualToString:@"system.getClasses"]) {
        *result = SpliceKit_handleSystemGetClasses(params);
    } else if ([method isEqualToString:@"system.getMethods"]) {
        *result = SpliceKit_handleSystemGetMethods(params);
    } else if ([method isEqualToString:@"system.callMethod"]) {
        *result = SpliceKit_handleSystemCallMethod(params);
    } else if ([method isEqualToString:@"system.swizzle"]) {
        *result = SpliceKit_handleSystemSwizzle(params);
    } else if ([method isEqualToString:@"system.getProperties"]) {
        *result = SpliceKit_handleSystemGetProperties(params);
    } else if ([method isEqualToString:@"system.getProtocols"]) {
        *result = SpliceKit_handleSystemGetProtocols(params);
    } else if ([method isEqualToString:@"system.getSuperchain"]) {
        *result = SpliceKit_handleSystemGetSuperchain(params);
    } else if ([method isEqualToString:@"system.getIvars"]) {
        *result = SpliceKit_handleSystemGetIvars(params);
    } else if ([method isEqualToString:@"system.callMethodWithArgs"]) {
        *result = SpliceKit_handleCallMethodWithArgs(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchObject(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // object.* namespace
    if ([method isEqualToString:@"object.get"]) {
        *result = SpliceKit_handleObjectGet(params);
    } else if ([method isEqualToString:@"object.release"]) {
        *result = SpliceKit_handleObjectRelease(params);
    } else if ([method isEqualToString:@"object.list"]) {
        *result = SpliceKit_handleObjectList(params);
    } else if ([method isEqualToString:@"object.getProperty"]) {
        *result = SpliceKit_handleGetProperty(params);
    } else if ([method isEqualToString:@"object.setProperty"]) {
        *result = SpliceKit_handleSetProperty(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchTimeline(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // timeline.* namespace
    if ([method isEqualToString:@"timeline.action"]) {
        *result = SpliceKit_handleTimelineAction(params);
    } else if ([method isEqualToString:@"timeline.directAction"]) {
        *result = SpliceKit_handleDirectTimelineAction(params);
    } else if ([method isEqualToString:@"timeline.getState"]) {
        *result = SpliceKit_handleTimelineGetState(params);
    } else if ([method isEqualToString:@"timeline.getDetailedState"]) {
        *result = SpliceKit_handleTimelineGetDetailedState(params);
    } else if ([method isEqualToString:@"timeline.setRange"]) {
        *result = SpliceKit_handleSetRange(params);
    } else if ([method isEqualToString:@"timeline.addMarkers"]) {
        *result = SpliceKit_handleBatchAddMarkers(params);
    } else if ([method isEqualToString:@"timeline.batchClipEdit"]) {
        *result = SpliceKit_handleBatchClipEdit(params);
    } else if ([method isEqualToString:@"timeline.bladeAtTimes"]) {
        *result = SpliceKit_handleBladeAtTimes(params);
    } else if ([method isEqualToString:@"timeline.trimClipsToBeats"]) {
        *result = SpliceKit_handleTrimClipsToBeats(params);
    } else if ([method isEqualToString:@"timeline.assembleRandomClipsToBeats"]) {
        *result = SpliceKit_handleAssembleRandomClipsToBeats(params);
    } else if ([method isEqualToString:@"timeline.batchActions"]) {
        *result = SpliceKit_handleBatchActions(params);
    } else if ([method isEqualToString:@"timeline.batchExport"]) {
        *result = SpliceKit_handleBatchExport(params);
    } else if ([method isEqualToString:@"timeline.beginEdit"] || [method isEqualToString:@"timeline.endEdit"]) {
        *result = SpliceKit_handleTimelineOpenEdit(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchSpine(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // spine.* namespace
    if ([method isEqualToString:@"spine.getItems"]) {
        *result = SpliceKit_handleSpineGetItems(params);
    } else if ([method isEqualToString:@"spine.reorder"]) {
        *result = SpliceKit_handleSpineReorder(params);
    } else if ([method isEqualToString:@"spine.removeItemAtIndex"]) {
        *result = SpliceKit_handleSpineRemoveItem(params);
    } else if ([method isEqualToString:@"spine.insertItem"]) {
        *result = SpliceKit_handleSpineInsertItem(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchPlayback(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // playback.* namespace
    if ([method isEqualToString:@"playback.action"]) {
        *result = SpliceKit_handlePlayback(params);
    } else if ([method isEqualToString:@"playback.seekToTime"]) {
        *result = SpliceKit_handlePlaybackSeek(params);
    } else if ([method isEqualToString:@"playback.getPosition"]) {
        *result = SpliceKit_handlePlaybackGetPosition(params);
    } else if ([method isEqualToString:@"playback.setRate"]) {
        *result = SpliceKit_handlePlaybackSetRate(params);
    } else if ([method isEqualToString:@"playback.shuttle"]) {
        *result = SpliceKit_handlePlaybackShuttle(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchFCPXMLImport(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // fcpxml.* namespace
    if ([method isEqualToString:@"fcpxml.import"]) {
        *result = SpliceKit_handleFCPXMLImport(params);
    } else if ([method isEqualToString:@"fcpxml.pasteImport"]) {
        *result = SpliceKit_handlePasteboardImportXML(params);
    } else if ([method isEqualToString:@"otio.toFCPXML"]) {
        *result = SpliceKit_handleOTIOToFCPXML(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchEffectQueries(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // effects.* namespace
    if ([method isEqualToString:@"effects.list"]) {
        *result = SpliceKit_handleEffectList(params);
    } else if ([method isEqualToString:@"effects.getClipEffects"]) {
        *result = SpliceKit_handleGetClipEffects(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchTranscript(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // transcript.* namespace
    if ([method isEqualToString:@"transcript.open"]) {
        *result = SpliceKit_handleTranscriptOpen(params);
    } else if ([method isEqualToString:@"transcript.close"]) {
        *result = SpliceKit_handleTranscriptClose(params);
    } else if ([method isEqualToString:@"transcript.getState"]) {
        *result = SpliceKit_handleTranscriptGetState(params);
    } else if ([method isEqualToString:@"transcript.deleteWords"]) {
        *result = SpliceKit_handleTranscriptDeleteWords(params);
    } else if ([method isEqualToString:@"transcript.moveWords"]) {
        *result = SpliceKit_handleTranscriptMoveWords(params);
    } else if ([method isEqualToString:@"transcript.search"]) {
        *result = SpliceKit_handleTranscriptSearch(params);
    } else if ([method isEqualToString:@"transcript.deleteSilences"]) {
        *result = SpliceKit_handleTranscriptDeleteSilences(params);
    } else if ([method isEqualToString:@"transcript.clear"]) {
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitTranscriptPanel sharedPanel] clearTranscript];
        });
        *result = @{@"status": @"ok", @"message": @"Transcript cleared from memory and disk cache."};
    } else if ([method isEqualToString:@"transcript.setSilenceThreshold"]) {
        *result = SpliceKit_handleTranscriptSetSilenceThreshold(params);
    } else if ([method isEqualToString:@"transcript.setSpeaker"]) {
        *result = SpliceKit_handleTranscriptSetSpeaker(params);
    } else if ([method isEqualToString:@"transcript.setEngine"]) {
        *result = SpliceKit_handleTranscriptSetEngine(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchCaptions(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // captions.* namespace
    if ([method isEqualToString:@"captions.open"]) {
        *result = SpliceKit_handleCaptionsOpen(params);
    } else if ([method isEqualToString:@"captions.close"]) {
        *result = SpliceKit_handleCaptionsClose(params);
    } else if ([method isEqualToString:@"captions.getState"]) {
        *result = SpliceKit_handleCaptionsGetState(params);
    } else if ([method isEqualToString:@"captions.getStyles"]) {
        *result = SpliceKit_handleCaptionsGetStyles(params);
    } else if ([method isEqualToString:@"captions.setStyle"]) {
        *result = SpliceKit_handleCaptionsSetStyle(params);
    } else if ([method isEqualToString:@"captions.setGrouping"]) {
        *result = SpliceKit_handleCaptionsSetGrouping(params);
    } else if ([method isEqualToString:@"captions.generate"]) {
        *result = SpliceKit_handleCaptionsGenerate(params);
    } else if ([method isEqualToString:@"captions.exportSRT"]) {
        *result = SpliceKit_handleCaptionsExportSRT(params);
    } else if ([method isEqualToString:@"captions.exportTXT"]) {
        *result = SpliceKit_handleCaptionsExportTXT(params);
    } else if ([method isEqualToString:@"captions.setWords"]) {
        *result = SpliceKit_handleCaptionsSetWords(params);
    } else if ([method isEqualToString:@"captions.setXML"]) {
        *result = SpliceKit_handleCaptionsSetXML(params);
    } else if ([method isEqualToString:@"captions.verify"]) {
        *result = SpliceKit_handleCaptionsVerify(params);
    } else if ([method isEqualToString:@"captions.cleanup"]) {
        *result = SpliceKit_handleCaptionsCleanup(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchNativeCaptions(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // native captions (FFAnchoredCaption objects in caption lane)
    if ([method isEqualToString:@"nativeCaptions.generate"]) {
        *result = SpliceKit_handleNativeCaptionsGenerate(params);
    } else if ([method isEqualToString:@"nativeCaptions.verify"]) {
        *result = SpliceKit_handleNativeCaptionsVerify(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchScene(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // scene detection
    if ([method isEqualToString:@"scene.detect"]) {
        *result = SpliceKit_handleDetectSceneChanges(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchEffectEdits(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // effects browse/apply
    if ([method isEqualToString:@"effects.listAvailable"]) {
        *result = SpliceKit_handleEffectsListAvailable(params);
    } else if ([method isEqualToString:@"effects.apply"]) {
        *result = SpliceKit_handleEffectsApply(params);
    } else if ([method isEqualToString:@"titles.insert"]) {
        *result = SpliceKit_handleTitleInsert(params);
    } else if ([method isEqualToString:@"stabilize.subject"]) {
        *result = SpliceKit_handleSubjectStabilize(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchTransitions(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // transitions.* namespace
    if ([method isEqualToString:@"transitions.list"]) {
        *result = SpliceKit_handleTransitionsList(params);
    } else if ([method isEqualToString:@"transitions.apply"]) {
        *result = SpliceKit_handleTransitionsApply(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchCommand(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // command.* namespace (command palette)
    if ([method isEqualToString:@"command.show"]) {
        *result = SpliceKit_handleCommandShow(params);
    } else if ([method isEqualToString:@"command.hide"]) {
        *result = SpliceKit_handleCommandHide(params);
    } else if ([method isEqualToString:@"command.search"]) {
        *result = SpliceKit_handleCommandSearch(params);
    } else if ([method isEqualToString:@"command.execute"]) {
        *result = SpliceKit_handleCommandExecute(params);
    } else if ([method isEqualToString:@"command.ai"]) {
        *result = SpliceKit_handleCommandAI(params);
    } else if ([method isEqualToString:@"command.aiGemma"]) {
        *result = SpliceKit_handleCommandAIGemma(params);
    } else if ([method isEqualToString:@"command.aiAppleAgentic"]) {
        *result = SpliceKit_handleCommandAIAppleAgentic(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchParameters(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // every command, plugin parameter, and interface control
    if ([method isEqualToString:@"timeline.listItems"]) {
        *result = SpliceKit_handleTimelineListItems(params);
    } else if ([method isEqualToString:@"timeline.selectItems"]) {
        *result = SpliceKit_handleTimelineSelectItems(params);
    } else if ([method isEqualToString:@"commands.list"]) {
        *result = SpliceKit_handleCommandsList(params);
    } else if ([method isEqualToString:@"commands.run"]) {
        *result = SpliceKit_handleCommandsRun(params);
    } else if ([method isEqualToString:@"effects.inspect"]) {
        *result = SpliceKit_handleEffectsInspect(params);
    } else if ([method isEqualToString:@"effects.schema"]) {
        *result = SpliceKit_handleEffectsSchema(params);
    } else if ([method isEqualToString:@"effects.change"]) {
        *result = SpliceKit_handleEffectsChange(params);
    } else if ([method isEqualToString:@"effects.presets"]) {
        *result = SpliceKit_handleEffectsPresets(params);
    } else if ([method isEqualToString:@"params.get"]) {
        *result = SpliceKit_handleParamsGet(params);
    } else if ([method isEqualToString:@"params.set"]) {
        *result = SpliceKit_handleParamsSet(params);
    } else if ([method isEqualToString:@"params.keyframes"]) {
        *result = SpliceKit_handleParamsKeyframes(params);
    } else if ([method isEqualToString:@"params.reset"]) {
        *result = SpliceKit_handleParamsReset(params);
    } else if ([method isEqualToString:@"params.press"]) {
        *result = SpliceKit_handleParamsPress(params);
    } else if ([method isEqualToString:@"ui.list"]) {
        *result = SpliceKit_handleUIList(params);
    } else if ([method isEqualToString:@"ui.act"]) {
        *result = SpliceKit_handleUIAct(params);
    } else {
        return NO;
    }
    return YES;
}

BOOL SpliceKit_dispatchEditingMethods(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    return SpliceKit_dispatchSystem(method, params, result) ||
           SpliceKit_dispatchObject(method, params, result) ||
           SpliceKit_dispatchTimeline(method, params, result) ||
           SpliceKit_dispatchSpine(method, params, result) ||
           SpliceKit_dispatchPlayback(method, params, result) ||
           SpliceKit_dispatchFCPXMLImport(method, params, result) ||
           SpliceKit_dispatchEffectQueries(method, params, result) ||
           SpliceKit_dispatchTranscript(method, params, result) ||
           SpliceKit_dispatchCaptions(method, params, result) ||
           SpliceKit_dispatchNativeCaptions(method, params, result) ||
           SpliceKit_dispatchScene(method, params, result) ||
           SpliceKit_dispatchEffectEdits(method, params, result) ||
           SpliceKit_dispatchTransitions(method, params, result) ||
           SpliceKit_dispatchParameters(method, params, result) ||
           SpliceKit_dispatchCommand(method, params, result);
}
