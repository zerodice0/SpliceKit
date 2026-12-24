//
//  SpliceKitBRAWProbes.mm
//  Resolves clips for BRAW probes and reports SDK, AVFoundation, and Final Cut Pro provider diagnostics.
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

static NSString *SpliceKitBRAWMissingReasonName(NSInteger reason) {
    switch (reason) {
        case 0: return @"none";
        case 2: return @"rosetta-required";
        case 3: return @"video-decoder-disabled";
        case 4: return @"video-decoder-conflict";
        case 5: return @"format-reader-disabled";
        case 6: return @"format-reader-conflict";
        case 7: return @"format-reader-unavailable";
        case 8: return @"stale-media-reader-cache";
        default: return [NSString stringWithFormat:@"unknown-%ld", (long)reason];
    }
}

static NSDictionary *SpliceKitBRAWProviderProbeForPath(NSString *path, BOOL includeProviderValidation) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"path"] = path ?: @"";

    if (!path.length) {
        result[@"error"] = @"missing path";
        return result;
    }

    Class providerClass = objc_getClass("FFProvider");
    Class providerFigClass = objc_getClass("FFProviderFig");
    if (!providerClass || !providerFigClass) {
        result[@"error"] = @"FFProvider / FFProviderFig classes are unavailable";
        return result;
    }

    NSURL *url = [NSURL fileURLWithPath:path];
    NSString *extension = url.pathExtension ?: @"";
    NSString *uti = ((id (*)(id, SEL, id))objc_msgSend)(providerClass, NSSelectorFromString(@"getUTTypeForURL:"), url);

    result[@"extension"] = extension;
    result[@"uti"] = uti ?: (id)[NSNull null];
    result[@"providerShimClass"] = NSStringFromClass(providerFigClass) ?: (id)[NSNull null];
    result[@"providerFigExtensions"] = SpliceKitBRAWArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(providerFigClass, @selector(extensions))) ?: @[];
    result[@"providerFigUTIs"] = SpliceKitBRAWArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(providerFigClass, @selector(utis))) ?: @[];

    if (!includeProviderValidation) {
        return result;
    }

    Class resolvedClass = ((Class (*)(id, SEL, id, id))objc_msgSend)(
        providerClass,
        NSSelectorFromString(@"providerClassForUTIType:extension:"),
        uti,
        extension);
    if (resolvedClass) {
        result[@"providerClass"] = NSStringFromClass(resolvedClass);
    } else {
        result[@"providerClass"] = [NSNull null];
    }

    BOOL pluginMissing = NO;
    int missingReason = 0;
    BOOL validSource = ((BOOL (*)(id, SEL, id, BOOL *, int *))objc_msgSend)(
        providerClass,
        NSSelectorFromString(@"providerHasValidSourceForURL:pluginMissing:missingReason:"),
        url,
        &pluginMissing,
        &missingReason);
    result[@"providerHasValidSource"] = @(validSource);
    result[@"pluginMissing"] = @(pluginMissing);
    result[@"missingReason"] = @(missingReason);
    result[@"missingReasonName"] = SpliceKitBRAWMissingReasonName(missingReason);

    if (!validSource && pluginMissing && missingReason == 8 && providerFigClass) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            providerFigClass,
            NSSelectorFromString(@"invalidateMediaReaderForURL:"),
            url);
        BOOL retryPluginMissing = NO;
        int retryReason = 0;
        BOOL retryValid = ((BOOL (*)(id, SEL, id, BOOL *, int *))objc_msgSend)(
            providerClass,
            NSSelectorFromString(@"providerHasValidSourceForURL:pluginMissing:missingReason:"),
            url,
            &retryPluginMissing,
            &retryReason);
        result[@"afterInvalidate"] = @{
            @"providerHasValidSource": @(retryValid),
            @"pluginMissing": @(retryPluginMissing),
            @"missingReason": @(retryReason),
            @"missingReasonName": SpliceKitBRAWMissingReasonName(retryReason),
        };
    }

    id provider = ((id (*)(id, SEL, id))objc_msgSend)(providerClass, NSSelectorFromString(@"newProviderForURL:"), url);
    if (provider) {
        result[@"newProviderClass"] = NSStringFromClass([provider class]) ?: (id)[NSNull null];

        int providerReason = 0;
        if ([provider respondsToSelector:NSSelectorFromString(@"pluginMissing:")]) {
            BOOL providerMissing = ((BOOL (*)(id, SEL, int *))objc_msgSend)(
                provider,
                NSSelectorFromString(@"pluginMissing:"),
                &providerReason);
            result[@"providerInstancePluginMissing"] = @(providerMissing);
            result[@"providerInstanceMissingReason"] = @(providerReason);
            result[@"providerInstanceMissingReasonName"] = SpliceKitBRAWMissingReasonName(providerReason);
        }

        if ([provider respondsToSelector:NSSelectorFromString(@"copyMediaExtensionInfo")]) {
            id info = ((id (*)(id, SEL))objc_msgSend)(provider, NSSelectorFromString(@"copyMediaExtensionInfo"));
            if (info) {
                result[@"mediaExtensionInfo"] = info;
            }
        }

        id source = ((id (*)(id, SEL))objc_msgSend)(provider, NSSelectorFromString(@"newFirstVideoSource"));
        if (!source) {
            id audioSource = ((id (*)(id, SEL))objc_msgSend)(provider, NSSelectorFromString(@"firstAudioSource"));
            if (audioSource) {
                source = audioSource;
            }
        }
        if (source) {
            result[@"sourceClass"] = NSStringFromClass([source class]) ?: (id)[NSNull null];
            if ([source respondsToSelector:@selector(isValid)]) {
                BOOL sourceValid = ((BOOL (*)(id, SEL))objc_msgSend)(source, @selector(isValid));
                result[@"sourceValid"] = @(sourceValid);
            }
        }
    }

    return result;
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

    NSString *singleHandle = [params[@"handle"] isKindOfClass:[NSString class]] ? params[@"handle"] : @"";
    if (singleHandle.length > 0) {
        id object = SpliceKit_resolveHandle(singleHandle);
        NSString *path = SpliceKitBRAWNormalizeProbePath(SpliceKitBRAWMediaURLForClipObject(object));
        if (path.length > 0) {
            SpliceKitBRAWAppendPath(paths, skipped, path, [NSString stringWithFormat:@"handle:%@", singleHandle]);
        } else {
            [skipped addObject:@{
                @"source": [NSString stringWithFormat:@"handle:%@", singleHandle],
                @"reason": @"Handle did not resolve to a clip media URL",
            }];
        }
    }

    id manyHandles = params[@"handles"];
    if ([manyHandles isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray *)manyHandles) {
            if (![value isKindOfClass:[NSString class]]) continue;
            NSString *handle = (NSString *)value;
            id object = SpliceKit_resolveHandle(handle);
            NSString *path = SpliceKitBRAWNormalizeProbePath(SpliceKitBRAWMediaURLForClipObject(object));
            if (path.length > 0) {
                SpliceKitBRAWAppendPath(paths, skipped, path, [NSString stringWithFormat:@"handle:%@", handle]);
            } else {
                [skipped addObject:@{
                    @"source": [NSString stringWithFormat:@"handle:%@", handle],
                    @"reason": @"Handle did not resolve to a clip media URL",
                }];
            }
        }
    }

    BOOL shouldUseSelection = (paths.count == 0) || [params[@"selected"] boolValue];
    if (shouldUseSelection) {
        __block NSArray *selectedItems = @[];
        SpliceKit_executeOnMainThread(^{
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) return;

            SEL richSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
            if ([timeline respondsToSelector:richSel]) {
                id result = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, richSel, NO, NO);
                selectedItems = [SpliceKitBRAWArrayFromContainer(result) copy];
                if (selectedItems.count > 0) return;
            }

            SEL selectedSel = @selector(selectedItems);
            if ([timeline respondsToSelector:selectedSel]) {
                id result = ((id (*)(id, SEL))objc_msgSend)(timeline, selectedSel);
                selectedItems = [SpliceKitBRAWArrayFromContainer(result) copy];
            }
        });

        for (id item in selectedItems) {
            NSString *path = SpliceKitBRAWNormalizeProbePath(SpliceKitBRAWMediaURLForClipObject(item));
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

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWProviderProbe(NSDictionary *params) {
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] begin params=%@", params ?: @{}]);
    NSMutableArray<NSDictionary *> *skipped = [NSMutableArray array];
    NSArray<NSString *> *paths = SpliceKitBRAWResolveProbePaths(params, skipped);
    if (paths.count == 0) {
        SpliceKitBRAWTrace(@"[providerProbe] no paths resolved");
        return SpliceKitBRAWErrorResult(@"No .braw paths were resolved. Provide `path`/`handle`, or select a .braw clip in the active timeline.");
    }

    BOOL installProviderShim = [params[@"installProviderShim"] boolValue];
    BOOL registerWorkflowPlugins = [params[@"registerWorkflowPlugins"] boolValue];
    BOOL installUTIHook = [params[@"installUTIHook"] boolValue];
    BOOL installAVHook = [params[@"installAVHook"] boolValue];
    BOOL includeProviderValidation = [params[@"includeProviderValidation"] boolValue];
    NSString *installPhase = [params[@"installPhase"] isKindOfClass:[NSString class]] ? params[@"installPhase"] : @"both";
    BOOL installOnMainThread = [params[@"installOnMainThread"] boolValue];
    __block BOOL installResult = NO;
    NSMutableDictionary *installDiagnostics = [NSMutableDictionary dictionary];

    if (installUTIHook) {
        BOOL utiInstalled = SpliceKit_installBRAWUTITypeConformanceHook();
        installDiagnostics[@"utiConformanceHookInstalled"] = @(utiInstalled);
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] UTI hook install result=%@", utiInstalled ? @"YES" : @"NO"]);
    }
    if (installAVHook) {
        BOOL avInstalled = SpliceKit_installBRAWAVURLAssetMIMEHook();
        installDiagnostics[@"avURLAssetMIMEHookInstalled"] = @(avInstalled);
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] AV hook install result=%@", avInstalled ? @"YES" : @"NO"]);
    }
    if (installProviderShim) {
        if (installOnMainThread) {
            SpliceKitBRAWTrace(@"[providerProbe] install provider shim on main thread begin");
            SpliceKit_executeOnMainThread(^{
                installResult = SpliceKitBRAWRegisterProviderShimPhase(installPhase, installDiagnostics);
            });
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] install provider shim on main thread end result=%@", installResult ? @"YES" : @"NO"]);
        } else {
            SpliceKitBRAWTrace(@"[providerProbe] install provider shim begin");
            installResult = SpliceKitBRAWRegisterProviderShimPhase(installPhase, installDiagnostics);
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] install provider shim end result=%@", installResult ? @"YES" : @"NO"]);
        }
        if (![params[@"returnStateAfterInstall"] boolValue]) {
            SpliceKitBRAWTrace(@"[providerProbe] returning after install only");
            return @{
                @"status": @"ok",
                @"paths": paths,
                @"skipped": skipped,
                @"providerShimInstalled": @(installResult),
                @"registerWorkflowPlugins": @(registerWorkflowPlugins),
                @"installPhase": installPhase,
                @"installOnMainThread": @(installOnMainThread),
                @"installDiagnostics": installDiagnostics,
                @"includeProviderValidation": @(includeProviderValidation),
            };
        }
    }

    if (registerWorkflowPlugins) {
        SpliceKitBRAWTrace(@"[providerProbe] register workflow plugins begin");
        SpliceKitBRAWRegisterProfessionalWorkflowPlugins(installDiagnostics);
        SpliceKitBRAWTrace(@"[providerProbe] register workflow plugins end");
        ((void (*)(id, SEL, id))objc_msgSend)(
            objc_getClass("FFProviderFig"),
            NSSelectorFromString(@"invalidateMediaReaderForURL:"),
            [NSURL fileURLWithPath:paths.firstObject]);
        SpliceKitBRAWTrace(@"[providerProbe] invalidated media reader cache");
    }

    SpliceKitBRAWTrace(@"[providerProbe] validating provider state");
    NSMutableDictionary *result = [[SpliceKitBRAWProviderProbeForPath(paths.firstObject, includeProviderValidation) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    result[@"status"] = result[@"error"] ? @"error" : @"ok";
    result[@"paths"] = paths;
    result[@"skipped"] = skipped;
    result[@"providerShimInstalled"] = @(installProviderShim && installResult);
    result[@"registerWorkflowPlugins"] = @(registerWorkflowPlugins);
    result[@"installUTIHook"] = @(installUTIHook);
    result[@"installAVHook"] = @(installAVHook);
    result[@"installPhase"] = installPhase;
    result[@"installOnMainThread"] = @(installOnMainThread);
    result[@"installDiagnostics"] = installDiagnostics;
    result[@"includeProviderValidation"] = @(includeProviderValidation);
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] end status=%@", result[@"status"] ?: @"<nil>"]);
    return result;
}

#endif
