//
//  SpliceKitFCPXML.m
//  Converts OTIO files and imports FCPXML through documents or the pasteboard.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitFCPXMLInternal.h"
#import <string.h>

extern NSString *SpliceKit_otioToFCPXML(NSString *otioPath);

static void SpliceKit_skipXMLImportProgress(id self, SEL _cmd) {}

static BOOL SpliceKit_acceptXMLImportColorMode(id self, SEL _cmd, id library, int libraryMode,
                                               int importingMode, NSError **error) {
    return YES;
}

static Method SpliceKit_FCPXMLMethod(Class cls, SEL selector, char result, const char *arguments) {
    if (!cls) return NULL;
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != strlen(arguments) + 2) return NULL;

    char type[8];
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != result && !(result == 'B' && type[0] == 'c')) return NULL;
    for (unsigned i = 0; arguments[i]; i++) {
        method_getArgumentType(method, i + 2, type, sizeof(type));
        if (type[0] != arguments[i] || (type[0] == '^' && type[1] != '@')) return NULL;
    }
    return method;
}

// The importer treats missing answers as cancellation, not acceptance.
static Class SpliceKit_XMLImportDelegateClass(void) {
    static Class delegateClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class base = objc_getClass("FFXMLTranslationTaskDelegate");
        SEL show = @selector(showProgressWindow);
        SEL hide = @selector(hideProgressWindow);
        SEL color = @selector(showLibraryColorProcessingModeConfirmationAlert:libraryMode:importingMode:error:);
        Method showMethod = SpliceKit_FCPXMLMethod(base, show, 'v', "");
        Method hideMethod = SpliceKit_FCPXMLMethod(base, hide, 'v', "");
        Method colorMethod = SpliceKit_FCPXMLMethod(base, color, 'B', "@ii^");
        if (!showMethod || !hideMethod || !colorMethod ||
            !SpliceKit_FCPXMLMethod(base, @selector(initWithTask:), '@', "i") ||
            !SpliceKit_FCPXMLMethod(base, @selector(confirmMerge:with:), 'i', "@@") ||
            !SpliceKit_FCPXMLMethod(base, @selector(setOptions:), 'v', "@")) return;

        Class cls = objc_allocateClassPair(base, "SpliceKitXMLTranslationTaskDelegate", 0);
        if (!cls) return;
        if (!class_addMethod(cls, show, (IMP)SpliceKit_skipXMLImportProgress, method_getTypeEncoding(showMethod)) ||
            !class_addMethod(cls, hide, (IMP)SpliceKit_skipXMLImportProgress, method_getTypeEncoding(hideMethod)) ||
            !class_addMethod(cls, color, (IMP)SpliceKit_acceptXMLImportColorMode, method_getTypeEncoding(colorMethod))) {
            objc_disposeClassPair(cls);
            return;
        }
        objc_registerClassPair(cls);
        delegateClass = cls;
    });
    return delegateClass;
}

BOOL SpliceKit_importFCPXMLTask(id task, id options) {
    Class taskClass = object_getClass(task);
    SEL quietImport = @selector(importClipsWithOptions:taskDelegate:);
    if (SpliceKit_FCPXMLMethod(taskClass, quietImport, 'B', "@@")) {
        Class cls = SpliceKit_XMLImportDelegateClass();
        typedef id (*Init)(id NS_RELEASES_ARGUMENT, SEL, int) NS_RETURNS_RETAINED;
        // Native importClipsWithOptions: uses task kind zero for clip and project imports.
        id delegate = cls ? ((Init)objc_msgSend)([cls alloc], @selector(initWithTask:), 0) : nil;
        if (delegate) {
            return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(task, quietImport, options, delegate);
        }
    }

    SEL nativeImport = @selector(importWithOptions:);
    if (!SpliceKit_FCPXMLMethod(taskClass, nativeImport, '@', "@")) return NO;
    return ((id (*)(id, SEL, id))objc_msgSend)(task, nativeImport, options) != nil;
}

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
    NSString *xml = SpliceKit_jsonString(params[@"xml"]);
    if (!xml.length) return @{@"error": @"xml must be a non-empty string"};
    NSNumber *internal = SpliceKit_jsonNumber(params[@"internal"] ?: @NO);
    NSNumber *fallback = SpliceKit_jsonNumber(params[@"allowFileFallback"] ?: @(!internal.boolValue));
    if (!internal || !fallback || (internal.doubleValue != 0 && internal.doubleValue != 1) ||
        (fallback.doubleValue != 0 && fallback.doubleValue != 1)) {
        return @{@"error": @"internal and allowFileFallback must be booleans"};
    }
    BOOL useInternal = internal.boolValue;
    BOOL allowFileFallback = fallback.boolValue;

    // Try the clean path first — no dialogs, no file I/O
    if (useInternal) {
        NSDictionary *pbResult = SpliceKit_handlePasteboardImportXML(@{@"xml": xml});
        if (!pbResult[@"error"]) {
            return pbResult;
        }
        if (!allowFileFallback) {
            return @{@"error": [NSString stringWithFormat:
                         @"Internal FCPXML import failed and file fallback is disabled: %@",
                         pbResult[@"error"]],
                     @"method": @"pasteboard"};
        }
        SpliceKit_log(@"Pasteboard import failed (%@), falling back to file import", pbResult[@"error"]);
    }

    NSString *fileName = [NSString stringWithFormat:@"splicekit_import_%@.fcpxml", [NSUUID UUID].UUIDString];
    NSURL *fileURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:fileName]];
    NSError *writeError = nil;
    NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
    if (![data writeToURL:fileURL options:NSDataWritingAtomic error:&writeError]) {
        return @{@"error": writeError.localizedDescription ?: @"Could not write the FCPXML import file", @"method": @"file"};
    }

    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    __block BOOL opened = NO;
    // The workspace may need the main thread to deliver the document or its completion.
    dispatch_semaphore_t sem = [NSThread isMainThread] ? nil : dispatch_semaphore_create(0);
    [[NSWorkspace sharedWorkspace] openURLs:@[fileURL]
        withApplicationAtURL:[[NSBundle mainBundle] bundleURL]
        configuration:config
        completionHandler:^(NSRunningApplication *app, NSError *error) {
            opened = (error == nil);
            if (sem) dispatch_semaphore_signal(sem);
            if (error) {
                [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
                SpliceKit_log(@"[FCPXMLImport] Could not open file: %@", error.localizedDescription);
            }
        }];
    BOOL triggered = !sem || (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0 && opened);
    return @{@"status": triggered ? @"ok" : @"failed",
             @"method": @"file",
             @"message": triggered ? @"FCPXML import triggered (may show library dialog)"
                                   : @"Failed to open file"};
}

#pragma mark - FCPXML Pasteboard Import (bypasses library dialog)
//
// This is the "good" import path. FCP internally uses FFXMLTranslationTask to
// parse FCPXML from the pasteboard during paste operations. We piggyback on
// that same mechanism: write our XML to the pasteboard using FCP's custom
// pasteboard types (IXXMLPasteboardType), then tell FFXMLTranslationTask
// to import it without a temp file.
NSDictionary *SpliceKit_handlePasteboardImportXML(NSDictionary *params) {
    NSString *xml = SpliceKit_jsonString(params[@"xml"]);
    if (params[@"xml"] && !xml.length) return @{@"error": @"xml must be a non-empty string"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            NSString *busy = SpliceKit_openEditError(sequence);
            if (busy) { result = @{@"error": busy}; return; }

            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            // If xml provided, write it to the pasteboard
            if (xml) {
                NSData *xmlData = [xml dataUsingEncoding:NSUTF8StringEncoding];
                [pb clearContents];
                // Use both generic and current versioned type
                Class IXType = objc_getClass("IXXMLPasteboardType");
                NSString *genericType = ((id (*)(id, SEL))objc_msgSend)((id)IXType, NSSelectorFromString(@"generic"));
                NSString *currentType = ((id (*)(id, SEL))objc_msgSend)((id)IXType, NSSelectorFromString(@"current"));
                if (genericType) [pb setData:xmlData forType:genericType];
                if (currentType) [pb setData:xmlData forType:currentType];
            }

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
                ((void (*)(id, SEL, int))objc_msgSend)(options, setConflictSel, 3);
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
            SEL eventSel = @selector(event);
            SEL containerEventSel = @selector(containerEvent);
            id event = nil;
            if ([sequence respondsToSelector:eventSel]) {
                event = ((id (*)(id, SEL))objc_msgSend)(sequence, eventSel);
            } else if ([sequence respondsToSelector:containerEventSel]) {
                event = ((id (*)(id, SEL))objc_msgSend)(sequence, containerEventSel);
            }
            if (event) {
                SEL setEventSel = @selector(setEvent:);
                if ([options respondsToSelector:setEventSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(options, setEventSel, event);
                }
                SEL setTargetSel = @selector(setTarget:);
                if ([options respondsToSelector:setTargetSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(options, setTargetSel, event);
                }
            }

            BOOL importOK = SpliceKit_importFCPXMLTask(task, options);

            // Check for import errors
            id importError = ((id (*)(id, SEL))objc_msgSend)(task, errorSel);
            if (!importOK || importError) {
                NSString *errDesc = [importError localizedDescription] ?: @"Final Cut Pro did not import the document";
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
            info[@"importOK"] = @YES;
            if (importResults) {
                info[@"hasResults"] = @YES;
                info[@"resultClass"] = NSStringFromClass([importResults class]);
            }

            result = info;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to import FCPXML on the main thread"};
}
