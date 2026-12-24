//
//  SpliceKitURLImportHooks.m
//  Registers provider formats and prepares timeline file drops.
//

#import "SpliceKitURLImportInternal.h"
#import "../ImportScan/SpliceKitImportScanInternal.h"

static NSArray<NSString *> *SpliceKitURLImportUniqueStrings(id base, NSArray<NSString *> *extras) {
    NSMutableOrderedSet<NSString *> *values = [NSMutableOrderedSet orderedSet];
    for (id item in SpliceKitURLImportArrayFromContainer(base)) {
        if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length) [values addObject:item];
    }
    [values addObjectsFromArray:extras];
    return values.array;
}

static id (*sProviderExtensions)(id, SEL);
static id (*sProviderUTIs)(id, SEL);
typedef id (*SpliceKitURLImportNewClipIMP)(id, SEL, id, int) NS_RETURNS_RETAINED;
static SpliceKitURLImportNewClipIMP sNewClip;
static NSDragOperation (*sDragEntered)(id, SEL, id);
static NSDragOperation (*sDragUpdated)(id, SEL, id);
static BOOL (*sPrepareDrag)(id, SEL, id);
static BOOL (*sPerformDrag)(id, SEL, id);
static void (*sConcludeDrag)(id, SEL, id);
static void (*sDragEnded)(id, SEL, id);
static BOOL (*sBrowserDrop)(id, SEL, id);
static BOOL (*sSidebarDrop)(id, SEL, NSOutlineView *, id, id, NSInteger);
static char sDragGenerationKey;
static char sDeferredSequenceKey;

static id SpliceKitURLImportProviderExtensions(id self, SEL cmd) {
    return SpliceKitURLImportUniqueStrings(sProviderExtensions(self, cmd), @[@"mkv", @"webm"]);
}

static id SpliceKitURLImportProviderUTIs(id self, SEL cmd) {
    return SpliceKitURLImportUniqueStrings(sProviderUTIs(self, cmd),
        @[@"org.matroska.mkv", @"org.webmproject.webm"]);
}

static NSArray<NSURL *> *SpliceKitURLImportFileURLsFromPasteboard(NSPasteboard *pasteboard) {
    if (![pasteboard isKindOfClass:[NSPasteboard class]]) return @[];
    NSArray<NSURL *> *urls = [pasteboard readObjectsForClasses:@[[NSURL class]]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];
    if (urls.count > 0) return urls;
    id paths = [pasteboard propertyListForType:NSFilenamesPboardType];
    if (![paths isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<NSURL *> *fileURLs = [NSMutableArray array];
    for (id path in paths) {
        if ([path isKindOfClass:[NSString class]] && [path length]) {
            [fileURLs addObject:[NSURL fileURLWithPath:path isDirectory:NO]];
        }
    }
    return fileURLs;
}

// The drag server and its pasteboard belong to AppKit's original drag session.
// Replay only captured file URLs and the drop coordinates, never a borrowed session.
@interface SpliceKitURLImportDrop : NSObject
@property (nonatomic, strong) NSPasteboard *draggingPasteboard;
@property (nonatomic, weak) NSWindow *draggingDestinationWindow;
@property (nonatomic) NSPoint draggingLocation;
@property (nonatomic) NSInteger draggingSequenceNumber;
@property (nonatomic) NSDragOperation draggingSourceOperationMask;
@property (nonatomic) NSInteger numberOfValidItemsForDrop;
@property (nonatomic) NSDraggingFormation draggingFormation;
@property (nonatomic) BOOL animatesToDestination;
- (id)draggingSource;
@end

@implementation SpliceKitURLImportDrop
- (id)draggingSource { return nil; }
@end

static id SpliceKitURLImportNewClip(id self, SEL cmd, id source, int manageType) NS_RETURNS_RETAINED;
static id SpliceKitURLImportNewClip(id self, SEL cmd, id source, int manageType) {
    return sNewClip(self, cmd, SpliceKitURLImport_CachedLocalURL(source, YES), manageType);
}

static NSArray<NSURL *> *SpliceKitURLImportExternalDragURLs(id<NSDraggingInfo> drag) {
    @try {
        if (!drag || drag.draggingSource || !(drag.draggingSourceOperationMask & NSDragOperationCopy)) return @[];
        return SpliceKitURLImportFileURLsFromPasteboard(drag.draggingPasteboard);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[VP9Import] Reading file drop: %@", exception.reason);
        return @[];
    }
}

static BOOL SpliceKitURLImportCanOfferUnpreparedDrop(id<NSDraggingInfo> drag) {
    for (NSURL *url in SpliceKitURLImportExternalDragURLs(drag)) {
        NSString *ext = url.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"mkv"] || [ext isEqualToString:@"webm"]) return YES;
    }
    return NO;
}

static NSDragOperation SpliceKitURLImportDraggingEntered(id self, SEL cmd, id<NSDraggingInfo> drag) {
    objc_setAssociatedObject(self, &sDragGenerationKey, [NSObject new], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSDragOperation operation = sDragEntered(self, cmd, drag);
    if (operation == NSDragOperationNone && SpliceKitURLImportCanOfferUnpreparedDrop(drag)) {
        return NSDragOperationCopy;
    }
    return operation;
}

static NSDragOperation SpliceKitURLImportDraggingUpdated(id self, SEL cmd, id<NSDraggingInfo> drag) {
    NSDragOperation operation = sDragUpdated(self, cmd, drag);
    if (operation == NSDragOperationNone && SpliceKitURLImportCanOfferUnpreparedDrop(drag)) {
        return NSDragOperationCopy;
    }
    return operation;
}

static BOOL SpliceKitURLImportPrepareDrag(id self, SEL cmd, id<NSDraggingInfo> drag) {
    return sPrepareDrag(self, cmd, drag) || SpliceKitURLImportCanOfferUnpreparedDrop(drag);
}

static SpliceKitURLImportDrop *SpliceKitURLImportCaptureDrop(id<NSDraggingInfo> drag) {
    SpliceKitURLImportDrop *snapshot = [[SpliceKitURLImportDrop alloc] init];
    snapshot.draggingDestinationWindow = drag.draggingDestinationWindow;
    snapshot.draggingLocation = drag.draggingLocation;
    snapshot.draggingSequenceNumber = drag.draggingSequenceNumber;
    snapshot.draggingSourceOperationMask = drag.draggingSourceOperationMask;
    return snapshot;
}

static BOOL SpliceKitURLImportRunSnapshotDrop(SpliceKitURLImportDrop *snapshot, NSArray<NSURL *> *urls,
    NSDictionary<NSURL *, NSURL *> *map, BOOL (^perform)(id)) {
    NSMutableArray *prepared = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *url in urls) [prepared addObject:map[url] ?: url];
    NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
    snapshot.draggingPasteboard = board;
    snapshot.numberOfValidItemsForDrop = prepared.count;
    @try {
        if (![board writeObjects:prepared]) return NO;
        [board addTypes:@[NSFilenamesPboardType] owner:nil];
        [board setPropertyList:[prepared valueForKey:@"path"] forType:NSFilenamesPboardType];
        __block BOOL accepted = NO;
        SpliceKitURLImportWithPreparedURLs(map, ^{ accepted = perform(snapshot); });
        return accepted;
    } @finally {
        snapshot.draggingPasteboard = nil;
        [board releaseGlobally];
    }
}

static BOOL SpliceKitURLImportRouteFileDrop(id<NSDraggingInfo> drag, NSArray *urls,
    BOOL pending, NSDictionary *ready, BOOL (^targetUnchanged)(void), BOOL (^perform)(id)) {
    SpliceKitURLImportDrop *snapshot = SpliceKitURLImportCaptureDrop(drag);
    if (!pending) return SpliceKitURLImportRunSnapshotDrop(snapshot, urls, ready, perform);
    SpliceKitURLImportPrepareWithProgress(urls, snapshot.draggingDestinationWindow, ^NSString *(NSDictionary *map) {
        if (!snapshot.draggingDestinationWindow.isVisible || !targetUnchanged()) {
            return @"The drop destination changed while the media was being prepared.";
        }
        return SpliceKitURLImportRunSnapshotDrop(snapshot, urls, map, perform) ?
            nil : @"Final Cut did not accept the prepared files.";
    });
    return YES;
}

static BOOL SpliceKitURLImportBrowserDrop(id self, SEL cmd, id<NSDraggingInfo> drag) {
    NSArray *urls = SpliceKitURLImportExternalDragURLs(drag);
    NSDictionary *ready = nil;
    BOOL pending = SpliceKitURLImportPlanLocalURLs(urls, &ready);
    if (!pending && !ready.count) return sBrowserDrop(self, cmd, drag);
    id project = pending ? SpliceKit_sendMsg(self, @selector(_projectForContents)) : nil;
    id contents = pending ? [SpliceKit_sendMsg(self, @selector(contents)) copy] : nil;
    __weak id target = self;
    return SpliceKitURLImportRouteFileDrop(drag, urls, pending, ready, ^BOOL{
        id live = target;
        id liveContents = SpliceKit_sendMsg(live, @selector(contents));
        return live && project && project == SpliceKit_sendMsg(live, @selector(_projectForContents)) &&
            (contents == liveContents || [contents isEqual:liveContents]);
    }, ^BOOL(id info) {
        id live = target;
        return live && sBrowserDrop(live, cmd, info);
    });
}

static BOOL SpliceKitURLImportSidebarDrop(id self, SEL cmd, NSOutlineView *view,
                                        id<NSDraggingInfo> drag, id item, NSInteger index) {
    if (![self isKindOfClass:objc_getClass("FFEventMediaSidebarController")]) {
        return sSidebarDrop(self, cmd, view, drag, item, index);
    }
    NSArray *urls = SpliceKitURLImportExternalDragURLs(drag);
    NSDictionary *ready = nil;
    BOOL pending = SpliceKitURLImportPlanLocalURLs(urls, &ready);
    if (!pending && !ready.count) return sSidebarDrop(self, cmd, view, drag, item, index);
    __weak NSOutlineView *outline = view;
    __weak id target = self;
    return SpliceKitURLImportRouteFileDrop(drag, urls, pending, ready, ^BOOL{
        NSOutlineView *liveView = outline;
        return liveView.window.isVisible && liveView == SpliceKit_sendMsg(target, @selector(outlineView)) &&
            (!item || [liveView rowForItem:item] >= 0) && (index == NSOutlineViewDropOnItemIndex ||
            (index >= 0 && index <= [liveView numberOfChildrenOfItem:item]));
    }, ^BOOL(id info) {
        NSOutlineView *liveView = outline;
        id live = target;
        return live && liveView && sSidebarDrop(live, cmd, liveView, info, item, index);
    });
}

static id SpliceKitURLImportSequence(id timeline) {
    return [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
}

static BOOL SpliceKitURLImportReplayTimelineDrop(NSView *view, id<NSDraggingInfo> snapshot) {
    BOOL dropped = NO;
    @try {
        if (sDragEntered(view, @selector(draggingEntered:), snapshot) != NSDragOperationNone &&
            sPrepareDrag(view, @selector(prepareForDragOperation:), snapshot)) {
            dropped = sPerformDrag(view, @selector(performDragOperation:), snapshot);
            if (dropped) sConcludeDrag(view, @selector(concludeDragOperation:), snapshot);
        }
        return dropped;
    } @finally {
        @try {
            if (!dropped) [view draggingExited:snapshot];
        } @finally {
            // Ending tracking closes the native undo action and processes deferred drops.
            sDragEnded(view, @selector(draggingEnded:), snapshot);
        }
    }
}

static BOOL SpliceKitURLImportPerformDrag(NSView *view, SEL cmd, id<NSDraggingInfo> drag) {
    NSArray *urls = SpliceKitURLImportExternalDragURLs(drag);
    NSDictionary *ready = nil;
    BOOL pending = SpliceKitURLImportPlanLocalURLs(urls, &ready);
    if (!pending && !ready.count) return sPerformDrag(view, cmd, drag);

    id timeline = SpliceKit_getActiveTimelineModule();
    id sequence = SpliceKitURLImportSequence(timeline);
    if (!sequence) return sPerformDrag(view, cmd, drag);
    id generation = objc_getAssociatedObject(view, &sDragGenerationKey);
    SpliceKitURLImportDrop *snapshot = SpliceKitURLImportCaptureDrop(drag);
    NSRect viewport = view.visibleRect;
    // Separate the synthetic session from AppKit's eventual callbacks for the original drop.
    static NSInteger replaySequence;
    snapshot.draggingSequenceNumber = --replaySequence;
    objc_setAssociatedObject(view, &sDeferredSequenceKey, @(drag.draggingSequenceNumber), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @try { [view draggingExited:drag]; }
    @finally { sDragEnded(view, @selector(draggingEnded:), drag); }

    if (!pending) {
        return SpliceKitURLImportRunSnapshotDrop(snapshot, urls, ready, ^BOOL(id info) {
            return SpliceKitURLImportReplayTimelineDrop(view, info);
        });
    }

    __weak NSView *targetView = view;
    __weak id targetTimeline = timeline;
    __weak id targetSequence = sequence;
    SpliceKitURLImportPrepareWithProgress(urls, view.window, ^NSString *(NSDictionary<NSURL *, NSURL *> *map) {
        NSView *liveView = targetView;
        id liveTimeline = SpliceKit_getActiveTimelineModule();
        if (!liveView.window.isVisible || liveView.window != snapshot.draggingDestinationWindow ||
            liveTimeline != targetTimeline || !targetSequence || SpliceKitURLImportSequence(liveTimeline) != targetSequence ||
            !NSEqualRects(viewport, liveView.visibleRect) ||
            objc_getAssociatedObject(liveView, &sDragGenerationKey) != generation) {
            return @"The timeline changed while the media was being prepared.";
        }
        BOOL accepted = SpliceKitURLImportRunSnapshotDrop(snapshot, urls, map, ^BOOL(id info) {
            return SpliceKitURLImportReplayTimelineDrop(liveView, info);
        });
        return accepted ? nil : @"Final Cut did not accept the prepared files.";
    });
    return YES;
}

static BOOL SpliceKitURLImportIsDeferredDrag(id view, id<NSDraggingInfo> drag) {
    NSNumber *deferredSequence = objc_getAssociatedObject(view, &sDeferredSequenceKey);
    return deferredSequence && deferredSequence.integerValue == drag.draggingSequenceNumber;
}

static void SpliceKitURLImportConcludeDrag(id self, SEL cmd, id<NSDraggingInfo> drag) {
    if (!SpliceKitURLImportIsDeferredDrag(self, drag)) sConcludeDrag(self, cmd, drag);
}

static void SpliceKitURLImportDragEnded(id self, SEL cmd, id<NSDraggingInfo> drag) {
    if (SpliceKitURLImportIsDeferredDrag(self, drag)) {
        objc_setAssociatedObject(self, &sDeferredSequenceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        sDragEnded(self, cmd, drag);
    }
}

#define SK_URL_HOOK(original, hook, cls, kind, selector) do { \
    Method m = cls ? class_get##kind##Method(cls, selector) : NULL; \
    if (m && !original) { \
        original = (__typeof__(original))method_getImplementation(m); \
        method_setImplementation(m, (IMP)hook); \
    } \
} while (0)

static void SpliceKitURLImportInstallProviderHooks(void) {
    Class provider = objc_getClass("FFProviderFig");
    SK_URL_HOOK(sProviderExtensions, SpliceKitURLImportProviderExtensions, provider, Class, @selector(extensions));
    SK_URL_HOOK(sProviderUTIs, SpliceKitURLImportProviderUTIs, provider, Class, @selector(utis));
}

void SpliceKitURLImport_installVP9ImportHook(void) {
    SpliceKitURLImportInstallProviderHooks();
    Class project = objc_getClass("FFMediaEventProject");
    SK_URL_HOOK(sNewClip, SpliceKitURLImportNewClip, project, Instance, @selector(newClipFromURL:manageFileType:));
    SpliceKitURLImport_installFileImporterHooks();
    Class browser = objc_getClass("FFOrganizerFilmstripModule");
    if (SpliceKitImportScan_hasMethod(browser, @selector(performImportDropOperation:), "B@:@") &&
        SpliceKitImportScan_hasMethod(browser, @selector(_projectForContents), "@@:") &&
        SpliceKitImportScan_hasMethod(browser, @selector(contents), "@@:")) {
        SK_URL_HOOK(sBrowserDrop, SpliceKitURLImportBrowserDrop, browser, Instance, @selector(performImportDropOperation:));
    }
    Class sidebar = objc_getClass("FFMediaSidebarController");
    SEL sidebarDrop = @selector(outlineView:acceptDrop:item:childIndex:);
    if (SpliceKitImportScan_hasMethod(sidebar, sidebarDrop, "B@:@@@q") &&
        SpliceKitImportScan_hasMethod(sidebar, @selector(outlineView), "@@:")) {
        SK_URL_HOOK(sSidebarDrop, SpliceKitURLImportSidebarDrop, sidebar, Instance, sidebarDrop);
    }

    Class view = objc_getClass("TLKTimelineView");
    if (!SpliceKitImportScan_hasMethod(view, @selector(draggingEntered:), "Q@:@") ||
        !SpliceKitImportScan_hasMethod(view, @selector(draggingUpdated:), "Q@:@") ||
        !SpliceKitImportScan_hasMethod(view, @selector(draggingExited:), "v@:@") ||
        !SpliceKitImportScan_hasMethod(view, @selector(prepareForDragOperation:), "B@:@") ||
        !SpliceKitImportScan_hasMethod(view, @selector(performDragOperation:), "B@:@") ||
        !SpliceKitImportScan_hasMethod(view, @selector(concludeDragOperation:), "v@:@") ||
        !SpliceKitImportScan_hasMethod(view, @selector(draggingEnded:), "v@:@")) return;
    SK_URL_HOOK(sDragEntered, SpliceKitURLImportDraggingEntered, view, Instance, @selector(draggingEntered:));
    SK_URL_HOOK(sDragUpdated, SpliceKitURLImportDraggingUpdated, view, Instance, @selector(draggingUpdated:));
    SK_URL_HOOK(sPrepareDrag, SpliceKitURLImportPrepareDrag, view, Instance, @selector(prepareForDragOperation:));
    SK_URL_HOOK(sConcludeDrag, SpliceKitURLImportConcludeDrag, view, Instance, @selector(concludeDragOperation:));
    SK_URL_HOOK(sDragEnded, SpliceKitURLImportDragEnded, view, Instance, @selector(draggingEnded:));
    SK_URL_HOOK(sPerformDrag, SpliceKitURLImportPerformDrag, view, Instance, @selector(performDragOperation:));
}

void SpliceKitURLImport_bootstrapAtLaunchPhase(NSString *phase) {
    NSString *phaseName = [SpliceKitURLImportTrimmedString(phase) lowercaseString];
    if ([phaseName isEqualToString:@"will-launch"] || [phaseName isEqualToString:@"will-finish-launching"]) {
        SpliceKitURLImportInstallProviderHooks();
        return;
    }
    SpliceKitURLImport_installVP9ImportHook();
}
