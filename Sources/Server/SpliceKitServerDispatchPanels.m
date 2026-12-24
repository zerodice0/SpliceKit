//
//  SpliceKitServerDispatchPanels.m
//  Routes preview, browser, media, menu, inspector, workspace, role, and audio mixer RPCs.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitServerRequestInternal.h"

NSDictionary *SpliceKit_handleBRAWProbe(NSDictionary *params);
NSDictionary *SpliceKit_handleBRAWProviderProbe(NSDictionary *params);
NSDictionary *SpliceKit_handleBRAWAVProbe(NSDictionary *params);

static BOOL SpliceKit_dispatchLiveCam(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // liveCam.* namespace
    if ([method isEqualToString:@"liveCam.show"]) {
        *result = SpliceKit_handleLiveCamShow(params);
    } else if ([method isEqualToString:@"liveCam.hide"]) {
        *result = SpliceKit_handleLiveCamHide(params);
    } else if ([method isEqualToString:@"liveCam.status"]) {
        *result = SpliceKit_handleLiveCamStatus(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchImmersivePreview(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // immersivePreview.* namespace
    if ([method isEqualToString:@"immersivePreview.show"]) {
        *result = SpliceKit_handleImmersivePreviewShow(params);
    } else if ([method isEqualToString:@"immersivePreview.hide"]) {
        *result = SpliceKit_handleImmersivePreviewHide(params);
    } else if ([method isEqualToString:@"immersivePreview.status"]) {
        *result = SpliceKit_handleImmersivePreviewStatus(params);
    } else if ([method isEqualToString:@"immersivePreview.resolveSelectedPath"]) {
        *result = SpliceKit_handleImmersivePreviewResolveSelectedPath(params);
    } else if ([method isEqualToString:@"immersivePreview.loadSelected"]) {
        *result = SpliceKit_handleImmersivePreviewLoadSelected(params);
    } else if ([method isEqualToString:@"immersivePreview.loadPath"]) {
        *result = SpliceKit_handleImmersivePreviewLoadPath(params);
    } else if ([method isEqualToString:@"immersivePreview.setFrame"]) {
        *result = SpliceKit_handleImmersivePreviewSetFrame(params);
    } else if ([method isEqualToString:@"immersivePreview.setEyeMode"]) {
        *result = SpliceKit_handleImmersivePreviewSetEyeMode(params);
    } else if ([method isEqualToString:@"immersivePreview.setViewMode"]) {
        *result = SpliceKit_handleImmersivePreviewSetViewMode(params);
    } else if ([method isEqualToString:@"immersivePreview.setViewport"]) {
        *result = SpliceKit_handleImmersivePreviewSetViewport(params);
    } else if ([method isEqualToString:@"immersivePreview.refresh"]) {
        *result = SpliceKit_handleImmersivePreviewRefresh(params);
    } else if ([method isEqualToString:@"immersivePreview.resetPerf"]) {
        *result = SpliceKit_handleImmersivePreviewResetPerf(params);
    } else if ([method isEqualToString:@"immersivePreview.sendCurrentFrame"]) {
        *result = SpliceKit_handleImmersivePreviewSendCurrentFrame(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchDualTimeline(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // dualTimeline.* namespace
    if ([method isEqualToString:@"dualTimeline.status"]) {
        *result = SpliceKit_handleDualTimelineStatus(params);
    } else if ([method isEqualToString:@"dualTimeline.open"]) {
        *result = SpliceKit_handleDualTimelineOpen(params);
    } else if ([method isEqualToString:@"dualTimeline.syncRoot"]) {
        *result = SpliceKit_handleDualTimelineSyncRoot(params);
    } else if ([method isEqualToString:@"dualTimeline.openSelectedInSecondary"]) {
        *result = SpliceKit_handleDualTimelineOpenSelectedInSecondary(params);
    } else if ([method isEqualToString:@"dualTimeline.focus"]) {
        *result = SpliceKit_handleDualTimelineFocus(params);
    } else if ([method isEqualToString:@"dualTimeline.close"]) {
        *result = SpliceKit_handleDualTimelineClose(params);
    } else if ([method isEqualToString:@"dualTimeline.togglePanel"]) {
        *result = SpliceKit_handleDualTimelineTogglePanel(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchBrowser(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // browser.* namespace
    if ([method isEqualToString:@"browser.listClips"]) {
        *result = SpliceKit_handleBrowserListClips(params);
    } else if ([method isEqualToString:@"browser.appendClip"]) {
        *result = SpliceKit_handleBrowserAppendClip(params);
    } else if ([method isEqualToString:@"browser.insertClip"]) {
        *result = SpliceKit_handleBrowserInsertClip(params);
    } else if ([method isEqualToString:@"browser.connectClip"]) {
        *result = SpliceKit_handleBrowserConnectClip(params);
    } else if ([method isEqualToString:@"media.importFile"]) {
        *result = SpliceKit_handleMediaImportFile(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchBRAW(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // braw.* namespace
    if ([method isEqualToString:@"braw.probe"]) {
        *result = SpliceKit_handleBRAWProbe(params);
    } else if ([method isEqualToString:@"braw.providerProbe"]) {
        *result = SpliceKit_handleBRAWProviderProbe(params);
    } else if ([method isEqualToString:@"braw.avProbe"]) {
        *result = SpliceKit_handleBRAWAVProbe(params);
    } else if ([method isEqualToString:@"braw.describeImmersive"]) {
        *result = SpliceKit_handleBRAWDescribeImmersive(params);
    } else if ([method isEqualToString:@"braw.readMotionSamples"]) {
        *result = SpliceKit_handleBRAWReadMotionSamples(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchMenu(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // menu.* namespace
    if ([method isEqualToString:@"menu.execute"]) {
        *result = SpliceKit_handleMenuExecute(params);
    } else if ([method isEqualToString:@"menu.list"]) {
        *result = SpliceKit_handleMenuList(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchInspector(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // inspector.* namespace
    if ([method isEqualToString:@"inspector.get"]) {
        *result = SpliceKit_handleInspectorGet(params);
    } else if ([method isEqualToString:@"inspector.set"]) {
        *result = SpliceKit_handleInspectorSet(params);
    } else if ([method isEqualToString:@"inspector.getTitle"]) {
        *result = SpliceKit_handleInspectorGetTitle(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchView(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // view.* namespace
    if ([method isEqualToString:@"view.toggle"]) {
        *result = SpliceKit_handleViewToggle(params);
    } else if ([method isEqualToString:@"view.workspace"]) {
        *result = SpliceKit_handleWorkspace(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchRoles(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // roles.* namespace
    if ([method isEqualToString:@"roles.assign"]) {
        *result = SpliceKit_handleRolesAssign(params);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchMixer(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // mixer.* namespace
    if ([method isEqualToString:@"mixer.getState"]) {
        *result = SpliceKit_handleMixerGetState(params);
    } else if ([method isEqualToString:@"mixer.setVolume"]) {
        *result = SpliceKit_handleMixerSetVolume(params);
    } else if ([method isEqualToString:@"mixer.setSolo"]) {
        *result = SpliceKit_handleMixerSetSolo(params);
    } else if ([method isEqualToString:@"mixer.setMute"]) {
        *result = SpliceKit_handleMixerSetMute(params);
    } else if ([method isEqualToString:@"mixer.applyBusEffect"]) {
        *result = SpliceKit_handleMixerApplyBusEffect(params);
    } else if ([method isEqualToString:@"mixer.openBusEffect"]) {
        *result = SpliceKit_handleMixerOpenBusEffect(params);
    } else if ([method isEqualToString:@"mixer.setBusEffectEnabled"]) {
        *result = SpliceKit_handleMixerSetBusEffectEnabled(params);
    } else if ([method isEqualToString:@"mixer.removeBusEffect"]) {
        *result = SpliceKit_handleMixerRemoveBusEffect(params);
    } else if ([method isEqualToString:@"mixer.setMasterVolume"]) {
        *result = SpliceKit_handleMixerSetMasterVolume(params);
    } else if ([method isEqualToString:@"mixer.volumeBegin"]) {
        *result = SpliceKit_handleMixerVolumeBegin(params);
    } else if ([method isEqualToString:@"mixer.volumeEnd"]) {
        *result = SpliceKit_handleMixerVolumeEnd(params);
    } else if ([method isEqualToString:@"mixer.setAllVolumes"]) {
        *result = SpliceKit_handleMixerSetAllVolumes(params);
    } else if ([method isEqualToString:@"mixer.open"]) {
        SpliceKit_executeOnMainThread(^{
            Class cls = objc_getClass("SpliceKitMixerPanel");
            if (cls) ((void (*)(id, SEL))objc_msgSend)(
                ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(sharedPanel)), @selector(showPanel));
        });
        *result = @{@"status": @"ok", @"message": @"Mixer panel opened"};
    } else if ([method isEqualToString:@"mixer.close"]) {
        SpliceKit_executeOnMainThread(^{
            Class cls = objc_getClass("SpliceKitMixerPanel");
            if (cls) ((void (*)(id, SEL))objc_msgSend)(
                ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(sharedPanel)), @selector(hidePanel));
        });
        *result = @{@"status": @"ok", @"message": @"Mixer panel closed"};
    } else if ([method isEqualToString:@"mixer.debug"]) {
        __block NSDictionary *debugResult = nil;
        SpliceKit_executeOnMainThread(^{
            Class cls = objc_getClass("SpliceKitMixerPanel");
            if (cls) {
                id panel = ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(sharedPanel));
                debugResult = ((NSDictionary * (*)(id, SEL))objc_msgSend)(panel, NSSelectorFromString(@"debugState"));
            }
        });
        *result = debugResult ?: @{@"error": @"Panel not found"};
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_dispatchAudioBusDiagnostics(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    // audioBusDiagnostics.* namespace
    if ([method hasPrefix:@"audioBusDiagnostics."]) {
        *result = SpliceKit_handleAudioBusDiagnostics(method, params);
    } else {
        return NO;
    }
    return YES;
}

BOOL SpliceKit_dispatchPanelsMethods(NSString *method, NSDictionary *params, NSDictionary *__strong *result) {
    return SpliceKit_dispatchLiveCam(method, params, result) ||
           SpliceKit_dispatchImmersivePreview(method, params, result) ||
           SpliceKit_dispatchDualTimeline(method, params, result) ||
           SpliceKit_dispatchBrowser(method, params, result) ||
           SpliceKit_dispatchBRAW(method, params, result) ||
           SpliceKit_dispatchMenu(method, params, result) ||
           SpliceKit_dispatchInspector(method, params, result) ||
           SpliceKit_dispatchView(method, params, result) ||
           SpliceKit_dispatchRoles(method, params, result) ||
           SpliceKit_dispatchMixer(method, params, result) ||
           SpliceKit_dispatchAudioBusDiagnostics(method, params, result);
}
