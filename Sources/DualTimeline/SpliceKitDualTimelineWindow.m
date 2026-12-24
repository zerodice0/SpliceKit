//
//  SpliceKitDualTimelineWindow.m
//  Manages the floating timeline through Final Cut Pro's editor-container window creation path.
//

#import "SpliceKitDualTimelineInternal.h"

static NSString * const kSpliceKitDualEditorWindowModuleID = @"SKDualEditorWindowModule";

IMP sOriginalWindowModuleShouldSaveToLayout = NULL;
IMP sOriginalLayoutManagerExistingModuleFromLayout = NULL;

static __weak id sSecondaryRootWindowModule = nil;

static id SpliceKit_dualTimelineWindowControllerForContainer(id container) {
    id window = SpliceKit_dualTimelineWindowForContainer(container);
    return window && [window respondsToSelector:@selector(windowController)]
        ? ((id (*)(id, SEL))objc_msgSend)(window, @selector(windowController))
        : nil;
}

static id SpliceKit_dualTimelineRootWindowModuleForContainer(id container) {
    id windowController = SpliceKit_dualTimelineWindowControllerForContainer(container);
    SEL rootModuleSel = NSSelectorFromString(@"rootModule");
    return [windowController respondsToSelector:rootModuleSel]
        ? ((id (*)(id, SEL))objc_msgSend)(windowController, rootModuleSel)
        : nil;
}

NSDictionary *SpliceKit_dualTimelineContainerInfo(id container, NSString *paneName) {
    if (!container) {
        return @{@"pane": paneName ?: @"",
                 @"present": @NO};
    }

    id window = SpliceKit_dualTimelineWindowForContainer(container);
    id editorModule = SpliceKit_dualTimelineEditorModuleForContainer(container);

    id sequence = nil;
    id rootItem = nil;
    if (editorModule && [editorModule respondsToSelector:NSSelectorFromString(@"sequence")]) {
        sequence = ((id (*)(id, SEL))objc_msgSend)(editorModule, NSSelectorFromString(@"sequence"));
    }
    if (editorModule && [editorModule respondsToSelector:NSSelectorFromString(@"rootItem")]) {
        rootItem = ((id (*)(id, SEL))objc_msgSend)(editorModule, NSSelectorFromString(@"rootItem"));
    }

    NSString *sequenceName = nil;
    if (sequence && [sequence respondsToSelector:@selector(displayName)]) {
        sequenceName = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(displayName));
    }

    NSString *rootName = nil;
    if (rootItem && [rootItem respondsToSelector:@selector(displayName)]) {
        rootName = ((id (*)(id, SEL))objc_msgSend)(rootItem, @selector(displayName));
    }

    NSString *windowTitle = nil;
    if (window && [window respondsToSelector:@selector(title)]) {
        windowTitle = ((id (*)(id, SEL))objc_msgSend)(window, @selector(title));
    }

    BOOL keyWindow = window && [window respondsToSelector:@selector(isKeyWindow)]
        ? ((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isKeyWindow))
        : NO;
    BOOL visible = window && [window respondsToSelector:@selector(isVisible)]
        ? ((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isVisible))
        : NO;

    return @{
        @"pane": paneName ?: @"",
        @"present": @YES,
        @"identifier": SpliceKit_dualTimelineIdentifierForContainer(container) ?: @"",
        @"windowTitle": windowTitle ?: @"",
        @"visible": @(visible),
        @"keyWindow": @(keyWindow),
        @"sequenceName": sequenceName ?: @"",
        @"rootName": rootName ?: @"",
        @"editorClass": editorModule ? NSStringFromClass([editorModule class]) : @"",
    };
}

static CGRect SpliceKit_dualTimelineDefaultFrame(void) {
    CGRect frame = CGRectMake(140.0, 120.0, 1400.0, 900.0);

    id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
    id window = SpliceKit_dualTimelineWindowForContainer(primary);
    if (window) {
        CGRect mainFrame = [(NSWindow *)window frame];
        frame = CGRectOffset(mainFrame, 36.0, -36.0);
    } else if ([NSScreen mainScreen]) {
        frame = [NSScreen mainScreen].visibleFrame;
        frame.origin.x += 60.0;
        frame.origin.y += 40.0;
        frame.size.width = MAX(900.0, frame.size.width * 0.78);
        frame.size.height = MAX(600.0, frame.size.height * 0.78);
    }

    return frame;
}

static void SpliceKit_dualTimelineTrackSecondaryWindowModule(id container) {
    NSString *containerIdentifier = SpliceKit_dualTimelineIdentifierForContainer(container) ?: @"";
    if (![containerIdentifier isEqualToString:kSpliceKitDualEditorContainerID]) {
        return;
    }

    id rootModule = SpliceKit_dualTimelineRootWindowModuleForContainer(container);
    if (!rootModule) return;

    sSecondaryRootWindowModule = rootModule;

    SEL identifierSel = NSSelectorFromString(@"identifier");
    id identifier = [rootModule respondsToSelector:identifierSel]
        ? ((id (*)(id, SEL))objc_msgSend)(rootModule, identifierSel)
        : nil;
    SEL setIdentifierSel = NSSelectorFromString(@"setIdentifier:");
    if ((!identifier || ([identifier isKindOfClass:[NSString class]] && [identifier length] == 0)) &&
        [rootModule respondsToSelector:setIdentifierSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(rootModule, setIdentifierSel, kSpliceKitDualEditorWindowModuleID);
    }
}

BOOL SpliceKit_dualTimelineWindowModuleIsSecondary(id windowModule) {
    if (!windowModule) return NO;
    if (windowModule == sSecondaryRootWindowModule) return YES;

    SEL identifierSel = NSSelectorFromString(@"identifier");
    id identifier = [windowModule respondsToSelector:identifierSel]
        ? ((id (*)(id, SEL))objc_msgSend)(windowModule, identifierSel)
        : nil;
    if ([identifier isKindOfClass:[NSString class]] &&
        [identifier isEqualToString:kSpliceKitDualEditorWindowModuleID]) {
        return YES;
    }

    SEL submoduleSel = NSSelectorFromString(@"submoduleWithIdentifier:");
    if ([windowModule respondsToSelector:submoduleSel]) {
        id submodule = ((id (*)(id, SEL, id))objc_msgSend)(windowModule, submoduleSel, kSpliceKitDualEditorContainerID);
        if (submodule) {
            sSecondaryRootWindowModule = windowModule;
            return YES;
        }
    }

    return NO;
}

void SpliceKit_dualTimelineFocusWindowForContainer(id container) {
    id window = SpliceKit_dualTimelineWindowForContainer(container);
    if (window && [window respondsToSelector:@selector(makeKeyAndOrderFront:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(makeKeyAndOrderFront:), nil);
    }
    SpliceKit_dualTimelineSetFocusedContainer(container, YES);
}

BOOL SpliceKit_dualTimelineSwizzledWindowModuleShouldSaveToLayout(id self, SEL _cmd) {
    if (SpliceKit_dualTimelineWindowModuleIsSecondary(self)) {
        return NO;
    }

    if (sOriginalWindowModuleShouldSaveToLayout) {
        return ((BOOL (*)(id, SEL))sOriginalWindowModuleShouldSaveToLayout)(self, _cmd);
    }
    return YES;
}

id SpliceKit_dualTimelineSwizzledExistingModuleFromLayoutDictionary(id self, SEL _cmd, id layoutDictionary) {
    id identifier = nil;
    if ([layoutDictionary respondsToSelector:@selector(objectForKey:)]) {
        identifier = ((id (*)(id, SEL, id))objc_msgSend)(layoutDictionary, @selector(objectForKey:), @"identifier");
    }

    if (!identifier || identifier == [NSNull null] ||
        ([identifier isKindOfClass:[NSString class]] && [identifier length] == 0)) {
        id className = [layoutDictionary respondsToSelector:@selector(objectForKey:)]
            ? ((id (*)(id, SEL, id))objc_msgSend)(layoutDictionary, @selector(objectForKey:), @"className")
            : nil;
        SpliceKit_log(@"[DualTimeline] Skipping existing-module restore lookup for layout without identifier (class=%@)",
                      className ?: @"");
        return nil;
    }

    if (sOriginalLayoutManagerExistingModuleFromLayout) {
        return ((id (*)(id, SEL, id))sOriginalLayoutManagerExistingModuleFromLayout)(self, _cmd, layoutDictionary);
    }
    return nil;
}

id SpliceKit_dualTimelineSecondaryEditorContainer(BOOL createIfNeeded) {
    id existing = SpliceKit_dualTimelineLookupInstalledContainer(kSpliceKitDualEditorContainerID);
    if (existing) {
        SpliceKit_dualTimelineTrackSecondaryWindowModule(existing);
        SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(existing);
        return existing;
    }
    if (!createIfNeeded) {
        return existing;
    }

    id appController = SpliceKit_dualTimelineAppController();
    if (!appController) return nil;

    SEL createSel = NSSelectorFromString(@"editorContainerWithID:createIfNeeded:withFrame:");
    if (![appController respondsToSelector:createSel]) {
        return nil;
    }

    CGRect frame = SpliceKit_dualTimelineDefaultFrame();
    id container = ((id (*)(id, SEL, id, BOOL, CGRect))objc_msgSend)(
        appController, createSel, kSpliceKitDualEditorContainerID, YES, frame);
    if (container) {
        SpliceKit_dualTimelineTrackSecondaryWindowModule(container);
        SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(container);
        SpliceKit_log(@"[DualTimeline] Secondary editor container ready");
    }
    return container;
}

NSDictionary *SpliceKit_dualTimelineStatus(void) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
        id secondary = SpliceKit_dualTimelineSecondaryEditorContainer(NO);
        id focused = SpliceKit_dualTimelineFocusedEditorContainer();

        result = @{
            @"secondaryIdentifier": kSpliceKitDualEditorContainerID,
            @"focusedPane": SpliceKit_dualTimelineIdentifierForContainer(focused) ?: @"",
            @"primary": SpliceKit_dualTimelineContainerInfo(primary, @"primary"),
            @"secondary": SpliceKit_dualTimelineContainerInfo(secondary, @"secondary"),
        };
    });
    return result ?: @{@"error": @"Failed to inspect dual timeline state"};
}

NSDictionary *SpliceKit_dualTimelineOpen(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        id sourceContainer = SpliceKit_dualTimelineSourceContainerForParams(params);
        id sourceEditor = SpliceKit_dualTimelineEditorModuleForContainer(sourceContainer);
        id sourceSequence = SpliceKit_dualTimelineSequenceForEditor(sourceEditor);
        if (!sourceSequence) {
            result = @{@"error": @"No source sequence available for the dual timeline"};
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
            @"action": @"open",
            @"source": SpliceKit_dualTimelineIdentifierForContainer(sourceContainer) ?: @"",
            @"focusedPane": focusSecondary ? @"secondary" : @"primary",
            @"secondary": SpliceKit_dualTimelineContainerInfo(secondary, @"secondary"),
        };
    });
    return result ?: @{@"error": @"Failed to open the secondary timeline"};
}

NSDictionary *SpliceKit_dualTimelineFocus(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        NSString *pane = [params[@"pane"] isKindOfClass:[NSString class]] ? params[@"pane"] : @"primary";
        id container = [pane isEqualToString:@"secondary"]
            ? SpliceKit_dualTimelineSecondaryEditorContainer(NO)
            : SpliceKit_dualTimelinePrimaryEditorContainer();
        if (!container) {
            result = @{@"error": [NSString stringWithFormat:@"No %@ editor container is available", pane]};
            return;
        }

        SpliceKit_dualTimelineFocusWindowForContainer(container);
        result = @{
            @"status": @"ok",
            @"action": @"focus",
            @"pane": pane,
            @"focusedPane": SpliceKit_dualTimelineIdentifierForContainer(container) ?: pane,
        };
    });
    return result ?: @{@"error": @"Failed to focus the requested timeline"};
}

NSDictionary *SpliceKit_dualTimelineClose(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        id secondary = SpliceKit_dualTimelineSecondaryEditorContainer(NO);
        if (!secondary) {
            result = @{@"status": @"ok", @"action": @"close", @"message": @"Secondary timeline is already closed"};
            return;
        }

        id window = SpliceKit_dualTimelineWindowForContainer(secondary);
        if (window && [window respondsToSelector:@selector(close)]) {
            ((void (*)(id, SEL))objc_msgSend)(window, @selector(close));
        }
        sSecondaryContentBrowserModule = nil;
        sSecondaryRootWindowModule = nil;

        id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
        BOOL focusPrimary = params[@"focusPrimary"] ? [params[@"focusPrimary"] boolValue] : YES;
        if (focusPrimary && primary) {
            SpliceKit_dualTimelineFocusWindowForContainer(primary);
        } else if (sFocusedEditorContainer == secondary) {
            sFocusedEditorContainer = primary;
        }

        result = @{
            @"status": @"ok",
            @"action": @"close",
            @"focusedPane": primary ? @"primary" : @"",
        };
    });
    return result ?: @{@"error": @"Failed to close the secondary timeline"};
}
