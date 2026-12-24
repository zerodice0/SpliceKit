//
//  SpliceKitTimelineOverviewRendering.m
//  Caches timeline images from Final Cut Pro's Touch Bar renderer so lane colors match.
//

#import "SpliceKitTimelineOverviewInternal.h"

@implementation SpliceKitTimelineOverviewView (Rendering)

- (void)invalidateImageCache {
    self.cachedImage = nil;
    self.cachedImageBackingSize = CGSizeZero;
    self.cachedCollectionHash = 0;
    self.cachedDuration = 0.0;
    [self setNeedsDisplay:YES];
}

- (void)invalidateImageCacheAndRerender {
    [self invalidateImageCache];
    [self rerenderIfNeeded];
}

- (void)scheduleInitialRerender {
    // The overview renderer crashes if we hit it synchronously while the child
    // panel is still attaching or the sequence is still becoming active.
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(invalidateImageCacheAndRerender)
                                               object:nil];
    [self performSelector:@selector(invalidateImageCacheAndRerender)
               withObject:nil
               afterDelay:0.15
                  inModes:@[NSRunLoopCommonModes]];
}

// Compare pixel-backed cache size to the view's current backing-size.
// Regenerate the image whenever size, duration, or identity changes.
- (BOOL)cacheIsFresh {
    if (!self.cachedImage) return NO;
    double dur = OV_sequenceDurationSeconds();
    if (fabs(dur - self.cachedDuration) > 0.5) return NO;
    id collection = OV_currentCollection();
    NSUInteger h = collection ? (NSUInteger)collection : 0;
    if (h != self.cachedCollectionHash) return NO;
    NSRect backing = [self convertRectToBacking:self.bounds];
    if (fabs(backing.size.width  - self.cachedImageBackingSize.width)  > 1.0) return NO;
    if (fabs(backing.size.height - self.cachedImageBackingSize.height) > 1.0) return NO;
    return YES;
}

- (void)rerenderIfNeeded {
    if ([self cacheIsFresh]) {
        [self setNeedsDisplay:YES];
        return;
    }
    [self renderCollectionImage];
    [self setNeedsDisplay:YES];
}

// FFModelLockFromRef is a C function exported by Flexo. Resolved lazily via
// dlsym. Returns an object we can message _readLock/_readUnlock on.
typedef id (*OV_FFModelLockFromRef_t)(id ref);

static OV_FFModelLockFromRef_t OV_modelLockFromRef(void) {
    static OV_FFModelLockFromRef_t fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (OV_FFModelLockFromRef_t)dlsym(RTLD_DEFAULT, "FFModelLockFromRef");
    });
    return fn;
}

// The collection must be suitable for the renderer. It has to be an
// FFAnchoredCollection that actually contains items and whose sequence has a
// positive duration — otherwise the renderer crashes deep in its item loop.
static BOOL OV_collectionIsRenderable(id collection) {
    if (!collection) return NO;
    Class wanted = objc_getClass("FFAnchoredCollection");
    if (wanted && ![collection isKindOfClass:wanted]) return NO;
    SEL hasSel = NSSelectorFromString(@"hasContainedItems");
    if ([collection respondsToSelector:hasSel]) {
        BOOL has = ((BOOL (*)(id, SEL))objc_msgSend)(collection, hasSel);
        if (!has) return NO;
    }
    if (OV_sequenceDurationSeconds() <= 0.0) return NO;
    return YES;
}

// Call FCP's own miniature-timeline renderer. Same code path the Touch Bar
// uses — color-coded rectangles per clip per lane.
- (void)renderCollectionImage {
    id collection = OV_currentCollection();
    if (!OV_collectionIsRenderable(collection)) {
        self.cachedImage = nil;
        return;
    }

    Class imageCreateCls = objc_getClass("FFAnchoredCollectionImageCreation");
    if (!imageCreateCls) {
        self.cachedImage = nil;
        return;
    }

    NSRect backing = [self convertRectToBacking:self.bounds];
    double w = backing.size.width;
    double h = backing.size.height;
    if (w < 10 || h < 4) { self.cachedImage = nil; return; }

    id modelLock = nil;
    BOOL locked = NO;
    @try {
        // Use the full initializer with explicit sRGB colors. The default
        // `[NSColor blackColor]` / `[NSColor grayColor]` are in the generic-
        // gray colorspace, and FFAnchoredCollectionImageCreation calls
        // -getRed:green:blue:alpha: on its colors during rendering — which
        // crashes when the color is non-RGB.
        SEL fullInit = NSSelectorFromString(
            @"initWithWidth:imageHeight:top:left:right:bottom:"
             "minLaneHeight:maxLaneHeight:gapBetweenLanes:showStartAndEndLines:"
             "imageColor:backgroundColor:");
        id inst = [imageCreateCls alloc];
        if (![inst respondsToSelector:fullInit]) {
            SpliceKit_log(@"[Overview] Full initializer missing on FFAnchoredCollectionImageCreation");
            return;
        }
        NSColor *imageColor =
            [NSColor colorWithSRGBRed:0.55 green:0.55 blue:0.58 alpha:1.0];
        NSColor *bgColor =
            [NSColor colorWithSRGBRed:0.08 green:0.08 blue:0.09 alpha:1.0];
        // The initializer consumes the allocated renderer and returns at +1.
        typedef id (*RendererInit)(id NS_RELEASES_ARGUMENT target, SEL selector,
                                   double, double, double, double, double, double,
                                   double, double, double, BOOL, id, id) NS_RETURNS_RETAINED;
        id renderer = ((RendererInit)objc_msgSend)(
            inst, fullInit,
            w, h,                 // width, imageHeight
            1.0, 0.0, 0.0, 0.0,   // top, left, right, bottom
            2.0, 10.0, 1.0,       // minLaneHeight, maxLaneHeight, gapBetweenLanes
            YES,                  // showStartAndEndLines
            imageColor, bgColor);
        if (!renderer) return;

        SEL renderSel = NSSelectorFromString(@"newImageFromCollection:addLineForTime:showWindow:rectsAndColors:itemsToSelect:");
        if (![renderer respondsToSelector:renderSel]) {
            SpliceKit_log(@"[Overview] newImageFromCollection:... missing on FFAnchoredCollectionImageCreation");
            return;
        }

        // Acquire FFModelLock around the render call — FFNavViewController
        // does this before reading the collection's timing, and the renderer
        // itself reads containedItems/clippedRange without taking any lock.
        OV_FFModelLockFromRef_t lockFn = OV_modelLockFromRef();
        if (lockFn) {
            modelLock = lockFn(collection);
            if (modelLock && [modelLock respondsToSelector:@selector(_readLock)]) {
                ((void (*)(id, SEL))objc_msgSend)(modelLock, @selector(_readLock));
                locked = YES;
            }
        }

        // Signature (ObjC type encoding `@112@0:8@16{?=qiIq}24{?={?=qiIq}{?=qiIq}}48@96@104`):
        //   newImageFromCollection:(id) addLineForTime:(CMTime)
        //   showWindow:(CMTimeRange) rectsAndColors:(id) itemsToSelect:(id)
        //
        // Pass nil for rectsAndColors — otherwise the renderer uses its
        // "accumulate mode": it appends rect/color pairs to the array for
        // an external compositor to draw later, and leaves the NSImage
        // empty. We want it to draw directly into the image, so nil here.
        NSMutableArray *rectsAndColors = nil;
        OV_CMTime     invalidTime  = {0, 0, 0, 0};
        OV_CMTimeRange invalidRange = {{0,0,0,0}, {0,0,0,0}};
        // newImageFromCollection: is in the new family and returns its image at +1.
        typedef NSImage *(*RenderImage)(id, SEL, id, OV_CMTime, OV_CMTimeRange, id, id) NS_RETURNS_RETAINED;
        NSImage *img = ((RenderImage)objc_msgSend)(
            renderer, renderSel, collection, invalidTime, invalidRange, rectsAndColors, nil);

        static int sRenderCount = 0;
        if ((sRenderCount++ % 10) == 0) {
            SpliceKit_log(@"[Overview] render #%d coll=%p dur=%.2fs img=%@ sz=%@",
                          sRenderCount,
                          collection, OV_sequenceDurationSeconds(),
                          img ? @"OK" : @"nil",
                          img ? NSStringFromSize(img.size) : @"n/a");
        }

        if (img) {
            self.cachedImage = img;
            self.cachedImageBackingSize = backing.size;
            self.cachedDuration = OV_sequenceDurationSeconds();
            self.cachedCollectionHash = (NSUInteger)collection;
            self.cachedAt = [NSDate date];
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Overview] render exception: %@", e.reason ?: e.description);
        self.cachedImage = nil;
    } @finally {
        if (locked && modelLock && [modelLock respondsToSelector:@selector(_readUnlock)]) {
            ((void (*)(id, SEL))objc_msgSend)(modelLock, @selector(_readUnlock));
        }
    }
}

@end
