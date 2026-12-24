//
//  SpliceKitSpine.m
//  spine.* handlers: reads and reorders the primary storyline.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitTimelineEdit.h"

#pragma mark - Spine Manipulation (spine.*)
//
// Direct manipulation of the timeline spine's containedItems array.
// This allows Lua scripts to reorder, insert, and remove clips at
// the data model level — no cut/paste, no FCPXML roundtrip.
//
// The spine is: sequence -> primaryObject (FFAnchoredCollection) -> containedItems.
// containedItems is an array of clips, transitions, and gaps.
//
// Every mutation runs in SpliceKit_performTimelineEdit. Background rendering reads
// containedItems at any time, so changing it without the library lock crashes Final Cut Pro.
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

// Runs `edit` on the primary storyline as one undo step, then redraws the timeline.
// `edit` returns nil to commit; an error rolls everything back. Returns the error response, or nil.
static NSDictionary *SpliceKit_editSpine(NSString *name, NSString *(^edit)(id spine, NSArray *items)) {
    NSString *error = SpliceKit_performTimelineEdit(name, ^NSString *(__unused id timeline, id sequence, __unused id root) {
        id spine = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        if (![spine respondsToSelector:@selector(containedItems)] ||
            ![spine respondsToSelector:@selector(removeObjectFromContainedItems:)] ||
            ![spine respondsToSelector:@selector(insertObject:inContainedItemsAtIndex:)]) {
            return @"This version of Final Cut Pro does not support storyline edits";
        }
        return edit(spine, [((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems)) copy]);
    });
    if (error) return @{@"error": error};
    SpliceKit_executeOnMainThread(^{
        id timeline = SpliceKit_getActiveTimelineModule();
        if ([timeline respondsToSelector:@selector(reloadTimelineView:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, @selector(reloadTimelineView:), nil);
        }
    });
    return nil;
}

static BOOL SpliceKit_removeSpineItem(id spine, id item) {
    return ((BOOL (*)(id, SEL, id))objc_msgSend)(spine, @selector(removeObjectFromContainedItems:), item);
}

static void SpliceKit_insertSpineItem(id spine, id item, NSUInteger index) {
    ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(
        spine, @selector(insertObject:inContainedItemsAtIndex:), item, index);
}

NSDictionary *SpliceKit_handleSpineReorder(NSDictionary *params) {
    NSArray *order = params[@"order"];  // array of integers (0-based indices into clip list)
    if (![order isKindOfClass:[NSArray class]] || order.count < 2) {
        return @{@"error": @"'order' must be an array of at least 2 indices"};
    }

    __block NSDictionary *success = nil;
    NSDictionary *failure = SpliceKit_editSpine(@"Shuffle Clips", ^NSString *(id spine, NSArray *items) {
        Class transitionClass = objc_getClass("FFAnchoredTransition");
        NSMutableArray *clips = [NSMutableArray arrayWithCapacity:items.count];
        for (id item in items) {
            if (![item isKindOfClass:transitionClass]) [clips addObject:item];
        }
        if (order.count != clips.count) {
            return [NSString stringWithFormat:@"order has %lu elements but there are %lu clips",
                (unsigned long)order.count, (unsigned long)clips.count];
        }

        NSMutableArray *newClips = [NSMutableArray arrayWithCapacity:clips.count];
        NSMutableIndexSet *used = [NSMutableIndexSet indexSet];
        for (id value in order) {
            NSNumber *number = SpliceKit_jsonNumber(value);
            NSInteger index = number.integerValue;
            if (!number) return @"'order' must contain only numbers";
            if (index < 0 || index >= (NSInteger)clips.count) {
                return [NSString stringWithFormat:@"Index %ld out of range (0-%ld)",
                    (long)index, (long)clips.count - 1];
            }
            if ([used containsIndex:index]) {
                return [NSString stringWithFormat:@"Duplicate index %ld in order array", (long)index];
            }
            [used addIndex:index];
            [newClips addObject:clips[index]];
        }

        // Transitions belong to the edit points that the new order removes.
        for (id item in items.reverseObjectEnumerator) {
            if (!SpliceKit_removeSpineItem(spine, item)) {
                return @"Final Cut Pro could not remove the storyline items for the new order";
            }
        }
        [newClips enumerateObjectsUsingBlock:^(id clip, NSUInteger index, __unused BOOL *stop) {
            SpliceKit_insertSpineItem(spine, clip, index);
        }];
        success = @{
            @"status": @"ok",
            @"clipsReordered": @(newClips.count),
            @"transitionsRemoved": @(items.count - clips.count)
        };
        return nil;
    });
    return failure ?: success;
}

// spine.removeItemAtIndex — remove a single item from the primary storyline.
NSDictionary *SpliceKit_handleSpineRemoveItem(NSDictionary *params) {
    NSNumber *indexNumber = SpliceKit_jsonNumber(params[@"index"]);
    if (!indexNumber) return @{@"error": @"'index' must be a number"};

    __block NSDictionary *success = nil;
    NSDictionary *failure = SpliceKit_editSpine(@"Remove Item", ^NSString *(id spine, NSArray *items) {
        NSInteger index = indexNumber.integerValue;
        if (index < 0 || index >= (NSInteger)items.count) {
            return [NSString stringWithFormat:@"Index %ld out of range (0-%ld)",
                (long)index, (long)items.count - 1];
        }
        if (!SpliceKit_removeSpineItem(spine, items[index])) return @"Final Cut Pro could not remove the item";
        success = @{@"status": @"ok", @"removedIndex": @(index), @"newCount": @(items.count - 1)};
        return nil;
    });
    return failure ?: success;
}

// spine.insertItem — insert a handle-referenced item at a specific index.
NSDictionary *SpliceKit_handleSpineInsertItem(NSDictionary *params) {
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    NSNumber *indexNumber = SpliceKit_jsonNumber(params[@"index"]);
    if (!handle || !indexNumber) return @{@"error": @"'handle' and 'index' are required"};
    id item = SpliceKit_resolveHandle(handle);
    if (!item) return @{@"error": [NSString stringWithFormat:@"Handle '%@' not found", handle]};

    __block NSDictionary *success = nil;
    NSDictionary *failure = SpliceKit_editSpine(@"Insert Item", ^NSString *(id spine, NSArray *items) {
        NSInteger index = indexNumber.integerValue;
        if (index < 0 || index > (NSInteger)items.count) {
            return [NSString stringWithFormat:@"Index %ld out of range (0-%lu)",
                (long)index, (unsigned long)items.count];
        }
        // Final Cut Pro does not check either condition, and a wrong item crashes it later.
        if (![item isKindOfClass:objc_getClass("FFAnchoredObject")]) return @"The handle is not a timeline item";
        // A project's own storyline has a parent but no container.
        if (((id (*)(id, SEL))objc_msgSend)(item, @selector(parentItem))) {
            return @"The item is already in a timeline. Remove it or insert a copy.";
        }
        SpliceKit_insertSpineItem(spine, item, index);
        success = @{@"status": @"ok", @"insertedAt": @(index)};
        return nil;
    });
    return failure ?: success;
}

// timeline.beginEdit and timeline.endEdit held the library lock between two requests. Rendering
// waited for it, forever when the second request never came, and an extra end broke the lock.
NSDictionary *SpliceKit_handleTimelineOpenEdit(__unused NSDictionary *params) {
    return @{@"error": @"An edit cannot stay open between requests. "
                       @"Use timeline.batchActions, timeline.batchClipEdit or spine.reorder instead."};
}
