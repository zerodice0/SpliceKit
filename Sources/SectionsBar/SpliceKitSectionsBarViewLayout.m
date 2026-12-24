//
//  SpliceKitSectionsBarViewLayout.m
//  Maps timeline coordinates and draws the colored section labels and drag indicators.
//

#import "SpliceKitSectionsBarInternal.h"

// On ARM64, large structs still return via objc_msgSend (hidden pointer param).
#if defined(__arm64__)
#define SEC_STRET objc_msgSend
#else
#define SEC_STRET objc_msgSend_stret
#endif

typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } SEC_CMTime;

@implementation SpliceKitSectionsBarView (Layout)

// rebuildLayers now just triggers a
// display
//
// cycle — actual rendering happens in drawRect:
- (void)rebuildLayers {
    [self setNeedsDisplay:YES];
    return;
    // Dead code below kept for reference — original CALayer approach
    // that didn't work in FCP's layer-backed hierarchy.
    // Remove old section layers
    NSArray *sublayers = [self.layer.sublayers copy];
    for (CALayer *sub in sublayers) {
        if ([sub.name hasPrefix:@"section_"] || [sub.name isEqualToString:@"sections_bg"]) {
            [sub removeFromSuperlayer];
        }
    }

    if (_sections.count == 0) return;

    CGRect bounds = self.layer.bounds;

    // Render the sections bar into an NSImage and set it as layer.contents.
    // This uses pure Cocoa drawing (NSBezierPath/NSColor) which handles
    // coordinate systems correctly in all scenarios.
    CGFloat scale = self.window.backingScaleFactor ?: 2.0;
    NSSize imageSize = bounds.size;
    if (imageSize.width <= 0 || imageSize.height <= 0) return;

    NSImage *image = [[NSImage alloc] initWithSize:imageSize];
    [image lockFocusFlipped:YES];

    // Dark background
    [[NSColor colorWithWhite:0.12 alpha:1.0] setFill];
    NSRectFill(NSMakeRect(0, 0, imageSize.width, imageSize.height));

    NSDictionary *labelAttrs = @{
        NSFontAttributeName: [NSFont boldSystemFontOfSize:10],
        NSForegroundColorAttributeName: [NSColor whiteColor],
    };

    for (SpliceKitSection *sec in _sections) {
        CGFloat x1 = [self xForTime:sec.startTime];
        CGFloat x2 = [self xForTime:sec.endTime];

        if (x2 < -10 || x1 > imageSize.width + 10) continue;
        x1 = MAX(x1, 0);
        x2 = MIN(x2, imageSize.width);
        CGFloat width = x2 - x1;
        if (width < 1) continue;

        // Colored rectangle
        NSRect rect = NSMakeRect(x1, 1, width, imageSize.height - 2);
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:3 yRadius:3];
        [sec.color setFill];
        [path fill];

        // Border
        [[sec.color blendedColorWithFraction:0.4 ofColor:[NSColor blackColor]] setStroke];
        path.lineWidth = 0.5;
        [path stroke];

        // Label text
        if (width > 20) {
            CGFloat textY = (imageSize.height - 13) / 2;
            [sec.label drawAtPoint:NSMakePoint(x1 + 5, textY) withAttributes:labelAttrs];
        }
    }

    // Bottom separator
    [[NSColor colorWithWhite:0.06 alpha:1.0] setFill];
    NSRectFill(NSMakeRect(0, imageSize.height - 1, imageSize.width, 1));

    [image unlockFocus];

    // Set as layer contents
    self.layer.contents = image;
    self.layer.contentsScale = scale;
    self.layer.contentsGravity = kCAGravityResize;
}

#pragma mark - Coordinate Mapping
- (double)timePerPixelSeconds {
    if (!_timelineView) return 0.05;
    SEL sel = NSSelectorFromString(@"timePerPixel");
    if (![_timelineView respondsToSelector:sel]) return 0.05;
    SEC_CMTime tpp = ((SEC_CMTime (*)(id, SEL))SEC_STRET)(_timelineView, sel);
    return (tpp.timescale > 0) ? (double)tpp.value / tpp.timescale : 0.05;
}

- (CGFloat)leftPaddingPx {
    if (!_timelineView) return 43.0;
    SEL sel = NSSelectorFromString(@"leftPadding");
    if (![_timelineView respondsToSelector:sel]) return 43.0;
    // leftPadding returns CGFloat
    return ((CGFloat (*)(id, SEL))objc_msgSend)(_timelineView, sel);
}

- (CGFloat)scrollOffsetX {
    if (!_clipView) return 0;
    return _clipView.bounds.origin.x;
}

- (CGFloat)xForTime:(double)seconds {
    double tpp = [self timePerPixelSeconds];
    if (tpp <= 0) tpp = 0.05;
    return [self leftPaddingPx] + (CGFloat)(seconds / tpp) - [self scrollOffsetX];
}

- (double)timeForX:(CGFloat)x {
    double tpp = [self timePerPixelSeconds];
    if (tpp <= 0) tpp = 0.05;
    return ((double)(x + [self scrollOffsetX] - [self leftPaddingPx])) * tpp;
}

- (NSPoint)localPointForEvent:(NSEvent *)event {
    if (!event) return NSZeroPoint;

    NSWindow *eventWindow = event.window ?: self.window;
    if (!eventWindow) return event.locationInWindow;

    NSPoint screenPoint = [eventWindow convertPointToScreen:event.locationInWindow];
    if (!self.window) return screenPoint;

    NSPoint panelPoint = [self.window convertPointFromScreen:screenPoint];
    return [self convertPoint:panelPoint fromView:nil];
}

- (NSRect)screenRectForView:(NSView *)view {
    if (!view || !view.window) return NSZeroRect;
    NSRect rectInWindow = [view convertRect:view.bounds toView:nil];
    return [view.window convertRectToScreen:rectInWindow];
}

#pragma mark - Drawing
- (void)spliceKit_drawSections {
    NSRect bounds = self.bounds;

    // Semi-transparent background so the ruler is visible behind
    [[NSColor colorWithCalibratedRed:0.12 green:0.12 blue:0.12 alpha:0.5] set];
    NSRectFill(bounds);

    if (_sections.count == 0) return;

    NSDictionary *labelAttrs = @{
        NSFontAttributeName: [NSFont boldSystemFontOfSize:10],
        NSForegroundColorAttributeName: [NSColor whiteColor],
    };

    for (SpliceKitSection *sec in _sections) {
        if (sec == _dragGhostSection && _dragInsertIndex != NSNotFound) continue;
        CGFloat x1 = [self xForTime:sec.startTime];
        CGFloat x2 = [self xForTime:sec.endTime];
        if (!isfinite(x1) || !isfinite(x2) || x2 < 0 || x1 > bounds.size.width) continue;
        x1 = MAX(x1, 0);
        x2 = MIN(x2, bounds.size.width);
        CGFloat width = x2 - x1;
        if (width < 2) continue;

        // Draw colored block using the CG context directly — NSBezierPath fill
        // may be suppressed by FCP's compositing layer, but CGContext calls
        // operate on the raw backing store.
        CGContextRef cgCtx = [[NSGraphicsContext currentContext] CGContext];
        if (cgCtx) {
            NSColor *srgb = [sec.color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
            CGFloat cr = 0.5, cg2 = 0.5, cb = 0.5;
            if (srgb) { cr = srgb.redComponent; cg2 = srgb.greenComponent; cb = srgb.blueComponent; }

            CGContextSaveGState(cgCtx);
            CGRect cgRect = CGRectMake(x1, 1, width, bounds.size.height - 2);
            CGFloat radius = MIN(3.0, width / 2.0);
            CGPathRef roundedPath = CGPathCreateWithRoundedRect(cgRect, radius, radius, NULL);
            CGContextAddPath(cgCtx, roundedPath);
            CGContextSetRGBFillColor(cgCtx, cr, cg2, cb, 0.5);
            CGContextFillPath(cgCtx);

            // Border
            CGContextAddPath(cgCtx, roundedPath);
            CGContextSetRGBStrokeColor(cgCtx, cr * 0.6, cg2 * 0.6, cb * 0.6, 0.6);
            CGContextSetLineWidth(cgCtx, 1.0);
            CGContextStrokePath(cgCtx);
            CGPathRelease(roundedPath);
            CGContextRestoreGState(cgCtx);
        }

        // Label (clipped to section bounds so text never overflows)
        if (width > 20) {
            CGFloat textY = (bounds.size.height - 13) / 2;
            NSRect textRect = NSMakeRect(x1 + 6, textY, width - 12, 14);
            NSMutableDictionary *clippedAttrs = [labelAttrs mutableCopy];
            NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
            ps.lineBreakMode = NSLineBreakByTruncatingTail;
            clippedAttrs[NSParagraphStyleAttributeName] = ps;
            [sec.label drawInRect:textRect withAttributes:clippedAttrs];
        }

        // Draw edge drag handles (thin bright lines at section edges)
        if (cgCtx) {
            CGContextSaveGState(cgCtx);
            CGContextSetRGBFillColor(cgCtx, 1.0, 1.0, 1.0, 0.3);
            // Left edge handle
            CGContextFillRect(cgCtx, CGRectMake(x1, 2, 2, bounds.size.height - 4));
            // Right edge handle
            CGContextFillRect(cgCtx, CGRectMake(x2 - 2, 2, 2, bounds.size.height - 4));
            CGContextRestoreGState(cgCtx);
        }
    }

    // During a move drag: draw the ghost (transparent copy) at the cursor position
    // and a yellow insertion line showing where it will land
    if (_isDragging && _dragGhostSection && _dragInsertIndex != NSNotFound &&
        [_sections indexOfObjectIdenticalTo:_dragGhostSection] != NSNotFound) {
        CGContextRef cgCtx = [[NSGraphicsContext currentContext] CGContext];
        if (cgCtx) {
            // Compute ghost dimensions
            double ghostDur = _dragGhostSection.endTime - _dragGhostSection.startTime;
            double tpp = [self timePerPixelSeconds];
            if (!isfinite(tpp) || tpp <= 0) tpp = 0.05;
            CGFloat ghostW = MIN(bounds.size.width, MAX(10, (CGFloat)(ghostDur / tpp)));
            CGFloat ghostX = _dragGhostX - _dragAnchorOffset;

            // Draw ghost section (semi-transparent)
            NSColor *ghostColor = [_dragGhostSection.color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
            CGFloat cr = 0.5, cg2 = 0.5, cb = 0.5;
            if (ghostColor) { cr = ghostColor.redComponent; cg2 = ghostColor.greenComponent; cb = ghostColor.blueComponent; }

            CGContextSaveGState(cgCtx);
            CGRect ghostRect = CGRectMake(ghostX, 1, ghostW, bounds.size.height - 2);
            CGPathRef ghostPath = CGPathCreateWithRoundedRect(ghostRect, 3, 3, NULL);

            // Semi-transparent fill
            CGContextSetRGBFillColor(cgCtx, cr, cg2, cb, 0.45);
            CGContextAddPath(cgCtx, ghostPath);
            CGContextFillPath(cgCtx);

            // Dashed border
            CGContextAddPath(cgCtx, ghostPath);
            CGContextSetRGBStrokeColor(cgCtx, 1.0, 1.0, 1.0, 0.6);
            CGFloat dashes[] = {4, 3};
            CGContextSetLineDash(cgCtx, 0, dashes, 2);
            CGContextSetLineWidth(cgCtx, 1.0);
            CGContextStrokePath(cgCtx);
            CGPathRelease(ghostPath);

            // Ghost label
            CGContextSetLineDash(cgCtx, 0, NULL, 0); // reset dash
            CGContextRestoreGState(cgCtx);

            if (ghostW > 20) {
                NSDictionary *ghostLabelAttrs = @{
                    NSFontAttributeName: [NSFont boldSystemFontOfSize:10],
                    NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.7],
                };
                CGFloat textY = (bounds.size.height - 13) / 2;
                [_dragGhostSection.label drawAtPoint:NSMakePoint(ghostX + 6, textY) withAttributes:ghostLabelAttrs];
            }

            // Draw insertion line at the target position
            CGFloat insertX = 0;
            if (_dragInsertIndex < _sections.count && _sections[_dragInsertIndex] != _dragGhostSection) {
                insertX = [self xForTime:_sections[_dragInsertIndex].startTime];
            } else {
                for (SpliceKitSection *section in [_sections reverseObjectEnumerator]) {
                    if (section == _dragGhostSection) continue;
                    insertX = [self xForTime:section.endTime];
                    break;
                }
            }

            CGContextSaveGState(cgCtx);
            // Bright yellow insertion line
            CGContextSetRGBFillColor(cgCtx, 1.0, 0.85, 0.0, 1.0);
            CGContextFillRect(cgCtx, CGRectMake(insertX - 1.5, 0, 3, bounds.size.height));
            // Triangle at top
            CGContextMoveToPoint(cgCtx, insertX - 5, 0);
            CGContextAddLineToPoint(cgCtx, insertX + 5, 0);
            CGContextAddLineToPoint(cgCtx, insertX, 6);
            CGContextClosePath(cgCtx);
            CGContextFillPath(cgCtx);
            CGContextRestoreGState(cgCtx);
        }
    }

    // Debug: draw a red vertical line at the last click position
    // so the user can see where the code registered their click
    if (_lastClickX > 0) {
        CGContextRef cgCtx = [[NSGraphicsContext currentContext] CGContext];
        if (cgCtx) {
            CGContextSaveGState(cgCtx);
            CGContextSetRGBFillColor(cgCtx, 1.0, 0.0, 0.0, 0.8);
            CGContextFillRect(cgCtx, CGRectMake(_lastClickX - 1, 0, 2, bounds.size.height));
            CGContextRestoreGState(cgCtx);
        }
    }
}

#pragma mark - Close Gaps (Magnetic Tiling)

// Ensures all sections are contiguous — no gaps between them.
// Each section's end == next section's start. Called after every mutation.
- (void)closeGaps {
    if (_sections.count < 2) return;

    [_sections sortUsingComparator:^NSComparisonResult(SpliceKitSection *a, SpliceKitSection *b) {
        return a.startTime < b.startTime ? NSOrderedAscending : NSOrderedDescending;
    }];

    for (NSUInteger i = 0; i < _sections.count - 1; i++) {
        SpliceKitSection *current = _sections[i];
        SpliceKitSection *next = _sections[i + 1];
        // Close the gap: extend current to meet next, or pull next back to meet current
        if (current.endTime < next.startTime) {
            // Gap exists — extend current's end to next's start
            current.endTime = next.startTime;
        }
    }
}

@end
