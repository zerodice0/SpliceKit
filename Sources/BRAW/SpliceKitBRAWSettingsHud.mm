//
//  SpliceKitBRAWSettingsHud.mm
//  Manages the adjustment window and resolves its selected asset.
//

#import "SpliceKitBRAWSettingsHudInternal.h"

#pragma mark - Path / asset helpers
static NSURL *SpliceKitBRAWHudURLFromValue(id value) {
    if (!value || value == (id)kCFNull) return nil;
    if ([value isKindOfClass:[NSURL class]]) return value;
    if ([value isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)value) {
            NSURL *url = SpliceKitBRAWHudURLFromValue(item);
            if (url) return url;
        }
        return nil;
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *string = (NSString *)value;
        if ([string hasPrefix:@"file://"]) {
            NSURL *url = [NSURL URLWithString:string];
            if (url.isFileURL) return url;
        }
        if ([string hasPrefix:@"/"]) {
            return [NSURL fileURLWithPath:string];
        }
    }
    return nil;
}

static NSString *SpliceKitBRAWHudNormalizedPath(id root) {
    if (!root) return nil;
    id target = root;
    if ([target respondsToSelector:@selector(primaryObject)]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(target, @selector(primaryObject));
        if (primary) target = primary;
    }
    NSArray<NSString *> *keyPaths = @[
        @"originalMediaURL", @"fileURL", @"URL", @"persistentFileURL",
        @"media.originalMediaURL", @"asset.originalMediaURL",
        @"originalMediaRep.fileURL", @"originalMediaRep.fileURLs",
        @"currentRep.fileURL", @"currentRep.fileURLs",
        @"clipInPlace.asset.originalMediaURL",
    ];
    for (NSString *keyPath in keyPaths) {
        @try {
            id value = [target valueForKeyPath:keyPath];
            NSURL *url = SpliceKitBRAWHudURLFromValue(value);
            if (url.isFileURL) {
                NSURL *resolved = [url URLByResolvingSymlinksInPath];
                NSString *resolvedPath = resolved.path.stringByStandardizingPath;
                return resolvedPath.length > 0 ? resolvedPath : url.path.stringByStandardizingPath;
            }
        } @catch (__unused NSException *e) {
        }
    }
    return nil;
}

// Walk an item (FFAssetRef / FFAnchoredMediaComponent / FFAsset / …) to the
// concrete FFAsset that holds rawProcessorSettings.
static id SpliceKitBRAWHudResolveAsset(id root) {
    if (!root) return nil;
    Class assetClass = objc_getClass("FFAsset");
    if (assetClass && [root isKindOfClass:assetClass]) return root;

    SEL probes[] = { @selector(asset), @selector(media), @selector(firstAsset),
                     @selector(firstAssetIfOnlyOneVideo), @selector(originalMediaRep) };
    id chain[8] = { root };
    NSUInteger chainLen = 1;
    for (size_t p = 0; p < sizeof(probes) / sizeof(SEL) && chainLen < 8; ++p) {
        id current = chain[chainLen - 1];
        if (!current || ![current respondsToSelector:probes[p]]) continue;
        id next = ((id (*)(id, SEL))objc_msgSend)(current, probes[p]);
        if (!next) continue;
        chain[chainLen++] = next;
        if (assetClass && [next isKindOfClass:assetClass]) return next;
    }
    return nil;
}

static id SpliceKitBRAWHudCurrentSequence(void) {
    id module = SpliceKit_getActiveTimelineModule();
    if (!module) return nil;
    SEL sel = NSSelectorFromString(@"sequence");
    if (![module respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(module, sel);
}

@implementation SpliceKitBRAWSettingsHud

+ (instancetype)shared {
    static SpliceKitBRAWSettingsHud *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _controlByKey = [NSMutableDictionary dictionary];
        _readoutByKey = [NSMutableDictionary dictionary];
        _revertButtonByKey = [NSMutableDictionary dictionary];
        _adjustmentInfo = [SpliceKitBRAWAdjustmentInfo infoWithSettings:nil];
    }
    return self;
}

- (BOOL)isHUDVisible {
    return _panel.isVisible;
}

- (void)openForItems:(NSArray *)items {
    self.items = items;
    [self resolveAssetFromItems];
    [self reloadAdjustmentInfoFromAsset];
    [self ensurePanel];
    [self rebuildControls];
    [self refreshControlValues];
    [_panel makeKeyAndOrderFront:nil];
}

- (void)closeHUD {
    [_panel orderOut:nil];
}

- (void)resolveAssetFromItems {
    self.currentAsset = nil;
    self.currentPath = nil;
    for (id item in _items) {
        id asset = SpliceKitBRAWHudResolveAsset(item);
        if (!asset) continue;
        NSString *path = SpliceKitBRAWHudNormalizedPath(asset);
        if (path.length == 0) path = SpliceKitBRAWHudNormalizedPath(item);
        if (path.length > 0) {
            self.currentAsset = asset;
            self.currentPath = path;
            return;
        }
    }
}

- (void)reloadAdjustmentInfoFromAsset {
    NSDictionary *top = nil;
    if ([_currentAsset respondsToSelector:@selector(rawProcessorSettings)]) {
        id raw = ((id (*)(id, SEL))objc_msgSend)(_currentAsset, @selector(rawProcessorSettings));
        if ([raw isKindOfClass:[NSDictionary class]]) top = raw;
    }
    self.adjustmentInfo = [SpliceKitBRAWAdjustmentInfo infoFromRawProcessorSettings:top];
}

#pragma mark NSWindowDelegate
- (void)windowWillClose:(NSNotification *)notification {
    // Nothing special — the singleton keeps its state for next open.
}

@end
