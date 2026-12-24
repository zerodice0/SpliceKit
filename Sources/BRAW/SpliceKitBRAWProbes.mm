//
//  SpliceKitBRAWProbes.mm
//  Resolves clips and reports SDK and AVFoundation diagnostics for BRAW media.
//

#import "SpliceKitBRAWInternal.h"

NSDictionary *SpliceKitBRAWErrorResult(NSString *message) {
    return @{@"error": message ?: @"Blackmagic RAW probe failed"};
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWAVProbe(NSDictionary *params) {
    NSString *path = params[@"path"];
    if (![path isKindOfClass:[NSString class]] || path.length == 0) {
        return SpliceKitBRAWErrorResult(@"avProbe requires `path`");
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    NSDictionary *opts = @{ @"AVURLAssetOverrideMIMETypeKey": @"video/quicktime" };
    AVURLAsset *asset = [[AVURLAsset alloc] initWithURL:url options:opts];
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"path"] = path;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration", @"playable"] completionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    (void)dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC));

    NSError *err = nil;
    AVKeyValueStatus status = [asset statusOfValueForKey:@"tracks" error:&err];
    result[@"tracksStatus"] = @((int)status);
    if (err) result[@"tracksError"] = err.localizedDescription ?: err.description;
    result[@"trackCount"] = @(asset.tracks.count);
    result[@"playable"] = @(asset.isPlayable);
    result[@"readable"] = @(asset.isReadable);

    NSMutableArray *tracks = [NSMutableArray array];
    for (AVAssetTrack *track in asset.tracks) {
        NSMutableDictionary *t = [NSMutableDictionary dictionary];
        t[@"type"] = track.mediaType ?: @"?";
        t[@"enabled"] = @(track.isEnabled);
        t[@"playable"] = @(track.isPlayable);
        t[@"decodable"] = @(track.isDecodable);
        NSMutableArray *fds = [NSMutableArray array];
        for (id fd in track.formatDescriptions) {
            CMFormatDescriptionRef f = (__bridge CMFormatDescriptionRef)fd;
            FourCharCode st = CMFormatDescriptionGetMediaSubType(f);
            char c[5] = { (char)((st>>24)&0xff), (char)((st>>16)&0xff), (char)((st>>8)&0xff), (char)(st&0xff), 0 };
            NSMutableDictionary *fdDict = [NSMutableDictionary dictionary];
            fdDict[@"fourcc"] = [NSString stringWithUTF8String:c];
            if (CMFormatDescriptionGetMediaType(f) == kCMMediaType_Video) {
                CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(f);
                fdDict[@"width"] = @(dims.width);
                fdDict[@"height"] = @(dims.height);
                fdDict[@"hasExtensions"] = @(CMFormatDescriptionGetExtensions(f) != NULL);
            }
            [fds addObject:fdDict];
        }
        t[@"formatDescriptions"] = fds;
        [tracks addObject:t];
    }
    result[@"tracks"] = tracks;

    AVAssetTrack *videoTrack = [[asset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (videoTrack) {
        NSError *readerErr = nil;
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&readerErr];
        if (readerErr) result[@"readerInitError"] = readerErr.localizedDescription;
        if (reader) {
            NSDictionary *outputSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) };
            AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:videoTrack outputSettings:outputSettings];
            if ([reader canAddOutput:output]) {
                [reader addOutput:output];
                BOOL started = [reader startReading];
                result[@"readerStartReading"] = @(started);
                if (started) {
                    CMSampleBufferRef sample = [output copyNextSampleBuffer];
                    if (sample) {
                        CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sample);
                        result[@"sampleValid"] = @(pb != NULL);
                        if (pb) {
                            result[@"sampleWidth"] = @(CVPixelBufferGetWidth(pb));
                            result[@"sampleHeight"] = @(CVPixelBufferGetHeight(pb));
                        }
                        CFRelease(sample);
                    } else {
                        result[@"sampleValid"] = @NO;
                        if (reader.error) result[@"readerError"] = reader.error.localizedDescription;
                        result[@"readerStatus"] = @(reader.status);
                    }
                    [reader cancelReading];
                }
            } else {
                result[@"canAddOutput"] = @NO;
            }
        }
    }
    return @{ @"status": @"ok", @"result": result };
}

#if SPLICEKIT_HAS_BRAW_SDK

static NSURL *SpliceKitBRAWURLFromValue(id value) {
    if (!value || value == (id)kCFNull) return nil;
    if ([value isKindOfClass:[NSURL class]]) return value;
    if ([value isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)value) {
            NSURL *url = SpliceKitBRAWURLFromValue(item);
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

static NSURL *SpliceKitBRAWMediaURLForClipObject(id clip) {
    if (!clip) return nil;

    id target = clip;
    SEL primarySel = NSSelectorFromString(@"primaryObject");
    if ([target respondsToSelector:primarySel]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(target, primarySel);
        if (primary) target = primary;
    }

    NSArray<NSString *> *keyPaths = @[
        @"originalMediaURL",
        @"media.originalMediaURL",
        @"media.fileURL",
        @"assetMediaReference.resolvedURL",
        @"media.originalMediaRep.fileURLs",
        @"media.currentRep.fileURLs",
        @"clipInPlace.asset.originalMediaURL",
    ];

    for (NSString *keyPath in keyPaths) {
        @try {
            id value = [target valueForKeyPath:keyPath];
            NSURL *url = SpliceKitBRAWURLFromValue(value);
            if (url) return url;
        } @catch (NSException *exception) {
        }
    }

    SEL containedSel = NSSelectorFromString(@"containedItems");
    if ([target respondsToSelector:containedSel]) {
        id contained = ((id (*)(id, SEL))objc_msgSend)(target, containedSel);
        for (id child in SpliceKitBRAWArrayFromContainer(contained)) {
            NSURL *url = SpliceKitBRAWMediaURLForClipObject(child);
            if (url) return url;
        }
    }

    return nil;
}

NSString *SpliceKitBRAWNormalizeProbePath(id candidate) {
    NSURL *url = SpliceKitBRAWURLFromValue(candidate);
    if (url.isFileURL) {
        NSURL *resolvedURL = [url URLByResolvingSymlinksInPath];
        NSString *resolvedPath = resolvedURL.path.stringByStandardizingPath;
        if (resolvedPath.length > 0) return resolvedPath;
        return url.path.stringByStandardizingPath;
    }
    if ([candidate isKindOfClass:[NSString class]]) {
        NSString *path = [(NSString *)candidate stringByStandardizingPath];
        if (path.length == 0) return nil;
        NSURL *resolvedURL = [[NSURL fileURLWithPath:path] URLByResolvingSymlinksInPath];
        NSString *resolvedPath = resolvedURL.path.stringByStandardizingPath;
        return resolvedPath.length > 0 ? resolvedPath : path;
    }
    return nil;
}

BOOL SpliceKitBRAWIsClipPath(NSString *path) {
    return [[path.pathExtension lowercaseString] isEqualToString:@"braw"];
}

static void SpliceKitBRAWAppendPath(NSMutableOrderedSet<NSString *> *paths,
                                    NSMutableArray<NSDictionary *> *skipped,
                                    NSString *path,
                                    NSString *source) {
    if (path.length == 0) return;
    if (!SpliceKitBRAWIsClipPath(path)) {
        [skipped addObject:@{
            @"source": source ?: @"input",
            @"path": path,
            @"reason": @"Not a .braw clip",
        }];
        return;
    }
    [paths addObject:path];
}

NSArray<NSString *> *SpliceKitBRAWResolveProbePaths(NSDictionary *params,
                                                           NSMutableArray<NSDictionary *> *skipped) {
    NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];

    NSString *singlePath = SpliceKitBRAWNormalizeProbePath(params[@"path"]);
    if (singlePath.length > 0) {
        SpliceKitBRAWAppendPath(paths, skipped, singlePath, @"path");
    }

    id manyPaths = params[@"paths"];
    if ([manyPaths isKindOfClass:[NSArray class]]) {
        for (id candidate in (NSArray *)manyPaths) {
            NSString *path = SpliceKitBRAWNormalizeProbePath(candidate);
            if (path.length > 0) {
                SpliceKitBRAWAppendPath(paths, skipped, path, @"paths");
            }
        }
    }

    NSMutableArray<NSString *> *handles = [NSMutableArray array];
    NSString *singleHandle = SpliceKit_jsonString(params[@"handle"]);
    if (singleHandle.length > 0) [handles addObject:singleHandle];
    if ([params[@"handles"] isKindOfClass:[NSArray class]]) {
        for (id value in params[@"handles"]) {
            NSString *handle = SpliceKit_jsonString(value);
            if (handle) [handles addObject:handle];
        }
    }
    if (handles.count > 0) {
        NSMutableArray<NSString *> *mediaPaths = [NSMutableArray arrayWithCapacity:handles.count];
        SpliceKit_executeOnMainThread(^{
            for (NSString *handle in handles) {
                NSURL *url = SpliceKitBRAWMediaURLForClipObject(SpliceKit_resolveHandle(handle));
                [mediaPaths addObject:url.isFileURL ? (url.path ?: @"") : @""];
            }
        });
        [mediaPaths enumerateObjectsUsingBlock:^(NSString *value, NSUInteger index, BOOL *stop) {
            NSString *source = [NSString stringWithFormat:@"handle:%@", handles[index]];
            NSString *path = value.length > 0 ? SpliceKitBRAWNormalizeProbePath(value) : nil;
            if (path.length > 0) {
                SpliceKitBRAWAppendPath(paths, skipped, path, source);
            } else {
                [skipped addObject:@{@"source": source, @"reason": @"Handle did not resolve to a clip media URL"}];
            }
        }];
    }

    BOOL shouldUseSelection = (paths.count == 0) || [params[@"selected"] boolValue];
    if (shouldUseSelection) {
        NSMutableArray<NSString *> *mediaPaths = [NSMutableArray array];
        SpliceKit_executeOnMainThread(^{
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) return;

            NSArray *selectedItems = nil;
            SEL richSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
            if ([timeline respondsToSelector:richSel]) {
                id result = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, richSel, NO, NO);
                selectedItems = SpliceKitBRAWArrayFromContainer(result);
            }

            SEL selectedSel = @selector(selectedItems);
            if (selectedItems.count == 0 && [timeline respondsToSelector:selectedSel]) {
                id result = ((id (*)(id, SEL))objc_msgSend)(timeline, selectedSel);
                selectedItems = SpliceKitBRAWArrayFromContainer(result);
            }
            for (id item in selectedItems) {
                NSURL *url = SpliceKitBRAWMediaURLForClipObject(item);
                [mediaPaths addObject:url.isFileURL ? (url.path ?: @"") : @""];
            }
        });

        for (NSString *value in mediaPaths) {
            NSString *path = value.length > 0 ? SpliceKitBRAWNormalizeProbePath(value) : nil;
            if (path.length > 0) {
                SpliceKitBRAWAppendPath(paths, skipped, path, @"selected");
            } else {
                [skipped addObject:@{
                    @"source": @"selected",
                    @"reason": @"Selected item did not resolve to a clip media URL",
                }];
            }
        }
    }

    return paths.array;
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWProbe(NSDictionary *params) {
    NSUInteger metadataLimit = 16;
    if ([params[@"metadataLimit"] respondsToSelector:@selector(unsignedIntegerValue)]) {
        metadataLimit = MAX((NSUInteger)1, [params[@"metadataLimit"] unsignedIntegerValue]);
    }

    NSInteger decodeFrameIndex = -1;
    if ([params[@"decodeFrameIndex"] respondsToSelector:@selector(integerValue)]) {
        decodeFrameIndex = [params[@"decodeFrameIndex"] integerValue];
    }

    BOOL includeMetadata = [params[@"includeMetadata"] boolValue];
    BOOL includeProcessing = [params[@"includeProcessing"] boolValue];
    BOOL includeAudio = [params[@"includeAudio"] boolValue];

    NSMutableArray<NSDictionary *> *skipped = [NSMutableArray array];
    NSArray<NSString *> *paths = SpliceKitBRAWResolveProbePaths(params, skipped);
    if (paths.count == 0) {
        return SpliceKitBRAWErrorResult(@"No .braw paths were resolved. Provide `path`/`handle`, or select a .braw clip in the active timeline.");
    }

    NSString *frameworkBinary = nil;
    NSString *frameworkLoadPath = nil;
    NSString *loadError = nil;
    IBlackmagicRawFactory *factory = SpliceKitBRAWCreateFactory(&frameworkBinary, &frameworkLoadPath, &loadError);
    if (!factory) {
        return SpliceKitBRAWErrorResult(loadError);
    }

    NSMutableArray<NSDictionary *> *clips = [NSMutableArray arrayWithCapacity:paths.count];
    for (NSString *path in paths) {
        [clips addObject:SpliceKitBRAWProbeClip(factory,
                                                path,
                                                decodeFrameIndex,
                                                metadataLimit,
                                                includeMetadata,
                                                includeProcessing,
                                                includeAudio)];
    }

    factory->Release();

    return @{
        @"status": @"ok",
        @"frameworkBinary": frameworkBinary ?: @"",
        @"frameworkLoadPath": frameworkLoadPath ?: @"",
        @"paths": paths,
        @"skipped": skipped,
        @"clips": clips,
    };
}

#endif
