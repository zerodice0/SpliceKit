//
//  SpliceKitDirectActionsMedia.m
//  Applies direct audio, multicam, effects, analysis, and alignment actions.
//

#import "SpliceKitDirectActionsInternal.h"

BOOL SpliceKit_tryDirectAudioAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    __unsafe_unretained id rootItem = context->rootItem;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Audio Operations ===
    // Direct audio manipulation — volume (absolute or relative dB), fades,
    // background music flag, audio detach, and A/V sync alignment.

    if ([action isEqualToString:@"changeAudioVolume"]) {
        double amount = [params[@"amount"] doubleValue];
        BOOL isRelative = params[@"relative"] ? [params[@"relative"] boolValue] : YES;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionChangeAudioVolume:byAmount:overRange:isRelative:error:");
        ((void (*)(id, SEL, id, double, id, BOOL, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, amount, nil, isRelative, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"amount": @(amount), @"relative": @(isRelative), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"applyAudioFadesDirect"]) {
        BOOL fadeIn = params[@"fadeIn"] ? [params[@"fadeIn"] boolValue] : YES;
        double duration = params[@"duration"] ? [params[@"duration"] doubleValue] : 0.5;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionApplyAudioFades:objects:fadeInNotOut:fadeDuration:error:");
        ((void (*)(id, SEL, id, id, BOOL, double, NSError **))objc_msgSend)(
            timeline, sel, nil, selectedItems, fadeIn, duration, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"fadeIn": @(fadeIn), @"duration": @(duration), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"setAudioPlayEnable"]) {
        BOOL enabled = params[@"enabled"] ? [params[@"enabled"] boolValue] : YES;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionSetAudioPlayEnable:error:");
        ((void (*)(id, SEL, BOOL, NSError **))objc_msgSend)(timeline, sel, enabled, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"enabled": @(enabled), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"setBackgroundMusic"]) {
        BOOL isBackground = params[@"enabled"] ? [params[@"enabled"] boolValue] : YES;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionSetBackgroundMusic:isBackgroundMusic:error:");
        ((void (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, isBackground, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"enabled": @(isBackground), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"detachAudioDirect"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionDetachAudio:newDetachedEdits:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"alignAudioToVideoDirect"]) {
        id selectedItems = getSelectedItems();
        SEL sel = NSSelectorFromString(@"actionAlignAudioToVideo:endEdits:container:");
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(
            timeline, sel, selectedItems, nil, rootItem);
        *result = @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectMulticamAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    __unsafe_unretained id rootItem = context->rootItem;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Multicam / Angles ===
    // FCP's multicam clips have "angles" that can be renamed, deleted,
    // or audio-synced independently.

    if ([action isEqualToString:@"deleteMultiAngle"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionDeleteMultiAngle:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"renameAngle"]) {
        NSString *newName = params[@"name"];
        if (!newName) { *result = @{@"error": @"name parameter required"}; return YES; }
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRenameAngle:newName:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, newName, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"name": newName, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"audioSyncMultiAngle"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionAudioSyncMultiAngleItems:rootItem:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectEffectAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Effects / Masks ===
    // Manipulate effects on selected clips: remove by ID, invert masks,
    // toggle enabled state.

    if ([action isEqualToString:@"removeEffectByID"]) {
        NSString *effectID = params[@"effectID"];
        if (!effectID) { *result = @{@"error": @"effectID parameter required"}; return YES; }
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRemoveEffectID:fromAnchoredObjects:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, effectID, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"effectID": effectID, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"invertEffectMasks"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionInvertEffectMasks:actionName:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, @"Invert Mask", &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"toggleEnabled"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionToggleEnabled:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectAnalysisAndAlignmentAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    __unsafe_unretained id rootItem = context->rootItem;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Auto-reframe (Direct) ===

    if ([action isEqualToString:@"autoReframeDirect"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionAutoReframe:forContainer:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    // === Music alignment ===

    if ([action isEqualToString:@"alignToMusicMarkers"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionAlignToMusicMarkers:rootItem:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"alignClipsAtMusicMarkers"]) {
        BOOL asSplit = [params[@"asSplit"] boolValue];
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionAlignClipsAtMusicMarkersOnItems:rootItem:asSplit:error:");
        ((void (*)(id, SEL, id, id, BOOL, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rootItem, asSplit, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"asSplit": @(asSplit), @"status": @"ok"};
        return YES;
    }

    // === Transition operations (Direct) ===

    if ([action isEqualToString:@"addTransitionsDirect"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionAddTransitionsToSpineObjects:before:after:effects:transitionOverlapType:transitionsCreated:rootItem:reportErrors:error:");
        ((void (*)(id, SEL, id, id, id, id, int, id, id, BOOL, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, nil, nil, 0, nil, rootItem, YES, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    // === Analyze and optimize ===

    if ([action isEqualToString:@"analyzeAndOptimize"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionPerformAnalyzeAndOptimizeClips:options:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}
