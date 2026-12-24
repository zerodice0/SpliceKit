//
//  SpliceKitBRAWSettingsHud.mm
//  Manages the adjustment window and resolves its selected asset.
//

#import "SpliceKitBRAWSettingsHudInternal.h"
#import "SpliceKit.h"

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

static id SpliceKitBRAWHudLibrary(id object) {
    return [object respondsToSelector:@selector(library)]
        ? ((id (*)(id, SEL))objc_msgSend)(object, @selector(library)) : nil;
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
        _closingLibraries = [NSHashTable weakObjectsHashTable];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(libraryWillClose:)
                                                     name:@"FFLibraryDocumentWillCloseNotification"
                                                   object:nil];
    }
    return self;
}

- (BOOL)isHUDVisible {
    return _panel.isVisible;
}

- (void)openForItems:(NSArray *)items {
    if (self.persistPending) {
        [self persistAssetSettingsNow];
        if (self.persistPending) {
            [_panel makeKeyAndOrderFront:nil];
            return;
        }
    }
    self.persistGeneration++;
    self.persistPending = NO;
    [self resolveAssetFromItems:items];
    [self reloadAdjustmentInfoFromAsset];
    [self ensurePanel];
    [self rebuildControls];
    [self refreshControlValues];
    [_panel makeKeyAndOrderFront:nil];
}

- (void)closeHUD {
    [_panel orderOut:nil];
}

- (void)resolveAssetFromItems:(NSArray *)items {
    self.currentAsset = nil;
    self.currentPath = nil;
    self.currentLibrary = nil;
    for (id item in items) {
        id asset = SpliceKitBRAWHudResolveAsset(item);
        if (!asset) continue;
        NSString *path = SpliceKitBRAWHudNormalizedPath(asset);
        if (path.length == 0) path = SpliceKitBRAWHudNormalizedPath(item);
        if (path.length > 0) {
            self.currentAsset = asset;
            self.currentPath = path;
            self.currentLibrary = SpliceKitBRAWHudLibrary(asset);
            return;
        }
    }
}

- (void)reloadAdjustmentInfoFromAsset {
    NSDictionary *top = nil;
    id asset = self.currentAsset;
    if ([asset respondsToSelector:@selector(rawProcessorSettings)]) {
        id raw = ((id (*)(id, SEL))objc_msgSend)(asset, @selector(rawProcessorSettings));
        if ([raw isKindOfClass:[NSDictionary class]]) top = raw;
    }
    self.adjustmentInfo = [SpliceKitBRAWAdjustmentInfo infoFromRawProcessorSettings:top];
}

- (void)libraryWillClose:(NSNotification *)notification {
    dispatch_block_t clear = ^{
        id closing = notification.object;
        id library = SpliceKitBRAWHudLibrary(closing) ?: closing;
        if (library) [self.closingLibraries addObject:library];
        if (library && self.currentLibrary && library != self.currentLibrary) return;

        self.persistGeneration++;
        if (self.persistPending && self.currentPath.length > 0) {
            SpliceKitBRAW_SetRAWSettingsForPath((__bridge CFStringRef)self.currentPath, NULL);
        }
        self.persistPending = NO;
        self.currentLibrary = nil;
        self.currentAsset = nil;
        self.currentPath = nil;
        [self closeHUD];
    };
    if ([NSThread isMainThread]) clear();
    else SpliceKit_executeOnMainThreadAsync(clear);
}

@end
