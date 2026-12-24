//
//  SpliceKitTimelineRefresh.m
//  Final Cut Pro rebuilds the same selection for each layer; reuse it for one pass.
//  It rebuilds layers for every rippled clip; leave unchanged clips alone and move
//  layers in runs that shift together. It refreshes the timeline and playhead after
//  each edit; combine those notifications during a burst, including undo and redo.
//  It resolves lane conflicts after each cut; resolve them once for the whole batch.
//

#import "SpliceKitTimelineRefresh.h"
#import "SpliceKit.h"
#import <CoreMedia/CoreMedia.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/message.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

#if defined(__x86_64__)
#define STRET_MSG objc_msgSend_stret
#else
#define STRET_MSG objc_msgSend
#endif

static NSString *const kFastTimelineRefresh = @"SpliceKitFastTimelineRefresh";
static BOOL sEnabled = YES, sInstallAttempted;
static BOOL sSelectionInstalled, sRippleInstalled, sBurstInstalled, sLaneBatchInstalled;

// Only the original IMPs are read by hooks on other threads.
static _Atomic(IMP) sOriginalSynchronizeSelection, sOriginalCachedSelection;
static _Atomic(IMP) sOriginalRemap, sOriginalReloadLanes, sOriginalPostChange;
static _Atomic(IMP) sOriginalObserve, sOriginalPlayhead, sOriginalUndo, sOriginalRedo;
static _Atomic(IMP) sOriginalResolve;

static id refreshObject(id receiver, SEL selector) {
    return ((id (*)(id, SEL))objc_msgSend)(receiver, selector);
}

#pragma mark - Selection pass
static BOOL sInSelectionPass, sSelectionCollected;
static NSSet *sPassSelection;

static void synchronizeSelection(id self, SEL cmd) {
    if (!NSThread.isMainThread || !sEnabled || !sSelectionInstalled || sInSelectionPass) {
        ((void (*)(id, SEL))sOriginalSynchronizeSelection)(self, cmd);
        return;
    }
    sInSelectionPass = YES;
    @try {
        ((void (*)(id, SEL))sOriginalSynchronizeSelection)(self, cmd);
    } @finally {
        sInSelectionPass = NO;
        sSelectionCollected = NO;
        sPassSelection = nil;
    }
}

static id cachedSelection(id self, SEL cmd) {
    if (!NSThread.isMainThread || !sEnabled || !sInSelectionPass) {
        return ((id (*)(id, SEL))sOriginalCachedSelection)(self, cmd);
    }
    if (!sSelectionCollected) {
        sPassSelection = ((id (*)(id, SEL))sOriginalCachedSelection)(self, cmd);
        sSelectionCollected = YES;
    }
    return sPassSelection;
}

#pragma mark - Ripple filter
static Class sTimelineModuleClass;
static BOOL sReloadingLanes, sFlushingChanges;
static NSUInteger sPostDepth;
static NSMutableSet *sDirtyItems;
static NSMapTable *sPendingChanges;
static const double kRippleTolerance = 1e-7;

typedef struct { double start, duration; } TimelineSecondsRange;
typedef struct { double start, shift; void *item; } RippleEntry;

static int compareRippleEntries(const void *left, const void *right) {
    double a = ((const RippleEntry *)left)->start;
    double b = ((const RippleEntry *)right)->start;
    return (a > b) - (a < b);
}

static void settleRippled(id operation) {
    NSSet *raw = refreshObject(operation, @selector(rawRippledItems));
    if (!raw.count) return;
    id module = SpliceKit_getActiveTimelineModule();
    if (![module isKindOfClass:sTimelineModuleClass] ||
        refreshObject(operation, @selector(rootItem)) != refreshObject(module, @selector(rootItem))) return;

    NSMutableSet *modified = refreshObject(operation, @selector(modifiedItems));
    NSMutableSet *candidates = [raw mutableCopy];
    [candidates intersectSet:modified];
    NSDictionary *changes = refreshObject(operation, @selector(sequenceChangeDictionary));
    for (NSString *key in changes) {
        id items = changes[key];
        if (![key isEqualToString:@"FFRippledObjects"] && [items isKindOfClass:NSSet.class]) {
            [candidates minusSet:items];
        }
    }
    if (!candidates.count) return;

    NSMutableSet *rippled = refreshObject(operation, @selector(rippledItems));
    id view = refreshObject(module, @selector(timelineView));
    id database = refreshObject(view, @selector(layoutDatabase));
    RippleEntry *entries = malloc(candidates.count * sizeof(*entries));
    if (!entries) return;
    @try {
        NSUInteger count = 0;
        for (id item in candidates) {
            id info = ((id (*)(id, SEL, id))objc_msgSend)(database, @selector(layoutInfoForItem:), item);
            if (!info) continue;
            TimelineSecondsRange old = ((TimelineSecondsRange (*)(id, SEL))objc_msgSend)(
                info, @selector(timeRangeInSeconds));
            CMTimeRange time = ((CMTimeRange (*)(id, SEL, id, id))STRET_MSG)(
                module, @selector(timelineView:timeRangeForItem:), view, item);
            if (fabs(CMTimeGetSeconds(time.duration) - old.duration) > kRippleTolerance) continue;
            double start = CMTimeGetSeconds(time.start);
            entries[count++] = (RippleEntry){start, start - old.start, (__bridge void *)item};
        }
        qsort(entries, count, sizeof(*entries), compareRippleEntries);
        // Rebuild where the shift changes; within a run, the layer can simply move.
        for (NSUInteger i = 1; i < count; i++) {
            RippleEntry entry = entries[i];
            if (fabs(entry.shift - entries[i - 1].shift) > kRippleTolerance) continue;
            id item = (__bridge id)entry.item;
            [modified removeObject:item];
            if (fabs(entry.shift) < kRippleTolerance && ![sDirtyItems containsObject:item]) continue;
            [rippled addObject:item];
            if (sReloadingLanes) {
                if (!sDirtyItems) sDirtyItems = [NSMutableSet set];
                [sDirtyItems addObject:item];
            }
        }
    } @finally {
        free(entries);
    }
}

static void remapNestedObjects(id self, SEL cmd) {
    ((void (*)(id, SEL))sOriginalRemap)(self, cmd);
    if (NSThread.isMainThread && sEnabled && sRippleInstalled) settleRippled(self);
}

static void reloadLanes(id self, SEL cmd, NSDictionary *changes) {
    if (!NSThread.isMainThread || !sEnabled || !sRippleInstalled) {
        ((void (*)(id, SEL, id))sOriginalReloadLanes)(self, cmd, changes);
        return;
    }
    BOOL wasReloading = sReloadingLanes;
    sReloadingLanes = YES;
    @try {
        ((void (*)(id, SEL, id))sOriginalReloadLanes)(self, cmd, changes);
    } @finally {
        sReloadingLanes = wasReloading;
    }
}

static void clearDirtyAfterPost(void) {
    if (!sPostDepth && !sFlushingChanges && !sPendingChanges.count) [sDirtyItems removeAllObjects];
}

static void postSequenceChange(id self, SEL cmd, NSDictionary *changes) {
    if (!NSThread.isMainThread || !sEnabled || !sRippleInstalled) {
        ((void (*)(id, SEL, id))sOriginalPostChange)(self, cmd, changes);
        return;
    }
    sPostDepth++;
    @try {
        ((void (*)(id, SEL, id))sOriginalPostChange)(self, cmd, changes);
    } @finally {
        sPostDepth--;
        clearDirtyAfterPost();
    }
}

#pragma mark - Edit bursts
static NSUInteger sBurstDepth;
static NSHashTable *sPendingPlayheads;
static NSString *const kAddedObjects = @"FFActionNewObjects";
static NSString *const kRemovedObjects = @"FFActionRemovedObjects";
static NSString *const kModifiedObjects = @"FFActionModifiedObjects";

static NSMutableSet *pendingSet(NSMutableDictionary *pending, NSString *key) {
    id set = pending[key];
    if (![set isKindOfClass:NSMutableSet.class]) pending[key] = set = [NSMutableSet set];
    return set;
}

static void mergeChanges(NSMutableDictionary *pending, NSDictionary *changes) {
    for (NSString *key in changes) {
        id value = changes[key];
        if (![value isKindOfClass:NSSet.class]) {
            pending[key] = value;
        } else if (![key isEqualToString:kAddedObjects] && ![key isEqualToString:kRemovedObjects]) {
            [pendingSet(pending, key) unionSet:value];
        }
    }
    // Removal followed by re-insertion is a modification, not a second addition.
    for (id item in changes[kAddedObjects]) {
        NSMutableSet *removed = pending[kRemovedObjects];
        if ([removed containsObject:item]) {
            [removed removeObject:item];
            [pendingSet(pending, kModifiedObjects) addObject:item];
        } else {
            [pendingSet(pending, kAddedObjects) addObject:item];
        }
    }
    NSSet *removed = changes[kRemovedObjects];
    if (removed.count) {
        for (id value in pending.objectEnumerator) {
            if ([value isKindOfClass:NSMutableSet.class]) [value minusSet:removed];
        }
        [pendingSet(pending, kRemovedObjects) unionSet:removed];
    }
}

static void setBridgeChanges(id bridge, NSDictionary *changes) {
    ((void (*)(id, SEL, id))objc_msgSend)(bridge, @selector(setSequenceChangeDictionary:), changes);
}

static void publishBridgeChanges(id bridge, NSMutableDictionary *changes) {
    for (NSString *key in changes.allKeys) {
        id value = changes[key];
        if ([value isKindOfClass:NSSet.class] && ![value count]) [changes removeObjectForKey:key];
    }
    @try {
        setBridgeChanges(bridge, changes);
        ((void (*)(id, SEL, id))objc_msgSend)(bridge, @selector(postSequenceChanged:), changes);
    } @finally {
        setBridgeChanges(bridge, nil);
    }
}

static void flushTimelineNotifications(void) {
    NSMapTable *changes = sPendingChanges;
    NSHashTable *playheads = sPendingPlayheads;
    if (!changes && !playheads) return;
    sPendingChanges = nil;
    sPendingPlayheads = nil;

    NSException *failure = nil;
    BOOL wasFlushing = sFlushingChanges;
    sFlushingChanges = YES;
    @try {
        for (id bridge in changes) {
            @try {
                publishBridgeChanges(bridge, [changes objectForKey:bridge]);
            } @catch (NSException *exception) {
                SpliceKit_log(@"[FastTimelineRefresh] Sequence refresh failed: %@", exception.reason);
                if (!failure) failure = exception;
            }
        }
    } @finally {
        sFlushingChanges = wasFlushing;
        if (changes.count) clearDirtyAfterPost();
    }
    for (id view in playheads) {
        @try {
            ((void (*)(id, SEL))sOriginalPlayhead)(view, @selector(_sendPlayheadSelectionChanged));
        } @catch (NSException *exception) {
            SpliceKit_log(@"[FastTimelineRefresh] Playhead refresh failed: %@", exception.reason);
            if (!failure) failure = exception;
        }
    }
    if (failure) @throw failure;
}

static void observeSequenceChange(id self, SEL cmd, id keyPath, id object, id change, void *context) {
    void (*original)(id, SEL, id, id, id, void *) = (void (*)(id, SEL, id, id, id, void *))sOriginalObserve;
    if (!NSThread.isMainThread || !sEnabled || !sBurstDepth || sFlushingChanges || context != (void *)1) {
        original(self, cmd, keyPath, object, change, context);
        return;
    }
    // Every edit turns this on, which publishes its changes, and then off, which publishes nothing.
    id sequence = refreshObject(self, @selector(sequence));
    if (!((BOOL (*)(id, SEL))objc_msgSend)(sequence, @selector(updateChangeListsOutsideOfWritelock))) {
        original(self, cmd, keyPath, object, change, context);
        return;
    }
    NSDictionary *changes = refreshObject(self, @selector(sequenceChangeDictionary));
    if (changes.count) {
        if (!sPendingChanges) {
            sPendingChanges = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality
                                                   valueOptions:NSPointerFunctionsStrongMemory];
        }
        NSMutableDictionary *pending = [sPendingChanges objectForKey:self];
        if (!pending) {
            pending = [NSMutableDictionary dictionary];
            [sPendingChanges setObject:pending forKey:self];
        }
        mergeChanges(pending, changes);
    }
    setBridgeChanges(self, nil);
}

static void playheadSelectionChanged(id self, SEL cmd) {
    if (!NSThread.isMainThread || !sEnabled || !sBurstDepth || sFlushingChanges) {
        ((void (*)(id, SEL))sOriginalPlayhead)(self, cmd);
        return;
    }
    if (!sPendingPlayheads) {
        sPendingPlayheads = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |
                                                               NSPointerFunctionsObjectPointerPersonality];
    }
    [sPendingPlayheads addObject:self];
}

void SpliceKit_beginTimelineBurst(void) {
    if (NSThread.isMainThread && sBurstInstalled && (sEnabled || sBurstDepth)) sBurstDepth++;
}

void SpliceKit_endTimelineBurst(void) {
    if (NSThread.isMainThread && sBurstDepth && --sBurstDepth == 0) flushTimelineNotifications();
}

static void runUndoAction(id self, SEL cmd, IMP original) {
    if (!NSThread.isMainThread || !sEnabled || !sBurstInstalled) {
        ((void (*)(id, SEL))original)(self, cmd);
        return;
    }
    SpliceKit_beginTimelineBurst();
    @try {
        ((void (*)(id, SEL))original)(self, cmd);
    } @finally {
        SpliceKit_endTimelineBurst();
    }
}

static void undo(id self, SEL cmd) { runUndoAction(self, cmd, sOriginalUndo); }
static void redo(id self, SEL cmd) { runUndoAction(self, cmd, sOriginalRedo); }

#pragma mark - Lane conflict batches
static id sLaneContainer, sLaneSequence, sLaneExcluded, sLaneSelected, sLaneChanged;
static long long sLaneFlags;
typedef BOOL (*ResolveLaneConflicts)(id, SEL, id, id, id, id, long long, NSError **);

static id unionLaneItems(id aggregate, id incoming) {
    if (!aggregate && incoming) {
        return [incoming isKindOfClass:NSSet.class] ? [incoming mutableCopy] :
                                                     [NSMutableOrderedSet orderedSetWithArray:incoming];
    }
    for (id item in incoming) [aggregate addObject:item];
    return aggregate;
}

static id laneCollection(id aggregate) {
    return [aggregate isKindOfClass:NSOrderedSet.class] ? [aggregate array] : aggregate;
}

static BOOL resolveLaneConflicts(id self, SEL cmd, id container, id excluded, id selected,
                                 id changed, long long flags, NSError **error) {
    if (!NSThread.isMainThread || !sEnabled || !sLaneContainer || sLaneContainer != container) {
        return ((ResolveLaneConflicts)sOriginalResolve)(self, cmd, container, excluded, selected, changed, flags, error);
    }
    sLaneSequence = self;
    sLaneExcluded = unionLaneItems(sLaneExcluded, excluded);
    sLaneSelected = unionLaneItems(sLaneSelected, selected);
    sLaneChanged = unionLaneItems(sLaneChanged, changed);
    sLaneFlags |= flags;
    return YES;
}

void SpliceKit_beginLaneConflictBatch(id container) {
    if (NSThread.isMainThread && sEnabled && sLaneBatchInstalled) sLaneContainer = container;
}

BOOL SpliceKit_endLaneConflictBatch(NSError **error) {
    if (!NSThread.isMainThread) return YES;
    id container = sLaneContainer, sequence = sLaneSequence;
    sLaneContainer = sLaneSequence = nil;
    if (!sequence) return YES;
    id excluded = sLaneExcluded, selected = sLaneSelected, changed = sLaneChanged;
    long long flags = sLaneFlags;
    sLaneExcluded = sLaneSelected = sLaneChanged = nil;
    sLaneFlags = 0;
    return ((ResolveLaneConflicts)sOriginalResolve)(sequence,
        @selector(operationResolveLaneConflictsInContainer:excludedItems:selectedItems:changedItems:verticalOrderFlags:error:),
        container, laneCollection(excluded), laneCollection(selected), laneCollection(changed), flags, error);
}

#pragma mark - Installation and preference
typedef struct {
    const char *className, *name, *encoding;
    IMP replacement;
    _Atomic(IMP) *original;
} RefreshMethod;

static BOOL installGroup(NSString *group, const RefreshMethod *methods, size_t count) {
    // Check the entire group before changing any method, including methods we only call.
    for (size_t i = 0; i < count; i++) {
        const RefreshMethod *entry = &methods[i];
        Class cls = objc_getClass(entry->className);
        Method method = cls ? class_getInstanceMethod(cls, sel_registerName(entry->name)) : NULL;
        const char *encoding = method ? method_getTypeEncoding(method) : NULL;
        Dl_info image;
        // BOOL is a signed char ("c") on Intel.
        if (!encoding || (encoding[0] == 'c' ? 'B' : encoding[0]) != entry->encoding[0] ||
            strcmp(encoding + 1, entry->encoding + 1) ||
            (entry->replacement && !dladdr((void *)method_getImplementation(method), &image))) {
            SpliceKit_log(@"[FastTimelineRefresh] Skipping %@: -[%s %s] expected %s, found %s",
                          group, entry->className, entry->name, entry->encoding, encoding ?: "missing");
            return NO;
        }
    }
    for (size_t i = 0; i < count; i++) {
        const RefreshMethod *entry = &methods[i];
        if (!entry->replacement) continue;
        Class cls = objc_getClass(entry->className);
        SEL sel = sel_registerName(entry->name);
        *entry->original = method_getImplementation(class_getInstanceMethod(cls, sel));
        IMP original = SpliceKit_swizzleMethod(cls, sel, entry->replacement);
        if (!original) {
            SpliceKit_log(@"[FastTimelineRefresh] Skipping %@: could not hook -[%s %s]",
                          group, entry->className, entry->name);
            return NO; // Hooks already installed for this group will pass through.
        }
        *entry->original = original;
    }
    return YES;
}

static BOOL readRefreshPreference(void) {
    NSNumber *value = [[NSUserDefaults standardUserDefaults] objectForKey:kFastTimelineRefresh];
    return value ? value.boolValue : YES;
}

void SpliceKit_installTimelineRefresh(void) {
    SpliceKit_executeOnMainThread(^{
        if (sInstallAttempted) return;
        sInstallAttempted = YES;
        sEnabled = readRefreshPreference();
        const RefreshMethod selection[] = {
            {"TLKTimelineView", "_synchronizeLayerSelectionMasks", "v16@0:8", (IMP)synchronizeSelection, &sOriginalSynchronizeSelection},
            {"TLKReloadMagneticSelectionSuboperation", "cachedSelectedItems", "@16@0:8", (IMP)cachedSelection, &sOriginalCachedSelection},
        };
        const RefreshMethod ripple[] = {
            {"FFTranslateSequenceItemChangesToStoryOperation", "_remapMediaComponentsAndOtherNestedObjects", "v16@0:8", (IMP)remapNestedObjects, &sOriginalRemap},
            {"FFTranslateSequenceItemChangesToStoryOperation", "rawRippledItems", "@16@0:8", NULL, NULL},
            {"FFTranslateSequenceItemChangesToStoryOperation", "modifiedItems", "@16@0:8", NULL, NULL},
            {"FFTranslateSequenceItemChangesToStoryOperation", "rippledItems", "@16@0:8", NULL, NULL},
            {"FFTranslateSequenceItemChangesToStoryOperation", "sequenceChangeDictionary", "@16@0:8", NULL, NULL},
            {"FFTranslateSequenceItemChangesToStoryOperation", "rootItem", "@16@0:8", NULL, NULL},
            {"FFAnchoredTimelineModule", "rootItem", "@16@0:8", NULL, NULL},
            {"FFAnchoredTimelineModule", "timelineView", "@16@0:8", NULL, NULL},
            {"FFAnchoredTimelineModule", "timelineView:timeRangeForItem:", "{?={?=qiIq}{?=qiIq}}32@0:8@16@24", NULL, NULL},
            {"TLKTimelineView", "layoutDatabase", "@16@0:8", NULL, NULL},
            {"TLKLayoutDatabase", "layoutInfoForItem:", "@24@0:8@16", NULL, NULL},
            {"TLKItemLayoutInfo", "timeRangeInSeconds", "{_TLKRange=dd}16@0:8", NULL, NULL},
            {"FFStoryTimelinePresentation", "reloadLaneManagerWithChangeDictionary:", "v24@0:8@16", (IMP)reloadLanes, &sOriginalReloadLanes},
            {"FFStorySequenceBridge", "postSequenceChanged:", "v24@0:8@16", (IMP)postSequenceChange, &sOriginalPostChange},
        };
        const RefreshMethod burst[] = {
            {"FFStorySequenceBridge", "observeValueForKeyPath:ofObject:change:context:", "v48@0:8@16@24@32^v40", (IMP)observeSequenceChange, &sOriginalObserve},
            {"FFStorySequenceBridge", "sequence", "@16@0:8", NULL, NULL},
            {"FFStorySequenceBridge", "sequenceChangeDictionary", "@16@0:8", NULL, NULL},
            {"FFStorySequenceBridge", "setSequenceChangeDictionary:", "v24@0:8@16", NULL, NULL},
            {"FFStorySequenceBridge", "postSequenceChanged:", "v24@0:8@16", NULL, NULL},
            {"FFAnchoredSequence", "updateChangeListsOutsideOfWritelock", "B16@0:8", NULL, NULL},
            {"TLKTimelineView", "_sendPlayheadSelectionChanged", "v16@0:8", (IMP)playheadSelectionChanged, &sOriginalPlayhead},
            {"FFUndoManager", "undo", "v16@0:8", (IMP)undo, &sOriginalUndo},
            {"FFUndoManager", "redo", "v16@0:8", (IMP)redo, &sOriginalRedo},
        };
        const RefreshMethod lane = {"FFAnchoredSequence",
            "operationResolveLaneConflictsInContainer:excludedItems:selectedItems:changedItems:verticalOrderFlags:error:",
            "B64@0:8@16@24@32@40q48^@56", (IMP)resolveLaneConflicts, &sOriginalResolve};
        sTimelineModuleClass = objc_getClass("FFAnchoredTimelineModule");
        sSelectionInstalled = installGroup(@"selection cache", selection, sizeof(selection) / sizeof(*selection));
        sRippleInstalled = installGroup(@"ripple filter", ripple, sizeof(ripple) / sizeof(*ripple));
        sBurstInstalled = installGroup(@"timeline bursts", burst, sizeof(burst) / sizeof(*burst));
        sLaneBatchInstalled = installGroup(@"lane conflict batches", &lane, 1);
    });
}

void SpliceKit_setFastTimelineRefreshEnabled(BOOL enabled) {
    SpliceKit_executeOnMainThread(^{
        [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kFastTimelineRefresh];
        sEnabled = enabled;
        if (!enabled) {
            @try {
                flushTimelineNotifications();
            } @finally {
                clearDirtyAfterPost();
            }
        }
    });
}

BOOL SpliceKit_isFastTimelineRefreshEnabled(void) {
    return NSThread.isMainThread && sInstallAttempted ? sEnabled : readRefreshPreference();
}
