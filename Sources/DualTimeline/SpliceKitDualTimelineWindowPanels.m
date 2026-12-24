//
//  SpliceKitDualTimelineWindowPanels.m
//  Manages browser widths and the subpanels available in the timeline window.
//

#import "SpliceKitDualTimelineInternal.h"

static const CGFloat kSpliceKitDualTimelineSecondaryBrowserMinimumCanvasWidth = 120.0;
static const CGFloat kSpliceKitDualTimelineSecondaryBrowserPaneMinimumWidth = 220.0;
static const CGFloat kSpliceKitDualTimelineSecondaryBrowserPaneMaximumWidth = 2400.0;

IMP sOriginalEditorContainerViewDidLoad = NULL;
IMP sOriginalMediaBrowserViewMinSize = NULL;
IMP sOriginalContentBrowserConstrainWidth = NULL;
IMP sOriginalContentBrowserViewDidLoad = NULL;

__weak id sSecondaryContentBrowserModule = nil;

static NSView *SpliceKit_dualTimelineOuterBrowserHostViewForContainer(id container) {
    if (!container) return nil;

    id browserView = nil;
    @try {
        browserView = [container valueForKey:@"_browserView"];
    } @catch (__unused NSException *e) {
    }

    return [browserView isKindOfClass:[NSView class]] ? browserView : nil;
}

static id SpliceKit_dualTimelineEditorSplitViewForContainer(id container) {
    if (!container) return nil;

    id splitView = nil;
    @try {
        splitView = [container valueForKey:@"_timelineAndIndexSplitView"];
    } @catch (__unused NSException *e) {
    }

    return splitView;
}

static BOOL SpliceKit_dualTimelineModuleBelongsToSecondaryWindow(id module) {
    if (!module) return NO;

    id view = [module respondsToSelector:@selector(view)]
        ? ((id (*)(id, SEL))objc_msgSend)(module, @selector(view))
        : nil;
    id window = view && [view respondsToSelector:@selector(window)]
        ? ((id (*)(id, SEL))objc_msgSend)(view, @selector(window))
        : nil;
    id windowController = window && [window respondsToSelector:@selector(windowController)]
        ? ((id (*)(id, SEL))objc_msgSend)(window, @selector(windowController))
        : nil;
    id rootModule = [windowController respondsToSelector:NSSelectorFromString(@"rootModule")]
        ? ((id (*)(id, SEL))objc_msgSend)(windowController, NSSelectorFromString(@"rootModule"))
        : nil;
    return SpliceKit_dualTimelineWindowModuleIsSecondary(rootModule);
}

static id SpliceKit_dualTimelineBrowserSplitView(id browserModule) {
    if (!browserModule) return nil;
    SEL splitViewSel = NSSelectorFromString(@"splitView");
    return [browserModule respondsToSelector:splitViewSel]
        ? ((id (*)(id, SEL))objc_msgSend)(browserModule, splitViewSel)
        : nil;
}

static BOOL SpliceKit_dualTimelineBrowserModuleBelongsToSecondaryWindow(id browserModule) {
    if (!browserModule) return NO;
    if (browserModule == sSecondaryContentBrowserModule) return YES;

    id view = [browserModule respondsToSelector:@selector(view)]
        ? ((id (*)(id, SEL))objc_msgSend)(browserModule, @selector(view))
        : nil;
    id window = view && [view respondsToSelector:@selector(window)]
        ? ((id (*)(id, SEL))objc_msgSend)(view, @selector(window))
        : nil;
    id windowController = window && [window respondsToSelector:@selector(windowController)]
        ? ((id (*)(id, SEL))objc_msgSend)(window, @selector(windowController))
        : nil;
    id rootModule = [windowController respondsToSelector:NSSelectorFromString(@"rootModule")]
        ? ((id (*)(id, SEL))objc_msgSend)(windowController, NSSelectorFromString(@"rootModule"))
        : nil;

    if (SpliceKit_dualTimelineWindowModuleIsSecondary(rootModule)) {
        sSecondaryContentBrowserModule = browserModule;
        return YES;
    }

    return NO;
}

static id SpliceKit_dualTimelineWrappedContentBrowserModuleForContainer(id container) {
    SEL browserSel = NSSelectorFromString(@"browserModule");
    id browserModule = [container respondsToSelector:browserSel]
        ? ((id (*)(id, SEL))objc_msgSend)(container, browserSel)
        : nil;
    if (!browserModule) return nil;

    if ([browserModule isKindOfClass:objc_getClass("FFContentBrowserModule")]) {
        return browserModule;
    }

    id wrapped = nil;
    @try {
        wrapped = [browserModule valueForKey:@"_contentBrowserModule"];
    } @catch (__unused NSException *e) {
    }
    return wrapped ?: browserModule;
}

static void SpliceKit_dualTimelineRelaxBrowserWidthConstraints(id browserModule) {
    id splitView = SpliceKit_dualTimelineBrowserSplitView(browserModule);
    if (!splitView || ![splitView respondsToSelector:@selector(subviews)]) return;

    NSArray *subviews = ((id (*)(id, SEL))objc_msgSend)(splitView, @selector(subviews));
    if (![subviews isKindOfClass:[NSArray class]] || subviews.count < 2) return;

    NSView *contentView = subviews[1];
    if (![contentView isKindOfClass:[NSView class]]) return;

    for (NSLayoutConstraint *constraint in contentView.constraints) {
        BOOL widthMinimum = constraint.firstItem == contentView &&
            constraint.firstAttribute == NSLayoutAttributeWidth &&
            constraint.relation == NSLayoutRelationGreaterThanOrEqual &&
            constraint.secondItem == nil;
        if (widthMinimum && constraint.constant > kSpliceKitDualTimelineSecondaryBrowserMinimumCanvasWidth) {
            constraint.constant = kSpliceKitDualTimelineSecondaryBrowserMinimumCanvasWidth;
        }
    }

    if ([splitView respondsToSelector:@selector(layoutSubtreeIfNeeded)]) {
        ((void (*)(id, SEL))objc_msgSend)(splitView, @selector(layoutSubtreeIfNeeded));
    }
    [contentView layoutSubtreeIfNeeded];
}

void SpliceKit_dualTimelineRelaxBrowserWidthConstraintsForContainer(id container) {
    if (!container) return;

    id browserModule = SpliceKit_dualTimelineWrappedContentBrowserModuleForContainer(container);
    if (!browserModule) return;

    if ([SpliceKit_dualTimelineIdentifierForContainer(container) isEqualToString:kSpliceKitDualEditorContainerID]) {
        sSecondaryContentBrowserModule = browserModule;
    }
    SpliceKit_dualTimelineRelaxBrowserWidthConstraints(browserModule);
}

void SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(id container) {
    if (!container) return;
    NSString *containerIdentifier = SpliceKit_dualTimelineIdentifierForContainer(container) ?: @"";
    if (![containerIdentifier isEqualToString:kSpliceKitDualEditorContainerID]) {
        return;
    }

    NSView *browserView = SpliceKit_dualTimelineOuterBrowserHostViewForContainer(container);
    if (!browserView) return;

    for (NSLayoutConstraint *constraint in browserView.constraints) {
        BOOL widthConstraint = constraint.firstItem == browserView &&
            constraint.firstAttribute == NSLayoutAttributeWidth &&
            constraint.secondItem == nil;
        if (!widthConstraint) continue;

        if (constraint.relation == NSLayoutRelationGreaterThanOrEqual &&
            constraint.constant > kSpliceKitDualTimelineSecondaryBrowserPaneMinimumWidth) {
            constraint.constant = kSpliceKitDualTimelineSecondaryBrowserPaneMinimumWidth;
        } else if (constraint.relation == NSLayoutRelationLessThanOrEqual &&
                   constraint.constant < kSpliceKitDualTimelineSecondaryBrowserPaneMaximumWidth) {
            constraint.constant = kSpliceKitDualTimelineSecondaryBrowserPaneMaximumWidth;
        }
    }

    id splitView = SpliceKit_dualTimelineEditorSplitViewForContainer(container);
    if ([splitView respondsToSelector:@selector(layoutSubtreeIfNeeded)]) {
        ((void (*)(id, SEL))objc_msgSend)(splitView, @selector(layoutSubtreeIfNeeded));
    }
    [browserView layoutSubtreeIfNeeded];
}

static BOOL SpliceKit_dualTimelineContainerSubmoduleVisible(id container, id submodule) {
    if (!container || !submodule) return NO;

    SEL isVisibleSel = NSSelectorFromString(@"isSubmoduleVisible:");
    if ([container respondsToSelector:isVisibleSel]) {
        return ((BOOL (*)(id, SEL, id))objc_msgSend)(container, isVisibleSel, submodule);
    }

    SEL isHiddenSel = NSSelectorFromString(@"isSubmoduleHidden:");
    if ([container respondsToSelector:isHiddenSel]) {
        return !((BOOL (*)(id, SEL, id))objc_msgSend)(container, isHiddenSel, submodule);
    }

    if ([submodule respondsToSelector:@selector(isVisible)]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(submodule, @selector(isVisible));
    }
    if ([submodule respondsToSelector:@selector(isHidden)]) {
        return !((BOOL (*)(id, SEL))objc_msgSend)(submodule, @selector(isHidden));
    }

    return NO;
}

static NSDictionary *SpliceKit_dualTimelinePanelInfo(id container, NSString *panel, BOOL visible, NSDictionary *extra) {
    NSMutableDictionary *result = [@{
        @"status": @"ok",
        @"action": @"togglePanel",
        @"pane": SpliceKit_dualTimelineIdentifierForContainer(container) ?: @"",
        @"panel": panel ?: @"",
        @"visible": @(visible),
    } mutableCopy];
    [result addEntriesFromDictionary:extra ?: @{}];
    return result;
}

static NSDictionary *SpliceKit_dualTimelineToggleSubmodule(id container, id submodule, NSString *panel) {
    if (!container || !submodule) {
        return @{@"error": [NSString stringWithFormat:@"Secondary window does not expose %@", panel ?: @"that panel"]};
    }

    BOOL visible = SpliceKit_dualTimelineContainerSubmoduleVisible(container, submodule);
    SEL actionSel = visible ? NSSelectorFromString(@"hideSubmodule:") : NSSelectorFromString(@"unhideSubmodule:");
    if (![container respondsToSelector:actionSel]) {
        return @{@"error": [NSString stringWithFormat:@"Container cannot toggle %@", panel ?: @"that panel"]};
    }

    ((void (*)(id, SEL, id))objc_msgSend)(container, actionSel, submodule);
    SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(container);
    BOOL newVisible = SpliceKit_dualTimelineContainerSubmoduleVisible(container, submodule);
    return SpliceKit_dualTimelinePanelInfo(container, panel, newVisible, nil);
}

static NSDictionary *SpliceKit_dualTimelineToggleMediaBrowserMode(id container,
                                                                  NSInteger tag,
                                                                  NSString *panel)
{
    if (!container) {
        return @{@"error": @"No secondary editor container is available"};
    }

    SEL browserSel = NSSelectorFromString(@"browserModule");
    id browserModule = [container respondsToSelector:browserSel]
        ? ((id (*)(id, SEL))objc_msgSend)(container, browserSel)
        : nil;
    if (!browserModule) {
        return @{@"error": @"Secondary window does not expose a media browser"};
    }

    BOOL visible = SpliceKit_dualTimelineContainerSubmoduleVisible(container, browserModule);
    NSInteger currentMode = [browserModule respondsToSelector:NSSelectorFromString(@"currentEffectsMode")]
        ? ((NSInteger (*)(id, SEL))objc_msgSend)(browserModule, NSSelectorFromString(@"currentEffectsMode"))
        : -1;

    if (visible && currentMode == tag) {
        SEL hideSel = NSSelectorFromString(@"hideSubmodule:");
        if ([container respondsToSelector:hideSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(container, hideSel, browserModule);
        }
        SEL stateSel = NSSelectorFromString(@"setMediaBrowserButtonState:");
        if ([container respondsToSelector:stateSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(container, stateSel, NO);
        }
        return SpliceKit_dualTimelinePanelInfo(container, panel, NO, @{@"modeTag": @(tag)});
    }

    SEL unhideSel = NSSelectorFromString(@"unhideSubmodule:");
    if ([container respondsToSelector:unhideSel] && !visible) {
        ((void (*)(id, SEL, id))objc_msgSend)(container, unhideSel, browserModule);
    }

    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    item.tag = tag;
    SEL revealSel = NSSelectorFromString(@"revealMediaBrowserModeFromMenuTag:");
    if (![container respondsToSelector:revealSel]) {
        return @{@"error": @"Secondary container cannot reveal media browser modes"};
    }
    ((void (*)(id, SEL, id))objc_msgSend)(container, revealSel, item);

    SEL stateSel = NSSelectorFromString(@"setMediaBrowserButtonState:");
    if ([container respondsToSelector:stateSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(container, stateSel, YES);
    }

    SpliceKit_dualTimelineRelaxBrowserWidthConstraints(browserModule);
    SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(container);

    BOOL newVisible = SpliceKit_dualTimelineContainerSubmoduleVisible(container, browserModule);
    NSInteger newMode = [browserModule respondsToSelector:NSSelectorFromString(@"currentEffectsMode")]
        ? ((NSInteger (*)(id, SEL))objc_msgSend)(browserModule, NSSelectorFromString(@"currentEffectsMode"))
        : tag;
    return SpliceKit_dualTimelinePanelInfo(container, panel, newVisible, @{@"modeTag": @(newMode)});
}

double SpliceKit_dualTimelineSwizzledContentBrowserConstrainWidth(id self, SEL _cmd, double proposedWidth) {
    if (SpliceKit_dualTimelineBrowserModuleBelongsToSecondaryWindow(self)) {
        sSecondaryContentBrowserModule = self;
    }

    SpliceKit_dualTimelineRelaxBrowserWidthConstraints(self);

    id splitView = SpliceKit_dualTimelineBrowserSplitView(self);
    if (splitView && [splitView respondsToSelector:@selector(bounds)]) {
        NSRect bounds = ((NSRect (*)(id, SEL))objc_msgSend)(splitView, @selector(bounds));
        double maxWidth = NSWidth(bounds) - kSpliceKitDualTimelineSecondaryBrowserMinimumCanvasWidth;
        return fmin(proposedWidth, fmax(80.0, maxWidth));
    }

    if (sOriginalContentBrowserConstrainWidth) {
        return ((double (*)(id, SEL, double))sOriginalContentBrowserConstrainWidth)(self, _cmd, proposedWidth);
    }
    return proposedWidth;
}

void SpliceKit_dualTimelineSwizzledContentBrowserViewDidLoad(id self, SEL _cmd) {
    if (sOriginalContentBrowserViewDidLoad) {
        ((void (*)(id, SEL))sOriginalContentBrowserViewDidLoad)(self, _cmd);
    }
    SpliceKit_dualTimelineRelaxBrowserWidthConstraints(self);
}

void SpliceKit_dualTimelineSwizzledEditorContainerViewDidLoad(id self, SEL _cmd) {
    if (sOriginalEditorContainerViewDidLoad) {
        ((void (*)(id, SEL))sOriginalEditorContainerViewDidLoad)(self, _cmd);
    }

    SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(self);
}

CGSize SpliceKit_dualTimelineSwizzledMediaBrowserViewMinSize(id self, SEL _cmd) {
    if (SpliceKit_dualTimelineModuleBelongsToSecondaryWindow(self)) {
        return CGSizeMake(kSpliceKitDualTimelineSecondaryBrowserPaneMinimumWidth, 182.0);
    }

    if (sOriginalMediaBrowserViewMinSize) {
        return ((CGSize (*)(id, SEL))sOriginalMediaBrowserViewMinSize)(self, _cmd);
    }

    return CGSizeMake(383.0, 182.0);
}

NSDictionary *SpliceKit_dualTimelineTogglePanel(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        NSString *panel = [params[@"panel"] isKindOfClass:[NSString class]] ? params[@"panel"] : nil;
        if (panel.length == 0) {
            result = @{@"error": @"panel parameter required"};
            return;
        }

        NSString *pane = [params[@"pane"] isKindOfClass:[NSString class]] ? params[@"pane"] : @"secondary";
        id container = [pane isEqualToString:@"primary"]
            ? SpliceKit_dualTimelinePrimaryEditorContainer()
            : SpliceKit_dualTimelineSecondaryEditorContainer(NO);
        if (!container) {
            result = @{@"error": [NSString stringWithFormat:@"No %@ editor container is available", pane]};
            return;
        }

        if ([panel isEqualToString:@"browser"]) {
            id submodule = [container respondsToSelector:NSSelectorFromString(@"browserModule")]
                ? ((id (*)(id, SEL))objc_msgSend)(container, NSSelectorFromString(@"browserModule"))
                : nil;
            result = SpliceKit_dualTimelineToggleSubmodule(container, submodule, panel);
            SpliceKit_dualTimelineRelaxBrowserWidthConstraintsForContainer(container);
            return;
        }
        if ([panel isEqualToString:@"timelineIndex"]) {
            id submodule = [container respondsToSelector:NSSelectorFromString(@"timelineIndex")]
                ? ((id (*)(id, SEL))objc_msgSend)(container, NSSelectorFromString(@"timelineIndex"))
                : nil;
            result = SpliceKit_dualTimelineToggleSubmodule(container, submodule, panel);
            return;
        }
        if ([panel isEqualToString:@"audioMeters"]) {
            id submodule = [container respondsToSelector:NSSelectorFromString(@"audioMeterModule")]
                ? ((id (*)(id, SEL))objc_msgSend)(container, NSSelectorFromString(@"audioMeterModule"))
                : nil;
            result = SpliceKit_dualTimelineToggleSubmodule(container, submodule, panel);
            return;
        }
        if ([panel isEqualToString:@"effectsBrowser"]) {
            result = SpliceKit_dualTimelineToggleMediaBrowserMode(container, 0, panel);
            return;
        }
        if ([panel isEqualToString:@"transitionsBrowser"]) {
            result = SpliceKit_dualTimelineToggleMediaBrowserMode(container, 1, panel);
            return;
        }

        result = @{@"error": [NSString stringWithFormat:
            @"Unsupported dual timeline panel '%@'. Available: browser, timelineIndex, audioMeters, effectsBrowser, transitionsBrowser",
            panel]};
    });
    return result ?: @{@"error": @"Failed to toggle dual timeline panel"};
}
