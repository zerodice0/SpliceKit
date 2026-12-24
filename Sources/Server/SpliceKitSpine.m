//
//  SpliceKitSpine.m
//  spine.* handlers: reads and reorders the primary storyline.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Spine Manipulation (spine.*)
//
// Direct manipulation of the timeline spine's containedItems array.
// This allows Lua scripts to reorder, insert, and remove clips at
// the data model level — no cut/paste, no FCPXML roundtrip.
//
// The spine is: sequence -> primaryObject (FFAnchoredCollection) -> containedItems.
// containedItems is an NSMutableArray of clips, transitions, and gaps.
//
// All mutations wrap in FCP's editing transaction system:
//   sequence.actionBeginEditing -> mutate -> sequence.actionEndEditing
// This ensures undo support and proper notification propagation.
//

// Helper: get the sequence and spine (primaryObject) for the active timeline.
// Returns NO and sets *outError if not available.
static BOOL SpliceKit_getSequenceAndSpine(id *outSequence, id *outSpine, NSDictionary **outError) {
    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) {
        *outError = @{@"error": @"No active timeline module. Is a project open?"};
        return NO;
    }
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    if (!sequence) {
        *outError = @{@"error": @"No sequence in timeline. Open a project first."};
        return NO;
    }
    id spine = nil;
    if ([sequence respondsToSelector:@selector(primaryObject)]) {
        spine = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
    }
    if (!spine || ![spine respondsToSelector:@selector(containedItems)]) {
        *outError = @{@"error": @"No primaryObject (spine) found on sequence."};
        return NO;
    }
    *outSequence = sequence;
    *outSpine = spine;
    return YES;
}

// spine.getItems — returns all items in the spine with handles, classes, durations.
// This is similar to timeline.getDetailedState but focused on the spine items
// and always returns handles suitable for reordering operations.
NSDictionary *SpliceKit_handleSpineGetItems(NSDictionary *params) {
    SpliceKit_QueryPage page;
    NSString *error = SpliceKit_parseQueryPage(params,
        QueryIndex | QueryClass | QueryName | QueryDuration | QueryHandle | QueryStartTime, YES, NSUIntegerMax, &page);
    if (error) return @{@"error": error};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id sequence = nil, spine = nil;
            NSDictionary *err = nil;
            if (!SpliceKit_getSequenceAndSpine(&sequence, &spine, &err)) {
                result = err;
                return;
            }
            id items = ((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems));
            if (![items isKindOfClass:[NSArray class]]) {
                result = @{@"error": @"containedItems is not an array"};
                return;
            }
            NSArray *arr = (NSArray *)items;
            NSUInteger first = page.filterTime ? 0 : MIN(page.offset, arr.count);
            NSUInteger skip = page.filterTime ? page.offset : 0;
            NSMutableArray *itemList = page.filterTime ? [NSMutableArray array]
                : [NSMutableArray arrayWithCapacity:MIN(arr.count - first, page.limit)];
            SEL erSel = @selector(effectiveRangeOfObject:);
            BOOL canGetRange = (page.filterTime || (page.fields & QueryStartTime)) && [spine respondsToSelector:erSel];
            for (NSUInteger i = first; i < arr.count && itemList.count < page.limit; i++) {
                @autoreleasepool {
                    id item = arr[i];
                    SpliceKit_CMTimeRange range;
                    BOOL hasRange = canGetRange && SpliceKit_queryItemRange(spine, erSel, item, &range);
                    if (page.filterTime) {
                        if (!hasRange || !SpliceKit_queryRangeOverlaps(range, page)) continue;
                        if (skip > 0) { skip--; continue; }
                    }
                    NSMutableDictionary *info = [NSMutableDictionary dictionary];
                    if (page.fields & QueryIndex) info[@"index"] = @(i);
                    if (page.fields & QueryClass) info[@"class"] = NSStringFromClass([item class]);
                    if (page.fields & QueryHandle) info[@"handle"] = SpliceKit_storeHandle(item);
                    SpliceKit_queryMediaFields(info, item, page);
                    if (hasRange && (page.fields & QueryStartTime)) {
                        info[@"startTime"] = SpliceKit_queryTime(range.start, page.compact);
                    }
                    [itemList addObject:info];
                }
            }
            NSString *spineHandle = SpliceKit_storeHandle(spine);
            NSString *seqHandle = SpliceKit_storeHandle(sequence);
            result = @{
                @"items": itemList,
                @"count": @(arr.count),
                @"spineHandle": spineHandle,
                @"sequenceHandle": seqHandle
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

id SpliceKit_getUndoManager(void) {
    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));

    SEL libSel = NSSelectorFromString(@"_targetLibrary");
    id library = nil;
    if ([delegate respondsToSelector:libSel]) {
        library = ((id (*)(id, SEL))objc_msgSend)(delegate, libSel);
    }
    if (!library) {
        id libs = SpliceKit_activeLibraries();
        if ([libs respondsToSelector:@selector(firstObject)]) {
            library = ((id (*)(id, SEL))objc_msgSend)(libs, @selector(firstObject));
        }
    }
    if (!library) return nil;
    id doc = ((id (*)(id, SEL))objc_msgSend)(library, @selector(libraryDocument));
    if (!doc) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(doc, @selector(undoManager));
}

// Helper: apply a specific item order to the spine. Used by both reorder and undo.
static void SpliceKit_applySpineOrder(id spine, NSArray *newItems) {
    SEL removeSel = NSSelectorFromString(@"removeObjectFromContainedItemsAtIndex:");
    SEL addSel = NSSelectorFromString(@"addObjectToContainedItems:");
    SEL deferSel = NSSelectorFromString(@"_setDeferUpdates:");

    // Defer updates during bulk mutation
    if ([spine respondsToSelector:deferSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(spine, deferSel, YES);
    }

    // Remove all items (reverse order)
    id currentItems = ((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems));
    NSInteger count = [(NSArray *)currentItems count];
    for (NSInteger i = count - 1; i >= 0; i--) {
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(spine, removeSel, (NSUInteger)i);
    }

    // Re-add in the target order
    for (id item in newItems) {
        ((void (*)(id, SEL, id))objc_msgSend)(spine, addSel, item);
    }

    // Un-defer and process
    if ([spine respondsToSelector:deferSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(spine, deferSel, NO);
    }
    SEL processSel = NSSelectorFromString(@"_processDeferredUpdates");
    if ([spine respondsToSelector:processSel]) {
        ((void (*)(id, SEL))objc_msgSend)(spine, processSel);
    }

    // Clear cached values on every item (invalidates sibling offset cache)
    SEL clearSel = NSSelectorFromString(@"clearCachedValues");
    id newContained = ((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems));
    if ([newContained isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)newContained) {
            if ([item respondsToSelector:clearSel]) {
                ((void (*)(id, SEL))objc_msgSend)(item, clearSel);
            }
        }
    }
    // Clear spine's own caches
    if ([spine respondsToSelector:clearSel]) {
        ((void (*)(id, SEL))objc_msgSend)(spine, clearSel);
    }
    // Invalidate lane sorting
    SEL updateLanesSel = NSSelectorFromString(@"_updateCollectionLanes");
    if ([spine respondsToSelector:updateLanesSel]) {
        ((void (*)(id, SEL))objc_msgSend)(spine, updateLanesSel);
    }
    // Notify that contained items changed
    SEL informSel = NSSelectorFromString(@"informContainedItemsAddedRemovedOrPlayEnableChanged:");
    if ([spine respondsToSelector:informSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(spine, informSel, YES);
    }
}

// Helper: refresh timeline after spine mutation.
static void SpliceKit_refreshTimeline(id sequence) {
    SEL forceUpdateSel = NSSelectorFromString(@"forceUpdate");
    if ([sequence respondsToSelector:forceUpdateSel]) {
        ((void (*)(id, SEL))objc_msgSend)(sequence, forceUpdateSel);
    }
    id timeline = SpliceKit_getActiveTimelineModule();
    if (timeline) {
        SEL reloadSel = NSSelectorFromString(@"reloadTimelineView:");
        if ([timeline respondsToSelector:reloadSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, reloadSel, nil);
        }
    }
}

NSDictionary *SpliceKit_handleSpineReorder(NSDictionary *params) {
    NSArray *order = params[@"order"];  // array of integers (0-based indices into clip list)
    if (!order || ![order isKindOfClass:[NSArray class]] || order.count < 2) {
        return @{@"error": @"'order' must be an array of at least 2 indices"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id sequence = nil, spine = nil;
            NSDictionary *err = nil;
            if (!SpliceKit_getSequenceAndSpine(&sequence, &spine, &err)) {
                result = err;
                return;
            }

            id containedItems = ((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems));
            if (![containedItems isKindOfClass:[NSArray class]]) {
                result = @{@"error": @"containedItems is not an array"};
                return;
            }

            // Snapshot the original order for undo
            NSArray *originalItems = [(NSArray *)containedItems copy];

            // Separate clips from transitions
            NSMutableArray *clips = [NSMutableArray array];
            NSMutableArray *transitions = [NSMutableArray array];
            for (id item in originalItems) {
                NSString *cls = NSStringFromClass([item class]);
                if ([cls containsString:@"Transition"]) {
                    [transitions addObject:item];
                } else {
                    [clips addObject:item];
                }
            }

            // Validate order indices
            if ((NSInteger)order.count != (NSInteger)clips.count) {
                result = @{@"error": [NSString stringWithFormat:
                    @"order has %lu elements but there are %lu clips",
                    (unsigned long)order.count, (unsigned long)clips.count]};
                return;
            }

            // Build the new clip order
            NSMutableArray *newClips = [NSMutableArray arrayWithCapacity:clips.count];
            NSMutableSet *usedIndices = [NSMutableSet set];
            for (NSNumber *idx in order) {
                NSInteger i = [idx integerValue];
                if (i < 0 || i >= (NSInteger)clips.count) {
                    result = @{@"error": [NSString stringWithFormat:
                        @"Index %ld out of range (0-%ld)", (long)i, (long)clips.count - 1]};
                    return;
                }
                if ([usedIndices containsObject:@(i)]) {
                    result = @{@"error": [NSString stringWithFormat:
                        @"Duplicate index %ld in order array", (long)i]};
                    return;
                }
                [usedIndices addObject:@(i)];
                [newClips addObject:clips[i]];
            }

            // Register undo with the library document's undo manager
            NSUndoManager *um = (NSUndoManager *)SpliceKit_getUndoManager();
            if (um) {
                [um beginUndoGrouping];
                [um setActionName:@"Shuffle Clips"];

                // Capture spine, sequence, and both orders for undo/redo
                id capturedSpine = spine;
                id capturedSequence = sequence;
                NSArray *capturedOriginal = originalItems;
                NSArray *capturedNew = [newClips copy];
                [um registerUndoWithTarget:(id)spine handler:^(id target) {
                    // UNDO: restore original order
                    SpliceKit_applySpineOrder(capturedSpine, capturedOriginal);
                    SpliceKit_refreshTimeline(capturedSequence);
                    // Register REDO: re-apply shuffled order
                    [um registerUndoWithTarget:(id)capturedSpine handler:^(id target2) {
                        SpliceKit_applySpineOrder(capturedSpine, capturedNew);
                        SpliceKit_refreshTimeline(capturedSequence);
                    }];
                }];
            }

            // Apply the new order
            SpliceKit_applySpineOrder(spine, newClips);
            SpliceKit_refreshTimeline(sequence);

            // Close the undo group
            if (um) {
                [um endUndoGrouping];
            }

            result = @{
                @"status": @"ok",
                @"clipsReordered": @(newClips.count),
                @"transitionsRemoved": @(transitions.count)
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// spine.removeItemAtIndex — remove a single item from the containedItems array.
// Wraps in an editing transaction for undo support.
NSDictionary *SpliceKit_handleSpineRemoveItem(NSDictionary *params) {
    NSNumber *indexNum = params[@"index"];
    if (!indexNum) {
        return @{@"error": @"'index' is required"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id sequence = nil, spine = nil;
            NSDictionary *err = nil;
            if (!SpliceKit_getSequenceAndSpine(&sequence, &spine, &err)) {
                result = err;
                return;
            }
            id items = ((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems));
            NSInteger count = [(NSArray *)items count];
            NSInteger idx = [indexNum integerValue];
            if (idx < 0 || idx >= count) {
                result = @{@"error": [NSString stringWithFormat:
                    @"Index %ld out of range (0-%ld)", (long)idx, (long)count - 1]};
                return;
            }
            SEL removeSel = NSSelectorFromString(@"removeObjectFromContainedItemsAtIndex:");
            if ([spine respondsToSelector:removeSel]) {
                ((void (*)(id, SEL, NSUInteger))objc_msgSend)(spine, removeSel, (NSUInteger)idx);
            }
            SEL informSel = NSSelectorFromString(@"informContainedItemsAddedRemovedOrPlayEnableChanged:");
            if ([spine respondsToSelector:informSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(spine, informSel, YES);
            }
            result = @{@"status": @"ok", @"removedIndex": @(idx), @"newCount": @(count - 1)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// spine.insertItem — insert a handle-referenced item at a specific index.
NSDictionary *SpliceKit_handleSpineInsertItem(NSDictionary *params) {
    NSString *handle = params[@"handle"];
    NSNumber *indexNum = params[@"index"];
    if (!handle || !indexNum) {
        return @{@"error": @"'handle' and 'index' are required"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id sequence = nil, spine = nil;
            NSDictionary *err = nil;
            if (!SpliceKit_getSequenceAndSpine(&sequence, &spine, &err)) {
                result = err;
                return;
            }
            id item = SpliceKit_resolveHandle(handle);
            if (!item) {
                result = @{@"error": [NSString stringWithFormat:@"Handle '%@' not found", handle]};
                return;
            }
            NSInteger idx = [indexNum integerValue];
            SEL insertSel = NSSelectorFromString(@"insertObject:inContainedItemsAtIndex:");
            if ([spine respondsToSelector:insertSel]) {
                ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(spine, insertSel, item, (NSUInteger)idx);
            }
            SEL informSel = NSSelectorFromString(@"informContainedItemsAddedRemovedOrPlayEnableChanged:");
            if ([spine respondsToSelector:informSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(spine, informSel, YES);
            }
            result = @{@"status": @"ok", @"insertedAt": @(idx)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// timeline.beginEdit — begin an editing transaction on the sequence.
// All spine mutations between beginEdit and endEdit are grouped as one undo step.
NSDictionary *SpliceKit_handleTimelineBeginEdit(NSDictionary *params) {
    NSString *name = params[@"name"] ?: @"Edit";
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module."};
                return;
            }
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline."};
                return;
            }
            // Begin editing on the sequence
            SEL beginSel = NSSelectorFromString(@"actionBeginEditing");
            if ([sequence respondsToSelector:beginSel]) {
                ((void (*)(id, SEL))objc_msgSend)(sequence, beginSel);
            }
            result = @{@"status": @"ok", @"name": name};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// timeline.endEdit — end the editing transaction, commit changes, and reload.
// This triggers undo registration, timing recalculation, and UI refresh.
NSDictionary *SpliceKit_handleTimelineEndEdit(NSDictionary *params) {
    BOOL save = params[@"save"] ? [params[@"save"] boolValue] : YES;
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module."};
                return;
            }
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline."};
                return;
            }

            // Force update to recalculate timing
            SEL forceUpdateSel = NSSelectorFromString(@"forceUpdate");
            if ([sequence respondsToSelector:forceUpdateSel]) {
                ((void (*)(id, SEL))objc_msgSend)(sequence, forceUpdateSel);
            }

            // End editing transaction
            SEL endSel = NSSelectorFromString(@"actionEndEditing:error:");
            if ([sequence respondsToSelector:endSel]) {
                ((BOOL (*)(id, SEL, BOOL, id *))objc_msgSend)(sequence, endSel, save, nil);
            }

            // Reload the timeline view
            SEL reloadSel = NSSelectorFromString(@"reloadTimelineView:");
            if ([timeline respondsToSelector:reloadSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(timeline, reloadSel, nil);
            }

            result = @{@"status": @"ok", @"saved": @(save)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}
