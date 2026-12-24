//
//  SpliceKitDirectActionsMetadata.m
//  Changes markers, keywords, roles, and caption metadata.
//

#import "SpliceKitDirectActionsInternal.h"

BOOL SpliceKit_tryDirectMarkerAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    __unsafe_unretained id sequence = context->sequence;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Marker Operations ===
    // Markers are owned by the sequence, not the timeline module. The action
    // methods live on FFAnchoredSequence and take the marker object directly.

    if ([action isEqualToString:@"changeMarkerType"]) {
        // Change marker type: "chapter", "todo", "note"
        NSString *type = params[@"type"] ?: @"note";
        SEL sel;
        if ([type isEqualToString:@"chapter"]) {
            sel = NSSelectorFromString(@"actionChangeMarkerTypeToChapter:error:");
        } else if ([type isEqualToString:@"todo"]) {
            sel = NSSelectorFromString(@"actionChangeMarkerTypeToTodo:error:");
        } else {
            sel = NSSelectorFromString(@"actionChangeMarkerTypeToNote:error:");
        }
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"type": type, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"changeMarkerName"]) {
        // Without a handle, rename the marker FCP's own Edit Marker command
        // would open: the active marker, or the one under the playhead.
        NSString *name = params[@"name"];
        NSString *markerHandle = params[@"marker"];
        if (!name) { *result = @{@"error": @"name parameter required"}; return YES; }
        id marker = nil;
        if (markerHandle) {
            marker = SpliceKit_resolveHandle(markerHandle);
            if (!marker) { *result = @{@"error": @"Marker handle not found"}; return YES; }
        } else {
            SEL markerSel = NSSelectorFromString(@"_preferredMarkerForPlayhead");
            if ([timeline respondsToSelector:markerSel]) {
                marker = ((id (*)(id, SEL))objc_msgSend)(timeline, markerSel);
            }
        }
        if (!marker) { *result = @{@"error": @"No marker at the playhead. Move the playhead to a marker or pass marker handle."}; return YES; }
        NSString *renameError = SpliceKit_renameMarker(sequence, marker, name);
        *result = renameError ? @{@"error": renameError}
                             : @{@"action": action, @"name": name, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"markMarkerCompleted"]) {
        // Mark a todo marker as completed
        id marker = params[@"marker"] ? SpliceKit_resolveHandle(params[@"marker"]) : nil;
        if (!marker) {
            id selected = getSelectedItems();
            if ([selected respondsToSelector:@selector(firstObject)]) {
                marker = ((id (*)(id, SEL))objc_msgSend)(selected, @selector(firstObject));
            }
        }
        if (!marker) { *result = @{@"error": @"No marker found"}; return YES; }
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionMarkMarkerAsCompleted:marker:error:");
        BOOL completed = [params[@"completed"] boolValue];
        ((void (*)(id, SEL, BOOL, id, NSError **))objc_msgSend)(timeline, sel, completed, marker, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"removeMarker"]) {
        id marker = params[@"marker"] ? SpliceKit_resolveHandle(params[@"marker"]) : nil;
        if (!marker) { *result = @{@"error": @"marker handle required"}; return YES; }
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRemoveMarker:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, marker, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectKeywordAndRoleAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Keywords / Roles ===
    // Keywords are FCP's tagging system. Roles control audio/video routing
    // for export (Dialogue, Music, Effects, Titles, etc).

    if ([action isEqualToString:@"addKeywords"]) {
        NSArray *keywords = params[@"keywords"];
        if (!keywords) { *result = @{@"error": @"keywords array required"}; return YES; }
        NSSet *keywordSet = [NSSet setWithArray:keywords];
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionAddKeywordsWithNames:forRange:animationHint:error:");
        ((void (*)(id, SEL, id, id, int, NSError **))objc_msgSend)(
            timeline, sel, keywordSet, nil, 0, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"keywords": keywords, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"removeKeywords"]) {
        NSArray *keywords = params[@"keywords"];
        if (!keywords) { *result = @{@"error": @"keywords array required"}; return YES; }
        NSSet *keywordSet = [NSSet setWithArray:keywords];
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionRemoveKeywordsWithNames:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, keywordSet, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    if ([action isEqualToString:@"setRole"]) {
        id selectedItems = getSelectedItems();
        NSError *error = nil;
        SEL sel = NSSelectorFromString(@"actionSetRole:error:");
        ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
        *result = error ? @{@"error": error.localizedDescription}
                       : @{@"action": action, @"status": @"ok"};
        return YES;
    }

    return NO;
}

BOOL SpliceKit_tryDirectCaptionAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result) {
    __unsafe_unretained NSString *action = context->action;
    __unsafe_unretained NSDictionary *params = context->params;
    __unsafe_unretained id timeline = context->timeline;
    id (^__unsafe_unretained getSelectedItems)(void) = context->getSelectedItems;

    // === Captions ===
    // Duplicate captions to a different language/format for localization.

    if ([action isEqualToString:@"duplicateCaptions"]) {
        NSString *language = params[@"language"] ?: @"en";
        NSString *format = params[@"format"] ?: @"ITT";
        id selectedItems = getSelectedItems();
        SEL sel = NSSelectorFromString(@"actionDuplicateCaptions:toLanguageIdentifier:andCaptionFormat:");
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(
            timeline, sel, selectedItems, language, format);
        *result = @{@"action": action, @"language": language, @"format": format, @"status": @"ok"};
        return YES;
    }

    return NO;
}
