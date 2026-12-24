//
//  SpliceKitSectionsBar.m
//  Installs a thin bar above FCP's timeline that shows color-coded song sections and
//  handles bridge requests.
//

#import "SpliceKitSectionsBarInternal.h"

#pragma mark - Installation into FCP's View Hierarchy
static BOOL sSectionsBarInstalled = NO;
static NSPanel *sSectionsPanel = nil;
static NSArray *sParentWindowObservers;

static BOOL SpliceKit_findTimelineContextInView(NSView *view,
                                                NSInteger depth,
                                                NSView **timelineViewOut,
                                                NSClipView **clipViewOut,
                                                NSView **scrollViewOut) {
    if (!view || depth > 20) return NO;

    NSString *className = NSStringFromClass([view class]);
    if ([className isEqualToString:@"FFProTimelineView"]) {
        if (timelineViewOut) *timelineViewOut = view;
        if ([view.superview isKindOfClass:[NSClipView class]]) {
            NSClipView *clipView = (NSClipView *)view.superview;
            if (clipViewOut) *clipViewOut = clipView;
            if (scrollViewOut) *scrollViewOut = clipView.superview;
        }
        return YES;
    }

    for (NSView *subview in view.subviews) {
        if (SpliceKit_findTimelineContextInView(subview,
                                                depth + 1,
                                                timelineViewOut,
                                                clipViewOut,
                                                scrollViewOut)) {
            return YES;
        }
    }

    return NO;
}

static void SpliceKit_updateSectionsPanelPosition(void) {
    if (!sSectionsPanel || !sSectionsBarInstalled) return;

    NSWindow *parentWindow = sSectionsPanel.parentWindow;
    if (!parentWindow) return;

    // Find the scroll view containing the timeline
    NSView *scrollView = nil;
    SpliceKit_findTimelineContextInView(parentWindow.contentView,
                                        0,
                                        NULL,
                                        NULL,
                                        &scrollView);
    if (!scrollView) return;

    // Position the panel at the top of the scroll view in screen coordinates
    NSRect scrollScreenFrame = [scrollView convertRect:scrollView.bounds toView:nil];
    scrollScreenFrame = [parentWindow convertRectToScreen:scrollScreenFrame];

    NSRect panelFrame = NSMakeRect(
        scrollScreenFrame.origin.x,
        scrollScreenFrame.origin.y + scrollScreenFrame.size.height - kSectionsBarHeight,
        scrollScreenFrame.size.width,
        kSectionsBarHeight
    );
    [sSectionsPanel setFrame:panelFrame display:YES];
}

static void SpliceKit_installSectionsBar(void) {
    if (sSectionsBarInstalled) return;

    NSWindow *parentWindow = nil;
    for (NSWindow *w in [NSApp windows]) {
        if ([NSStringFromClass([w class]) containsString:@"PEWindow"]) {
            parentWindow = w;
            break;
        }
    }
    if (!parentWindow) {
        SpliceKit_log(@"[Sections] PEWindow not found");
        return;
    }

    NSView *timelineView = nil;
    NSClipView *clipView = nil;
    NSView *scrollView = nil;
    SpliceKit_findTimelineContextInView(parentWindow.contentView, 0, &timelineView, &clipView, &scrollView);
    if (!timelineView || !scrollView) {
        SpliceKit_log(@"[Sections] FFProTimelineView not found");
        return;
    }

    SpliceKitSectionsBarView *bar = [SpliceKitSectionsBarView shared];
    bar.timelineView = timelineView;
    bar.clipView = clipView;

    NSRect scrollScreenFrame = [scrollView convertRect:scrollView.bounds toView:nil];
    scrollScreenFrame = [parentWindow convertRectToScreen:scrollScreenFrame];
    NSRect panelFrame = NSMakeRect(scrollScreenFrame.origin.x,
                                  NSMaxY(scrollScreenFrame) - kSectionsBarHeight,
                                  scrollScreenFrame.size.width, kSectionsBarHeight);
    sSectionsPanel = [[NSPanel alloc] initWithContentRect:panelFrame
                                               styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                 backing:NSBackingStoreBuffered defer:NO];
    sSectionsPanel.level = NSNormalWindowLevel;
    sSectionsPanel.backgroundColor = [NSColor clearColor];
    sSectionsPanel.opaque = NO;
    sSectionsPanel.hasShadow = NO;
    sSectionsPanel.ignoresMouseEvents = NO;
    sSectionsPanel.acceptsMouseMovedEvents = YES;
    sSectionsPanel.floatingPanel = YES;
    sSectionsPanel.becomesKeyOnlyIfNeeded = YES;
    sSectionsPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                        NSWindowCollectionBehaviorTransient;

    bar.frame = NSMakeRect(0, 0, panelFrame.size.width, kSectionsBarHeight);
    bar.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    sSectionsPanel.contentView = bar;
    [parentWindow addChildWindow:sSectionsPanel ordered:NSWindowAbove];
    [sSectionsPanel orderFront:nil];
    [bar startObserving];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    NSOperationQueue *queue = [NSOperationQueue mainQueue];
    void (^reposition)(NSNotification *) = ^(__unused NSNotification *note) {
        SpliceKit_updateSectionsPanelPosition();
    };
    sParentWindowObservers = @[
        [center addObserverForName:NSWindowDidResizeNotification object:parentWindow queue:queue usingBlock:reposition],
        [center addObserverForName:NSWindowDidMoveNotification object:parentWindow queue:queue usingBlock:reposition],
    ];

    sSectionsBarInstalled = YES;
    SpliceKit_log(@"[Sections] Panel installed at %@", NSStringFromRect(panelFrame));
}

#pragma mark - Bridge Handlers
NSDictionary *SpliceKit_handleSectionsShow(NSDictionary *params) {
    NSArray *sections = params[@"sections"];
    if (sections && ![sections isKindOfClass:[NSArray class]]) return @{@"error": @"sections must be an array"};
    for (NSDictionary *entry in sections) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSNumber *start = SpliceKit_jsonNumber(entry[@"start"]), *end = SpliceKit_jsonNumber(entry[@"end"]);
        if (!start || !end || end.doubleValue <= start.doubleValue ||
            !isfinite(end.doubleValue - start.doubleValue)) {
            return @{@"error": @"Each section needs finite start and end times, with end > start"};
        }
    }
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        SpliceKit_installSectionsBar();
        SpliceKitSectionsBarView *bar = [SpliceKitSectionsBarView shared];
        if (sections.count > 0) {
            [bar setSectionsFromArray:sections];
            [bar saveSections];
        } else {
            [bar loadSections];
        }
        result = @{@"status": @"ok", @"installed": @(sSectionsBarInstalled), @"sectionCount": @(bar.sections.count)};
    });
    return result ?: @{@"error": @"Final Cut Pro did not show the sections bar"};
}

NSDictionary *SpliceKit_handleSectionsHide(NSDictionary *params) {
    __block BOOL hidden = NO;
    SpliceKit_executeOnMainThread(^{
        if (!sSectionsBarInstalled) return;
        sSectionsBarInstalled = NO;
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        for (id observer in sParentWindowObservers) [center removeObserver:observer];
        sParentWindowObservers = nil;
        [[SpliceKitSectionsBarView shared] stopObserving];
        if (sSectionsPanel) {
            [sSectionsPanel.parentWindow removeChildWindow:sSectionsPanel];
            [sSectionsPanel orderOut:nil];
            sSectionsPanel = nil;
        }
        hidden = YES;
    });

    return @{@"status": @"ok", @"message": hidden ? @"hidden" : @"not installed"};
}

NSDictionary *SpliceKit_handleSectionsSetColor(NSDictionary *params) {
    NSString *sectionId = SpliceKit_jsonString(params[@"id"]);
    NSString *label = SpliceKit_jsonString(params[@"label"]);
    if ((params[@"id"] && !sectionId) || (params[@"label"] && !label))
        return @{@"error": @"id and label must be strings"};
    NSColor *nsColor = [SpliceKitSection colorFromDict:params[@"color"]];
    if (!nsColor) return @{@"error": @"color requires finite r, g, b components"};

    __block BOOL found = NO;
    SpliceKit_executeOnMainThread(^{
        for (SpliceKitSection *sec in [SpliceKitSectionsBarView shared].sections) {
            BOOL match = NO;
            if (sectionId && [sec.sectionId isEqualToString:sectionId]) match = YES;
            if (!match && label && [sec.label caseInsensitiveCompare:label] == NSOrderedSame) match = YES;
            if (match) {
                sec.color = nsColor;
                found = YES;
            }
        }
        if (found) {
            [[SpliceKitSectionsBarView shared] setNeedsDisplay:YES];
            [[SpliceKitSectionsBarView shared] saveSections];
        }
    });

    return found ? @{@"status": @"ok"} : @{@"error": @"section not found"};
}

NSDictionary *SpliceKit_handleSectionsAdd(NSDictionary *params) {
    SpliceKitSection *sec = [SpliceKitSection fromDict:params];
    if (!sec) return @{@"error": @"Each section needs finite start and end times, with end > start"};
    if (params[@"color"] && ![SpliceKitSection colorFromDict:params[@"color"]])
        return @{@"error": @"color requires finite r, g, b components"};
    if (params[@"id"]) sec.sectionId = [[NSUUID UUID] UUIDString];

    SpliceKit_executeOnMainThread(^{
        BOOL wasInstalled = sSectionsBarInstalled;
        SpliceKit_installSectionsBar();
        SpliceKitSectionsBarView *bar = [SpliceKitSectionsBarView shared];
        if (!wasInstalled && sSectionsBarInstalled) [bar loadSections];
        [bar.sections addObject:sec];
        [bar.sections sortUsingComparator:^NSComparisonResult(SpliceKitSection *a, SpliceKitSection *b) {
            return a.startTime < b.startTime ? NSOrderedAscending : NSOrderedDescending;
        }];
        [bar setNeedsDisplay:YES];
        [bar saveSections];
    });

    return @{@"status": @"ok", @"id": sec.sectionId, @"label": sec.label};
}

NSDictionary *SpliceKit_handleSectionsRemove(NSDictionary *params) {
    NSString *sectionId = SpliceKit_jsonString(params[@"id"]);
    NSString *label = SpliceKit_jsonString(params[@"label"]);
    if ((params[@"id"] && !sectionId) || (params[@"label"] && !label))
        return @{@"error": @"id and label must be strings"};
    NSNumber *allValue = SpliceKit_jsonNumber(params[@"all"]);
    if (params[@"all"] && !allValue) return @{@"error": @"all must be a boolean"};
    BOOL all = allValue.boolValue;

    __block NSUInteger removed = 0;
    SpliceKit_executeOnMainThread(^{
        SpliceKitSectionsBarView *bar = [SpliceKitSectionsBarView shared];
        if (all) {
            removed = bar.sections.count;
            [bar.sections removeAllObjects];
        } else {
            NSMutableArray *toRemove = [NSMutableArray array];
            for (SpliceKitSection *sec in bar.sections) {
                if (sectionId && [sec.sectionId isEqualToString:sectionId]) [toRemove addObject:sec];
                else if (label && [sec.label caseInsensitiveCompare:label] == NSOrderedSame) [toRemove addObject:sec];
            }
            removed = toRemove.count;
            [bar.sections removeObjectsInArray:toRemove];
        }
        [bar setNeedsDisplay:YES];
        [bar saveSections];
    });

    return @{@"status": @"ok", @"removed": @(removed)};
}

NSDictionary *SpliceKit_handleSectionsGet(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        result = @{
            @"status": @"ok",
            @"installed": @(sSectionsBarInstalled),
            @"sections": [[SpliceKitSectionsBarView shared] sectionsAsArray],
        };
    });
    return result ?: @{@"error": @"Final Cut Pro did not read the sections bar"};
}
