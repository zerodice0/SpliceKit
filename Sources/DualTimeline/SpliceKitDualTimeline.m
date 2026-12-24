//
//  SpliceKitDualTimeline.m
//  Tracks which Final Cut Pro editor container owns the key window and first
//  responder chain so commands reach the focused editor. Installs the dual
//  timeline swizzles.
//

#import "SpliceKitDualTimelineInternal.h"

NSString * const kSpliceKitDualEditorContainerID = @"SKDualEditorContainer";

static IMP sOriginalActiveEditorContainer = NULL;
static IMP sOriginalEditorContainerFirstResponderChanged = NULL;
static IMP sOriginalEditorContainerWindowDidBecomeKey = NULL;

// Track whether the dual timeline swizzles were fully installed.
// Code that walks the focus chain (e.g. getActiveTimelineModule) must
// check this before calling into the dual timeline functions.
static BOOL sDualTimelineInstalled = NO;

__weak id sFocusedEditorContainer = nil;

id SpliceKit_dualTimelineAppController(void) {
    id app = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("NSApplication"), @selector(sharedApplication));
    return app ? ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate)) : nil;
}

NSString *SpliceKit_dualTimelineIdentifierForContainer(id container) {
    if (!container) return nil;

    SEL identifierSel = NSSelectorFromString(@"identifier");
    if ([container respondsToSelector:identifierSel]) {
        id identifier = ((id (*)(id, SEL))objc_msgSend)(container, identifierSel);
        if ([identifier isKindOfClass:[NSString class]]) {
            return identifier;
        }
    }

    @try {
        id identifier = [container valueForKey:@"identifier"];
        if ([identifier isKindOfClass:[NSString class]]) {
            return identifier;
        }
    } @catch (__unused NSException *e) {
    }

    return nil;
}

id SpliceKit_dualTimelineEditorModuleForContainer(id container) {
    if (!container) return nil;
    SEL editorModuleSel = NSSelectorFromString(@"editorModule");
    return [container respondsToSelector:editorModuleSel]
        ? ((id (*)(id, SEL))objc_msgSend)(container, editorModuleSel)
        : nil;
}

id SpliceKit_dualTimelineTimelineModuleForContainer(id container) {
    if (!container) return nil;
    SEL timelineModuleSel = NSSelectorFromString(@"timelineModule");
    if ([container respondsToSelector:timelineModuleSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(container, timelineModuleSel);
    }
    return SpliceKit_dualTimelineEditorModuleForContainer(container);
}

id SpliceKit_dualTimelineWindowForContainer(id container) {
    if (!container) return nil;
    SEL windowSel = NSSelectorFromString(@"window");
    if ([container respondsToSelector:windowSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(container, windowSel);
    }

    id view = ((id (*)(id, SEL))objc_msgSend)(container, @selector(view));
    return view ? ((id (*)(id, SEL))objc_msgSend)(view, @selector(window)) : nil;
}

static id SpliceKit_dualTimelineOriginalActiveEditorContainer(id appController) {
    if (appController && sOriginalActiveEditorContainer) {
        return ((id (*)(id, SEL))sOriginalActiveEditorContainer)(appController, @selector(activeEditorContainer));
    }

    if (appController && [appController respondsToSelector:NSSelectorFromString(@"mainEditorContainer")]) {
        return ((id (*)(id, SEL))objc_msgSend)(appController, NSSelectorFromString(@"mainEditorContainer"));
    }

    return nil;
}

static BOOL SpliceKit_dualTimelineContainerOwnsActiveModule(id container) {
    if (!container) return NO;

    id window = SpliceKit_dualTimelineWindowForContainer(container);
    if (!window || ![window respondsToSelector:NSSelectorFromString(@"activeModule")]) {
        return YES;
    }

    id activeModule = ((id (*)(id, SEL))objc_msgSend)(window, NSSelectorFromString(@"activeModule"));
    SEL ancestorSel = NSSelectorFromString(@"isAncestorOfModule:");
    if ([container respondsToSelector:ancestorSel]) {
        return ((BOOL (*)(id, SEL, id))objc_msgSend)(container, ancestorSel, activeModule);
    }

    return YES;
}

static BOOL SpliceKit_dualTimelineIsUsableContainer(id container) {
    if (!container) return NO;
    if (!SpliceKit_dualTimelineEditorModuleForContainer(container)) return NO;

    id window = SpliceKit_dualTimelineWindowForContainer(container);
    if (window && [window respondsToSelector:@selector(isVisible)] &&
        !((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isVisible))) {
        return NO;
    }

    return YES;
}

id SpliceKit_dualTimelineLookupInstalledContainer(NSString *identifier) {
    if (identifier.length == 0) return nil;

    Class lkViewModuleClass = objc_getClass("LKViewModule");
    SEL installedSel = NSSelectorFromString(@"installedModuleWithIdentifier:");
    if (!lkViewModuleClass || ![lkViewModuleClass respondsToSelector:installedSel]) {
        return nil;
    }

    return ((id (*)(id, SEL, id))objc_msgSend)((id)lkViewModuleClass, installedSel, identifier);
}

void SpliceKit_dualTimelineSetFocusedContainer(id container, BOOL rebindEditorState) {
    if (!container) return;
    sFocusedEditorContainer = container;

    if (!rebindEditorState) return;

    id editorModule = SpliceKit_dualTimelineEditorModuleForContainer(container);
    SEL makeActiveSel = NSSelectorFromString(@"_makeEditorActive:");
    if (editorModule && [container respondsToSelector:makeActiveSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(container, makeActiveSel, editorModule);
    }

    if (editorModule) {
        Class numericEntryManagerClass = objc_getClass("PENumericEntryManager");
        SEL sharedSel = NSSelectorFromString(@"sharedNumericEntryManager");
        SEL setActiveSel = NSSelectorFromString(@"setActiveModule:");
        if (numericEntryManagerClass && [numericEntryManagerClass respondsToSelector:sharedSel]) {
            id manager = ((id (*)(id, SEL))objc_msgSend)((id)numericEntryManagerClass, sharedSel);
            if (manager && [manager respondsToSelector:setActiveSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(manager, setActiveSel, editorModule);
            }
        }
    }

    SEL footerSel = NSSelectorFromString(@"focusChangedUpdateTimelineFooterString");
    if ([container respondsToSelector:footerSel]) {
        ((void (*)(id, SEL))objc_msgSend)(container, footerSel);
    }
}

static id SpliceKit_dualTimelineSwizzledActiveEditorContainer(id self, SEL _cmd) {
    id focused = sFocusedEditorContainer;
    if (SpliceKit_dualTimelineIsUsableContainer(focused)) {
        id focusedWindow = SpliceKit_dualTimelineWindowForContainer(focused);
        BOOL keyWindow = focusedWindow && [focusedWindow respondsToSelector:@selector(isKeyWindow)]
            ? ((BOOL (*)(id, SEL))objc_msgSend)(focusedWindow, @selector(isKeyWindow))
            : NO;
        if (keyWindow || SpliceKit_dualTimelineContainerOwnsActiveModule(focused)) {
            return focused;
        }
    }

    id secondary = SpliceKit_dualTimelineLookupInstalledContainer(kSpliceKitDualEditorContainerID);
    if (SpliceKit_dualTimelineIsUsableContainer(secondary)) {
        id secondaryWindow = SpliceKit_dualTimelineWindowForContainer(secondary);
        if (secondaryWindow && [secondaryWindow respondsToSelector:@selector(isKeyWindow)] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(secondaryWindow, @selector(isKeyWindow))) {
            sFocusedEditorContainer = secondary;
            return secondary;
        }
    }

    id original = SpliceKit_dualTimelineOriginalActiveEditorContainer(self);
    if (SpliceKit_dualTimelineIsUsableContainer(original)) {
        sFocusedEditorContainer = original;
    }
    return original;
}

static void SpliceKit_dualTimelineSwizzledFirstResponderChanged(id self, SEL _cmd, id sender) {
    if (sOriginalEditorContainerFirstResponderChanged) {
        ((void (*)(id, SEL, id))sOriginalEditorContainerFirstResponderChanged)(self, _cmd, sender);
    }

    id window = SpliceKit_dualTimelineWindowForContainer(self);
    if (window && [window respondsToSelector:@selector(isKeyWindow)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isKeyWindow)) &&
        SpliceKit_dualTimelineContainerOwnsActiveModule(self) &&
        SpliceKit_dualTimelineEditorModuleForContainer(self)) {
        SpliceKit_dualTimelineSetFocusedContainer(self, NO);
    }
}

static void SpliceKit_dualTimelineSwizzledWindowDidBecomeKey(id self, SEL _cmd, id notification) {
    if (sOriginalEditorContainerWindowDidBecomeKey) {
        ((void (*)(id, SEL, id))sOriginalEditorContainerWindowDidBecomeKey)(self, _cmd, notification);
    }

    if (SpliceKit_dualTimelineEditorModuleForContainer(self)) {
        SpliceKit_dualTimelineSetFocusedContainer(self, YES);
    }
}

void SpliceKit_installDualTimeline(void) {
    Class appControllerClass = objc_getClass("PEAppController");
    Class editorContainerClass = objc_getClass("PEEditorContainerModule");
    Class mediaBrowserContainerClass = objc_getClass("PEMediaBrowserContainerModule");
    Class contentBrowserClass = objc_getClass("FFContentBrowserModule");
    Class windowModuleClass = objc_getClass("LKWindowModule");
    Class layoutManagerClass = objc_getClass("LKModuleLayoutManager");
    if (!appControllerClass || !editorContainerClass || !mediaBrowserContainerClass || !contentBrowserClass ||
        !windowModuleClass || !layoutManagerClass) {
        SpliceKit_log(@"[DualTimeline] Required classes missing — PEAppController=%@ PEEditorContainerModule=%@ PEMediaBrowserContainerModule=%@ FFContentBrowserModule=%@ LKWindowModule=%@ LKModuleLayoutManager=%@",
                      appControllerClass ? @"YES" : @"NO",
                      editorContainerClass ? @"YES" : @"NO",
                      mediaBrowserContainerClass ? @"YES" : @"NO",
                      contentBrowserClass ? @"YES" : @"NO",
                      windowModuleClass ? @"YES" : @"NO",
                      layoutManagerClass ? @"YES" : @"NO");
        return;
    }

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // The activeEditorContainer swizzle is the critical one — everything else
        // (focus tracking, constraint relaxation) depends on it.  If it fails, bail
        // rather than leaving partial state that corrupts the editor container path.
        sOriginalActiveEditorContainer = SpliceKit_swizzleMethod(
            appControllerClass, @selector(activeEditorContainer),
            (IMP)SpliceKit_dualTimelineSwizzledActiveEditorContainer);
        if (!sOriginalActiveEditorContainer) {
            SpliceKit_log(@"[DualTimeline] activeEditorContainer swizzle failed — aborting install");
            return;
        }

        sOriginalEditorContainerFirstResponderChanged = SpliceKit_swizzleMethod(
            editorContainerClass, NSSelectorFromString(@"firstResponderChanged:"),
            (IMP)SpliceKit_dualTimelineSwizzledFirstResponderChanged);
        sOriginalEditorContainerWindowDidBecomeKey = SpliceKit_swizzleMethod(
            editorContainerClass, NSSelectorFromString(@"windowDidBecomeKey:"),
            (IMP)SpliceKit_dualTimelineSwizzledWindowDidBecomeKey);
        sOriginalEditorContainerViewDidLoad = SpliceKit_swizzleMethod(
            editorContainerClass, @selector(viewDidLoad),
            (IMP)SpliceKit_dualTimelineSwizzledEditorContainerViewDidLoad);
        sOriginalMediaBrowserViewMinSize = SpliceKit_swizzleMethod(
            mediaBrowserContainerClass, @selector(viewMinSize),
            (IMP)SpliceKit_dualTimelineSwizzledMediaBrowserViewMinSize);
        sOriginalContentBrowserConstrainWidth = SpliceKit_swizzleMethod(
            contentBrowserClass, NSSelectorFromString(@"constrainWidth:"),
            (IMP)SpliceKit_dualTimelineSwizzledContentBrowserConstrainWidth);
        sOriginalContentBrowserViewDidLoad = SpliceKit_swizzleMethod(
            contentBrowserClass, @selector(viewDidLoad),
            (IMP)SpliceKit_dualTimelineSwizzledContentBrowserViewDidLoad);
        sOriginalWindowModuleShouldSaveToLayout = SpliceKit_swizzleMethod(
            windowModuleClass, @selector(shouldSaveToLayout),
            (IMP)SpliceKit_dualTimelineSwizzledWindowModuleShouldSaveToLayout);
        sOriginalLayoutManagerExistingModuleFromLayout = SpliceKit_swizzleMethod(
            layoutManagerClass, NSSelectorFromString(@"newExistingRegisteredModuleMatchingLayoutDictionary:"),
            (IMP)SpliceKit_dualTimelineSwizzledExistingModuleFromLayoutDictionary);

        id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
        if (primary) {
            sFocusedEditorContainer = primary;
            SpliceKit_dualTimelineRelaxBrowserWidthConstraintsForContainer(primary);
        }
        sDualTimelineInstalled = YES;
        SpliceKit_log(@"[DualTimeline] Installed focused editor routing swizzles");
    });
}

BOOL SpliceKit_isDualTimelineInstalled(void) {
    return sDualTimelineInstalled;
}

NSString *SpliceKit_dualTimelineSecondaryIdentifier(void) {
    return kSpliceKitDualEditorContainerID;
}

id SpliceKit_dualTimelineFocusedEditorContainer(void) {
    id focused = sFocusedEditorContainer;
    if (SpliceKit_dualTimelineIsUsableContainer(focused)) {
        return focused;
    }

    id secondary = SpliceKit_dualTimelineSecondaryEditorContainer(NO);
    id secondaryWindow = SpliceKit_dualTimelineWindowForContainer(secondary);
    if (secondaryWindow && [secondaryWindow respondsToSelector:@selector(isKeyWindow)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(secondaryWindow, @selector(isKeyWindow))) {
        sFocusedEditorContainer = secondary;
        return secondary;
    }

    id primary = SpliceKit_dualTimelinePrimaryEditorContainer();
    if (primary) {
        sFocusedEditorContainer = primary;
    }
    return primary;
}

id SpliceKit_dualTimelinePrimaryEditorContainer(void) {
    id appController = SpliceKit_dualTimelineAppController();
    if (!appController) return nil;

    SEL mainEditorContainerSel = NSSelectorFromString(@"mainEditorContainer");
    if ([appController respondsToSelector:mainEditorContainerSel]) {
        id container = ((id (*)(id, SEL))objc_msgSend)(appController, mainEditorContainerSel);
        if (container) return container;
    }

    return SpliceKit_dualTimelineOriginalActiveEditorContainer(appController);
}
