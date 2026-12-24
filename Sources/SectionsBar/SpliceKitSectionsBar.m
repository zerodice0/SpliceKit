//
//  SpliceKitSectionsBar.m
//  Installs a thin bar above FCP's timeline that shows color-coded song sections and
//  handles bridge requests.
//

#import "SpliceKitSectionsBarInternal.h"

#pragma mark - Installation into FCP's View Hierarchy
static BOOL sSectionsBarInstalled = NO;
static NSPanel *sSectionsPanel = nil;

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

    NSWindow *parentWindow = nil;
    for (NSWindow *w in [NSApp windows]) {
        if ([NSStringFromClass([w class]) containsString:@"PEWindow"]) {
            parentWindow = w;
            break;
        }
    }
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

    SpliceKit_executeOnMainThread(^{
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

        // Find FFProTimelineView
        NSView *timelineView = nil;
        NSClipView *clipView = nil;
        NSView *scrollView = nil;
        SpliceKit_findTimelineContextInView(parentWindow.contentView,
                                            0,
                                            &timelineView,
                                            &clipView,
                                            &scrollView);

        if (!timelineView || !scrollView) {
            SpliceKit_log(@"[Sections] FFProTimelineView not found");
            return;
        }

        // Create the sections bar view
        SpliceKitSectionsBarView *bar = [SpliceKitSectionsBarView shared];
        bar.timelineView = timelineView;
        bar.clipView = clipView;

        // Create a borderless floating panel (like transcript/caption panels)
        // that sits exactly over the top of the timeline scroll area.
        NSRect scrollScreenFrame = [scrollView convertRect:scrollView.bounds toView:nil];
        scrollScreenFrame = [parentWindow convertRectToScreen:scrollScreenFrame];

        NSRect panelFrame = NSMakeRect(
            scrollScreenFrame.origin.x,
            scrollScreenFrame.origin.y + scrollScreenFrame.size.height - kSectionsBarHeight,
            scrollScreenFrame.size.width,
            kSectionsBarHeight
        );

        // Use a custom NSPanel subclass that accepts mouse events and can become key
        sSectionsPanel = [[NSPanel alloc] initWithContentRect:panelFrame
                                                    styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        sSectionsPanel.level = NSNormalWindowLevel; // same level as FCP window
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
        [bar loadSections];

        // Observe parent window resize/move to reposition the panel
        [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidResizeNotification
            object:parentWindow queue:nil usingBlock:^(NSNotification *note) {
            SpliceKit_updateSectionsPanelPosition();
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidMoveNotification
            object:parentWindow queue:nil usingBlock:^(NSNotification *note) {
            SpliceKit_updateSectionsPanelPosition();
        }];

        sSectionsBarInstalled = YES;
        SpliceKit_log(@"[Sections] Panel installed at %@", NSStringFromRect(panelFrame));
    });
}

#pragma mark - Bridge Handlers
NSDictionary *SpliceKit_handleSectionsShow(NSDictionary *params) {
    SpliceKit_installSectionsBar();

    NSArray *sections = params[@"sections"];
    if ([sections isKindOfClass:[NSArray class]] && sections.count > 0) {
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitSectionsBarView shared] setSectionsFromArray:sections];
            [[SpliceKitSectionsBarView shared] saveSections];
        });
    } else {
        // Try loading from saved state
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitSectionsBarView shared] loadSections];
        });
    }

    return @{
        @"status": @"ok",
        @"installed": @(sSectionsBarInstalled),
        @"sectionCount": @([SpliceKitSectionsBarView shared].sections.count),
    };
}

NSDictionary *SpliceKit_handleSectionsHide(NSDictionary *params) {
    if (!sSectionsBarInstalled) return @{@"status": @"ok", @"message": @"not installed"};

    SpliceKit_executeOnMainThread(^{
        if (sSectionsPanel) {
            [sSectionsPanel.parentWindow removeChildWindow:sSectionsPanel];
            [sSectionsPanel orderOut:nil];
            sSectionsPanel = nil;
        }
        sSectionsBarInstalled = NO;
    });

    return @{@"status": @"ok", @"message": @"hidden"};
}

NSDictionary *SpliceKit_handleSectionsSetColor(NSDictionary *params) {
    NSString *sectionId = params[@"id"];
    NSString *label = params[@"label"];
    NSDictionary *color = params[@"color"];
    if (!color) return @{@"error": @"color required {r, g, b}"};

    NSColor *nsColor = [NSColor colorWithSRGBRed:[color[@"r"] doubleValue]
                                           green:[color[@"g"] doubleValue]
                                            blue:[color[@"b"] doubleValue]
                                           alpha:1.0];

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
    NSString *label = params[@"label"] ?: @"Section";
    double start = [params[@"start"] doubleValue];
    double end = [params[@"end"] doubleValue];
    if (end <= start) return @{@"error": @"end must be > start"};

    NSDictionary *color = params[@"color"];

    SpliceKitSection *sec = [[SpliceKitSection alloc] init];
    sec.label = label;
    sec.startTime = start;
    sec.endTime = end;
    sec.sectionId = [[NSUUID UUID] UUIDString];
    if (color) {
        sec.color = [NSColor colorWithSRGBRed:[color[@"r"] doubleValue]
                                        green:[color[@"g"] doubleValue]
                                         blue:[color[@"b"] doubleValue]
                                        alpha:1.0];
    } else {
        sec.color = [SpliceKitSection defaultColorForLabel:label];
    }

    SpliceKit_installSectionsBar();

    SpliceKit_executeOnMainThread(^{
        SpliceKitSectionsBarView *bar = [SpliceKitSectionsBarView shared];
        [bar.sections addObject:sec];
        [bar.sections sortUsingComparator:^NSComparisonResult(SpliceKitSection *a, SpliceKitSection *b) {
            return a.startTime < b.startTime ? NSOrderedAscending : NSOrderedDescending;
        }];
        [bar setNeedsDisplay:YES];
        [bar saveSections];
    });

    return @{@"status": @"ok", @"id": sec.sectionId, @"label": label};
}

NSDictionary *SpliceKit_handleSectionsRemove(NSDictionary *params) {
    NSString *sectionId = params[@"id"];
    NSString *label = params[@"label"];
    BOOL all = [params[@"all"] boolValue];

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
    return @{
        @"status": @"ok",
        @"installed": @(sSectionsBarInstalled),
        @"sections": [[SpliceKitSectionsBarView shared] sectionsAsArray],
    };
}
