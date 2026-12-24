//
//  SpliceKitTimelineQuery.m
//  timeline.getState and timeline.getDetailedState.
//

#import "SpliceKitServerInternal.h"

static const NSUInteger kTimelineDefaultQueryLimit = 200;

static BOOL SpliceKit_queryNumber(id value) {
    return [value isKindOfClass:[NSNumber class]] &&
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() &&
        isfinite([value doubleValue]);
}

static BOOL SpliceKit_queryPageInteger(id value) {
    if (!SpliceKit_queryNumber(value)) return NO;
    double n = [value doubleValue];
    return n >= 0 && floor(n) == n && [value compare:@(NSIntegerMax)] != NSOrderedDescending;
}

// Pagination applies after filtering. An omitted fields array returns the existing
// fields, and an empty array returns empty item objects. Response metadata is not projected.
NSString *SpliceKit_parseQueryPage(NSDictionary *params, SpliceKit_QueryFields allowed,
                                         BOOL allowTime, NSUInteger defaultLimit, SpliceKit_QueryPage *page) {
    *page = (SpliceKit_QueryPage){.fields = allowed, .limit = defaultLimit, .start = -INFINITY, .end = INFINITY};
    id fields = params[@"fields"];
    if (fields) {
        if (![fields isKindOfClass:[NSArray class]]) return @"fields must be an array of field names";
        static const struct { __unsafe_unretained NSString *name; SpliceKit_QueryFields flag; } names[] = {
            {@"index", QueryIndex}, {@"class", QueryClass}, {@"name", QueryName},
            {@"duration", QueryDuration}, {@"handle", QueryHandle}, {@"event", QueryEvent},
            {@"lane", QueryLane}, {@"mediaType", QueryMediaType}, {@"selected", QuerySelected},
            {@"trimmedOffset", QueryTrimmedOffset}, {@"startTime", QueryStartTime}, {@"endTime", QueryEndTime},
            {@"isCompound", QueryIsCompound}, {@"nestedItemCount", QueryNestedItemCount}, {@"nestedItems", QueryNestedItems},
        };
        page->fields = 0;
        for (id field in fields) {
            if (![field isKindOfClass:[NSString class]]) return @"fields must contain only field names";
            SpliceKit_QueryFields flag = 0;
            for (NSUInteger i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
                if ([field isEqualToString:names[i].name]) {
                    flag = names[i].flag;
                    break;
                }
            }
            if (!(allowed & flag)) return [NSString stringWithFormat:@"Unknown field: %@", field];
            page->fields |= flag;
        }
    }

    id offset = params[@"offset"];
    if (offset) {
        if (!SpliceKit_queryPageInteger(offset)) return @"offset must be a nonnegative integer";
        page->offset = [offset unsignedIntegerValue];
    }
    id limit = params[@"limit"];
    if (limit) {
        BOOL legacyZero = defaultLimit == kTimelineDefaultQueryLimit;
        if (!SpliceKit_queryPageInteger(limit) || (!legacyZero && [limit unsignedIntegerValue] == 0)) {
            return legacyZero ? @"limit must be a nonnegative integer" : @"limit must be a positive integer";
        }
        // timeline.getDetailedState already treated zero as the default.
        page->limit = [limit unsignedIntegerValue] ?: defaultLimit;
    }
    if (!allowTime) return nil;

    id compact = params[@"compact"];
    if (compact) {
        if (![compact isKindOfClass:[NSNumber class]] ||
            CFGetTypeID((__bridge CFTypeRef)compact) != CFBooleanGetTypeID()) return @"compact must be a boolean";
        page->compact = [compact boolValue];
    }

    id start = params[@"startSeconds"], end = params[@"endSeconds"];
    if (start) {
        if (!SpliceKit_queryNumber(start)) return @"startSeconds must be a finite number";
        page->start = [start doubleValue];
    }
    if (end) {
        if (!SpliceKit_queryNumber(end)) return @"endSeconds must be a finite number";
        page->end = [end doubleValue];
    }
    if (page->start >= page->end) return @"startSeconds must be less than endSeconds";
    page->filterTime = start != nil || end != nil;
    return nil;
}

id SpliceKit_queryTime(SpliceKit_CMTime time, BOOL compact) {
    if (!compact) return SpliceKit_serializeCMTime(time);
    return @((time.timescale > 0) ? (double)time.value / time.timescale : 0);
}

// Flexo resolves this via clippedRangeInContainerSpace:, caching sibling offsets
// on the first miss. Keep its transition/retiming math rather than summing durations.
BOOL SpliceKit_queryItemRange(id container, SEL selector, id item, SpliceKit_CMTimeRange *range) {
    @try {
        *range = ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(container, selector, item);
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

BOOL SpliceKit_queryRangeOverlaps(SpliceKit_CMTimeRange range, SpliceKit_QueryPage page) {
    if (range.start.timescale <= 0 || range.duration.timescale <= 0 || range.duration.value <= 0) return NO;
    double start = (double)range.start.value / range.start.timescale;
    if (start >= page.end) return NO;
    if (page.start == -INFINITY) return YES;
    // Add rational times before converting so adjacent clips do not overlap
    // a boundary just because addition rounded two independently converted times.
    CMTime end = CMTimeAdd(CMTimeMake(range.start.value, range.start.timescale),
                          CMTimeMake(range.duration.value, range.duration.timescale));
    return CMTimeGetSeconds(end) > page.start;
}

void SpliceKit_queryMediaFields(NSMutableDictionary *info, id item, SpliceKit_QueryPage page) {
    if ((page.fields & QueryName) && [item respondsToSelector:@selector(displayName)]) {
        id name = ((id (*)(id, SEL))objc_msgSend)(item, @selector(displayName));
        info[@"name"] = name ?: @"";
    }
    if ((page.fields & QueryDuration) && [item respondsToSelector:@selector(duration)]) {
        SpliceKit_CMTime duration = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
        info[@"duration"] = SpliceKit_queryTime(duration, page.compact);
    }
}

NSDictionary *SpliceKit_handleTimelineGetDetailedState(NSDictionary *params) {
    SpliceKit_QueryPage page;
    NSString *error = SpliceKit_parseQueryPage(params,
        QueryIndex | QueryClass | QueryName | QueryDuration | QueryHandle | QueryLane | QueryMediaType |
        QuerySelected | QueryTrimmedOffset | QueryStartTime | QueryEndTime | QueryIsCompound |
        QueryNestedItemCount | QueryNestedItems, YES, kTimelineDefaultQueryLimit, &page);
    if (error) return @{@"error": error};

    SpliceKit_installEffectDragSwizzlesNow();
    BOOL includeNested = [params[@"include_nested"] boolValue] && (page.fields & QueryNestedItems);

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module. Is a project open?"};
                return;
            }

            NSMutableDictionary *state = [NSMutableDictionary dictionary];
            id sequence = nil;

            if ([timeline respondsToSelector:@selector(sequence)]) {
                sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            }

            if (!sequence) {
                result = @{@"error": @"No sequence in timeline. Open a project first."};
                return;
            }

            // Sequence info
            if ([sequence respondsToSelector:@selector(displayName)]) {
                id name = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(displayName));
                state[@"sequenceName"] = name ?: @"<unnamed>";
            }
            state[@"sequenceClass"] = NSStringFromClass([sequence class]);

            // Playhead
            if ([timeline respondsToSelector:@selector(playheadTime)]) {
                SpliceKit_CMTime t = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(playheadTime));
                state[@"playheadTime"] = SpliceKit_queryTime(t, page.compact);
            }

            // Sequence duration — try sequence.duration first, fall back to summing spine clips
            BOOL durationSet = NO;
            if ([sequence respondsToSelector:@selector(duration)]) {
                SpliceKit_CMTime d = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, @selector(duration));
                double secs = (d.timescale > 0) ? (double)d.value / d.timescale : 0;
                if (secs > 0) {
                    state[@"duration"] = SpliceKit_queryTime(d, page.compact);
                    durationSet = YES;
                }
            }
            if (!durationSet) {
                // Fallback: sum durations of primary spine items
                id pObj = [sequence respondsToSelector:@selector(primaryObject)]
                    ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
                if (pObj && [pObj respondsToSelector:@selector(containedItems)]) {
                    id cItems = ((id (*)(id, SEL))objc_msgSend)(pObj, @selector(containedItems));
                    if ([cItems isKindOfClass:[NSArray class]]) {
                        int64_t totalValue = 0;
                        int32_t totalTs = 0;
                        for (id ci in (NSArray *)cItems) {
                            if (![ci respondsToSelector:@selector(duration)]) continue;
                            SpliceKit_CMTime cd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(ci, @selector(duration));
                            if (cd.timescale > 0) {
                                if (totalTs == 0) totalTs = cd.timescale;
                                if (cd.timescale == totalTs) {
                                    totalValue += cd.value;
                                } else {
                                    totalValue += cd.value * totalTs / cd.timescale;
                                }
                            }
                        }
                        if (totalTs > 0) {
                            SpliceKit_CMTime computed = {totalValue, totalTs, 1, 0};
                            state[@"duration"] = SpliceKit_queryTime(computed, page.compact);
                        }
                    }
                }
            }

            // Selected items (get set for checking)
            NSSet *selectedSet = nil;
            SEL selItemsSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
            if ([timeline respondsToSelector:selItemsSel]) {
                id selItems = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, selItemsSel, NO, NO);
                if ([selItems isKindOfClass:[NSArray class]]) {
                    if (page.fields & QuerySelected) selectedSet = [NSSet setWithArray:selItems];
                    state[@"selectedCount"] = @([(NSArray *)selItems count]);
                }
            }

            // Contained items - FCP uses spine model: sequence -> primaryObject (collection) -> items
            id itemsSource = nil;
            id primaryObj = nil;
            if ([sequence respondsToSelector:@selector(primaryObject)]) {
                primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
                if (primaryObj && [primaryObj respondsToSelector:@selector(containedItems)]) {
                    itemsSource = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
                }
            }
            // Fallback to sequence.containedItems
            if (!itemsSource && [sequence respondsToSelector:@selector(containedItems)]) {
                itemsSource = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(containedItems));
            }

            if (itemsSource) {
                id items = itemsSource;
                if ([items isKindOfClass:[NSArray class]]) {
                    NSArray *arr = (NSArray *)items;
                    state[@"itemCount"] = @(arr.count);
                    NSUInteger first = page.filterTime ? 0 : MIN(page.offset, arr.count);
                    NSUInteger skip = page.filterTime ? page.offset : 0;
                    NSMutableArray *itemList = page.filterTime ? [NSMutableArray array]
                        : [NSMutableArray arrayWithCapacity:MIN(arr.count - first, page.limit)];

                    SEL erSel = @selector(effectiveRangeOfObject:);
                    BOOL canGetRange = (page.filterTime || (page.fields & (QueryStartTime | QueryEndTime))) &&
                        [primaryObj respondsToSelector:erSel];
                    BOOL inspectCompound = includeNested || (page.fields & (QueryIsCompound | QueryNestedItemCount));
                    NSUInteger nestedRemaining = 1000;

                    for (NSUInteger i = first; i < arr.count && itemList.count < page.limit; i++) {
                        @autoreleasepool {
                            id item = arr[i];
                            SpliceKit_CMTimeRange range;
                            BOOL hasRange = canGetRange && SpliceKit_queryItemRange(primaryObj, erSel, item, &range);
                            if (page.filterTime) {
                                if (!hasRange || !SpliceKit_queryRangeOverlaps(range, page)) continue;
                                if (skip > 0) { skip--; continue; }
                            }

                            NSMutableDictionary *info = [NSMutableDictionary dictionary];
                            NSString *cls = (inspectCompound || (page.fields & QueryClass))
                                ? NSStringFromClass([item class]) : nil;
                            if (page.fields & QueryIndex) info[@"index"] = @(i);
                            if (page.fields & QueryClass) info[@"class"] = cls;
                            SpliceKit_queryMediaFields(info, item, page);
                            if ((page.fields & QueryLane) && [item respondsToSelector:@selector(anchoredLane)]) {
                                long long lane = ((long long (*)(id, SEL))objc_msgSend)(item, @selector(anchoredLane));
                                info[@"lane"] = @(lane);
                            }
                            if ((page.fields & QueryMediaType) && [item respondsToSelector:@selector(mediaType)]) {
                                long long mt = ((long long (*)(id, SEL))objc_msgSend)(item, @selector(mediaType));
                                info[@"mediaType"] = @(mt);
                            }
                            if (page.fields & QuerySelected) info[@"selected"] = @([selectedSet containsObject:item]);
                            if (page.fields & QueryHandle) info[@"handle"] = SpliceKit_storeHandle(item);
                            if ((page.fields & QueryTrimmedOffset) && [item respondsToSelector:@selector(trimmedOffset)]) {
                                SpliceKit_CMTime t = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(trimmedOffset));
                                info[@"trimmedOffset"] = SpliceKit_queryTime(t, page.compact);
                            }
                            if (hasRange && (page.fields & QueryStartTime)) {
                                info[@"startTime"] = SpliceKit_queryTime(range.start, page.compact);
                            }
                            if (hasRange && (page.fields & QueryEndTime)) {
                                SpliceKit_CMTime endTime = range.start;
                                if (range.duration.timescale == range.start.timescale) {
                                    endTime.value += range.duration.value;
                                } else if (range.duration.timescale > 0) {
                                    endTime.value += range.duration.value * range.start.timescale / range.duration.timescale;
                                }
                                info[@"endTime"] = SpliceKit_queryTime(endTime, page.compact);
                            }

                            if (inspectCompound &&
                                ([cls containsString:@"Collection"] || [cls containsString:@"AnchoredClip"]) &&
                                [item respondsToSelector:@selector(primaryObject)]) {
                                if (page.fields & QueryIsCompound) info[@"isCompound"] = @YES;
                                if (includeNested || (page.fields & QueryNestedItemCount)) {
                                    id innerPrimary = ((id (*)(id, SEL))objc_msgSend)(item, @selector(primaryObject));
                                    id innerItems = [innerPrimary respondsToSelector:@selector(containedItems)]
                                        ? ((id (*)(id, SEL))objc_msgSend)(innerPrimary, @selector(containedItems)) : nil;
                                    if ([innerItems isKindOfClass:[NSArray class]]) {
                                        NSArray *inner = innerItems;
                                        if (page.fields & QueryNestedItemCount) info[@"nestedItemCount"] = @(inner.count);
                                        if (includeNested) {
                                            NSUInteger count = MIN(nestedRemaining, inner.count);
                                            nestedRemaining -= count;
                                            if (count < inner.count) {
                                                info[@"truncated"] = @YES;
                                                state[@"truncated"] = @YES;
                                            }
                                            NSMutableArray *nested = [NSMutableArray arrayWithCapacity:count];
                                            BOOL canGetInnerRange = count > 0 && (page.fields & QueryStartTime) &&
                                                [innerPrimary respondsToSelector:erSel];
                                            for (NSUInteger j = 0; j < count; j++) {
                                                id nestedItem = inner[j];
                                                NSMutableDictionary *ni = [NSMutableDictionary dictionary];
                                                if (page.fields & QueryClass) ni[@"class"] = NSStringFromClass([nestedItem class]);
                                                SpliceKit_queryMediaFields(ni, nestedItem, page);
                                                if (page.fields & QueryHandle) ni[@"handle"] = SpliceKit_storeHandle(nestedItem);
                                                SpliceKit_CMTimeRange nr;
                                                if (canGetInnerRange &&
                                                    SpliceKit_queryItemRange(innerPrimary, erSel, nestedItem, &nr)) {
                                                    ni[@"startTime"] = SpliceKit_queryTime(nr.start, page.compact);
                                                }
                                                [nested addObject:ni];
                                            }
                                            info[@"nestedItems"] = nested;
                                        }
                                    }
                                }
                            }
                            [itemList addObject:info];
                        }
                    }
                    state[@"items"] = itemList;
                }
            }

            // Frame rate from sequence
            SEL frdSel = NSSelectorFromString(@"frameDuration");
            if ([sequence respondsToSelector:frdSel]) {
                SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, frdSel);
                state[@"frameDuration"] = SpliceKit_queryTime(fd, page.compact);
                if (fd.value > 0) {
                    state[@"frameRate"] = @((double)fd.timescale / fd.value);
                }
            }

            result = state;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

NSDictionary *SpliceKit_handleTimelineGetState(NSDictionary *params) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module"};
                return;
            }

            NSMutableDictionary *state = [NSMutableDictionary dictionary];

            // Get sequence
            SEL seqSel = @selector(sequence);
            if ([timeline respondsToSelector:seqSel]) {
                id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
                if (sequence) {
                    state[@"sequence"] = [sequence description];
                    state[@"sequenceClass"] = NSStringFromClass([sequence class]);

                    // Get contained items count
                    SEL ciSel = @selector(containedItems);
                    if ([sequence respondsToSelector:ciSel]) {
                        id items = ((id (*)(id, SEL))objc_msgSend)(sequence, ciSel);
                        if ([items respondsToSelector:@selector(count)]) {
                            state[@"itemCount"] = @([(NSArray *)items count]);
                        }
                        // Describe each item
                        if ([items respondsToSelector:@selector(objectEnumerator)]) {
                            NSMutableArray *itemDescs = [NSMutableArray array];
                            for (id item in (NSArray *)items) {
                                NSMutableDictionary *desc = [NSMutableDictionary dictionary];
                                desc[@"class"] = NSStringFromClass([item class]);
                                desc[@"description"] = [item description];

                                // Try to get name
                                if ([item respondsToSelector:@selector(name)]) {
                                    id name = ((id (*)(id, SEL))objc_msgSend)(item, @selector(name));
                                    if (name) desc[@"name"] = name;
                                }
                                // Try to get mediaType
                                if ([item respondsToSelector:@selector(mediaType)]) {
                                    long long mt = ((long long (*)(id, SEL))objc_msgSend)(item, @selector(mediaType));
                                    desc[@"mediaType"] = @(mt);
                                }

                                [itemDescs addObject:desc];
                            }
                            state[@"items"] = itemDescs;
                        }
                    }

                    // Get hasContainedItems
                    if ([sequence respondsToSelector:@selector(hasContainedItems)]) {
                        BOOL has = ((BOOL (*)(id, SEL))objc_msgSend)(sequence, @selector(hasContainedItems));
                        state[@"hasItems"] = @(has);
                    }
                } else {
                    state[@"sequence"] = [NSNull null];
                }
            }

            // Get playhead time (CMTime struct - value/timescale/flags/epoch)
            SEL ptSel = @selector(playheadTime);
            if ([timeline respondsToSelector:ptSel]) {
                // CMTime is {value:int64, timescale:int32, flags:uint32, epoch:int64}
                // Total 24 bytes. We need to use objc_msgSend_stret or check struct return
                typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } CMTime;
                CMTime t;
                // On arm64, small structs are returned in registers
                t = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, ptSel);
                state[@"playheadTime"] = @{
                    @"value": @(t.value),
                    @"timescale": @(t.timescale),
                    @"seconds": (t.timescale > 0) ? @((double)t.value / t.timescale) : @(0)
                };
            }

            result = state;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}
