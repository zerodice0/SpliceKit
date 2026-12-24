//
//  SpliceKitDualTimelineDragRouting.m
//  Finds source and destination timelines and determines when a drag can cross windows.
//

#import "SpliceKitDualTimelineInternal.h"
#import <objc/runtime.h>

static NSWindow *SpliceKit_dualTimelineDragWindowForContainer(id container) {
    if (!container) return nil;

    SEL windowSel = NSSelectorFromString(@"window");
    if ([container respondsToSelector:windowSel]) {
        id window = ((id (*)(id, SEL))objc_msgSend)(container, windowSel);
        if ([window isKindOfClass:[NSWindow class]]) {
            return (NSWindow *)window;
        }
    }

    if ([container respondsToSelector:@selector(view)]) {
        id view = ((id (*)(id, SEL))objc_msgSend)(container, @selector(view));
        if ([view respondsToSelector:@selector(window)]) {
            id window = ((id (*)(id, SEL))objc_msgSend)(view, @selector(window));
            if ([window isKindOfClass:[NSWindow class]]) {
                return (NSWindow *)window;
            }
        }
    }

    return nil;
}

id SpliceKit_dualTimelineDragTimelineModuleForContainer(id container) {
    if (!container) return nil;
    SEL timelineModuleSel = NSSelectorFromString(@"timelineModule");
    if ([container respondsToSelector:timelineModuleSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(container, timelineModuleSel);
    }
    return nil;
}

static BOOL SpliceKit_dualTimelineDragWindowUsable(NSWindow *window) {
    return window && window.visible && !window.miniaturized;
}

static id SpliceKit_dualTimelineDragContainerForWindow(NSWindow *window) {
    if (!window) return nil;

    id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
    if (SpliceKit_dualTimelineDragWindowForContainer(primary) == window) {
        return primary;
    }

    id secondary = SpliceKit_dualTimelineSecondaryEditorContainer(NO);
    if (SpliceKit_dualTimelineDragWindowForContainer(secondary) == window) {
        return secondary;
    }

    return nil;
}

static id SpliceKit_dualTimelineDragOppositeContainer(id sourceContainer) {
    if (!sourceContainer) return nil;

    id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
    id secondary = SpliceKit_dualTimelineSecondaryEditorContainer(NO);
    if (sourceContainer == primary) return secondary;
    if (sourceContainer == secondary) return primary;
    return nil;
}

NSArray *SpliceKit_dualTimelineDragSelectedItemsForTimeline(id timelineModule) {
    if (!timelineModule) return @[];

    SEL selectedItemsWithFallbackSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if ([timelineModule respondsToSelector:selectedItemsWithFallbackSel]) {
        id selected = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timelineModule, selectedItemsWithFallbackSel, NO, NO);
        if ([selected isKindOfClass:[NSArray class]]) {
            return selected;
        }
    }

    SEL selectedItemsSel = NSSelectorFromString(@"selectedItems");
    if ([timelineModule respondsToSelector:selectedItemsSel]) {
        id selected = ((id (*)(id, SEL))objc_msgSend)(timelineModule, selectedItemsSel);
        if ([selected isKindOfClass:[NSArray class]]) {
            return selected;
        }
    }

    return @[];
}

NSArray *SpliceKit_dualTimelineDragItemsForHandler(id handler) {
    if (!handler) return @[];

    SEL clickedItemSel = NSSelectorFromString(@"clickedItem");
    id clickedItem = [handler respondsToSelector:clickedItemSel]
        ? ((id (*)(id, SEL))objc_msgSend)(handler, clickedItemSel)
        : nil;

    SEL selectedItemsSel = NSSelectorFromString(@"selectedItemsIncludingEntireRangesWithClickedItem:");
    if ([handler respondsToSelector:selectedItemsSel]) {
        id items = ((id (*)(id, SEL, id))objc_msgSend)(handler, selectedItemsSel, clickedItem);
        if ([items isKindOfClass:[NSArray class]]) {
            return items;
        }
    }

    id timelineView = [handler respondsToSelector:NSSelectorFromString(@"timelineView")]
        ? ((id (*)(id, SEL))objc_msgSend)(handler, NSSelectorFromString(@"timelineView"))
        : nil;
    id sourceContainer = SpliceKit_dualTimelineDragContainerForWindow(
        [timelineView respondsToSelector:@selector(window)] ? ((id (*)(id, SEL))objc_msgSend)(timelineView, @selector(window)) : nil);
    id timelineModule = SpliceKit_dualTimelineDragTimelineModuleForContainer(sourceContainer);
    return SpliceKit_dualTimelineDragSelectedItemsForTimeline(timelineModule);
}

BOOL SpliceKit_dualTimelineShouldPromoteDrag(id handler,
                                                    id timelineView,
                                                    CGPoint currentPoint,
                                                    id *outSourceContainer,
                                                    id *outTargetContainer)
{
    NSWindow *sourceWindow = [timelineView respondsToSelector:@selector(window)]
        ? ((id (*)(id, SEL))objc_msgSend)(timelineView, @selector(window))
        : nil;
    if (!SpliceKit_dualTimelineDragWindowUsable(sourceWindow)) {
        return NO;
    }

    id sourceContainer = SpliceKit_dualTimelineDragContainerForWindow(sourceWindow);
    id targetContainer = SpliceKit_dualTimelineDragOppositeContainer(sourceContainer);
    NSWindow *targetWindow = SpliceKit_dualTimelineDragWindowForContainer(targetContainer);
    if (!sourceContainer || !SpliceKit_dualTimelineDragWindowUsable(targetWindow)) {
        return NO;
    }

    NSPoint windowPoint = [timelineView convertPoint:currentPoint toView:nil];
    NSPoint screenPoint = [sourceWindow convertPointToScreen:windowPoint];

    if (NSPointInRect(screenPoint, sourceWindow.frame)) {
        return NO;
    }

    if (outSourceContainer) *outSourceContainer = sourceContainer;
    if (outTargetContainer) *outTargetContainer = targetContainer;
    return YES;
}
