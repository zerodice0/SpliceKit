//
//  SpliceKitFreezeExtend.m
//  Installs and runs the freeze-frame transition and modal hooks.
//

#import "SpliceKitFreezeExtendInternal.h"

#pragma mark - Freeze Extend Transition Swizzle

// When FCP shows "not enough extra media" for a transition, this swizzle replaces
// the dialog with our own that includes a "Use Freeze Frames" button.
//
// We swizzle -[FFAnchoredSequence displayTransitionAvailableMediaAlertDialog:] directly
// rather than NSAlert's runModal, because FCP uses the deprecated NSAlert API with
// unpredictable return value mapping. By owning the dialog entirely, we control the
// output parameter (*a3): 1 = accept (create with overlap), 0 = cancel.
static IMP sOrigDefaultOverlapType = NULL;
BOOL sForceOverlap = NO; // When YES, defaultTransitionOverlapType returns 2
BOOL sFreezeExtendPendingAutoAccept = NO;
BOOL sFreezeExtendDidApply = NO;
static BOOL sFreezeExtendInTransitionAlert = NO;
static BOOL sFreezeExtendUseFreezeFramesForCurrentAlert = NO;
static IMP sOrigNSAlertRunModal = NULL;
static IMP sOrigNSAppStopModalWithCode = NULL;
IMP sOrigActionAddTransitions = NULL;
static IMP sOrigOperationAddTransitions = NULL;
IMP sOrigOperationAddTransitionsAskedRetry = NULL;

// Swizzled -[FFAnchoredSequence defaultTransitionOverlapType]
// Original returns 1 (needs handles). We return 2 (overlap/use edge frames) when forced.
static int SpliceKit_swizzled_defaultTransitionOverlapType(id self, SEL _cmd) {
    if (sForceOverlap) {
        SpliceKit_log(@"[FreezeExtend] defaultTransitionOverlapType -> 2 (freeze-frame overlap)");
        return 2;
    }
    return ((int (*)(id, SEL))sOrigDefaultOverlapType)(self, _cmd);
}

IMP sOrigDisplayTransitionAlert = NULL;

static BOOL SpliceKit_isTransitionAvailableMediaAlert(NSAlert *alert) {
    if (![alert isKindOfClass:[NSAlert class]]) return NO;
    NSString *message = [alert messageText] ?: @"";
    return [message isEqualToString:
        @"There is not enough extra media beyond clip edges to create the transition."];
}

static void SpliceKit_prepareTransitionAlertButtons(NSAlert *alert) {
    if (![alert isKindOfClass:[NSAlert class]]) return;

    NSArray<NSButton *> *buttons = [alert buttons];
    BOOL hasFreezeButton = NO;
    for (NSButton *button in buttons) {
        if ([[button title] isEqualToString:@"Use Freeze Frames"]) {
            hasFreezeButton = YES;
            break;
        }
    }
    if (hasFreezeButton) return;

    NSString *info = [alert informativeText] ?: @"";
    if (![info containsString:@"Use Freeze Frames"]) {
        NSString *extra = @"\n\n\"Use Freeze Frames\" keeps the edit in place by "
            @"letting Final Cut Pro create the transition with frozen edge frames instead.";
        [alert setInformativeText:[info stringByAppendingString:extra]];
    }

    if (buttons.count >= 2 && [[[buttons objectAtIndex:1] title] isEqualToString:@"Cancel"]) {
        [[buttons objectAtIndex:1] setTitle:@"Use Freeze Frames"];
        [alert addButtonWithTitle:@"Cancel"];
    } else {
        [alert addButtonWithTitle:@"Use Freeze Frames"];
    }
}

static BOOL SpliceKit_isFreezeFramesResponse(NSModalResponse response) {
    return response == NSAlertSecondButtonReturn || response == 0;
}

static BOOL SpliceKit_isCancelResponse(NSModalResponse response) {
    return response == NSAlertThirdButtonReturn || response == -1;
}

static BOOL SpliceKit_shouldForceFreezeOverlap(void) {
    return sForceOverlap || sFreezeExtendUseFreezeFramesForCurrentAlert;
}

void SpliceKit_clearFreezeExtendTransientState(void) {
    sFreezeExtendPendingAutoAccept = NO;
    sFreezeExtendUseFreezeFramesForCurrentAlert = NO;
    sForceOverlap = NO;
}

static int SpliceKit_effectiveTransitionOverlapType(int overlapType, NSString *source) {
    if (!SpliceKit_shouldForceFreezeOverlap()) {
        return overlapType;
    }

    if (overlapType != 2) {
        SpliceKit_log(@"[FreezeExtend] Forcing transitionOverlapType -> 2");
        if (source.length > 0) {
            SpliceKit_log(@"%@", [NSString stringWithFormat:
                @"[FreezeExtend] Source=%@ original transitionOverlapType=%d",
                source, overlapType]);
        }
    }
    return 2;
}

static NSModalResponse SpliceKit_swizzled_NSAlert_runModal(id self, SEL _cmd) {
    // Only intercept when a freeze_extend API call is in progress.
    // All other alerts (including FCP's native transition dialog) pass through
    // completely unmodified so the user sees the original FCP behavior.
    if (!sFreezeExtendPendingAutoAccept && !sFreezeExtendInTransitionAlert) {
        return ((NSModalResponse (*)(id, SEL))sOrigNSAlertRunModal)(self, _cmd);
    }

    if (sFreezeExtendPendingAutoAccept) {
        SpliceKit_log(@"[FreezeExtend] Auto-accepting NSAlert");
        sFreezeExtendUseFreezeFramesForCurrentAlert = YES;
        return 0;
    }

    return ((NSModalResponse (*)(id, SEL))sOrigNSAlertRunModal)(self, _cmd);
}

static BOOL SpliceKit_swizzled_actionAddTransitions(id self, SEL _cmd, id spineObjects,
                                                    BOOL before, BOOL after, id effects,
                                                    int transitionOverlapType,
                                                    id *transitionsCreated, id rootItem,
                                                    BOOL reportErrors, id *error) {
    SpliceKit_captureTransitionReplayRequest(self, spineObjects, before, after, effects,
        rootItem, reportErrors, @"actionAddTransitionsToSpineObjects");
    SpliceKit_transitionCaptureTargetFromObjects(spineObjects, rootItem ?: self,
        @"actionAddTransitionsToSpineObjects");
    int effectiveType = SpliceKit_effectiveTransitionOverlapType(transitionOverlapType,
        @"actionAddTransitionsToSpineObjects");
    return ((BOOL (*)(id, SEL, id, BOOL, BOOL, id, int, id *, id, BOOL, id *))
        sOrigActionAddTransitions)(self, _cmd, spineObjects, before, after, effects,
            effectiveType, transitionsCreated, rootItem, reportErrors, error);
}

static BOOL SpliceKit_swizzled_operationAddTransitions(id self, SEL _cmd, id spineObject,
                                                       id spineObjectsToAddTransition,
                                                       BOOL before, BOOL after,
                                                       id *spineTransitionClipsCreated,
                                                       id effects, CMTime transitionDuration,
                                                       int transitionOverlapType,
                                                       BOOL reportErrors, id *error) {
    SpliceKit_transitionCaptureTargetFromObjects(spineObjectsToAddTransition, spineObject ?: self,
        @"operationAddTransitionsToObjectsOnSpineObject");
    int effectiveType = SpliceKit_effectiveTransitionOverlapType(transitionOverlapType,
        @"operationAddTransitionsToObjectsOnSpineObject");
    return ((BOOL (*)(id, SEL, id, id, BOOL, BOOL, id *, id, CMTime, int, BOOL, id *))
        sOrigOperationAddTransitions)(self, _cmd, spineObject, spineObjectsToAddTransition,
            before, after, spineTransitionClipsCreated, effects, transitionDuration,
            effectiveType, reportErrors, error);
}

static BOOL SpliceKit_swizzled_operationAddTransitionsAskedRetry(
    id self, SEL _cmd, id spineObject, id spineObjectsToAddTransition, BOOL before,
    BOOL after, id *spineTransitionClipsCreated, id effects, CMTime transitionDuration,
    int transitionOverlapType, id spareTransition, int reportErrors, int *askedRetry,
    id *error) {
    SpliceKit_captureOperationTransitionReplayRequest(
        self, spineObject, spineObjectsToAddTransition, before, after, effects,
        transitionDuration, spareTransition, reportErrors,
        @"operationAddTransitionsToObjectsOnSpineObject askedRetry");
    SpliceKit_transitionCaptureTargetFromObjects(spineObjectsToAddTransition, spineObject ?: self,
        @"operationAddTransitionsToObjectsOnSpineObject askedRetry");
    int effectiveType = SpliceKit_effectiveTransitionOverlapType(transitionOverlapType,
        @"operationAddTransitionsToObjectsOnSpineObject askedRetry");
    return ((BOOL (*)(id, SEL, id, id, BOOL, BOOL, id *, id, CMTime, int, id, int, int *, id *))
        sOrigOperationAddTransitionsAskedRetry)(self, _cmd, spineObject,
            spineObjectsToAddTransition, before, after, spineTransitionClipsCreated,
            effects, transitionDuration, effectiveType, spareTransition, reportErrors,
            askedRetry, error);
}

static void SpliceKit_swizzled_NSApp_stopModalWithCode(id self, SEL _cmd, NSModalResponse code) {
    if (sFreezeExtendInTransitionAlert) {
        SpliceKit_log(@"%@", [NSString stringWithFormat:
            @"[FreezeExtend] stopModalWithCode raw=%ld", (long)code]);
        if (SpliceKit_isFreezeFramesResponse(code)) {
            SpliceKit_log(@"[FreezeExtend] stopModalWithCode detected 'Use Freeze Frames'");
            sForceOverlap = YES;
            sFreezeExtendUseFreezeFramesForCurrentAlert = YES;
        }
    }

    ((void (*)(id, SEL, NSModalResponse))sOrigNSAppStopModalWithCode)(self, _cmd, code);
}

// Install the swizzles (called once at startup)
void SpliceKit_installTransitionFreezeExtendSwizzle(void) {
    Class seqClass = objc_getClass("FFAnchoredSequence");
    if (!seqClass) {
        SpliceKit_log(@"[FreezeExtend] WARNING: FFAnchoredSequence class not found");
        return;
    }

    // Swizzle defaultTransitionOverlapType to allow forcing freeze-frame overlap
    SEL overlapSel = NSSelectorFromString(@"defaultTransitionOverlapType");
    Method overlapMethod = class_getInstanceMethod(seqClass, overlapSel);
    if (overlapMethod) {
        sOrigDefaultOverlapType = method_setImplementation(overlapMethod,
            (IMP)SpliceKit_swizzled_defaultTransitionOverlapType);
        SpliceKit_log(@"[FreezeExtend] Swizzled -[FFAnchoredSequence defaultTransitionOverlapType]");
    }

    // Swizzle displayTransitionAvailableMediaAlertDialog: to add our button
    SEL alertSel = NSSelectorFromString(@"displayTransitionAvailableMediaAlertDialog:");
    Method alertMethod = class_getInstanceMethod(seqClass, alertSel);
    if (alertMethod) {
        sOrigDisplayTransitionAlert = method_setImplementation(alertMethod,
            (IMP)SpliceKit_swizzled_displayTransitionAlert);
        SpliceKit_log(@"[FreezeExtend] Swizzled -[FFAnchoredSequence displayTransitionAvailableMediaAlertDialog:]");
    }

    Method runModalMethod = class_getInstanceMethod([NSAlert class], @selector(runModal));
    if (runModalMethod) {
        sOrigNSAlertRunModal = method_setImplementation(runModalMethod,
            (IMP)SpliceKit_swizzled_NSAlert_runModal);
        SpliceKit_log(@"[FreezeExtend] Swizzled -[NSAlert runModal]");
    }

    Method stopModalMethod = class_getInstanceMethod([NSApplication class],
        @selector(stopModalWithCode:));
    if (stopModalMethod) {
        sOrigNSAppStopModalWithCode = method_setImplementation(stopModalMethod,
            (IMP)SpliceKit_swizzled_NSApp_stopModalWithCode);
        SpliceKit_log(@"[FreezeExtend] Swizzled -[NSApplication stopModalWithCode:]");
    }

    SEL actionAddSel = NSSelectorFromString(
        @"actionAddTransitionsToSpineObjects:before:after:effects:transitionOverlapType:transitionsCreated:rootItem:reportErrors:error:");
    Method actionAddMethod = class_getInstanceMethod(seqClass, actionAddSel);
    if (actionAddMethod) {
        sOrigActionAddTransitions = method_setImplementation(actionAddMethod,
            (IMP)SpliceKit_swizzled_actionAddTransitions);
        SpliceKit_log(@"[FreezeExtend] Swizzled actionAddTransitionsToSpineObjects...");
    }

    SEL opAddSel = NSSelectorFromString(
        @"operationAddTransitionsToObjectsOnSpineObject:spineObjectsToAddTransition:before:after:spineTransitionClipsCreated:effects:transitionDuration:transitionOverlapType:reportErrors:error:");
    Method opAddMethod = class_getInstanceMethod(seqClass, opAddSel);
    if (opAddMethod) {
        sOrigOperationAddTransitions = method_setImplementation(opAddMethod,
            (IMP)SpliceKit_swizzled_operationAddTransitions);
        SpliceKit_log(@"[FreezeExtend] Swizzled operationAddTransitionsToObjectsOnSpineObject...");
    }

    SEL opAddRetrySel = NSSelectorFromString(
        @"operationAddTransitionsToObjectsOnSpineObject:spineObjectsToAddTransition:before:after:spineTransitionClipsCreated:effects:transitionDuration:transitionOverlapType:spareTransition:reportErrors:askedRetry:error:");
    Method opAddRetryMethod = class_getInstanceMethod(seqClass, opAddRetrySel);
    if (opAddRetryMethod) {
        sOrigOperationAddTransitionsAskedRetry = method_setImplementation(opAddRetryMethod,
            (IMP)SpliceKit_swizzled_operationAddTransitionsAskedRetry);
        SpliceKit_log(@"[FreezeExtend] Swizzled operationAddTransitionsToObjectsOnSpineObject...askedRetry...");
    }
}
