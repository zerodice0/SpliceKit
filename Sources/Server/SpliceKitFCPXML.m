//
//  SpliceKitFCPXML.m
//  Converts OTIO files and imports FCPXML through documents or the pasteboard.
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
