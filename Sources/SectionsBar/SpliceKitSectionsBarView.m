//
//  SpliceKitSectionsBarView.m
//  Hosts the timeline sections bar and handles its drag, tracking, and menu events.
//

#import "SpliceKitSectionsBarInternal.h"

#pragma mark - Color Presets
static NSArray<NSDictionary *> *SectionColorPresets(void) {
    return @[
        @{@"name": @"Blue (Verse)",    @"color": [NSColor colorWithSRGBRed:0.22 green:0.50 blue:0.85 alpha:1.0]},
        @{@"name": @"Orange (Chorus)", @"color": [NSColor colorWithSRGBRed:0.92 green:0.55 blue:0.12 alpha:1.0]},
        @{@"name": @"Purple (Bridge)", @"color": [NSColor colorWithSRGBRed:0.58 green:0.28 blue:0.75 alpha:1.0]},
        @{@"name": @"Gray (Intro)",    @"color": [NSColor colorWithSRGBRed:0.40 green:0.50 blue:0.60 alpha:1.0]},
        @{@"name": @"Red (Drop)",      @"color": [NSColor colorWithSRGBRed:0.90 green:0.18 blue:0.18 alpha:1.0]},
        @{@"name": @"Green",           @"color": [NSColor colorWithSRGBRed:0.20 green:0.68 blue:0.32 alpha:1.0]},
        @{@"name": @"Teal",            @"color": [NSColor colorWithSRGBRed:0.18 green:0.62 blue:0.65 alpha:1.0]},
        @{@"name": @"Pink",            @"color": [NSColor colorWithSRGBRed:0.88 green:0.32 blue:0.52 alpha:1.0]},
        @{@"name": @"Yellow",          @"color": [NSColor colorWithSRGBRed:0.90 green:0.78 blue:0.15 alpha:1.0]},
    ];
}

static const CGFloat kEdgeHitZone = 3.0;  // pixels from edge to trigger resize cursor

@implementation SpliceKitSectionsBarView

+ (instancetype)shared {
    static SpliceKitSectionsBarView *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] initWithFrame:NSMakeRect(0, 0, 100, kSectionsBarHeight)];
    });
    return instance;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _sections = [NSMutableArray array];
        _dragInsertIndex = NSNotFound;
    }
    return self;
}

- (void)drawRect:(NSRect)dirtyRect {
    [self spliceKit_drawSections];
}

- (BOOL)isFlipped { return YES; }

- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }

- (BOOL)acceptsFirstResponder { return YES; }

- (BOOL)canBecomeKeyView { return YES; }

#pragma mark - Drag to Resize
- (SBDragMode)dragModeAtPoint:(NSPoint)point forSection:(SpliceKitSection **)outSection {
    NSArray *sorted = [_sections sortedArrayUsingComparator:^NSComparisonResult(SpliceKitSection *a, SpliceKitSection *b) {
        return a.startTime < b.startTime ? NSOrderedAscending : NSOrderedDescending;
    }];
    if (sorted.count == 0) return SBDragModeNone;

    // Two-pass hit test:
    // 1. Very tight boundary zones (2px) for resize at shared edges
    // 2. Everything else inside a section body is move/reorder

    // Pass 1: check shared boundaries between adjacent sections (2px zone)
    for (NSUInteger i = 0; i + 1 < sorted.count; i++) {
        CGFloat boundaryX = [self xForTime:[sorted[i] endTime]];
        if (fabs(point.x - boundaryX) <= 2.0) {
            if (outSection) *outSection = sorted[i];
            return SBDragModeEdgeRight;
        }
    }
    // Outer left edge
    CGFloat firstX = [self xForTime:[sorted[0] startTime]];
    if (fabs(point.x - firstX) <= 2.0) {
        if (outSection) *outSection = sorted[0];
        return SBDragModeEdgeLeft;
    }
    // Outer right edge
    CGFloat lastX = [self xForTime:[[sorted lastObject] endTime]];
    if (fabs(point.x - lastX) <= 2.0) {
        if (outSection) *outSection = [sorted lastObject];
        return SBDragModeEdgeRight;
    }

    // Pass 2: body = move
    for (SpliceKitSection *sec in sorted) {
        CGFloat x1 = [self xForTime:sec.startTime];
        CGFloat x2 = [self xForTime:sec.endTime];
        if (point.x >= x1 && point.x <= x2) {
            if (outSection) *outSection = sec;
            return SBDragModeMove;
        }
    }

    return SBDragModeNone;
}

- (void)updateCursorForPoint:(NSPoint)point {
    SpliceKitSection *sec = nil;
    SBDragMode mode = [self dragModeAtPoint:point forSection:&sec];
    switch (mode) {
        case SBDragModeEdgeLeft:
        case SBDragModeEdgeRight:
            [[NSCursor resizeLeftRightCursor] set];
            break;
        case SBDragModeMove:
            [[NSCursor openHandCursor] set];
            break;
        default:
            [[NSCursor arrowCursor] set];
            break;
    }
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint loc = [self localPointForEvent:event];
    [self updateCursorForPoint:loc];
}

- (void)mouseDown:(NSEvent *)event {
    NSWindow *eventWindow = event.window ?: self.window;
    NSPoint winLoc = event.locationInWindow;
    NSPoint screenLoc = eventWindow ? [eventWindow convertPointToScreen:winLoc] : winLoc;
    NSPoint loc = [self localPointForEvent:event];
    NSRect panelScreenFrame = self.window ? self.window.frame : NSZeroRect;
    NSRect clipScreenFrame = [self screenRectForView:_clipView];
    NSRect timelineScreenFrame = [self screenRectForView:_timelineView];

    SpliceKit_log(@"[Sections][DOWN_RAW] eventWindow=%@ winLoc=(%.1f,%.1f) screenLoc=(%.1f,%.1f) local=(%.1f,%.1f)",
                  NSStringFromClass([eventWindow class]), winLoc.x, winLoc.y, screenLoc.x, screenLoc.y, loc.x, loc.y);

    SpliceKit_log(@"[Sections][DOWN_GEOM] panel=(x=%.1f w=%.1f) clip=(x=%.1f w=%.1f) timeline=(x=%.1f w=%.1f) deltaClip=%.1f deltaTimeline=%.1f",
                  panelScreenFrame.origin.x, panelScreenFrame.size.width,
                  clipScreenFrame.origin.x, clipScreenFrame.size.width,
                  timelineScreenFrame.origin.x, timelineScreenFrame.size.width,
                  screenLoc.x - clipScreenFrame.origin.x,
                  screenLoc.x - timelineScreenFrame.origin.x);

    _lastClickX = loc.x;  // save for debug drawing

    for (SpliceKitSection *sec in _sections) {
        CGFloat x1 = [self xForTime:sec.startTime];
        CGFloat x2 = [self xForTime:sec.endTime];
        CGFloat midX = (x1 + x2) / 2.0;
        SpliceKit_log(@"[Sections][DOWN_POS] '%@' x1=%.1f x2=%.1f mid=%.1f deltaMid=%.1f (%.1fs-%.1fs)",
                      sec.label, x1, x2, midX, loc.x - midX, sec.startTime, sec.endTime);
    }

    SpliceKitSection *sec = nil;
    SBDragMode mode = [self dragModeAtPoint:loc forSection:&sec];

    if (mode == SBDragModeNone || !sec) {
        // Double-click on empty area → create a new section
        if (event.clickCount >= 2) {
            NSMenuItem *fakeItem = [[NSMenuItem alloc] init];
            fakeItem.representedObject = @([self timeForX:loc.x]);
            [self addSectionAtClick:fakeItem];
        }
        return;
    }

    NSString *modeStr = (mode == SBDragModeMove) ? @"MOVE" :
                        (mode == SBDragModeEdgeLeft) ? @"EDGE_LEFT" : @"EDGE_RIGHT";
    CGFloat x1 = [self xForTime:sec.startTime];
    CGFloat x2 = [self xForTime:sec.endTime];
    SpliceKit_log(@"[Sections][DOWN] mode=%@ section='%@' locX=%.1f x1=%.1f x2=%.1f width=%.1f",
                  modeStr, sec.label, loc.x, x1, x2, x2-x1);

    // Double-click on a section → rename it
    if (event.clickCount >= 2 && mode == SBDragModeMove) {
        _clickedSection = sec;
        [self renameSection:nil];
        return;
    }

    _dragSection = sec;
    _dragMode = mode;
    _isDragging = YES;
    if (mode == SBDragModeMove) {
        [[NSCursor closedHandCursor] set];

        // Store ghost info for rendering during drag
        _dragGhostSection = sec;
        _dragAnchorOffset = MAX(0.0, MIN(loc.x - x1, x2 - x1));
        _dragGhostX = loc.x;

        // Compute the ghost width in pixels (stays constant during drag)
        double draggedDuration = sec.endTime - sec.startTime;
        double tpp = [self timePerPixelSeconds];
        if (tpp <= 0) tpp = 0.05;
        CGFloat ghostWidthPx = MAX(10.0, (CGFloat)(draggedDuration / tpp));

        // Remove from the live array but DON'T re-tile yet.
        // The remaining sections stay at their original positions during
        // the drag so the layout doesn't jump. Re-tiling happens on drop.
        [_sections removeObject:sec];
        _dragInsertIndex = NSNotFound;
        [self setNeedsDisplay:YES];

        // Track mouse in a local loop
        NSUInteger insertIdx = 0;
        while (YES) {
            NSEvent *nextEvent = [self.window nextEventMatchingMask:
                NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp];
            if (!nextEvent) break;

            NSPoint eLoc = [self localPointForEvent:nextEvent];
            _dragGhostX = eLoc.x;

            // Find insertion index
            insertIdx = _sections.count;
            for (NSUInteger i = 0; i < _sections.count; i++) {
                CGFloat sx1 = [self xForTime:_sections[i].startTime];
                CGFloat sx2 = [self xForTime:_sections[i].endTime];
                CGFloat midX = (sx1 + sx2) / 2.0;
                if (eLoc.x < midX) {
                    insertIdx = i;
                    break;
                }
            }

            _dragInsertIndex = insertIdx;
            [self setNeedsDisplay:YES];

            if (nextEvent.type == NSEventTypeLeftMouseUp) break;
        }

        // Re-insert at the chosen position
        [_sections insertObject:sec atIndex:insertIdx];

        // Re-tile everything contiguously
        {
            double c = 0;
            for (SpliceKitSection *s in _sections) {
                double dur = s.endTime - s.startTime;
                s.startTime = c;
                s.endTime = c + dur;
                c += dur;
            }
        }

        // Clear ghost
        _dragGhostSection = nil;

        _isDragging = NO;
        _dragSection = nil;
        _dragMode = SBDragModeNone;
        _dragInsertIndex = NSNotFound;
        _dragAnchorOffset = 0;
        [self closeGaps];
        [self setNeedsDisplay:YES];
        [self saveSections];
        [[NSCursor arrowCursor] set];
        SpliceKit_log(@"[Sections] Moved '%@' to index %lu", sec.label, (unsigned long)insertIdx);
        return; // skip the generic tracking loop below
    }

    // For edge resize: run the standard tracking loop
    while (_isDragging) {
        NSEvent *nextEvent = [self.window nextEventMatchingMask:
            NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp];
        if (!nextEvent) break;

        if (nextEvent.type == NSEventTypeLeftMouseUp) {
            [self mouseUp:nextEvent];
            break;
        }
        [self mouseDragged:nextEvent];
    }
}

- (void)mouseDragged:(NSEvent *)event {
    if (!_isDragging || !_dragSection) return;

    NSPoint loc = [self localPointForEvent:event];
    double newTime = [self timeForX:loc.x];
    if (newTime < 0) newTime = 0;

    double minDur = 0.1;
    double snapThreshold = 0.15;

    // Keep sections sorted for neighbor detection
    [_sections sortUsingComparator:^NSComparisonResult(SpliceKitSection *a, SpliceKitSection *b) {
        return a.startTime < b.startTime ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSUInteger dragIdx = [_sections indexOfObject:_dragSection];
    SpliceKitSection *leftNeighbor = (dragIdx > 0) ? _sections[dragIdx - 1] : nil;
    SpliceKitSection *rightNeighbor = (dragIdx + 1 < _sections.count) ? _sections[dragIdx + 1] : nil;

    BOOL cmdHeld = (event.modifierFlags & NSEventModifierFlagCommand) != 0;

    if (_dragMode == SBDragModeEdgeRight) {
        double clampedTime = newTime;
        clampedTime = MAX(clampedTime, _dragSection.startTime + minDur);

        if (cmdHeld) {
            // Command+drag: push ALL sections to the right, preserving their durations.
            // The dragged section grows/shrinks, everything after shifts.
            double delta = clampedTime - _dragSection.endTime;
            _dragSection.endTime = clampedTime;
            for (NSUInteger i = dragIdx + 1; i < _sections.count; i++) {
                double dur = _sections[i].endTime - _sections[i].startTime;
                _sections[i].startTime += delta;
                _sections[i].endTime = _sections[i].startTime + dur;
            }
        } else {
            // Normal drag: resize shared boundary (neighbor shrinks/grows).
            if (rightNeighbor) {
                clampedTime = MIN(clampedTime, rightNeighbor.endTime - minDur);
            }
            _dragSection.endTime = clampedTime;
            if (rightNeighbor) {
                rightNeighbor.startTime = clampedTime;
            }
        }

    } else if (_dragMode == SBDragModeEdgeLeft) {
        double clampedTime = newTime;
        clampedTime = MIN(clampedTime, _dragSection.endTime - minDur);
        if (clampedTime < 0) clampedTime = 0;

        if (cmdHeld) {
            // Command+drag: push ALL sections to the left, preserving their durations.
            double delta = clampedTime - _dragSection.startTime;
            _dragSection.startTime = clampedTime;
            for (NSInteger i = (NSInteger)dragIdx - 1; i >= 0; i--) {
                double dur = _sections[i].endTime - _sections[i].startTime;
                _sections[i].endTime += delta;
                _sections[i].startTime = _sections[i].endTime - dur;
                if (_sections[i].startTime < 0) {
                    _sections[i].startTime = 0;
                    _sections[i].endTime = dur;
                }
            }
        } else {
            // Normal drag: resize shared boundary.
            if (leftNeighbor) {
                clampedTime = MAX(clampedTime, leftNeighbor.startTime + minDur);
            }
            if (clampedTime < 0) clampedTime = 0;
            _dragSection.startTime = clampedTime;
            if (leftNeighbor) {
                leftNeighbor.endTime = clampedTime;
            }
        }

    }
    // Move is handled entirely in mouseDown:'s tracking loop — not here.

    [self closeGaps];
    [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent *)event {
    if (_isDragging && _dragSection) {
        // Re-sort and close gaps after any drag
        [self closeGaps];
        [self saveSections];
        NSString *action = (_dragMode == SBDragModeMove) ? @"Moved" : @"Resized";
        SpliceKit_log(@"[Sections] %@ '%@' to %.1f-%.1f",
                      action, _dragSection.label, _dragSection.startTime, _dragSection.endTime);
    }
    _isDragging = NO;
    _dragSection = nil;
    _dragMode = SBDragModeNone;
    _dragAnchorOffset = 0;

    NSPoint loc = [self localPointForEvent:event];
    [self updateCursorForPoint:loc];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    // Remove old tracking areas
    for (NSTrackingArea *area in self.trackingAreas) {
        [self removeTrackingArea:area];
    }
    // Add new tracking area for the entire view
    NSTrackingArea *ta = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
               owner:self
            userInfo:nil];
    [self addTrackingArea:ta];
}

- (void)mouseExited:(NSEvent *)event {
    [[NSCursor arrowCursor] set];
}

- (void)updateFromTimeline {
    [self rebuildLayers];
}

#pragma mark - Scroll/Zoom Observation
- (void)startObserving {
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(clipViewBoundsChanged:)
        name:NSViewBoundsDidChangeNotification
        object:_clipView];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(clipViewBoundsChanged:)
        name:NSViewFrameDidChangeNotification
        object:_clipView];
    // Also observe the timeline view frame changes (zoom)
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(clipViewBoundsChanged:)
        name:NSViewFrameDidChangeNotification
        object:_timelineView];
    _clipView.postsBoundsChangedNotifications = YES;
}

- (void)clipViewBoundsChanged:(NSNotification *)note {
    [self rebuildLayers];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - Right-Click Context Menu
- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSPoint loc = [self localPointForEvent:event];
    _clickedSection = [self sectionAtPoint:loc];

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Sections"];

    if (_clickedSection) {
        // Section-specific items
        NSMenuItem *header = [[NSMenuItem alloc] initWithTitle:_clickedSection.label
                                                        action:nil keyEquivalent:@""];
        header.enabled = NO;
        [menu addItem:header];
        [menu addItem:[NSMenuItem separatorItem]];

        // Color submenu
        NSMenuItem *colorItem = [[NSMenuItem alloc] initWithTitle:@"Change Color"
                                                           action:nil keyEquivalent:@""];
        NSMenu *colorMenu = [[NSMenu alloc] initWithTitle:@"Change Color"];
        for (NSDictionary *preset in SectionColorPresets()) {
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:preset[@"name"]
                                                          action:@selector(changeColor:)
                                                   keyEquivalent:@""];
            item.target = self;
            item.representedObject = preset[@"color"];
            // Color swatch
            NSImage *swatch = [[NSImage alloc] initWithSize:NSMakeSize(12, 12)];
            [swatch lockFocus];
            [preset[@"color"] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0.5, 0.5, 11, 11) xRadius:2 yRadius:2] fill];
            [swatch unlockFocus];
            item.image = swatch;
            [colorMenu addItem:item];
        }
        colorItem.submenu = colorMenu;
        [menu addItem:colorItem];

        // Rename
        NSMenuItem *rename = [[NSMenuItem alloc] initWithTitle:@"Rename Section…"
                                                        action:@selector(renameSection:)
                                                 keyEquivalent:@""];
        rename.target = self;
        [menu addItem:rename];

        // Remove
        NSMenuItem *remove = [[NSMenuItem alloc] initWithTitle:@"Remove Section"
                                                        action:@selector(removeSection:)
                                                 keyEquivalent:@""];
        remove.target = self;
        [menu addItem:remove];

        [menu addItem:[NSMenuItem separatorItem]];
    }

    // General items
    NSMenuItem *addItem = [[NSMenuItem alloc] initWithTitle:@"Add Section Here…"
                                                     action:@selector(addSectionAtClick:)
                                              keyEquivalent:@""];
    addItem.target = self;
    addItem.representedObject = @([self timeForX:loc.x]);
    [menu addItem:addItem];

    if (_sections.count > 0) {
        NSMenuItem *removeAll = [[NSMenuItem alloc] initWithTitle:@"Remove All Sections"
                                                           action:@selector(removeAllSections:)
                                                    keyEquivalent:@""];
        removeAll.target = self;
        [menu addItem:removeAll];
    }

    return menu;
}

@end
