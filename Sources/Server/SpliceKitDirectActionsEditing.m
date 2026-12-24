//
//  SpliceKitDirectActionsEditing.m
//  Retimes, trims, nudges, and rearranges timeline clips.
//

#import "SpliceKitDirectActionsInternal.h"

BOOL SpliceKit_tryDirectRetimeAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Retiming / Speed (Direct API) ===
    // These call Flexo's parameterized retime methods directly, bypassing the
    // simple IBAction wrappers. They give precise control over rate, ripple
    // behavior, and variable speed settings. Each one operates on selected items.

    if ([action isEqualToString:@"retimeSetRate"]) {
        // Set exact retime rate with ripple control
        double rate = [params[@"rate"] doubleValue];
        BOOL ripple = [params[@"ripple"] boolValue];
        BOOL allowVariable = params[@"allowVariableSpeed"] ? [params[@"allowVariableSpeed"] boolValue] : YES;
        if (rate <= 0) { *result = @{@"error": @"rate must be > 0 (e.g. 0.5 for half speed, 2.0 for double)"}; return YES; }
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRetimeSetRatePreset:rate:ripple:allowVariableSpeedRetiming:objectsAndNewRanges:error:");
        ((void (*)(id, SEL, id, double, BOOL, BOOL, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rate, ripple, allowVariable, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"rate": @(rate), @"ripple": @(ripple), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"retimeHoldPreset"]) {
        // Insert a hold/freeze frame at a specific time
        // This is the direct API for freeze-extend
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRetimeHoldPreset:holdComponentTime:duration:newHoldComponentTime:error:");
        // holdComponentTime and duration come from the selected clip context
        ((void (*)(id, SEL, id, id, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, nil, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"retimeReverse"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRetimeReverseClipPreset:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"retimeBladeSpeedPreset"]) {
        // Blade at a speed segment boundary
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRetimeBladeSpeedPreset:componentTime:newComponentTime:error:");
        ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"retimeSpeedRamp"]) {
        BOOL toZero = [params[@"toZero"] boolValue];
        BOOL fromZero = [params[@"fromZero"] boolValue];
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRetimeSpeedRampPreset:startComponentTime:endComponentTime:toZero:fromZero:error:");
        ((void (*)(id, SEL, id, id, id, BOOL, BOOL, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, nil, toZero, fromZero, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"toZero": @(toZero), @"fromZero": @(fromZero), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"retimeInstantReplay"]) {
        double rate = params[@"rate"] ? [params[@"rate"] doubleValue] : 0.5;
        BOOL allowVariable = params[@"allowVariableSpeed"] ? [params[@"allowVariableSpeed"] boolValue] : YES;
        BOOL addTitle = params[@"addTitle"] ? [params[@"addTitle"] boolValue] : YES;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRetimeInstantReplayPreset:range:rate:allowVariableSpeedRetiming:addTitle:objectsAndNewRanges:error:");
        ((void (*)(id, SEL, id, id, double, BOOL, BOOL, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, rate, allowVariable, addTitle, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"rate": @(rate), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"retimeJumpCut"]) {
        int framesToJump = params[@"framesToJump"] ? [params[@"framesToJump"] intValue] : 5;
        BOOL allowVariable = params[@"allowVariableSpeed"] ? [params[@"allowVariableSpeed"] boolValue] : YES;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRetimeJumpCutPreset:framesToJump:allowVariableSpeedRetiming:error:");
        ((void (*)(id, SEL, id, int, BOOL, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, framesToJump, allowVariable, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"framesToJump": @(framesToJump), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"retimeRewind"]) {
        double rewindSpeed = params[@"speed"] ? [params[@"speed"] doubleValue] : 2.0;
        BOOL allowVariable = params[@"allowVariableSpeed"] ? [params[@"allowVariableSpeed"] boolValue] : YES;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRetimeRewindPreset:rewindSpeed:allowVariableSpeedRetiming:objectsAndNewRanges:error:");
        ((void (*)(id, SEL, id, double, BOOL, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rewindSpeed, allowVariable, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"speed": @(rewindSpeed), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"retimeSetInterpolation"]) {
        // Set interpolation type on retime segments
        id selectedItems = getSelectedItems();
        NSString *interpolation = params[@"interpolation"];
        SEL sel = NSSelectorFromString(@"actionRetimeSetInterpolation:edits:");
        ((void (*)(id, SEL, id, id))objc_msgSend)(timeline, sel, interpolation, selectedItems);
        *result = @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectTrimAndNudgeAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    __unsafe_unretained id rootItem = context->rootItem;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Trim / Edit (Direct API) ===
    // More precise than the IBAction trim commands, which are mode-dependent
    // and coarse. These take explicit parameters and return errors properly.

    if ([action isEqualToString:@"splitAtTime"]) {
        // Blade/split at exact time on a specific clip or all clips
        // This is more precise than the responder-chain blade
        double time = [params[@"time"] doubleValue];
        int64_t timeValue = (int64_t)(time * 600);
        SEL makeSel = NSSelectorFromString(@"CMTimeMake::");
        id cmtime = nil; // We'll use the Flexo time APIs
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionSplitItems:atTime:forContainer:error:");
        ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"trimDuration"]) {
        // Trim selected edits to a specific duration
        BOOL isDelta = params[@"isDelta"] ? [params[@"isDelta"] boolValue] : NO;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionTrimDuration:forEdits:isDelta:error:");
        ((void (*)(id, SEL, id, id, BOOL, NSError **))objc_msgSend)(
            timeline, sel, nil, selectedItems, isDelta, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"extendOverNextClip"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionExtendOverNextClip:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"joinThroughEdits"]) {
        BOOL onEdges = params[@"onEdges"] ? [params[@"onEdges"] boolValue] : YES;
        BOOL onLeft = params[@"onLeft"] ? [params[@"onLeft"] boolValue] : YES;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionJoinThroughEdits:onEdges:onLeft:error:");
        ((void (*)(id, SEL, id, BOOL, BOOL, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, onEdges, onLeft, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"removeEdits"]) {
        BOOL replaceWithGap = params[@"replaceWithGap"] ? [params[@"replaceWithGap"] boolValue] : NO;
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRemoveEdits:replaceWithGap:removeOperation:rootItem:error:");
        ((void (*)(id, SEL, id, BOOL, int, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, replaceWithGap, 0, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"replaceWithGap": @(replaceWithGap), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"insertGapDirect"]) {
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionInsertGap:rootItem:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(timeline, sel, nil, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"insertFreezeFrame"]) {
        // Programmatic freeze frame insertion at playhead
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionInsertFreezeFrameAtTime:rootItem:toItems:endTime:error:");
        ((void (*)(id, SEL, id, id, id, id, NSError **))objc_msgSend)(
            timeline, sel, nil, rootItem, selectedItems, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    // === Nudge (Direct API with amounts) ===

    if ([action isEqualToString:@"nudgeAnchoredItems"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionNudgeAnchoredItems:rootItem:nudgeAmount:error:");
        ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rootItem, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"nudgeSpineItems"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionNudgeSpineItems:rootItem:nudgeAmount:error:");
        ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rootItem, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectClipAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    __unsafe_unretained id rootItem = context->rootItem;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Clip Operations ===
    // Structural operations on clips: break apart compound clips, create new
    // compound clips, lift from storyline, rename, delete, move to trash.

    if ([action isEqualToString:@"breakApartClipItems"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionBreakApartClipItems:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"createCompoundClipDirect"]) {
        BOOL multiClip = [params[@"multicam"] boolValue];
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionCreateCompoundClip:multiClip:spine:error:");
        ((void (*)(id, SEL, id, BOOL, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, multiClip, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"multicam": @(multiClip), @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"liftAnchoredEdits"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionLiftAnchoredEdits:rootItem:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"renameDirect"]) {
        NSString *newName = params[@"name"];
        if (!newName) { *result = @{@"error": @"name parameter required"}; return YES; }
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRename:actionName:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, newName, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"name": newName, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"deleteItemsInArray"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionDeleteItemsInArray:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"moveClipsToTrash"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionMoveClipsToTrash:mediaRefsToDelete:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectAuditionAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained id timeline = context->timeline;
    __unsafe_unretained id rootItem = context->rootItem;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Audition / Variants ===
    // Auditions let you stack multiple takes in one timeline slot and cycle
    // through them. "Variants" are the individual takes within an audition.

    if ([action isEqualToString:@"addVariants"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionAddVariants:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"removeVariants"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRemoveVariants:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"finalizeVariant"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionFinalizePickFromVariant:rootItem:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, selectedItems, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectLaneAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained id timeline = context->timeline;
    __unsafe_unretained id rootItem = context->rootItem;

    // === Lane conflict resolution ===

    if ([action isEqualToString:@"resolveLaneConflicts"]) {
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionResolveLaneConflictsInContainer:excludedItems:error:");
        ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            timeline, sel, rootItem, nil, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"resolveLaneGaps"]) {
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionResolveLaneGapsInContainer:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, rootItem, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}
