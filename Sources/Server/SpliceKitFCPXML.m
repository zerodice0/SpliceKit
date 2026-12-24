//
//  SpliceKitFCPXML.m
//  FCPXML import through the document and the pasteboard, direct paste, and export.
//

#import "SpliceKitServerInternal.h"

extern NSString *SpliceKit_otioToFCPXML(NSString *otioPath);

// Convert .otio file → FCPXML via the native ObjC converter.
// This produces better FCPXML than the Python adapter (correct transitions,
// titles, connected clips, exact frame-rate math).
NSDictionary *SpliceKit_handleOTIOToFCPXML(NSDictionary *params) {
    NSString *path = params[@"path"];
    if (!path) return @{@"error": @"path parameter required (path to .otio file)"};

    // If raw JSON provided instead of file, write to temp file
    NSString *otioJson = params[@"otio_json"];
    NSString *tmpPath = nil;
    if (otioJson) {
        tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_otio_bridge.otio"];
        NSData *data = [otioJson dataUsingEncoding:NSUTF8StringEncoding];
        [data writeToFile:tmpPath atomically:YES];
        path = tmpPath;
    }

    NSString *fcpxml = SpliceKit_otioToFCPXML(path);

    // Clean up temp file
    if (tmpPath) {
        [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
    }

    if (!fcpxml) {
        return @{@"error": @"Failed to convert .otio to FCPXML"};
    }
    return @{@"status": @"ok", @"fcpxml": fcpxml};
}

NSDictionary *SpliceKit_handleFCPXMLImport(NSDictionary *params) {
    NSString *xml = params[@"xml"];
    if (!xml) return @{@"error": @"xml parameter required"};
    BOOL useInternal = [params[@"internal"] boolValue];
    BOOL allowFileFallback = params[@"allowFileFallback"] ?
        [params[@"allowFileFallback"] boolValue] : !useInternal;

    // Try the clean path first — no dialogs, no file I/O
    if (useInternal) {
        NSDictionary *pbResult = SpliceKit_handlePasteboardImportXML(@{@"xml": xml});
        if (!pbResult[@"error"]) {
            return pbResult;
        }
        SpliceKit_log(@"Pasteboard import failed (%@), falling back to file import",
                      pbResult[@"error"]);
        if (!allowFileFallback) {
            return @{@"error": [NSString stringWithFormat:
                         @"Internal FCPXML import failed and file fallback is disabled: %@",
                         pbResult[@"error"]],
                     @"method": @"pasteboard"};
        }
    }

    // Fallback: file-based import via NSWorkspace (async, won't block bridge)
    NSString *tmpPath = [NSTemporaryDirectory()
        stringByAppendingPathComponent:@"splicekit_import.fcpxml"];
    NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
    [data writeToFile:tmpPath atomically:YES];
    NSURL *fileURL = [NSURL fileURLWithPath:tmpPath];

    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    __block BOOL opened = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSWorkspace sharedWorkspace] openURLs:@[fileURL]
        withApplicationAtURL:[[NSBundle mainBundle] bundleURL]
        configuration:config
        completionHandler:^(NSRunningApplication *app, NSError *error) {
            opened = (error == nil);
            dispatch_semaphore_signal(sem);
        }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    return @{@"status": opened ? @"ok" : @"failed",
             @"method": @"file",
             @"message": opened ? @"FCPXML import triggered (may show library dialog)"
                                : @"Failed to open file"};
}

#pragma mark - FCPXML Pasteboard Import (bypasses library dialog)
//
// This is the "good" import path. FCP internally uses FFXMLTranslationTask to
// parse FCPXML from the pasteboard during paste operations. We piggyback on
// that same mechanism: write our XML to the pasteboard using FCP's custom
// pasteboard types (IXXMLPasteboardType), then tell FFXMLTranslationTask
// to import it. Result: clean import, no dialogs, no temp files.
NSDictionary *SpliceKit_handlePasteboardImportXML(NSDictionary *params) {
    NSString *xml = params[@"xml"];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // If xml provided, write it to the pasteboard
            if (xml) {
                NSData *xmlData = [xml dataUsingEncoding:NSUTF8StringEncoding];
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                [pb clearContents];
                // Use both generic and current versioned type
                Class IXType = objc_getClass("IXXMLPasteboardType");
                NSString *genericType = ((id (*)(id, SEL))objc_msgSend)((id)IXType, NSSelectorFromString(@"generic"));
                NSString *currentType = ((id (*)(id, SEL))objc_msgSend)((id)IXType, NSSelectorFromString(@"current"));
                if (genericType) [pb setData:xmlData forType:genericType];
                if (currentType) [pb setData:xmlData forType:currentType];
            }

            NSPasteboard *pb = [NSPasteboard generalPasteboard];

            // Check if pasteboard has XML
            SEL containsXMLSel = NSSelectorFromString(@"containsXML");
            if (![pb respondsToSelector:containsXMLSel]) {
                result = @{@"error": @"NSPasteboard does not have containsXML (Interchange not loaded)"};
                return;
            }
            BOOL hasXML = ((BOOL (*)(id, SEL))objc_msgSend)(pb, containsXMLSel);
            if (!hasXML) {
                result = @{@"error": @"No FCPXML on pasteboard"};
                return;
            }

            // Create FFXMLTranslationTask from pasteboard
            Class taskClass = objc_getClass("FFXMLTranslationTask");
            if (!taskClass) {
                result = @{@"error": @"FFXMLTranslationTask class not found"};
                return;
            }
            // initForPasteboard: consumes the result of +alloc and returns at +1.
            SEL initPBSel = NSSelectorFromString(@"initForPasteboard:");
            id task = ((SpliceKitInitSend1)objc_msgSend)([taskClass alloc], initPBSel, pb);
            if (!task) {
                result = @{@"error": @"Failed to create FFXMLTranslationTask from pasteboard"};
                return;
            }

            // Check for parse errors
            SEL errorSel = NSSelectorFromString(@"error");
            id parseError = ((id (*)(id, SEL))objc_msgSend)(task, errorSel);
            if (parseError) {
                NSString *errDesc = ((id (*)(id, SEL))objc_msgSend)(parseError, @selector(localizedDescription));
                result = @{@"error": [NSString stringWithFormat:@"FCPXML parse error: %@", errDesc]};
                return;
            }

            // Create FFXMLImportOptions for incremental import into current project
            Class optionsClass = objc_getClass("FFXMLImportOptions");
            if (!optionsClass) {
                result = @{@"error": @"FFXMLImportOptions class not found"};
                return;
            }
            id options = [[optionsClass alloc] init];

            // Set incremental import (merge into existing library)
            SEL setIncrementalSel = NSSelectorFromString(@"setIncrementalImport:");
            if ([options respondsToSelector:setIncrementalSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(options, setIncrementalSel, YES);
            }

            // Set conflict resolution to merge (type 3)
            SEL setConflictSel = NSSelectorFromString(@"setConflictResolutionType:");
            if ([options respondsToSelector:setConflictSel]) {
                ((void (*)(id, SEL, long long))objc_msgSend)(options, setConflictSel, 3);
            }

            // Set the target library (required to avoid "which library?" dialog)
            id activeLibs = SpliceKit_activeLibraries();
            if (activeLibs && [(NSArray *)activeLibs count] > 0) {
                id library = ((id (*)(id, SEL, unsigned long))objc_msgSend)(
                    activeLibs, @selector(objectAtIndex:), 0);
                SEL setLibrarySel = NSSelectorFromString(@"setLibrary:");
                if ([options respondsToSelector:setLibrarySel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(options, setLibrarySel, library);
                }
                // Also set libraryURL
                SEL urlSel = NSSelectorFromString(@"url");
                if ([library respondsToSelector:urlSel]) {
                    id libURL = ((id (*)(id, SEL))objc_msgSend)(library, urlSel);
                    SEL setLibURLSel = NSSelectorFromString(@"setLibraryURL:");
                    if (libURL && [options respondsToSelector:setLibURLSel]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(options, setLibURLSel, libURL);
                    }
                }
            }

            // Set target event from the current timeline's sequence
            id timeline = SpliceKit_getActiveTimelineModule();
            if (timeline) {
                SEL seqSel = NSSelectorFromString(@"sequence");
                id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
                if (sequence) {
                    SEL eventSel = NSSelectorFromString(@"event");
                    SEL containerEventSel = NSSelectorFromString(@"containerEvent");
                    id event = nil;
                    if ([sequence respondsToSelector:eventSel]) {
                        event = ((id (*)(id, SEL))objc_msgSend)(sequence, eventSel);
                    } else if ([sequence respondsToSelector:containerEventSel]) {
                        event = ((id (*)(id, SEL))objc_msgSend)(sequence, containerEventSel);
                    }
                    if (event) {
                        SEL setEventSel = NSSelectorFromString(@"setEvent:");
                        if ([options respondsToSelector:setEventSel]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(options, setEventSel, event);
                        }
                        SEL setTargetSel = NSSelectorFromString(@"setTarget:");
                        if ([options respondsToSelector:setTargetSel]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(options, setTargetSel, event);
                        }
                    }
                }
            }

            // Import full FCPXML documents first. importClipsWithOptions: only
            // imports browser clips from project XML and can miss the timeline.
            SEL importDocSel = NSSelectorFromString(@"importWithOptions:");
            id importObject = nil;
            BOOL importOK = NO;
            if ([task respondsToSelector:importDocSel]) {
                importObject = ((id (*)(id, SEL, id))objc_msgSend)(task, importDocSel, options);
                importOK = importObject != nil;
            }

            // Fallback: clip-only imports for XML snippets that do not contain
            // a project/sequence document.
            SEL importSel = NSSelectorFromString(@"importClipsWithOptions:");
            if (!importOK && [task respondsToSelector:importSel]) {
                importOK = ((BOOL (*)(id, SEL, id))objc_msgSend)(task, importSel, options);
            } else {
                // Fallback: try importWithOptions:
                SEL importSel2 = NSSelectorFromString(@"importWithOptions:");
                if (!importOK && [task respondsToSelector:importSel2]) {
                    importOK = ((BOOL (*)(id, SEL, id))objc_msgSend)(task, importSel2, options);
                }
            }

            // Check for import errors
            id importError = ((id (*)(id, SEL))objc_msgSend)(task, errorSel);
            if (importError) {
                NSString *errDesc = ((id (*)(id, SEL))objc_msgSend)(importError, @selector(localizedDescription));
                result = @{@"error": [NSString stringWithFormat:@"Import error: %@", errDesc],
                           @"parseOK": @YES};
                return;
            }

            // Get import results
            SEL resultsSel = NSSelectorFromString(@"importResults");
            id importResults = [task respondsToSelector:resultsSel] ?
                ((id (*)(id, SEL))objc_msgSend)(task, resultsSel) : nil;

            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[@"status"] = @"ok";
            info[@"importOK"] = @(importOK);
            if (importResults) {
                info[@"hasResults"] = @YES;
                info[@"resultClass"] = NSStringFromClass([importResults class]);
            }

            result = info;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

#pragma mark - FCPXML Direct Paste (swizzle pasteAnchored: and paste:)
//
// FCP's paste path only handles native proFFPasteboardUTI data. When FCPXML is
// on the pasteboard (from generate_captions, paste_fcpxml, etc.), paste actions
// silently ignore it because hasEdits: returns NO for FCPXML.
//
// For an XML-only paste, reuse cached native data or import a temporary project
// into the active sequence's library. Copy its items directly without opening
// the project, then trash it and call the original paste in the same undo group.
static IMP sOrigPasteAnchored = NULL;
static IMP sOrigPaste = NULL;
static NSCache *sFCPXMLNativeCache = nil;

static BOOL SpliceKit_convertFCPXMLToNativeClipboard(NSPasteboard *pb, id ffPasteboard, id sequence) {
    NSString *nativeType = @"com.apple.flexo.proFFPasteboardUTI";
    NSString *genericType = nil, *currentType = nil;
    NSData *originalGeneric = nil, *originalCurrent = nil;
    NSPasteboard *importPasteboard = nil;
    id library = nil, project = nil;
    BOOL changedPasteboard = NO, success = NO;

    @try {
        if (((BOOL (*)(id, SEL, BOOL))objc_msgSend)(ffPasteboard, @selector(hasEdits:), NO)) return YES;
        SEL containsXMLSel = @selector(containsXML);
        if (![pb respondsToSelector:containsXMLSel] ||
            !((BOOL (*)(id, SEL))objc_msgSend)(pb, containsXMLSel)) return NO;

        library = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(library));
        if (!library) {
            SpliceKit_log(@"[FCPXMLPaste] No active sequence library");
            return NO;
        }

        Class xmlType = objc_getClass("IXXMLPasteboardType");
        genericType = ((id (*)(id, SEL))objc_msgSend)(xmlType, @selector(generic));
        currentType = ((id (*)(id, SEL))objc_msgSend)(xmlType, @selector(current));
        NSString *xml = genericType ? [pb stringForType:genericType] : nil;
        if (!xml.length && currentType) xml = [pb stringForType:currentType];
        if (!xml.length) return NO;
        originalGeneric = genericType ? [pb dataForType:genericType] : nil;
        originalCurrent = currentType ? [pb dataForType:currentType] : nil;

        NSString *cacheKey = nil;
        if (sFCPXMLNativeCache) {
            id libraryID = ((id (*)(id, SEL))objc_msgSend)(library, @selector(persistentID));
            const char *utf8 = xml.UTF8String;
            uint64_t hash = 14695981039346656037ULL;
            while (*utf8) { hash ^= (uint8_t)*utf8++; hash *= 1099511628211ULL; }
            cacheKey = [NSString stringWithFormat:@"%@_%llx", libraryID, (unsigned long long)hash];
            NSData *cached = [sFCPXMLNativeCache objectForKey:cacheKey];
            if (cached) {
                changedPasteboard = YES;
                [pb clearContents];
                success = [pb setData:cached forType:nativeType];
                return success;
            }
        }

        uint64_t projectID;
        arc4random_buf(&projectID, sizeof(projectID));
        NSString *projectName = [NSString stringWithFormat:@"_SKPaste_%llu", (unsigned long long)projectID];
        NSRegularExpression *projRegex = [NSRegularExpression
            regularExpressionWithPattern:@"<project\\s+name=\"[^\"]*\"" options:0 error:nil];
        xml = [projRegex stringByReplacingMatchesInString:xml options:0
            range:NSMakeRange(0, xml.length)
            withTemplate:[NSString stringWithFormat:@"<project name=\"%@\"", projectName]];

        importPasteboard = [NSPasteboard pasteboardWithUniqueName];
        NSData *xmlData = [xml dataUsingEncoding:NSUTF8StringEncoding];
        if (genericType) [importPasteboard setData:xmlData forType:genericType];
        if (currentType) [importPasteboard setData:xmlData forType:currentType];

        Class taskClass = objc_getClass("FFXMLTranslationTask");
        Class optionsClass = objc_getClass("FFXMLImportOptions");
        id task = ((SpliceKitInitSend1)objc_msgSend)([taskClass alloc],
            @selector(initForPasteboard:), importPasteboard);
        id options = [[optionsClass alloc] init];
        if (!task || !options) {
            SpliceKit_log(@"[FCPXMLPaste] Could not initialize FCPXML import");
            return NO;
        }
        NSError *parseError = ((id (*)(id, SEL))objc_msgSend)(task, @selector(error));
        if (parseError) {
            SpliceKit_log(@"[FCPXMLPaste] FCPXML parse error: %@", parseError.localizedDescription);
            return NO;
        }

        ((void (*)(id, SEL, BOOL))objc_msgSend)(options, @selector(setIncrementalImport:), YES);
        ((void (*)(id, SEL, int))objc_msgSend)(options, @selector(setConflictResolutionType:), 3);
        ((void (*)(id, SEL, id))objc_msgSend)(options, @selector(setLibrary:), library);

        @try {
            // A nil delegate skips the animated progress sheet.
            BOOL imported = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
                task, @selector(importClipsWithOptions:taskDelegate:), options, nil);
            if (!imported) {
                // The dialog-capable importer only targets the first active library.
                if (library != [SpliceKit_activeLibraries() firstObject]) {
                    SpliceKit_log(@"[FCPXMLPaste] Fallback would import into another library");
                    return NO;
                }
                changedPasteboard = YES;
                NSDictionary *result = SpliceKit_handlePasteboardImportXML(@{@"xml": xml});
                if (result[@"error"]) {
                    SpliceKit_log(@"[FCPXMLPaste] Import failed: %@", result[@"error"]);
                    return NO;
                }
            }
        } @finally {
            // An unsuccessful import may still have created the project.
            id sequences = ((id (*)(id, SEL))objc_msgSend)(library, @selector(_deepLoadedSequences));
            for (id match in sequences) {
                NSString *name = ((id (*)(id, SEL))objc_msgSend)(match, @selector(displayName));
                if ([name isEqualToString:projectName]) {
                    project = SpliceKit_projectSequence(match);
                    break;
                }
            }
        }
        if (!project) {
            SpliceKit_log(@"[FCPXMLPaste] Temporary project '%@' not found", projectName);
            return NO;
        }

        id primary = ((id (*)(id, SEL))objc_msgSend)(project, @selector(primaryObject));
        NSArray *items = ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems));
        NSMutableArray *selection = [NSMutableArray arrayWithCapacity:items.count];
        for (id item in items) {
            SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(
                item, @selector(clippedRange));
            id rangeObject = SpliceKit_mediaRangeObject(item, range);
            if (!rangeObject) {
                SpliceKit_log(@"[FCPXMLPaste] Could not prepare a clip for copying");
                return NO;
            }
            [selection addObject:rangeObject];
        }
        if (selection.count == 0) {
            SpliceKit_log(@"[FCPXMLPaste] Temporary project contains no clips to copy");
            return NO;
        }

        changedPasteboard = YES;
        BOOL copied = ((BOOL (*)(id, SEL, id, CMTimeRange, id))objc_msgSend)(
            project, @selector(copyWithSelection:selectedRange:toPasteboard:),
            selection, kCMTimeRangeInvalid, ffPasteboard);
        NSData *nativeData = copied ? [pb dataForType:nativeType] : nil;
        if (!nativeData.length) {
            SpliceKit_log(@"[FCPXMLPaste] Could not copy clips to the native pasteboard");
            return NO;
        }
        if (cacheKey) [sFCPXMLNativeCache setObject:nativeData forKey:cacheKey cost:nativeData.length];
        success = YES;
    } @catch (NSException *e) {
        SpliceKit_log(@"[FCPXMLPaste] Conversion failed: %@", e.reason);
    } @finally {
        @try {
            @try {
                if (project) {
                    id record = ((id (*)(id, SEL))objc_msgSend)(project, @selector(targetSequenceRecord));
                    NSError *error = nil;
                    BOOL trashed = ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                        library, @selector(actionMoveLibraryItemToTrash:actionName:error:),
                        record, @"Paste", &error);
                    if (!trashed) SpliceKit_log(@"[FCPXMLPaste] Could not trash temporary project: %@", error);
                }
            } @finally {
                [importPasteboard releaseGlobally];
            }
        } @catch (NSException *e) {
            success = NO;
            SpliceKit_log(@"[FCPXMLPaste] Cleanup failed: %@", e.reason);
        }
        if (!success && changedPasteboard) {
            @try {
                [pb clearContents];
                if (originalGeneric) [pb setData:originalGeneric forType:genericType];
                if (originalCurrent) [pb setData:originalCurrent forType:currentType];
            } @catch (NSException *e) {
                SpliceKit_log(@"[FCPXMLPaste] Could not restore original FCPXML: %@", e.reason);
            }
        }
    }

    return success;
}

static void SpliceKit_handleFCPXMLPaste(id self, SEL _cmd, id sender, IMP original) {
    Class pasteboardClass = objc_getClass("FFPasteboard");
    id ffPasteboard = ((SpliceKitInitSend1)objc_msgSend)([pasteboardClass alloc],
        @selector(initWithName:), NSPasteboardNameGeneral);
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    SEL containsXMLSel = @selector(containsXML);
    if (!ffPasteboard ||
        ((BOOL (*)(id, SEL, BOOL))objc_msgSend)(ffPasteboard, @selector(hasEdits:), NO) ||
        ![pb respondsToSelector:containsXMLSel] ||
        !((BOOL (*)(id, SEL))objc_msgSend)(pb, containsXMLSel)) {
        ((void (*)(id, SEL, id))original)(self, _cmd, sender);
        return;
    }

    id timeline = SpliceKit_getActiveTimelineModule();
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id undoHandler = [sequence respondsToSelector:@selector(undoHandler)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(undoHandler)) : nil;
    NSUndoManager *undo = [undoHandler respondsToSelector:@selector(undoManager)]
        ? ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager)) : nil;

    [undo beginUndoGrouping];
    @try {
        SpliceKit_convertFCPXMLToNativeClipboard(pb, ffPasteboard, sequence);
        ((void (*)(id, SEL, id))original)(self, _cmd, sender);
        [undo setActionName:@"Paste"];
    } @finally {
        [undo endUndoGrouping];
    }
}

static void SpliceKit_swizzled_pasteAnchored(id self, SEL _cmd, id sender) {
    SpliceKit_handleFCPXMLPaste(self, _cmd, sender, sOrigPasteAnchored);
}

static void SpliceKit_swizzled_paste(id self, SEL _cmd, id sender) {
    SpliceKit_handleFCPXMLPaste(self, _cmd, sender, sOrigPaste);
}

void SpliceKit_installFCPXMLPasteSwizzle(void) {
    Class tlClass = objc_getClass("FFAnchoredTimelineModule");
    if (!tlClass) {
        SpliceKit_log(@"[FCPXMLPaste] WARNING: FFAnchoredTimelineModule not found");
        return;
    }

    sFCPXMLNativeCache = [[NSCache alloc] init];
    sFCPXMLNativeCache.totalCostLimit = 50 * 1024 * 1024;

    // Swizzle pasteAnchored: (paste as connected)
    SEL pasteAnchoredSel = NSSelectorFromString(@"pasteAnchored:");
    Method pasteAnchoredMethod = class_getInstanceMethod(tlClass, pasteAnchoredSel);
    if (pasteAnchoredMethod) {
        sOrigPasteAnchored = method_setImplementation(pasteAnchoredMethod,
            (IMP)SpliceKit_swizzled_pasteAnchored);
        SpliceKit_log(@"[FCPXMLPaste] Swizzled -[FFAnchoredTimelineModule pasteAnchored:]");
    }

    // Swizzle paste: (insert paste)
    SEL pasteSel = NSSelectorFromString(@"paste:");
    Method pasteMethod = class_getInstanceMethod(tlClass, pasteSel);
    if (pasteMethod) {
        sOrigPaste = method_setImplementation(pasteMethod,
            (IMP)SpliceKit_swizzled_paste);
        SpliceKit_log(@"[FCPXMLPaste] Swizzled -[FFAnchoredTimelineModule paste:]");
    }
}

#pragma mark - Export FCPXML Programmatically
@protocol SpliceKit_XMLDefaultsOptions
- (instancetype)initWithUserDefaults;
@end

NSDictionary *SpliceKit_handleFCPXMLExport(NSDictionary *params) {
    NSString *outputPath = params[@"path"] ?: @"/tmp/splicekit_export.fcpxml";

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            // Use the same safe export path as FCP's own exportXML: action:
            //   1. Get the active sequence
            //   2. FFLibrary.eventClipForSequence: → get the event clip
            //   3. FFXMLTranslationTask.translationTaskForClips: → create export task
            //   4. task.exportToFile:withOptions: → write directly to file
            //
            // This uses FFXMLTranslationEventClipsExporter which only serializes the
            // sequence/clips, avoiding the whole-document crash in FFXMLExporter.

            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module"};
                return;
            }

            id sequence = nil;
            if ([timeline respondsToSelector:@selector(sequence)]) {
                sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            }
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline"};
                return;
            }

            // Step 1: Get the event clip for this sequence
            Class ffLibrary = objc_getClass("FFLibrary");
            if (!ffLibrary) {
                result = @{@"error": @"FFLibrary class not found"};
                return;
            }

            SEL eventClipSel = NSSelectorFromString(@"eventClipForSequence:");
            if (![ffLibrary respondsToSelector:eventClipSel]) {
                result = @{@"error": @"FFLibrary does not respond to eventClipForSequence:"};
                return;
            }

            id eventClip = ((id (*)(id, SEL, id))objc_msgSend)((id)ffLibrary, eventClipSel, sequence);
            if (!eventClip) {
                // eventClipForSequence: returns nil if the sequence IS the event clip
                // (happens for top-level sequences). Fall back to the sequence itself.
                eventClip = sequence;
            }

            // Step 2: Create translation task for export
            Class taskClass = objc_getClass("FFXMLTranslationTask");
            if (!taskClass) {
                result = @{@"error": @"FFXMLTranslationTask class not found"};
                return;
            }

            SEL taskForClipsSel = NSSelectorFromString(@"translationTaskForClips:");
            if (![taskClass respondsToSelector:taskForClipsSel]) {
                result = @{@"error": @"translationTaskForClips: not available"};
                return;
            }

            NSArray *clips = @[eventClip];
            id task = ((id (*)(id, SEL, id))objc_msgSend)((id)taskClass, taskForClipsSel, clips);
            if (!task) {
                result = @{@"error": @"Failed to create FFXMLTranslationTask"};
                return;
            }

            // Step 3: Create export options
            Class optionsClass = objc_getClass("FFXMLExportOptions");
            id options = nil;
            if (optionsClass) {
                if ([optionsClass instancesRespondToSelector:@selector(initWithUserDefaults)]) {
                    id<SpliceKit_XMLDefaultsOptions> allocatedOptions = [optionsClass alloc];
                    options = [allocatedOptions initWithUserDefaults];
                } else {
                    options = [[optionsClass alloc] init];
                }
            }

            // Step 4: Export to file
            NSURL *outURL = [NSURL fileURLWithPath:outputPath];
            SEL exportSel = NSSelectorFromString(@"exportToFile:withOptions:");
            if (![task respondsToSelector:exportSel]) {
                result = @{@"error": @"exportToFile:withOptions: not available on task"};
                return;
            }

            BOOL success = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
                task, exportSel, outURL, options);

            // Check for error on the task
            NSError *taskError = nil;
            SEL errorSel = NSSelectorFromString(@"error");
            if ([task respondsToSelector:errorSel]) {
                taskError = ((id (*)(id, SEL))objc_msgSend)(task, errorSel);
            }

            if (!success || taskError) {
                NSString *errMsg = taskError ? [taskError localizedDescription] : @"Export returned false";
                result = @{@"error": [NSString stringWithFormat:@"Export failed: %@", errMsg]};
                return;
            }

            // NSFileManager would also read the bookmark key attribute, which blocks while
            // ScopedBookmarkAgent does not answer.
            NSNumber *fileSize = nil;
            [outURL getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];

            result = @{
                @"status": @"ok",
                @"path": outputPath,
                @"bytes": fileSize ?: @0,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}
