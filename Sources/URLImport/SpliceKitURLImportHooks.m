//
//  SpliceKitURLImportHooks.m
//  Installs and runs normalization hooks for provider formats, project clips, and timeline drags.
//

#import "SpliceKitURLImportInternal.h"

static NSArray<NSString *> *SpliceKitURLImportUniqueStrings(id base, NSArray<NSString *> *extras) {
    NSMutableOrderedSet<NSString *> *values = [NSMutableOrderedSet orderedSet];
    for (id item in SpliceKitURLImportArrayFromContainer(base)) {
        if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length > 0) {
            [values addObject:item];
        }
    }
    for (NSString *item in extras) {
        if (item.length > 0) {
            [values addObject:item];
        }
    }
    return values.array ?: @[];
}

static id (*sSpliceKitURLImportOriginalNewClipFromURLManageFileType)(id, SEL, id, int) = NULL;

static NSDragOperation (*sSpliceKitURLImportOriginalTLKTimelineViewDraggingEntered)(id, SEL, id) = NULL;
static char (*sSpliceKitURLImportOriginalTLKTimelineViewPerformDragOperation)(id, SEL, id) = NULL;
static IMP sSpliceKitURLImportOriginalProviderFigExtensionsIMP = NULL;
static IMP sSpliceKitURLImportOriginalProviderFigUTIsIMP = NULL;
static BOOL sSpliceKitURLImportVP9ImportHookInstalled = NO;
static BOOL sSpliceKitURLImportProviderShimInstalled = NO;

static id SpliceKitURLImportProviderFigExtensions(id self, SEL _cmd) {
    id base = sSpliceKitURLImportOriginalProviderFigExtensionsIMP
        ? ((id (*)(id, SEL))sSpliceKitURLImportOriginalProviderFigExtensionsIMP)(self, _cmd)
        : nil;
    return [SpliceKitURLImportUniqueStrings(base, @[@"mkv", @"webm"]) copy];
}

static id SpliceKitURLImportProviderFigUTIs(id self, SEL _cmd) {
    id base = sSpliceKitURLImportOriginalProviderFigUTIsIMP
        ? ((id (*)(id, SEL))sSpliceKitURLImportOriginalProviderFigUTIsIMP)(self, _cmd)
        : nil;
    return [SpliceKitURLImportUniqueStrings(base,
                                            @[@"org.matroska.mkv",
                                              @"org.webmproject.webm"]) copy];
}

static BOOL SpliceKitURLImport_installProviderShim(void) {
    if (sSpliceKitURLImportProviderShimInstalled) return YES;

    Class providerFigClass = objc_getClass("FFProviderFig");
    if (!providerFigClass) {
        SpliceKit_log(@"[VP9Import] FFProviderFig unavailable; Matroska provider shim not installed");
        return NO;
    }

    @try {
        Method extensionsMethod = class_getClassMethod(providerFigClass, @selector(extensions));
        Method utisMethod = class_getClassMethod(providerFigClass, @selector(utis));
        if (!extensionsMethod || !utisMethod) {
            SpliceKit_log(@"[VP9Import] FFProviderFig missing extensions/utis methods; Matroska provider shim not installed");
            return NO;
        }

        if (!sSpliceKitURLImportOriginalProviderFigExtensionsIMP) {
            sSpliceKitURLImportOriginalProviderFigExtensionsIMP = method_setImplementation(
                extensionsMethod,
                (IMP)SpliceKitURLImportProviderFigExtensions);
        }
        if (!sSpliceKitURLImportOriginalProviderFigUTIsIMP) {
            sSpliceKitURLImportOriginalProviderFigUTIsIMP = method_setImplementation(
                utisMethod,
                (IMP)SpliceKitURLImportProviderFigUTIs);
        }

        sSpliceKitURLImportProviderShimInstalled =
            (sSpliceKitURLImportOriginalProviderFigExtensionsIMP != NULL) &&
            (sSpliceKitURLImportOriginalProviderFigUTIsIMP != NULL);
        if (sSpliceKitURLImportProviderShimInstalled) {
            SpliceKit_log(@"[VP9Import] Installed FFProviderFig Matroska/WebM provider shim");
        } else {
            SpliceKit_log(@"[VP9Import] FFProviderFig Matroska/WebM provider shim incomplete");
        }
        return sSpliceKitURLImportProviderShimInstalled;
    } @catch (NSException *e) {
        SpliceKit_log(@"[VP9Import] Exception installing Matroska/WebM provider shim: %@", e.reason);
        return NO;
    }
}

static NSArray<NSURL *> *SpliceKitURLImportFileURLsFromPasteboard(NSPasteboard *pasteboard) {
    if (![pasteboard isKindOfClass:[NSPasteboard class]]) return @[];

    NSArray<NSURL *> *urls = [pasteboard readObjectsForClasses:@[[NSURL class]]
                                                       options:@{ NSPasteboardURLReadingFileURLsOnlyKey : @YES }];
    if (urls.count > 0) return urls;

    NSArray *filenamePaths = [pasteboard propertyListForType:NSFilenamesPboardType];
    if (![filenamePaths isKindOfClass:[NSArray class]] || filenamePaths.count == 0) return @[];

    NSMutableArray<NSURL *> *fileURLs = [NSMutableArray arrayWithCapacity:filenamePaths.count];
    for (id item in filenamePaths) {
        if (![item isKindOfClass:[NSString class]]) continue;
        [fileURLs addObject:[NSURL fileURLWithPath:[(NSString *)item stringByStandardizingPath]]];
    }
    return [fileURLs copy];
}

static BOOL SpliceKitURLImportRewriteFileURLsOnPasteboard(NSPasteboard *pasteboard) {
    NSArray<NSURL *> *fileURLs = SpliceKitURLImportFileURLsFromPasteboard(pasteboard);
    if (fileURLs.count == 0) return NO;

    NSMutableArray<NSURL *> *rewrittenURLs = [NSMutableArray arrayWithCapacity:fileURLs.count];
    BOOL changed = NO;

    for (NSURL *fileURL in fileURLs) {
        NSString *errorText = nil;
        NSURL *rewrittenURL = SpliceKitURLImportMaybeRewriteLocalFileURL(fileURL, &errorText);
        if (rewrittenURL && ![rewrittenURL isEqual:fileURL]) {
            changed = YES;
            SpliceKit_log(@"[VP9Import] Rewrote dragged URL %@ -> %@",
                          fileURL.path, rewrittenURL.path);
        } else if (errorText.length > 0) {
            SpliceKit_log(@"[VP9Import] Drag rewrite failed for %@: %@. Falling back to original file.",
                          fileURL.path, errorText);
        }
        [rewrittenURLs addObject:rewrittenURL ?: fileURL];
    }

    if (!changed) return NO;

    @try {
        [pasteboard clearContents];
        BOOL wrote = [pasteboard writeObjects:rewrittenURLs];
        if (!wrote) {
            SpliceKit_log(@"[VP9Import] Failed to write rewritten dragged URLs back to pasteboard");
            return NO;
        }
        SpliceKit_log(@"[VP9Import] Rewrote %lu dragged file URL(s) on pasteboard",
                      (unsigned long)rewrittenURLs.count);
        return YES;
    } @catch (NSException *e) {
        SpliceKit_log(@"[VP9Import] Exception while rewriting drag pasteboard: %@", e.reason);
        return NO;
    }
}

static id SpliceKitURLImport_swizzled_newClipFromURL_manageFileType(id self,
                                                                    SEL _cmd,
                                                                    id sourceURL,
                                                                    int manageFileType) {
    id importURL = sourceURL;

    @try {
        if ([sourceURL isKindOfClass:[NSURL class]] && ((NSURL *)sourceURL).isFileURL) {
            NSURL *fileURL = (NSURL *)sourceURL;
            NSString *errorText = nil;
            // Route through the shared cache-aware helper so every remux site
            // benefits from the deterministic shadow path — avoids creating
            // Fix-1.mp4, Fix-2.mp4, … on each Media Import hook trigger.
            NSURL *rewrittenURL = SpliceKitURLImportMaybeRewriteLocalFileURL(fileURL, &errorText);
            if (rewrittenURL && ![rewrittenURL isEqual:fileURL]) {
                importURL = rewrittenURL;
                SpliceKit_log(@"[VP9Import] Rewrote local import %@ -> %@",
                              fileURL.path, rewrittenURL.path);
            } else if (errorText.length > 0) {
                SpliceKit_log(@"[VP9Import] Stream-copy normalization failed for %@: %@. Falling back to original file.",
                              fileURL.path, errorText);
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[VP9Import] Exception while preparing local import: %@", e.reason);
    }

    if (sSpliceKitURLImportOriginalNewClipFromURLManageFileType) {
        return sSpliceKitURLImportOriginalNewClipFromURLManageFileType(self, _cmd, importURL, manageFileType);
    }
    return nil;
}

static NSDragOperation SpliceKitURLImport_swizzled_TLKTimelineView_draggingEntered(id self,
                                                                                    SEL _cmd,
                                                                                    id draggingInfo) {
    @try {
        id pasteboard = [draggingInfo respondsToSelector:@selector(draggingPasteboard)]
            ? [draggingInfo draggingPasteboard]
            : nil;
        if (SpliceKitURLImportRewriteFileURLsOnPasteboard(pasteboard)) {
            SpliceKit_log(@"[VP9Import] Rewrote timeline drag pasteboard before draggingEntered");
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[VP9Import] Exception in timeline draggingEntered rewrite: %@", e.reason);
    }

    if (sSpliceKitURLImportOriginalTLKTimelineViewDraggingEntered) {
        return sSpliceKitURLImportOriginalTLKTimelineViewDraggingEntered(self, _cmd, draggingInfo);
    }
    return NSDragOperationNone;
}

static char SpliceKitURLImport_swizzled_TLKTimelineView_performDragOperation(id self,
                                                                              SEL _cmd,
                                                                              id draggingInfo) {
    @try {
        id pasteboard = [draggingInfo respondsToSelector:@selector(draggingPasteboard)]
            ? [draggingInfo draggingPasteboard]
            : nil;
        if (SpliceKitURLImportRewriteFileURLsOnPasteboard(pasteboard)) {
            SpliceKit_log(@"[VP9Import] Rewrote timeline drag pasteboard before performDragOperation");
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[VP9Import] Exception in timeline performDragOperation rewrite: %@", e.reason);
    }

    if (sSpliceKitURLImportOriginalTLKTimelineViewPerformDragOperation) {
        return sSpliceKitURLImportOriginalTLKTimelineViewPerformDragOperation(self, _cmd, draggingInfo);
    }
    return 0;
}

void SpliceKitURLImport_installVP9ImportHook(void) {
    if (sSpliceKitURLImportVP9ImportHookInstalled) return;

    (void)SpliceKitURLImport_installProviderShim();

    Class projectClass = objc_getClass("FFMediaEventProject");
    SEL selector = NSSelectorFromString(@"newClipFromURL:manageFileType:");
    Method method = projectClass ? class_getInstanceMethod(projectClass, selector) : NULL;
    if (!method) {
        SpliceKit_log(@"[VP9Import] FFMediaEventProject.newClipFromURL:manageFileType: not available");
        return;
    }

    sSpliceKitURLImportOriginalNewClipFromURLManageFileType =
        (id (*)(id, SEL, id, int))method_setImplementation(
            method,
            (IMP)SpliceKitURLImport_swizzled_newClipFromURL_manageFileType);

    SpliceKitURLImport_installFileImporterHooks();

    Class timelineViewClass = objc_getClass("TLKTimelineView");
    Method draggingEnteredMethod = timelineViewClass
        ? class_getInstanceMethod(timelineViewClass, @selector(draggingEntered:))
        : NULL;
    if (draggingEnteredMethod) {
        sSpliceKitURLImportOriginalTLKTimelineViewDraggingEntered =
            (NSDragOperation (*)(id, SEL, id))method_setImplementation(
                draggingEnteredMethod,
                (IMP)SpliceKitURLImport_swizzled_TLKTimelineView_draggingEntered);
    } else {
        SpliceKit_log(@"[VP9Import] TLKTimelineView.draggingEntered: not available");
    }

    Method performDragOperationMethod = timelineViewClass
        ? class_getInstanceMethod(timelineViewClass, @selector(performDragOperation:))
        : NULL;
    if (performDragOperationMethod) {
        sSpliceKitURLImportOriginalTLKTimelineViewPerformDragOperation =
            (char (*)(id, SEL, id))method_setImplementation(
                performDragOperationMethod,
                (IMP)SpliceKitURLImport_swizzled_TLKTimelineView_performDragOperation);
    } else {
        SpliceKit_log(@"[VP9Import] TLKTimelineView.performDragOperation: not available");
    }

    sSpliceKitURLImportVP9ImportHookInstalled = YES;
    SpliceKit_log(@"[VP9Import] Installed local-file + Media Import VP9 hooks");
}

void SpliceKitURLImport_bootstrapAtLaunchPhase(NSString *phase) {
    NSString *phaseName = [SpliceKitURLImportTrimmedString(phase) lowercaseString];
    if (phaseName.length == 0) phaseName = @"did-launch";

    if ([phaseName isEqualToString:@"will-launch"] ||
        [phaseName isEqualToString:@"will-finish-launching"]) {
        (void)SpliceKitURLImport_installProviderShim();
        return;
    }

    SpliceKitURLImport_installVP9ImportHook();
}
