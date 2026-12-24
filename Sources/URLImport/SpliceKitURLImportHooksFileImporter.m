//
//  SpliceKitURLImportHooksFileImporter.m
//  Prepares Media Import files and keeps their parallel metadata aligned.
//

#import "SpliceKitURLImportInternal.h"
#import "../ImportScan/SpliceKitImportScanInternal.h"

static void SpliceKitURLImportShowNotice(NSWindow *window, NSString *title, NSString *message) {
    SpliceKit_log(@"[VP9Import] %@: %@", title, message);
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = message.length > 500 ? [message substringToIndex:500] : message;
    NSButton *dismiss = [alert addButtonWithTitle:@"OK"];
    NSWindow *parent = window.isVisible ? window : NSApp.mainWindow;
    if (parent.isVisible) {
        [alert beginSheetModalForWindow:parent completionHandler:nil];
    } else {
        NSWindow *notice = alert.window;
        dismiss.target = notice;
        dismiss.action = @selector(performClose:);
        notice.styleMask |= NSWindowStyleMaskClosable;
        [notice center];
        [notice makeKeyAndOrderFront:nil];
    }
}

void SpliceKitURLImportPrepareWithProgress(NSArray *urls, NSWindow *window,
    NSString *(^resume)(NSDictionary<NSURL *, NSURL *> *)) {
    __weak NSWindow *parent = window;
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 320, 58)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskUtilityWindow
        backing:NSBackingStoreBuffered defer:NO];
    panel.title = @"Preparing Media for Import";
    panel.becomesKeyOnlyIfNeeded = YES;
    NSProgressIndicator *indicator = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(16, 20, 288, 18)];
    indicator.indeterminate = YES;
    [panel.contentView addSubview:indicator];
    [indicator startAnimation:nil];
    if (window) [window addChildWindow:panel ordered:NSWindowAbove];
    else [panel center];
    [panel orderFront:nil];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *preparationError = nil;
        NSDictionary *map = nil;
        @try {
            map = SpliceKitURLImportPrepareLocalURLs(urls, &preparationError);
        } @catch (NSException *exception) {
            preparationError = exception.reason ?: @"Media preparation failed.";
        }
        SpliceKit_executeOnMainThreadAsync(^{
            [indicator stopAnimation:nil];
            [panel.parentWindow removeChildWindow:panel];
            [panel orderOut:nil];
            NSString *error = preparationError;
            NSDictionary *fresh = SpliceKitURLImportFreshRewrites(map);
            if (!error && fresh.count < map.count) error = @"A source or its prepared copy changed before import.";
            __block NSString *resumeError = nil;
            @try {
                SpliceKitURLImportWithPreparedURLs(fresh, ^{ resumeError = resume(fresh ?: @{}); });
            } @catch (NSException *exception) {
                resumeError = exception.reason ?: @"Final Cut could not resume the import.";
            }
            if (resumeError) {
                NSString *message = error ? [NSString stringWithFormat:@"%@\n\n%@", resumeError, error] : resumeError;
                SpliceKitURLImportShowNotice(parent, @"Media Import Not Completed", message);
            } else if (error) SpliceKitURLImportShowNotice(parent, @"Some Media Could Not Be Prepared",
                [NSString stringWithFormat:@"The original files were used where possible.\n\n%@", error]);
        });
    });
}

static id (*sImportToEvent)(id, SEL, id, int, BOOL, BOOL, id *);
static id (*sImportFileURLs)(id, SEL, id, id, id, int, BOOL, BOOL, id, id, id);
static BOOL (*sValidateURLs)(id, SEL, id, id, id, BOOL, id, BOOL, id *, id);
static void (*sScanURL)(id, SEL, id, id, id, id, id, id, void *);
static id (*sImportFiles)(id, SEL, id, id, id, id, BOOL *, id, id);
static void (*sImportPickerFile)(id, SEL, id, id, BOOL);

static id SpliceKitURLImportRemapObject(id value, NSDictionary<NSURL *, NSURL *> *map) {
    if (!value || !map.count) return value;
    if ([value isKindOfClass:[NSURL class]]) return map[value] ?: value;
    if ([value isKindOfClass:[NSString class]]) {
        for (NSURL *url in map) {
            if ([value isEqual:url.path]) return map[url].path;
            if ([value isEqual:url.absoluteString]) return map[url].absoluteString;
        }
    } else if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *changed = nil;
        NSArray *array = value;
        for (NSUInteger i = 0; i < array.count; i++) {
            id item = array[i];
            id mapped = SpliceKitURLImportRemapObject(item, map);
            if (mapped == item) continue;
            if (!changed) changed = [array mutableCopy];
            changed[i] = mapped;
        }
        if (changed) return [value isKindOfClass:[NSMutableArray class]] ? changed : [changed copy];
    } else if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *changed = nil;
        NSDictionary *dictionary = value;
        for (id key in dictionary) {
            id item = dictionary[key];
            id mappedKey = SpliceKitURLImportRemapObject(key, map);
            id mapped = SpliceKitURLImportRemapObject(item, map);
            if (mappedKey == key && mapped == item) continue;
            if (!changed) changed = [dictionary mutableCopy];
            if (mappedKey != key) [changed removeObjectForKey:key];
            changed[mappedKey] = mapped;
        }
        if (changed) return [value isKindOfClass:[NSMutableDictionary class]] ? changed : [changed copy];
    }
    return value;
}

static void SpliceKitURLImportAddCachedRewrites(id collection, NSMutableDictionary *map) {
    if (![collection isKindOfClass:[NSArray class]]) return;
    for (id item in collection) {
        if (![item isKindOfClass:[NSURL class]] || map[item]) continue;
        NSURL *shadow = SpliceKitURLImport_CachedLocalURL(item, NO);
        if (shadow && ![shadow isEqual:item]) map[item] = shadow;
    }
}

static void SpliceKitURLImportRewriteFFFileImporterIvarsIfNeeded(id importer) {
    @try {
        Class cls = object_getClass(importer);
        Ivar importURLs = class_getInstanceVariable(cls, "_importURLs");
        Ivar acceptedURLs = class_getInstanceVariable(cls, "_acceptedURLs");
        Ivar info = class_getInstanceVariable(cls, "_importURLsInfo");
        Ivar ivars[] = {importURLs, acceptedURLs, info};
        NSMutableDictionary *map = [NSMutableDictionary dictionary];
        if (importURLs) SpliceKitURLImportAddCachedRewrites(object_getIvar(importer, importURLs), map);
        if (acceptedURLs) SpliceKitURLImportAddCachedRewrites(object_getIvar(importer, acceptedURLs), map);
        if (!map.count) return;
        for (size_t i = 0; i < sizeof(ivars) / sizeof(ivars[0]); i++) {
            if (!ivars[i]) continue;
            id original = object_getIvar(importer, ivars[i]);
            id rewritten = SpliceKitURLImportRemapObject(original, map);
            if (rewritten != original) object_setIvarWithStrongDefault(importer, ivars[i], rewritten);
        }
    } @catch (NSException *exception) {
        SpliceKit_log(@"[VP9Import] Updating file importer URLs: %@", exception.reason);
    }
}

static id SpliceKitURLImportImportToEvent(id self, SEL cmd, id event, int manageType,
                                        BOOL processNow, BOOL warn, id *error) {
    SpliceKitURLImportRewriteFFFileImporterIvarsIfNeeded(self);
    return sImportToEvent(self, cmd, event, manageType, processNow, warn, error);
}

static BOOL SpliceKitURLImportValidateURLs(id self, SEL cmd, id urls, id info, id location,
                                         BOOL warn, id window, BOOL copy, id *accepted, id options) {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    SpliceKitURLImportAddCachedRewrites(urls, map);
    BOOL valid = sValidateURLs(self, cmd, SpliceKitURLImportRemapObject(urls, map),
        SpliceKitURLImportRemapObject(info, map), location, warn, window, copy, accepted, options);
    if (map.count) SpliceKitURLImportRewriteFFFileImporterIvarsIfNeeded(self);
    return valid;
}

static void SpliceKitURLImportScanURL(id self, SEL cmd, id url, id urls, id keywordSets,
                                    id keywords, id rejected, id extensions, void *reasons) {
    sScanURL(self, cmd, SpliceKitURLImport_CachedLocalURL(url, NO), urls, keywordSets, keywords,
             rejected, extensions, reasons);
}

static id SpliceKitURLImportPadParallelArray(id candidate, NSUInteger count, id fill) {
    if (!count) return candidate;
    NSArray *array = [candidate isKindOfClass:[NSArray class]] ? candidate : nil;
    if (array.count >= count) return candidate;
    NSMutableArray *padded = [array mutableCopy] ?: [NSMutableArray arrayWithCapacity:count];
    while (padded.count < count) [padded addObject:fill];
    return padded;
}

static id SpliceKitURLImportImportFileURLs(id self, SEL cmd, id urls, id info, id event,
    int manageType, BOOL processNow, BOOL warn, id keywordSets, id metadata, id completion) {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    SpliceKitURLImportAddCachedRewrites(urls, map);
    NSUInteger count = [urls isKindOfClass:[NSArray class]] ? [urls count] : 0;
    // Native import indexes metadata and keyword sets in parallel with the URLs.
    return sImportFileURLs(self, cmd, SpliceKitURLImportRemapObject(urls, map),
        SpliceKitURLImportRemapObject(info, map), event, manageType, processNow, warn,
        SpliceKitURLImportPadParallelArray(keywordSets, count, [NSSet set]),
        SpliceKitURLImportPadParallelArray(metadata, count, @{}), completion);
}

static BOOL SpliceKitURLImportEventIsOpen(id event) {
    if (![event respondsToSelector:@selector(library)]) return YES;
    NSArray *libraries = SpliceKit_activeLibraries();
    id library = SpliceKit_sendMsg(event, @selector(library));
    return !libraries || (library && [libraries containsObject:library]);
}

static id SpliceKitURLImportManagerImport(id self, SEL cmd, id files, id event, id keywords,
                                         NSWindow *window, BOOL *valid, id validateSize, id didBegin) {
    if ([NSThread isMainThread] && !SpliceKitURLImportIsResuming() &&
        !valid && didBegin && [files isKindOfClass:[NSArray class]]) {
        NSMutableArray<NSURL *> *urls = [NSMutableArray array];
        for (id entry in files) {
            NSURL *url = [entry isKindOfClass:[NSDictionary class]] ? entry[@"URL"] : nil;
            if ([url isKindOfClass:[NSURL class]]) [urls addObject:url];
        }
        NSDictionary *ready = nil;
        if (SpliceKitURLImportPlanLocalURLs(urls, &ready)) {
            NSArray *entries = [[NSArray alloc] initWithArray:files copyItems:YES];
            id sizeCheck = [validateSize copy];
            id begin = [didBegin copy];
            id capturedKeywords = [keywords copy];
            __weak NSWindow *targetWindow = window;
            SpliceKitURLImportPrepareWithProgress(urls, window, ^NSString *(NSDictionary *map) {
                if (!SpliceKitURLImportEventIsOpen(event)) return @"The destination library was closed.";
                sImportFiles(self, cmd, SpliceKitURLImportRemapObject(entries, map), event,
                    SpliceKitURLImportRemapObject(capturedKeywords, map), targetWindow, NULL, sizeCheck, begin);
                return nil;
            });
            // The Media Import action supplies a continuation and ignores this return value.
            return nil;
        }
        files = SpliceKitURLImportRemapObject(files, ready);
        keywords = SpliceKitURLImportRemapObject(keywords, ready);
    }
    return sImportFiles(self, cmd, files, event, keywords, window, valid, validateSize, didBegin);
}

static void SpliceKitURLImportPickerFile(id self, SEL cmd, NSURL *url, id event, BOOL forceCopy) {
    NSDictionary *ready = nil;
    if ([NSThread isMainThread] && url && !SpliceKitURLImportIsResuming() &&
        SpliceKitURLImportPlanLocalURLs(@[url], &ready)) {
        SpliceKitURLImportPrepareWithProgress(@[url], NSApp.keyWindow, ^NSString *(NSDictionary *map) {
            if (!SpliceKitURLImportEventIsOpen(event)) return @"The destination library was closed.";
            sImportPickerFile(self, cmd, map[url] ?: url, event, forceCopy);
            return nil;
        });
        return;
    }
    sImportPickerFile(self, cmd, ready[url] ?: url, event, forceCopy);
}

#define SK_IMPORT_HOOK(original, hook, cls, kind, selector) do { \
    Method m = cls ? class_get##kind##Method(cls, NSSelectorFromString(selector)) : NULL; \
    if (m && !original) { \
        original = (__typeof__(original))method_getImplementation(m); \
        method_setImplementation(m, (IMP)hook); \
    } \
} while (0)

void SpliceKitURLImport_installFileImporterHooks(void) {
    Class importer = objc_getClass("FFFileImporter");
    SK_IMPORT_HOOK(sImportToEvent, SpliceKitURLImportImportToEvent, importer, Instance,
        @"importToEvent:manageFileType:processNow:warnClipsAlreadyExist:error:");
    SK_IMPORT_HOOK(sValidateURLs, SpliceKitURLImportValidateURLs, importer, Instance,
        @"validateURLs:withURLsInfo:forImportToLocation:showWarnings:window:copyFiles:acceptedURLs:options:");
    SK_IMPORT_HOOK(sScanURL, SpliceKitURLImportScanURL, importer, Instance,
        @"scanURLForFiles:fileURLs:keywordSets:keywords:rejectedURLs:rejectedURLExtensions:rejectedReasons:");
    SK_IMPORT_HOOK(sImportFileURLs, SpliceKitURLImportImportFileURLs, importer, Class,
        @"importFileURLs:fileURLsInfo:toEvent:manageFileType:processNow:warnClipsAlreadyExist:keywordSets:metadataArray:completionBlock:");
    Class manager = objc_getClass("FFImportFileManager");
    if (SpliceKitImportScan_hasMethod(manager,
        @selector(importFiles:toEvent:keywords:window:isValid:sizeValidation:importDidBegin:), "@@:@@@@^B@?@?")) {
        SK_IMPORT_HOOK(sImportFiles, SpliceKitURLImportManagerImport, manager, Instance,
            @"importFiles:toEvent:keywords:window:isValid:sizeValidation:importDidBegin:");
    }
    Class picker = objc_getClass("FFImportOrganizerFilmstripModule");
    if (SpliceKitImportScan_hasMethod(picker, @selector(importClipFromURL:toEvent:forceManageFileCopy:), "v@:@@B")) {
        SK_IMPORT_HOOK(sImportPickerFile, SpliceKitURLImportPickerFile, picker, Instance,
            @"importClipFromURL:toEvent:forceManageFileCopy:");
    }
}
