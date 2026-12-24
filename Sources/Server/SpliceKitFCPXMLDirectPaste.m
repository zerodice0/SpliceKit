//
//  SpliceKitFCPXMLDirectPaste.m
//  Converts FCPXML into native clipboard contents during direct paste.
//

#import "SpliceKitServerInternal.h"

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
