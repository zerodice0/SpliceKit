//
//  SpliceKitBRAWRAWTiles.mm
//  Injects the BRAW inspector tile and registers inspector diagnostic methods.
//

#import "SpliceKitBRAWRAWInternal.h"
#import "SpliceKit.h"

#pragma mark - Tile injection
static NSMutableDictionary<NSString *, NSNumber *> *sSpliceKitBRAWRAWInitCounters = nil;
static IMP sSpliceKitBRAWRAWOriginalAddTilesForItems = NULL;
static IMP sSpliceKitBRAWRAWOriginalClipControllerAddTiles = NULL;

static void SpliceKitBRAWRAWAddTilesForItemsOverride(id self, SEL _cmd, id items, id refs, id owner) {
    NSUInteger n = 0;
    if ([items respondsToSelector:@selector(count)]) {
        n = ((NSUInteger (*)(id, SEL))objc_msgSend)(items, @selector(count));
    }

    @synchronized (sSpliceKitBRAWRAWInitCounters) {
        NSString *key = [NSString stringWithFormat:@"PARENT:%@", NSStringFromClass([self class])];
        NSInteger k = [sSpliceKitBRAWRAWInitCounters[key] integerValue];
        sSpliceKitBRAWRAWInitCounters[key] = @(k + 1);
    }
    BOOL isBRAW = SpliceKitBRAWRAWAnyItemIsBRAW(items);
    SpliceKitBRAWRAWTrace([NSString stringWithFormat:@"addTilesForItems self=%@ count=%lu isBRAW=%d",
        NSStringFromClass([self class]), (unsigned long)n, isBRAW]);

    // Call through to the original so FCP's stock tiles (file info, metadata,
    // location, etc.) continue to populate.
    if (sSpliceKitBRAWRAWOriginalAddTilesForItems) {
        ((void (*)(id, SEL, id, id, id))sSpliceKitBRAWRAWOriginalAddTilesForItems)(self, _cmd, items, refs, owner);
    }

    if (!isBRAW) return;
    if (![self respondsToSelector:@selector(_addTileOfClass:items:references:owner:)]) return;

    Class tileClass = [SpliceKitBRAWInspectorTile registerTileClass];
    if (!tileClass) {
        SpliceKitBRAWRAWTrace(@"tile class registration failed (FFInspectorBaseController missing?)");
        return;
    }
    SpliceKitBRAWRAWTrace(@"injecting SpliceKitBRAWInspectorTile");
    id newTile = ((id (*)(id, SEL, Class, id, id, id))objc_msgSend)(
        self, @selector(_addTileOfClass:items:references:owner:),
        tileClass, items, refs, owner);

    // FCP's _addTileOfClass: only calls -addTilesForItems:references:owner: on
    // FFInspectorFileInfoContainerTile subclasses; plain leaf tiles like ours
    // don't get -updateWithItems:references:owner: dispatched until the next
    // FFInspectorContainerController update cycle. Trigger it directly so the
    // tile's _items associated object is populated immediately — the HUD reads
    // _items when the "Modify BRAW…" button fires.
    if (newTile && [newTile respondsToSelector:@selector(updateWithItems:references:owner:)]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(
            newTile, @selector(updateWithItems:references:owner:),
            items, refs, owner);
        SpliceKitBRAWRAWTrace(@"forwarded updateWithItems: to new tile");
    }
}

static void SpliceKitBRAWRAWClipControllerAddTilesOverride(id self, SEL _cmd, id items, id refs, id owner) {
    @synchronized (sSpliceKitBRAWRAWInitCounters) {
        NSString *key = @"CLIPCTRL:_addTilesForItems";
        NSInteger k = [sSpliceKitBRAWRAWInitCounters[key] integerValue];
        sSpliceKitBRAWRAWInitCounters[key] = @(k + 1);
    }
    if (sSpliceKitBRAWRAWOriginalClipControllerAddTiles) {
        ((void (*)(id, SEL, id, id, id))sSpliceKitBRAWRAWOriginalClipControllerAddTiles)(self, _cmd, items, refs, owner);
    }
}

#pragma mark - Debug RPC helpers
static BOOL SpliceKitBRAWRAWClassMatchesFilter(NSString *cls, NSString *filter) {
    if (filter.length == 0) return YES;
    return [cls rangeOfString:filter options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static void SpliceKitBRAWRAWWalkInspectorViews(NSView *view, int depth, NSString *winTag, NSMutableArray *tiles, NSString *filter) {
    if (!view) return;
    NSString *cls = NSStringFromClass([view class]);
    if (cls.length && SpliceKitBRAWRAWClassMatchesFilter(cls, filter)) {
        [tiles addObject:@{
            @"class": cls,
            @"frame": NSStringFromRect(view.frame),
            @"hidden": @(view.isHidden),
            @"alphaValue": @((double)view.alphaValue),
            @"depth": @(depth),
            @"window": winTag ?: @"<?>",
        }];
    }
    for (NSView *sub in view.subviews) {
        SpliceKitBRAWRAWWalkInspectorViews(sub, depth + 1, winTag, tiles, filter);
    }
}

static NSInteger SpliceKitBRAWRAWCountInstancesOfClass(NSView *view, Class cls) {
    if (!view) return 0;
    NSInteger count = [view isKindOfClass:cls] ? 1 : 0;
    for (NSView *sub in view.subviews) {
        count += SpliceKitBRAWRAWCountInstancesOfClass(sub, cls);
    }
    return count;
}

static NSDictionary *SpliceKitBRAWRAWHandleListTiles(NSDictionary *params) {
    NSString *filter = [params[@"filter"] isKindOfClass:[NSString class]] ? params[@"filter"] : nil;
    __block NSDictionary *result;
    SpliceKit_executeOnMainThread(^{
        NSMutableArray *tiles = [NSMutableArray array];
        for (NSWindow *win in [NSApp windows]) {
            if (!win.isVisible) continue;
            NSString *tag = [NSString stringWithFormat:@"%@(%p)", NSStringFromClass([win class]), win];
            SpliceKitBRAWRAWWalkInspectorViews(win.contentView, 0, tag, tiles, filter);
        }
        result = @{@"tiles": tiles, @"count": @(tiles.count), @"filter": filter ?: @""};
    });
    return result;
}

static NSDictionary *SpliceKitBRAWRAWHandleInitCounters(NSDictionary *params) {
    @synchronized (sSpliceKitBRAWRAWInitCounters) {
        return @{@"counters": [sSpliceKitBRAWRAWInitCounters copy] ?: @{}};
    }
}

static NSDictionary *SpliceKitBRAWRAWHandleHasClassInstance(NSDictionary *params) {
    id rawName = params[@"class"];
    if (![rawName isKindOfClass:[NSString class]]) {
        return @{@"error": @"missing 'class' param"};
    }
    NSString *className = (NSString *)rawName;
    Class cls = NSClassFromString(className);
    if (!cls) return @{@"class": className, @"exists": @NO, @"found": @NO};

    __block NSInteger total = 0;
    SpliceKit_executeOnMainThread(^{
        for (NSWindow *win in [NSApp windows]) {
            total += SpliceKitBRAWRAWCountInstancesOfClass(win.contentView, cls);
        }
    });
    return @{
        @"class": className,
        @"exists": @YES,
        @"found": @(total > 0),
        @"viewInstances": @(total),
    };
}

void SpliceKitBRAWRAWRegisterInspectorRPCs(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sSpliceKitBRAWRAWInitCounters = [NSMutableDictionary dictionary];

        SpliceKit_registerPluginMethod(@"inspector.listTiles",
            ^NSDictionary *(NSDictionary *params) {
                return SpliceKitBRAWRAWHandleListTiles(params);
            },
            @{@"description": @"List NSView instances matching an optional name filter."});

        SpliceKit_registerPluginMethod(@"inspector.hasClassInstance",
            ^NSDictionary *(NSDictionary *params) {
                return SpliceKitBRAWRAWHandleHasClassInstance(params);
            },
            @{@"description": @"Check if a given NSView class has live instances in any visible window."});

        SpliceKit_registerPluginMethod(@"inspector.initCounters",
            ^NSDictionary *(NSDictionary *params) {
                return SpliceKitBRAWRAWHandleInitCounters(params);
            },
            @{@"description": @"Per-class init counters for inspector tiles we track."});

        BOOL (^classDefines)(Class, SEL) = ^BOOL(Class cls, SEL sel) {
            unsigned int count = 0;
            Method *methods = class_copyMethodList(cls, &count);
            BOOL found = NO;
            for (unsigned int i = 0; i < count; ++i) {
                if (method_getName(methods[i]) == sel) { found = YES; break; }
            }
            free(methods);
            return found;
        };

        Class baseTile = objc_getClass("FFInspectorFileInfoTile");
        if (baseTile && classDefines(baseTile, @selector(addTilesForItems:references:owner:)) &&
            !sSpliceKitBRAWRAWOriginalAddTilesForItems) {
            Method m = class_getInstanceMethod(baseTile, @selector(addTilesForItems:references:owner:));
            sSpliceKitBRAWRAWOriginalAddTilesForItems = method_getImplementation(m);
            method_setImplementation(m, (IMP)SpliceKitBRAWRAWAddTilesForItemsOverride);
            SpliceKitBRAWRAWTrace(@"installed FFInspectorFileInfoTile.addTilesForItems swizzle");
        }

        Class clipCtrl = objc_getClass("FFInspectorFileInfoClipController");
        if (clipCtrl && classDefines(clipCtrl, @selector(_addTilesForItems:references:owner:)) &&
            !sSpliceKitBRAWRAWOriginalClipControllerAddTiles) {
            Method m = class_getInstanceMethod(clipCtrl, @selector(_addTilesForItems:references:owner:));
            sSpliceKitBRAWRAWOriginalClipControllerAddTiles = method_getImplementation(m);
            method_setImplementation(m, (IMP)SpliceKitBRAWRAWClipControllerAddTilesOverride);
            SpliceKitBRAWRAWTrace(@"installed FFInspectorFileInfoClipController._addTilesForItems counter");
        }
    });
}
