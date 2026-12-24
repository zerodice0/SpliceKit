//
//  SpliceKitBatchExport.m
//  Exports timeline clips to individual files without opening the share panel.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitBatchExportInternal.h"

static NSArray *SpliceKit_collectExportableClips(id primaryObj, NSSet *selectedSet) {
    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primaryObj respondsToSelector:erSel]) return nil;

    NSArray *allItems = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
    if (![allItems isKindOfClass:[NSArray class]]) return nil;

    Class transitionClass = objc_getClass("FFAnchoredTransition");
    NSMutableArray *clips = [NSMutableArray array];

    for (id item in allItems) {
        if (transitionClass && [item isKindOfClass:transitionClass]) continue;
        NSString *className = NSStringFromClass([item class]);
        if ([className containsString:@"Gap"]) continue;
        if (selectedSet && ![selectedSet containsObject:item]) continue;

        @try {
            SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                primaryObj, erSel, item);
            NSString *name = @"Untitled";
            if ([item respondsToSelector:@selector(displayName)]) {
                id n = ((id (*)(id, SEL))objc_msgSend)(item, @selector(displayName));
                if (n) name = n;
            }
            SpliceKit_CMTime endTime = range.start;
            if (range.duration.timescale == range.start.timescale) {
                endTime.value = range.start.value + range.duration.value;
            } else if (range.duration.timescale > 0) {
                endTime.value = range.start.value +
                    (range.duration.value * range.start.timescale / range.duration.timescale);
            }
            [clips addObject:@{
                @"name": name,
                @"startTime": SpliceKit_serializeCMTime(range.start),
                @"endTime": SpliceKit_serializeCMTime(endTime),
                @"startCMTime": [NSValue valueWithBytes:&range.start objCType:@encode(SpliceKit_CMTime)],
                @"endCMTime": [NSValue valueWithBytes:&endTime objCType:@encode(SpliceKit_CMTime)],
            }];
        } @catch (NSException *e) { /* skip */ }
    }
    return clips;
}

static NSURL *sBatchExportFolderURL = nil;
static NSString *sBatchExportFileName = nil;
static BOOL sBatchExportActive = NO;
static BOOL sBatchExportSharing = NO;
static BOOL sBatchExportDidQueue = NO;
static SpliceKit_CMTime sBatchExportClipStart;
static SpliceKit_CMTime sBatchExportClipEnd;

NSString *SpliceKit_exportBusyError(void) {
    return sBatchExportActive ? @"A batch export is already in progress" : nil;
}

static BOOL SpliceKit_isCurrentExportTimeline(id timeline, id sequence) {
    return SpliceKit_getActiveTimelineModule() == timeline &&
        ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) == sequence;
}

// Workspace calls can arrive off-main. Suppress only files in this batch's output directory.
static os_unfair_lock sWorkspaceLock = OS_UNFAIR_LOCK_INIT;
static NSString *sBatchExportWorkspaceFolder = nil;
static NSUInteger sBatchExportPendingCount = 0;
static IMP sOrigOpenURL, sOrigRevealURLs, sOrigOpenURLConfig, sOrigOpenURLs, sOrigOpenFile;

static void SpliceKit_setBatchWorkspaceState(NSString *folder, NSUInteger count) {
    os_unfair_lock_lock(&sWorkspaceLock);
    sBatchExportWorkspaceFolder = folder;
    sBatchExportPendingCount = count;
    os_unfair_lock_unlock(&sWorkspaceLock);
}

static BOOL SpliceKit_isBatchOutput(id item, NSString *folder) {
    NSString *path = [item isKindOfClass:[NSURL class]] && [(NSURL *)item isFileURL] ? [(NSURL *)item path] :
        SpliceKit_jsonString(item);
    return [path.stringByStandardizingPath.stringByDeletingLastPathComponent isEqualToString:folder];
}

static BOOL SpliceKit_suppressWorkspaceOutput(id item, BOOL consume) {
    os_unfair_lock_lock(&sWorkspaceLock);
    @try {
        if (!sBatchExportPendingCount) return NO;
        if ([item isKindOfClass:[NSArray class]]) {
            if (![(NSArray *)item count]) return NO;
            for (id url in (NSArray *)item) {
                if (!SpliceKit_isBatchOutput(url, sBatchExportWorkspaceFolder)) return NO;
            }
        } else if (!SpliceKit_isBatchOutput(item, sBatchExportWorkspaceFolder)) {
            return NO;
        }
        if (consume) sBatchExportPendingCount--;
        return YES;
    } @finally {
        os_unfair_lock_unlock(&sWorkspaceLock);
    }
}

static BOOL SpliceKit_swizzled_openURL(id self, SEL _cmd, id url) {
    return SpliceKit_suppressWorkspaceOutput(url, YES) ||
        ((BOOL (*)(id, SEL, id))sOrigOpenURL)(self, _cmd, url);
}

static void SpliceKit_swizzled_revealURLs(id self, SEL _cmd, id urls) {
    if (!SpliceKit_suppressWorkspaceOutput(urls, NO))
        ((void (*)(id, SEL, id))sOrigRevealURLs)(self, _cmd, urls);
}

static void SpliceKit_swizzled_openURLConfig(id self, SEL _cmd, id url, id config, void (^handler)(id, id)) {
    if (SpliceKit_suppressWorkspaceOutput(url, YES)) {
        if (handler) handler(nil, nil);
        return;
    }
    ((void (*)(id, SEL, id, id, id))sOrigOpenURLConfig)(self, _cmd, url, config, handler);
}

static void SpliceKit_swizzled_openURLs(id self, SEL _cmd, id urls, id appURL, id config, void (^handler)(id, id)) {
    if (SpliceKit_suppressWorkspaceOutput(urls, YES)) {
        if (handler) handler(nil, nil);
        return;
    }
    ((void (*)(id, SEL, id, id, id, id))sOrigOpenURLs)(self, _cmd, urls, appURL, config, handler);
}

static BOOL SpliceKit_swizzled_openFile(id self, SEL _cmd, id path) {
    return SpliceKit_suppressWorkspaceOutput(path, YES) ||
        ((BOOL (*)(id, SEL, id))sOrigOpenFile)(self, _cmd, path);
}

static void SpliceKit_installBatchWorkspaceSwizzles(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        struct { SEL selector; IMP replacement; IMP *original; } hooks[] = {
            { @selector(openURL:), (IMP)SpliceKit_swizzled_openURL, &sOrigOpenURL },
            { @selector(activateFileViewerSelectingURLs:), (IMP)SpliceKit_swizzled_revealURLs, &sOrigRevealURLs },
            { @selector(openURL:configuration:completionHandler:), (IMP)SpliceKit_swizzled_openURLConfig, &sOrigOpenURLConfig },
            { @selector(openURLs:withApplicationAtURL:configuration:completionHandler:), (IMP)SpliceKit_swizzled_openURLs, &sOrigOpenURLs },
            { @selector(openFile:), (IMP)SpliceKit_swizzled_openFile, &sOrigOpenFile },
        };
        for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
            Method method = class_getInstanceMethod(NSWorkspace.class, hooks[i].selector);
            if (method) {
                *hooks[i].original = method_getImplementation(method);
                method_setImplementation(method, hooks[i].replacement);
            }
        }
    });
}

// shareToDestination:parentWindow: has already converted the sources to CK format.
static void SpliceKit_swizzled_showSharePanel(id self, SEL _cmd, id sources, id dest, id destURL, id parentWindow) {
    if (![NSThread isMainThread] || !sBatchExportSharing) {
        SpliceKit_log(@"[BatchExport] Share is unavailable until the batch finishes");
        return;
    }
    sBatchExportSharing = NO;

    @try {
        // Determine panel class (consumer vs pro)
        BOOL isConsumer = ((BOOL (*)(id, SEL))objc_msgSend)(
            objc_getClass("Flexo"), NSSelectorFromString(@"isConsumerUI"));

        Class panelClass = isConsumer
            ? objc_getClass("FFConsumerSharePanel")
            : objc_getClass("FFSharePanel");
        if (!panelClass) panelClass = objc_getClass("FFBaseSharePanel");

        // Modify source to set clip-specific in/out range
        id firstSource = [sources isKindOfClass:[NSArray class]] ? [(NSArray *)sources firstObject] : nil;
        if (!firstSource) return;
        id sourceToUse = firstSource;

        Class timeObjClass = objc_getClass("PCTimeObject");
        SEL timeSel = @selector(timeObjectWithCMTime:);
        SEL setInOutSel = @selector(setInPoint:outPoint:);
        if ([firstSource respondsToSelector:@selector(mutableCopy)] && [(id)timeObjClass respondsToSelector:timeSel] &&
            sBatchExportClipStart.flags == 1 && sBatchExportClipEnd.flags == 1) {
            id source = [firstSource mutableCopy];
            if ([source respondsToSelector:setInOutSel]) {
                id start = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(timeObjClass, timeSel, sBatchExportClipStart);
                id end = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(timeObjClass, timeSel, sBatchExportClipEnd);
                if (start && end) {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(source, setInOutSel, start, end);
                    sourceToUse = source;
                }
            }
        }

        // Only build share jobs; running the panel would open a modal loop.
        SEL createSel = isConsumer ? @selector(sharePanelWithSource:destination:error:)
                                   : @selector(sharePanelWithSources:destination:error:);
        if (![(id)panelClass respondsToSelector:createSel]) return;
        NSError *panelError = nil;
        id panel = ((id (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            panelClass, createSel, isConsumer ? sourceToUse : @[sourceToUse], dest, &panelError);
        if (!panel) {
            SpliceKit_log(@"[BatchExport] Panel creation failed: %@", panelError.localizedDescription);
            return;
        }

        // Set destination URL to our batch export folder
        NSURL *outputFolderURL = sBatchExportFolderURL ?: (NSURL *)destURL;
        SEL setURLSel = NSSelectorFromString(@"setDestinationURL:");
        if ([panel respondsToSelector:setURLSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(panel, setURLSel, outputFolderURL);
        }

        // Set delegate (the exporter itself, needed for queuing)
        SEL setDelegateSel = NSSelectorFromString(@"setDelegate:");
        if ([panel respondsToSelector:setDelegateSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(panel, setDelegateSel, self);
        }

        // Get batches (created during panel init)
        NSArray *batches = ((id (*)(id, SEL))objc_msgSend)(panel, NSSelectorFromString(@"batches"));
        SpliceKit_log(@"[BatchExport] Panel created %lu batches", (unsigned long)(batches ? batches.count : 0));

        if (!batches || batches.count == 0) {
            SpliceKit_log(@"[BatchExport] No batches from panel");
            return;
        }

        // Set per-clip filename on targets if provided
        if (sBatchExportFileName && sBatchExportFolderURL) {
            NSURL *fileURL = [sBatchExportFolderURL URLByAppendingPathComponent:sBatchExportFileName];
            for (id batch in batches) {
                id jobs = ((id (*)(id, SEL))objc_msgSend)(batch, NSSelectorFromString(@"jobs"));
                if (!jobs || ![jobs isKindOfClass:[NSArray class]]) continue;
                for (id job in jobs) {
                    id targets = ((id (*)(id, SEL))objc_msgSend)(job, NSSelectorFromString(@"targets"));
                    if (!targets || ![targets isKindOfClass:[NSArray class]]) continue;
                    for (id target in targets) {
                        if ([target respondsToSelector:NSSelectorFromString(@"setDestinationURL:")]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(target,
                                NSSelectorFromString(@"setDestinationURL:"), fileURL);
                        }
                    }
                }
            }
        }

        // Queue the export operations directly (no dialog!)
        SEL queueSel = NSSelectorFromString(@"queueShareOperationsForBatches:addToTheater:");
        if ([self respondsToSelector:queueSel]) {
            SpliceKit_log(@"[BatchExport] Queuing batches on %@", NSStringFromClass([self class]));
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(self, queueSel, batches, NO);
            sBatchExportDidQueue = YES;
        } else {
            SpliceKit_log(@"[BatchExport] Exporter doesn't respond to queueShareOperationsForBatches:");
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[BatchExport] Exception in swizzled showSharePanel: %@", e.reason);
    }
}

NSDictionary *SpliceKit_handleBatchExport(NSDictionary *params) {
    NSString *scope = SpliceKit_jsonString(params[@"scope"] ?: @"all");
    NSString *folderPath = SpliceKit_jsonString(params[@"folder"]);
    if (![scope isEqualToString:@"all"] && ![scope isEqualToString:@"selected"]) {
        return @{@"error": @"scope must be all or selected"};
    }
    if (params[@"folder"] && !folderPath) return @{@"error": @"folder must be a path string"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        NSString *busy = SpliceKit_exportBusyError();
        if (busy) { result = @{@"error": busy}; return; }

        sBatchExportActive = YES;
        Method sharePanelMethod = NULL;
        IMP originalSharePanel = NULL;
        id dest = nil, originalAction = nil;
        SEL setActionSel = @selector(setAction:);
        BOOL restoreAction = NO, markedRange = NO;
        id timeline = nil, sequence = nil;
        @try {
            timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { result = @{@"error": @"No sequence in timeline"}; return; }

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
            if (!primaryObj) { result = @{@"error": @"Cannot access primary storyline"}; return; }

            // Show folder picker
            NSURL *folderURL = nil;
            if (folderPath.length) {
                folderURL = [NSURL fileURLWithPath:folderPath];
            } else {
                NSOpenPanel *openPanel = [NSOpenPanel openPanel];
                openPanel.canChooseFiles = NO;
                openPanel.canChooseDirectories = YES;
                openPanel.canCreateDirectories = YES;
                openPanel.prompt = @"Export Here";
                openPanel.message = @"Choose destination folder for batch export";
                NSModalResponse resp = [openPanel runModal];
                if (resp != NSModalResponseOK) { result = @{@"status": @"cancelled"}; return; }
                folderURL = openPanel.URL;
            }
            if (!folderURL) { result = @{@"error": @"No folder selected"}; return; }
            if (!SpliceKit_isCurrentExportTimeline(timeline, sequence)) {
                result = @{@"error": @"The active timeline changed while choosing the export folder"};
                return;
            }
            NSError *directoryError = nil;
            if (![[NSFileManager defaultManager] createDirectoryAtURL:folderURL
                                          withIntermediateDirectories:YES attributes:nil error:&directoryError]) {
                result = @{@"error": directoryError.localizedDescription ?: @"Could not create the export folder"};
                return;
            }

            // Get selected set if needed
            NSSet *selectedSet = nil;
            if ([scope isEqualToString:@"selected"]) {
                SEL selSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
                if ([timeline respondsToSelector:selSel]) {
                    id sel = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, selSel, NO, NO);
                    if ([sel isKindOfClass:[NSArray class]]) selectedSet = [NSSet setWithArray:sel];
                }
                if (!selectedSet || selectedSet.count == 0) {
                    result = @{@"error": @"No clips selected"}; return;
                }
            }

            // Get default share destination
            Class destClass = objc_getClass("FFShareDestination");
            dest = destClass ? ((id (*)(id, SEL))objc_msgSend)((id)destClass,
                NSSelectorFromString(@"defaultUserDestination")) : nil;
            if (!dest) { result = @{@"error": @"No default share destination. Configure in File > Share > Add Destination."}; return; }

            // Collect clips
            NSArray *clips = SpliceKit_collectExportableClips(primaryObj, selectedSet);
            if (!clips || clips.count == 0) { result = @{@"error": @"No exportable clips"}; return; }

            // Install swizzle on FFSequenceExporter to bypass share dialog
            Class exporterClass = objc_getClass("FFSequenceExporter");
            SEL showPanelSel = NSSelectorFromString(@"showSharePanelWithSources:destination:destinationURL:parentWindow:");
            sharePanelMethod = exporterClass ? class_getInstanceMethod(exporterClass, showPanelSel) : NULL;

            if (!sharePanelMethod) {
                result = @{@"error": @"Cannot find showSharePanelWithSources: method on FFSequenceExporter"};
                return;
            }

            originalSharePanel = method_setImplementation(sharePanelMethod, (IMP)SpliceKit_swizzled_showSharePanel);
            sBatchExportFolderURL = folderURL;
            SpliceKit_installBatchWorkspaceSwizzles();
            SpliceKit_setBatchWorkspaceState(folderURL.path.stringByStandardizingPath, clips.count);

            SEL actionSel = @selector(action);
            if ([dest respondsToSelector:actionSel] && [dest respondsToSelector:setActionSel]) {
                originalAction = ((id (*)(id, SEL))objc_msgSend)(dest, actionSel);
                restoreAction = YES;
                // Nil means save without opening the output.
                ((void (*)(id, SEL, id))objc_msgSend)(dest, setActionSel, nil);
            }

            // Get share helper
            id shareHelper = ((id (*)(id, SEL))objc_msgSend)(timeline, NSSelectorFromString(@"shareHelper"));
            SEL shareSel = NSSelectorFromString(@"_shareToDestination:isDefault:");

            NSMutableArray *exportResults = [NSMutableArray array];
            NSInteger exported = 0;

            for (NSDictionary *clipInfo in clips) {
                if (!SpliceKit_isCurrentExportTimeline(timeline, sequence)) {
                    result = @{@"error": @"The active timeline changed during batch export"};
                    return;
                }
                SpliceKit_CMTime startCMTime, endCMTime;
                [clipInfo[@"startCMTime"] getValue:&startCMTime];
                [clipInfo[@"endCMTime"] getValue:&endCMTime];

                NSString *clipName = clipInfo[@"name"];
                NSString *safeName = [[clipName stringByReplacingOccurrencesOfString:@"/" withString:@"-"]
                                      stringByReplacingOccurrencesOfString:@":" withString:@"-"];
                // Use clip name directly; append index only if duplicate
                NSString *baseName = safeName;
                NSString *candidate = baseName;
                NSUInteger dupIdx = 2;
                while ([[NSFileManager defaultManager] fileExistsAtPath:
                        [[folderURL URLByAppendingPathComponent:
                          [candidate stringByAppendingPathExtension:@"mov"]] path]]) {
                    candidate = [NSString stringWithFormat:@"%@ %lu", baseName, (unsigned long)dupIdx++];
                }
                sBatchExportFileName = candidate;

                NSString *status = @"unknown";
                @try {
                    // Store clip range for the swizzled showSharePanel
                    sBatchExportClipStart = startCMTime;
                    sBatchExportClipEnd = endCMTime;

                    markedRange = YES;
                    BOOL marked = SpliceKit_seekAndMark(timeline, startCMTime, @"setRangeStart:") &&
                        SpliceKit_isCurrentExportTimeline(timeline, sequence) &&
                        SpliceKit_seekAndMark(timeline, endCMTime, @"setRangeEnd:") &&
                        SpliceKit_isCurrentExportTimeline(timeline, sequence);
                    if (!marked) {
                        status = @"could not select clip range";
                    } else if ([shareHelper respondsToSelector:shareSel]) {
                        sBatchExportDidQueue = NO;
                        sBatchExportSharing = YES;
                        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(shareHelper, shareSel, dest, YES);
                        status = sBatchExportDidQueue ? @"queued" : @"share did not queue the clip";
                        if (sBatchExportDidQueue) exported++;
                    } else {
                        status = @"no share helper";
                    }
                } @catch (NSException *e) {
                    status = [NSString stringWithFormat:@"error: %@", e.reason ?: e.name];
                } @finally {
                    sBatchExportSharing = NO;
                }

                // Let FCP process events between clips
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

                [exportResults addObject:@{
                    @"name": clipName,
                    @"startTime": clipInfo[@"startTime"],
                    @"endTime": clipInfo[@"endTime"],
                    @"status": status,
                }];
            }

            result = @{
                @"status": @"ok",
                @"folder": [folderURL path] ?: @"",
                @"exported": @(exported),
                @"total": @(clips.count),
                @"clips": exportResults,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason ?: e.name]};
        } @finally {
            if (originalSharePanel) method_setImplementation(sharePanelMethod, originalSharePanel);
            sBatchExportSharing = NO;
            sBatchExportDidQueue = NO;
            sBatchExportFileName = nil;
            sBatchExportFolderURL = nil;
            sBatchExportClipStart = (SpliceKit_CMTime){0};
            sBatchExportClipEnd = (SpliceKit_CMTime){0};
            SpliceKit_setBatchWorkspaceState(nil, 0);
            @try {
                if (restoreAction) ((void (*)(id, SEL, id))objc_msgSend)(dest, setActionSel, originalAction);
                if (markedRange && SpliceKit_isCurrentExportTimeline(timeline, sequence)) {
                    [NSApp sendAction:@selector(clearRange:) to:nil from:nil];
                }
            } @catch (NSException *e) {
                NSString *error = [NSString stringWithFormat:@"Could not restore export state: %@", e.reason ?: e.name];
                if (!result[@"error"]) result = @{@"error": error};
                else SpliceKit_log(@"[BatchExport] %@", error);
            } @finally {
                sBatchExportActive = NO;
            }
        }
    });
    return result ?: @{@"error": @"Failed to batch export"};
}
