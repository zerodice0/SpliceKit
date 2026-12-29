//
//  SpliceKitTimelineItems.m
//  timeline.listItems and timeline.selectItems, which also reach clips in connected
//  storylines and clips stacked under other clips.
//

#import "SpliceKitParametersInternal.h"
#import "SpliceKitServerHandlers.h"

// A storyline stores the times of its items from its own start. `offset` turns them into timeline seconds.
static void SpliceKit_appendTimelineItems(id container, NSString *parent, double offset, NSArray *selected,
                                          NSMutableArray *rows) {
    for (id item in SpliceKit_channelArray(container, @selector(containedItems))) {
        NSMutableArray *found = [NSMutableArray arrayWithObject:item];
        [found addObjectsFromArray:SpliceKit_channelArray(item, @selector(anchoredItems))];
        for (id each in found) {
            if ([each isKindOfClass:objc_getClass("FFAnchoredTimeMarker")]) continue;
            CMTimeRange range = ((CMTimeRange (*)(id, SEL))STRET_MSG)(each, @selector(timelineRange));
            NSString *handle = SpliceKit_storeHandle(each);
            NSMutableDictionary *row = [@{
                @"handle": handle, @"name": SpliceKit_channelObject(each, @selector(displayName)) ?: @"",
                @"class": NSStringFromClass([each class]),
                @"selected": @([selected indexOfObjectIdenticalTo:each] != NSNotFound),
                @"lane": @(((long long (*)(id, SEL))objc_msgSend)(each, @selector(anchoredLane)))} mutableCopy];
            double start = offset;
            if (CMTIMERANGE_IS_VALID(range)) {
                start += CMTimeGetSeconds(range.start);
                row[@"start"] = @(start);
                row[@"duration"] = @(CMTimeGetSeconds(range.duration));
            }
            if (parent) row[@"storyline"] = parent;
            [rows addObject:row];
            if (SpliceKit_channelBool(each, @selector(isSpine))) {
                SpliceKit_appendTimelineItems(each, handle, start, selected, rows);
            }
        }
    }
}

NSDictionary *SpliceKit_handleTimelineListItems(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = SpliceKit_channelObject(timeline, @selector(sequence));
            if (!sequence) { result = @{@"error": @"Open a project first"}; return; }
            NSArray *selected = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(
                timeline, @selector(selectedItems:includeItemBeforePlayheadIfLast:), NO, NO);
            NSMutableArray *rows = [NSMutableArray array];
            SpliceKit_appendTimelineItems(SpliceKit_channelObject(sequence, @selector(primaryObject)), nil, 0, selected, rows);
            result = @{@"items": rows, @"count": @(rows.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

NSDictionary *SpliceKit_handleTimelineSelectItems(NSDictionary *params) {
    NSArray *handles = [params[@"items"] isKindOfClass:[NSArray class]] ? params[@"items"] : nil;
    if (!handles) return @{@"error": @"items must be an array of handles from timeline.listItems"};
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"Open a project first"}; return; }
            NSMutableArray *items = [NSMutableArray array];
            for (id handle in handles) {
                id item = [handle isKindOfClass:[NSString class]] ? SpliceKit_resolveHandle(handle) : nil;
                if (![item isKindOfClass:objc_getClass("FFAnchoredObject")]) {
                    result = @{@"error": [NSString stringWithFormat:@"%@ is not a timeline item", handle]};
                    return;
                }
                [items addObject:item];
            }
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, @selector(setSelectedItems:), items);
            result = @{@"status": @"ok", @"count": @(items.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}
