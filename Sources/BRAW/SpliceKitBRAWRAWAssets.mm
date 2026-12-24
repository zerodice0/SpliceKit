//
//  SpliceKitBRAWRAWAssets.mm
//  Identifies BRAW-backed items and reads their media paths and adjustment settings.
//

#import "SpliceKitBRAWRAWInternal.h"

#pragma mark - BRAW detection helpers
static BOOL SpliceKitBRAWRAWIsBRAWFourCC(FourCharCode c) {
    return c == 'braw' || c == 'brxq' || c == 'brst' || c == 'brvn' ||
           c == 'brs2' || c == 'brxh';
}

void SpliceKitBRAWRAWTrace(NSString *message) {
    if (message.length == 0) return;
    NSString *path = @"/tmp/splicekit-braw.log";
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
    }
    NSString *line = [NSString stringWithFormat:@"%@ [raw-settings] %@\n", [NSDate date], message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) return;
    @try { [handle seekToEndOfFile]; [handle writeData:data]; }
    @catch (__unused NSException *e) {}
    @finally { [handle closeFile]; }
}

// Return YES if the receiver is backed by a .braw file. Works on FFAsset /
// FFSourceVideoFig / FFAnchoredMediaComponent. Prefers the codecType fourcc
// when available, falls back to URL extension because fresh FFAssets can
// have codecType == 0 before the decoder has populated it.
BOOL SpliceKitBRAWRAWHasBRAWCodec(id obj) {
    if (!obj) return NO;
    if ([obj respondsToSelector:@selector(codecType)]) {
        FourCharCode codec = ((FourCharCode (*)(id, SEL))objc_msgSend)(obj, @selector(codecType));
        if (SpliceKitBRAWRAWIsBRAWFourCC(codec)) return YES;
    }
    if ([obj respondsToSelector:@selector(videoCodecType4CC)]) {
        FourCharCode codec = ((FourCharCode (*)(id, SEL))objc_msgSend)(obj, @selector(videoCodecType4CC));
        if (SpliceKitBRAWRAWIsBRAWFourCC(codec)) return YES;
    }
    if ([obj respondsToSelector:@selector(videoFormatName)]) {
        NSString *name = ((NSString *(*)(id, SEL))objc_msgSend)(obj, @selector(videoFormatName));
        if ([name isKindOfClass:[NSString class]] &&
            ([name rangeOfString:@"BRAW" options:NSCaseInsensitiveSearch].location != NSNotFound ||
             [name rangeOfString:@"Blackmagic" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
            return YES;
        }
    }
    SEL urlSelectors[] = { @selector(originalMediaURL), @selector(fileURL), @selector(URL) };
    for (size_t i = 0; i < sizeof(urlSelectors) / sizeof(SEL); ++i) {
        if (![obj respondsToSelector:urlSelectors[i]]) continue;
        NSURL *url = ((NSURL *(*)(id, SEL))objc_msgSend)(obj, urlSelectors[i]);
        if ([url isKindOfClass:[NSURL class]] &&
            [url.pathExtension caseInsensitiveCompare:@"braw"] == NSOrderedSame) {
            return YES;
        }
    }
    return NO;
}

static NSURL *SpliceKitBRAWRAWURLFromValue(id value) {
    if (!value || value == (id)kCFNull) return nil;
    if ([value isKindOfClass:[NSURL class]]) return value;
    if ([value isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)value) {
            NSURL *url = SpliceKitBRAWRAWURLFromValue(item);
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

NSString *SpliceKitBRAWRAWNormalizedMediaPathFromObject(id root) {
    if (!root) return nil;
    id target = root;
    if ([target respondsToSelector:@selector(primaryObject)]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(target, @selector(primaryObject));
        if (primary) target = primary;
    }
    NSArray<NSString *> *keyPaths = @[
        @"originalMediaURL", @"fileURL", @"URL", @"persistentFileURL",
        @"media.originalMediaURL", @"media.fileURL", @"asset.originalMediaURL",
        @"originalMediaRep.fileURL", @"originalMediaRep.fileURLs",
        @"currentRep.fileURL", @"currentRep.fileURLs",
        @"media.originalMediaRep.fileURLs",
        @"assetMediaReference.resolvedURL",
        @"clipInPlace.asset.originalMediaURL",
    ];
    for (NSString *keyPath in keyPaths) {
        @try {
            id value = [target valueForKeyPath:keyPath];
            NSURL *url = SpliceKitBRAWRAWURLFromValue(value);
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

NSDictionary *SpliceKitBRAWRAWSettingsDictFromRAWAdjustmentInfo(id rawAdjustmentInfo) {
    if (!rawAdjustmentInfo || rawAdjustmentInfo == (id)kCFNull) return nil;
    SEL snapshotSel = NSSelectorFromString(@"snapshotSettings");
    if (![rawAdjustmentInfo respondsToSelector:snapshotSel]) return nil;
    id snapshot = ((id (*)(id, SEL))objc_msgSend)(rawAdjustmentInfo, snapshotSel);
    SEL settingsSel = NSSelectorFromString(@"settings");
    if (!snapshot || ![snapshot respondsToSelector:settingsSel]) return nil;
    id settings = ((id (*)(id, SEL))objc_msgSend)(snapshot, settingsSel);
    return [settings isKindOfClass:[NSDictionary class]] ? settings : nil;
}

// Determine whether any of the given inspector items resolves back to a
// BRAW-backed asset. Walks item -> asset/media/firstAsset/originalMediaRep.
BOOL SpliceKitBRAWRAWAnyItemIsBRAW(id items) {
    if (![items respondsToSelector:@selector(count)]) return NO;
    NSUInteger n = ((NSUInteger (*)(id, SEL))objc_msgSend)(items, @selector(count));
    if (n == 0) return NO;
    for (NSUInteger i = 0; i < n; ++i) {
        id item = nil;
        if ([items respondsToSelector:@selector(objectAtIndex:)]) {
            item = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(items, @selector(objectAtIndex:), i);
        }
        if (!item) continue;
        SEL probes[] = {
            @selector(asset),
            @selector(media),
            @selector(firstAsset),
            @selector(firstAssetIfOnlyOneVideo),
            @selector(originalMediaRep),
        };
        id chain[8] = { item };
        size_t chainLen = 1;
        for (size_t p = 0; p < sizeof(probes) / sizeof(SEL) && chainLen < 8; ++p) {
            id current = chain[chainLen - 1];
            if (!current || ![current respondsToSelector:probes[p]]) continue;
            id next = ((id (*)(id, SEL))objc_msgSend)(current, probes[p]);
            if (next) chain[chainLen++] = next;
        }
        for (size_t c = 0; c < chainLen; ++c) {
            if (SpliceKitBRAWRAWHasBRAWCodec(chain[c])) return YES;
        }
    }
    return NO;
}
