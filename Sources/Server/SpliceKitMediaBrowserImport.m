//
//  SpliceKitMediaBrowserImport.m
//  Resolves destination events and imports media files into them.
//

#import "SpliceKitServerInternal.h"
#import "../URLImport/SpliceKitURLImportInternal.h"

#pragma mark - Media Import

// Find an event by name across all open libraries. An event with exactly this
// name wins over one that only contains it. If name is nil or empty, picks the
// first event of the first library. Returns nil if nothing matches.
// Optional library name filters the library too.
static id SpliceKit_resolveMediaImportEvent(NSString *libraryName, NSString *eventName) {
    id libs = SpliceKit_activeLibraries();
    if (![libs isKindOfClass:[NSArray class]] || [(NSArray *)libs count] == 0) {
        return nil;
    }

    NSString *libLower = libraryName.length ? [libraryName lowercaseString] : nil;
    NSString *evtLower = eventName.length ? [eventName lowercaseString] : nil;
    id partialMatch = nil;

    for (id library in (NSArray *)libs) {
        if (libLower) {
            NSString *name = nil;
            if ([library respondsToSelector:@selector(displayName)]) {
                name = ((id (*)(id, SEL))objc_msgSend)(library, @selector(displayName));
            }
            if (!name || ![[name lowercaseString] containsString:libLower]) continue;
        }

        SEL eventsSel = NSSelectorFromString(@"events");
        if (![library respondsToSelector:eventsSel]) continue;
        id events = ((id (*)(id, SEL))objc_msgSend)(library, eventsSel);
        if (![events isKindOfClass:[NSArray class]]) continue;

        for (id eventRecord in (NSArray *)events) {
            NSString *ename = evtLower ? [SpliceKit_displayNameForItem(eventRecord) lowercaseString] : nil;
            if (evtLower && ![ename containsString:evtLower]) continue;
            BOOL exact = !evtLower || [ename isEqualToString:evtLower];
            if (!exact && partialMatch) continue;
            if (![eventRecord respondsToSelector:@selector(project)]) continue;
            id project = ((id (*)(id, SEL))objc_msgSend)(eventRecord, @selector(project));
            if (project && exact) return project;
            if (project) partialMatch = project;
        }

        // If event name wasn't specified, return first event of this library.
        if (!evtLower && [(NSArray *)events count] > 0) {
            id eventRecord = [(NSArray *)events firstObject];
            if ([eventRecord respondsToSelector:@selector(project)]) {
                return ((id (*)(id, SEL))objc_msgSend)(eventRecord, @selector(project));
            }
        }
    }
    return partialMatch;
}

// media.importFile — import one or more local files into an event's browser.
// Uses -[FFMediaEventProject newClipFromURL:manageFileType:] + addOwnedClipsObject:
// which is the same path drag-and-drop funnels into once the user drops.
//
// Params:
//   paths       : [str]  — absolute file paths (required)
//   event?      : str    — event name, case-insensitive; exact match wins over partial
//   library?    : str    — case-insensitive substring match for library display name
//   manageFileType? : int — 0 = leave in place (default), other values per FCP
//                          (e.g. 1 = copy to managed media location).
//
// Returns { status, event, imported:[{path, handle, name}], skipped:[{path, reason}] }.
NSDictionary *SpliceKit_handleMediaImportFile(NSDictionary *params) {
    NSArray *pathsAny = params[@"paths"];
    NSString *single = SpliceKit_jsonString(params[@"path"]);
    if ((pathsAny && ![pathsAny isKindOfClass:[NSArray class]]) || (params[@"path"] && !single.length)) {
        return @{@"error": @"paths must be an array of path strings and path must be a non-empty string"};
    }

    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:pathsAny.count + (single != nil)];
    for (id p in pathsAny) {
        NSString *path = SpliceKit_jsonString(p);
        if (!path.length) return @{@"error": @"paths must contain non-empty path strings"};
        [paths addObject:path];
    }
    if (single) [paths addObject:single];
    if (paths.count == 0) {
        return @{@"error": @"No paths provided. Pass `paths` (array of absolute file paths) or `path` (single)."};
    }

    NSString *libHint = SpliceKit_jsonString(params[@"library"]);
    NSString *eventHint = SpliceKit_jsonString(params[@"event"]);
    if ((params[@"library"] && !libHint) || (params[@"event"] && !eventHint)) {
        return @{@"error": @"library and event must be strings"};
    }
    NSNumber *manageNum = SpliceKit_jsonNumber(params[@"manageFileType"] ?: @0);
    if (!manageNum || manageNum.doubleValue != (double)manageNum.intValue || manageNum.intValue < 0) {
        return @{@"error": @"manageFileType must be a non-negative integer"};
    }
    int manageFileType = manageNum.intValue;

    NSMutableDictionary<NSString *, NSURL *> *sourceURLs = [NSMutableDictionary dictionaryWithCapacity:paths.count];
    NSFileManager *files = [NSFileManager defaultManager];
    for (NSString *path in paths) {
        if ([files fileExistsAtPath:path]) sourceURLs[path] = [NSURL fileURLWithPath:path];
    }
    NSDictionary<NSURL *, NSURL *> *rewrites = nil;
    // Remux before taking the library's write lock. Native UI imports use the same cache.
    if (![NSThread isMainThread] && sourceURLs.count) {
        NSString *prepareError = nil;
        rewrites = SpliceKitURLImportPrepareLocalURLs(sourceURLs.allValues, &prepareError);
        if (prepareError) SpliceKit_log(@"[MediaImport] Local media preparation: %@", prepareError);
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id project = SpliceKit_resolveMediaImportEvent(libHint, eventHint);
            if (!project) {
                result = @{@"error": @"No event found. Make sure a library with at least one event is open."};
                return;
            }
            NSString *eventName = nil;
            if ([project respondsToSelector:@selector(displayName)]) {
                eventName = ((id (*)(id, SEL))objc_msgSend)(project, @selector(displayName));
            }

            SEL newClipSel = @selector(newClipFromURL:manageFileType:);
            SEL addOwnedSel = @selector(addOwnedClipsObject:);
            if (![project respondsToSelector:newClipSel] || ![project respondsToSelector:addOwnedSel]) {
                result = @{@"error": @"This event does not support importing media files"};
                return;
            }

            NSMutableArray *imported = [NSMutableArray array];
            NSMutableArray *skipped = [NSMutableArray array];
            typedef id (*NewClipSend)(id, SEL, NSURL *, int) NS_RETURNS_RETAINED;
            NSString *error = SpliceKit_performLibraryEdit(project, @"Import Media", ^NSString *{
                for (NSString *path in paths) {
                    NSURL *url = sourceURLs[path];
                    if (!url) {
                        [skipped addObject:@{@"path": path, @"reason": @"file not found"}];
                        continue;
                    }
                    id clip = ((NewClipSend)objc_msgSend)(project, newClipSel, rewrites[url] ?: url, manageFileType);
                    if (!clip) {
                        [skipped addObject:@{@"path": path, @"reason": @"newClipFromURL returned nil (unsupported format or invalid source?)"}];
                        continue;
                    }
                    ((void (*)(id, SEL, id))objc_msgSend)(project, addOwnedSel, clip);
                    [imported addObject:@{@"path": path, @"clip": clip}];
                }
                return nil;
            });
            if (error) {
                result = @{@"error": error};
                return;
            }

            for (NSUInteger i = 0; i < imported.count; i++) {
                NSDictionary *entry = imported[i];
                id clip = entry[@"clip"];
                imported[i] = @{
                    @"path": entry[@"path"],
                    @"handle": SpliceKit_storeHandle(clip) ?: @"",
                    @"name": SpliceKit_displayNameForItem(clip) ?: @"",
                };
            }

            result = @{
                @"status": imported.count > 0 ? @"ok" : @"error",
                @"event": eventName ?: @"",
                @"imported": imported,
                @"skipped": skipped,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Import failed on main thread"};
}
