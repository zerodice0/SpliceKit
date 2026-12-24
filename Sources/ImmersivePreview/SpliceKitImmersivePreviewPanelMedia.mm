//
//  SpliceKitImmersivePreviewPanelMedia.mm
//  Describes immersive clips and resolves media paths from clip objects, the playhead, and selection.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

NSDictionary *SKIPDescribeImmersiveClipAtPath(NSString *path, NSError **error) {
    NSString *standardizedPath = path.stringByStandardizingPath ?: @"";
    if (standardizedPath.length == 0) {
        if (error) *error = SKIPImmersivePreviewError(-21, @"No immersive BRAW path was provided");
        return nil;
    }
    if (!standardizedPath.isAbsolutePath) {
        if (error) *error = SKIPImmersivePreviewError(-21, @"Immersive BRAW path must be absolute");
        return nil;
    }
    if (![[standardizedPath.pathExtension lowercaseString] isEqualToString:@"braw"]) {
        if (error) *error = SKIPImmersivePreviewError(-21, @"Immersive preview only supports .braw files");
        return nil;
    }
    BOOL isDirectory = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:standardizedPath isDirectory:&isDirectory] || isDirectory) {
        if (error) *error = SKIPImmersivePreviewError(-21, @"Immersive BRAW file does not exist");
        return nil;
    }

    NSDictionary *description = SpliceKit_handleBRAWDescribeImmersive(@{
        @"path": standardizedPath,
        @"motionPreviewCount": @4,
    });
    NSArray *clips = [description[@"clips"] isKindOfClass:[NSArray class]] ? description[@"clips"] : nil;
    NSDictionary *clip = [clips.firstObject isKindOfClass:[NSDictionary class]] ? clips.firstObject : nil;
    NSString *clipError = [clip[@"error"] isKindOfClass:[NSString class]] ? clip[@"error"] : nil;
    if (!clip || clipError.length > 0) {
        if (error) {
            *error = SKIPImmersivePreviewError(-22,
                                               clipError.length > 0
                                                ? clipError
                                                : @"Unable to describe immersive BRAW clip");
        }
        return nil;
    }
    return clip;
}

static NSURL *SKIPFirstFileURLFromArray(id value) {
    if (![value isKindOfClass:[NSArray class]]) return nil;
    NSArray *items = (NSArray *)value;
    if (items.count == 0) return nil;
    id first = items.firstObject;
    return [first isKindOfClass:[NSURL class]] ? first : nil;
}

NSURL *SKIPDirectMediaURLForClipObject(id clip) {
    if (!clip) return nil;

    id clipForMedia = clip;
    SEL primarySel = NSSelectorFromString(@"primaryObject");
    if ([clipForMedia respondsToSelector:primarySel]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, primarySel);
        if (primary) clipForMedia = primary;
    }

    SEL containedSel = NSSelectorFromString(@"containedItems");
    if ([clipForMedia respondsToSelector:containedSel]) {
        id contained = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, containedSel);
        if ([contained isKindOfClass:[NSArray class]]) {
            for (id child in (NSArray *)contained) {
                NSString *className = NSStringFromClass([child class]);
                if ([className containsString:@"MediaComponent"] ||
                    [className containsString:@"Asset"] ||
                    [className containsString:@"Clip"]) {
                    clipForMedia = child;
                    break;
                }
            }
        }
    }

    @try {
        SEL originalMediaURLSel = NSSelectorFromString(@"originalMediaURL");
        if ([clipForMedia respondsToSelector:originalMediaURLSel]) {
            id url = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, originalMediaURLSel);
            if ([url isKindOfClass:[NSURL class]]) return url;
        }

        id media = nil;
        SEL mediaSel = NSSelectorFromString(@"media");
        if ([clipForMedia respondsToSelector:mediaSel]) {
            media = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, mediaSel);
        }
        if (media) {
            if ([media respondsToSelector:originalMediaURLSel]) {
                id url = ((id (*)(id, SEL))objc_msgSend)(media, originalMediaURLSel);
                if ([url isKindOfClass:[NSURL class]]) return url;
            }

            SEL repSel = NSSelectorFromString(@"originalMediaRep");
            if ([media respondsToSelector:repSel]) {
                id rep = ((id (*)(id, SEL))objc_msgSend)(media, repSel);
                SEL fileURLsSel = NSSelectorFromString(@"fileURLs");
                if (rep && [rep respondsToSelector:fileURLsSel]) {
                    NSURL *url = SKIPFirstFileURLFromArray(((id (*)(id, SEL))objc_msgSend)(rep, fileURLsSel));
                    if (url) return url;
                }
            }

            repSel = NSSelectorFromString(@"currentRep");
            if ([media respondsToSelector:repSel]) {
                id rep = ((id (*)(id, SEL))objc_msgSend)(media, repSel);
                SEL fileURLsSel = NSSelectorFromString(@"fileURLs");
                if (rep && [rep respondsToSelector:fileURLsSel]) {
                    NSURL *url = SKIPFirstFileURLFromArray(((id (*)(id, SEL))objc_msgSend)(rep, fileURLsSel));
                    if (url) return url;
                }
            }
        }

        SEL refSel = NSSelectorFromString(@"assetMediaReference");
        if ([clipForMedia respondsToSelector:refSel]) {
            id ref = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, refSel);
            SEL resolvedSel = NSSelectorFromString(@"resolvedURL");
            if (ref && [ref respondsToSelector:resolvedSel]) {
                id url = ((id (*)(id, SEL))objc_msgSend)(ref, resolvedSel);
                if ([url isKindOfClass:[NSURL class]]) return url;
            }
        }
    } @catch (__unused NSException *exception) {
    }

    return nil;
}

static NSString *SKIPTimelineClipPathNearPlayheadOnMainThread(void) {
    id item = SKIPTimelineClipNearPlayhead();
    if (!item) return nil;

    NSURL *mediaURL = SKIPDirectMediaURLForClipObject(item);
    NSString *path = mediaURL.path.stringByStandardizingPath;
    return path.length > 0 ? path : nil;
}

NSString *SpliceKit_copyTimelineClipPathNearPlayhead(void) {
    __block NSString *path = nil;
    if ([NSThread isMainThread]) {
        path = SKIPTimelineClipPathNearPlayheadOnMainThread();
    } else {
        SpliceKit_executeOnMainThread(^{
            path = SKIPTimelineClipPathNearPlayheadOnMainThread();
        });
    }
    return path;
}

NSString *SKIPResolveFirstPathFromSelection(void) {
    @try {
        NSString *timelinePath = SpliceKit_copyTimelineClipPathNearPlayhead() ?: @"";
        if (timelinePath.length == 0) return nil;

        NSString *path = SpliceKitBRAWResolveOriginalPathForPublic(timelinePath) ?: @"";
        if (path.length == 0 || ![[path.pathExtension lowercaseString] isEqualToString:@"braw"]) {
            return nil;
        }

        return [[NSURL fileURLWithPath:path] URLByResolvingSymlinksInPath].path.stringByStandardizingPath;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}
