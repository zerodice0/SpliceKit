//
//  SpliceKitDualTimelineWindowSequences.m
//  Loads, synchronizes, and opens timeline sequences in the secondary window.
//

#import "SpliceKitDualTimelineInternal.h"

id SpliceKit_dualTimelineSourceContainerForParams(NSDictionary *params) {
    NSString *source = [params[@"source"] isKindOfClass:[NSString class]] ? params[@"source"] : @"primary";

    if ([source isEqualToString:@"focused"]) {
        id focused = SpliceKit_dualTimelineFocusedEditorContainer();
        return focused ?: SpliceKit_dualTimelinePrimaryEditorContainer();
    }
    if ([source isEqualToString:@"secondary"]) {
        return SpliceKit_dualTimelineSecondaryEditorContainer(NO);
    }

    return SpliceKit_dualTimelinePrimaryEditorContainer();
}

id SpliceKit_dualTimelineSequenceForEditor(id editorModule) {
    if (!editorModule) return nil;

    SEL sequenceSel = NSSelectorFromString(@"sequence");
    if ([editorModule respondsToSelector:sequenceSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(editorModule, sequenceSel);
    }

    SEL providerSel = NSSelectorFromString(@"provider");
    SEL objectSel = NSSelectorFromString(@"object");
    if ([editorModule respondsToSelector:providerSel]) {
        id provider = ((id (*)(id, SEL))objc_msgSend)(editorModule, providerSel);
        if (provider && [provider respondsToSelector:objectSel]) {
            return ((id (*)(id, SEL))objc_msgSend)(provider, objectSel);
        }
    }

    return nil;
}

static id SpliceKit_dualTimelineRootItemForEditor(id editorModule) {
    if (!editorModule) return nil;
    SEL rootItemSel = NSSelectorFromString(@"rootItem");
    if ([editorModule respondsToSelector:rootItemSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(editorModule, rootItemSel);
    }
    return nil;
}

static id SpliceKit_dualTimelinePrimaryObjectForSequence(id sequence) {
    if (!sequence) return nil;
    SEL primaryObjectSel = NSSelectorFromString(@"primaryObject");
    if ([sequence respondsToSelector:primaryObjectSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(sequence, primaryObjectSel);
    }
    return nil;
}

static NSArray *SpliceKit_dualTimelineSelectedItemsForTimeline(id timelineModule) {
    if (!timelineModule) return nil;

    SEL selectedItemsWithFallbackSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if ([timelineModule respondsToSelector:selectedItemsWithFallbackSel]) {
        id selected = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timelineModule, selectedItemsWithFallbackSel, NO, NO);
        return [selected isKindOfClass:[NSArray class]] ? selected : nil;
    }

    SEL selectedItemsSel = NSSelectorFromString(@"selectedItems");
    if ([timelineModule respondsToSelector:selectedItemsSel]) {
        id selected = ((id (*)(id, SEL))objc_msgSend)(timelineModule, selectedItemsSel);
        return [selected isKindOfClass:[NSArray class]] ? selected : nil;
    }

    return nil;
}

void SpliceKit_dualTimelineLoadSequenceIntoContainer(id container, id sequence) {
    if (!container || !sequence) return;
    SEL loadSel = NSSelectorFromString(@"loadEditorForSequence:");
    if ([container respondsToSelector:loadSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(container, loadSel, sequence);
    }
}

NSDictionary *SpliceKit_dualTimelineSyncRoot(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        id sourceContainer = SpliceKit_dualTimelineSourceContainerForParams(params);
        id sourceEditor = SpliceKit_dualTimelineEditorModuleForContainer(sourceContainer);
        id sourceSequence = SpliceKit_dualTimelineSequenceForEditor(sourceEditor);
        id sourceRootItem = SpliceKit_dualTimelineRootItemForEditor(sourceEditor);
        if (!sourceSequence || !sourceRootItem) {
            result = @{@"error": @"No source editor root is available to sync"};
            return;
        }

        id secondary = SpliceKit_dualTimelineSecondaryEditorContainer(YES);
        if (!secondary) {
            result = @{@"error": @"Failed to create the secondary editor container"};
            return;
        }

        SpliceKit_dualTimelineLoadSequenceIntoContainer(secondary, sourceSequence);
        SpliceKit_dualTimelineRelaxBrowserWidthConstraintsForContainer(secondary);
        SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(secondary);

        id secondaryEditor = SpliceKit_dualTimelineEditorModuleForContainer(secondary);
        id primaryObject = SpliceKit_dualTimelinePrimaryObjectForSequence(sourceSequence);
        if (secondaryEditor && sourceRootItem != primaryObject &&
            [secondaryEditor respondsToSelector:NSSelectorFromString(@"pushRootItem:")]) {
            ((void (*)(id, SEL, id))objc_msgSend)(secondaryEditor, NSSelectorFromString(@"pushRootItem:"), sourceRootItem);
        }

        BOOL focusSecondary = [params[@"focus"] boolValue];
        if (focusSecondary) {
            SpliceKit_dualTimelineFocusWindowForContainer(secondary);
        } else {
            id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
            if (primary) {
                SpliceKit_dualTimelineFocusWindowForContainer(primary);
            }
        }

        result = @{
            @"status": @"ok",
            @"action": @"syncRoot",
            @"source": SpliceKit_dualTimelineIdentifierForContainer(sourceContainer) ?: @"",
            @"rootName": [sourceRootItem respondsToSelector:@selector(displayName)]
                ? (((id (*)(id, SEL))objc_msgSend)(sourceRootItem, @selector(displayName)) ?: @"")
                : @"",
            @"secondary": SpliceKit_dualTimelineContainerInfo(secondary, @"secondary"),
        };
    });
    return result ?: @{@"error": @"Failed to sync the secondary root"};
}

NSDictionary *SpliceKit_dualTimelineOpenSelectedInSecondary(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        id sourceContainer = SpliceKit_dualTimelineSourceContainerForParams(params);
        id sourceTimeline = SpliceKit_dualTimelineTimelineModuleForContainer(sourceContainer);
        id sourceEditor = SpliceKit_dualTimelineEditorModuleForContainer(sourceContainer);
        id sourceSequence = SpliceKit_dualTimelineSequenceForEditor(sourceEditor);
        if (!sourceTimeline || !sourceSequence) {
            result = @{@"error": @"No source timeline is available"};
            return;
        }

        NSArray *selectedItems = SpliceKit_dualTimelineSelectedItemsForTimeline(sourceTimeline);
        id selectedItem = selectedItems.firstObject;
        if (!selectedItem) {
            result = @{@"error": @"Select a compound clip, multicam angle, or related item first"};
            return;
        }

        id secondary = SpliceKit_dualTimelineSecondaryEditorContainer(YES);
        if (!secondary) {
            result = @{@"error": @"Failed to create the secondary editor container"};
            return;
        }

        SpliceKit_dualTimelineLoadSequenceIntoContainer(secondary, sourceSequence);
        SpliceKit_dualTimelineRelaxBrowserWidthConstraintsForContainer(secondary);
        SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(secondary);

        id secondaryTimeline = SpliceKit_dualTimelineTimelineModuleForContainer(secondary);
        SEL openInTimelineSel = NSSelectorFromString(@"openInTimeline:");
        if (!secondaryTimeline || ![secondaryTimeline respondsToSelector:openInTimelineSel]) {
            result = @{@"error": @"Secondary timeline does not support openInTimeline:"};
            return;
        }

        ((void (*)(id, SEL, id))objc_msgSend)(secondaryTimeline, openInTimelineSel, selectedItem);

        BOOL focusSecondary = params[@"focus"] ? [params[@"focus"] boolValue] : YES;
        if (focusSecondary) {
            SpliceKit_dualTimelineFocusWindowForContainer(secondary);
        } else {
            id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
            if (primary) {
                SpliceKit_dualTimelineFocusWindowForContainer(primary);
            }
        }

        NSString *selectedName = [selectedItem respondsToSelector:@selector(displayName)]
            ? (((id (*)(id, SEL))objc_msgSend)(selectedItem, @selector(displayName)) ?: @"")
            : @"";

        result = @{
            @"status": @"ok",
            @"action": @"openSelectedInSecondary",
            @"selectedItemName": selectedName,
            @"secondary": SpliceKit_dualTimelineContainerInfo(secondary, @"secondary"),
        };
    });
    return result ?: @{@"error": @"Failed to open the selected item in the secondary timeline"};
}
