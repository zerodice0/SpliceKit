//
//  SpliceKitMediaBrowser.m
//  Browser clips, media import, and the options that change how media enters
//  the timeline.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Video-Only Keeps Audio Disabled

// When FCP's AV edit mode is "Video Only", the normal behavior strips audio entirely.
// This feature intercepts the four video-only edit methods on FFEditActionMgr and
// instead performs a normal (both A+V) edit, then disables the audio component sources
// on the newly-added clips. The result: clips land with audio present but disabled
// in the inspector, so users can re-enable it later.
static NSString * const kSpliceKitVideoOnlyKeepsAudioDisabled = @"SpliceKitVideoOnlyKeepsAudioDisabled";
static IMP sOrigInsertVideo = NULL;
static IMP sOrigAppendVideo = NULL;
static IMP sOrigOverwriteVideo = NULL;
static IMP sOrigAnchorVideo = NULL;
static BOOL sVideoOnlyKeepsAudioInstalled = NO;

BOOL SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kSpliceKitVideoOnlyKeepsAudioDisabled];
}

void SpliceKit_setVideoOnlyKeepsAudioDisabledEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kSpliceKitVideoOnlyKeepsAudioDisabled];
    if (enabled) {
        SpliceKit_installVideoOnlyKeepsAudioDisabled();
    }
    SpliceKit_log(@"[VideoOnlyKeepsAudio] %@", enabled ? @"Enabled" : @"Disabled");
}

// Get selected items from the timeline module (snapshot for before/after comparison)
static NSArray *SpliceKit_videoOnlyGetSelectedItems(id timelineModule) {
    if (!timelineModule) return @[];
    SEL sel = NSSelectorFromString(@"selectedItems");
    if (![timelineModule respondsToSelector:sel]) return @[];
    id items = ((id (*)(id, SEL))objc_msgSend)(timelineModule, sel);
    return [items isKindOfClass:[NSArray class]] ? [items copy] : @[];
}

// Build a set of pointer values for fast identity comparison
static NSSet *SpliceKit_videoOnlyPointerSet(NSArray *items) {
    NSMutableSet *set = [NSMutableSet setWithCapacity:items.count];
    for (id item in items) {
        [set addObject:[NSValue valueWithNonretainedObject:item]];
    }
    return set;
}

// Disable audio component sources on clips that are in selectedAfter but not in selectedBefore
static void SpliceKit_videoOnlyDisableNewClipAudio(id timelineModule, NSArray *selectedBefore) {
    if (!timelineModule) return;

    NSArray *selectedAfter = SpliceKit_videoOnlyGetSelectedItems(timelineModule);
    if (!selectedAfter.count) return;

    NSSet *beforeSet = SpliceKit_videoOnlyPointerSet(selectedBefore);

    // Get the sequence for undo grouping
    id sequence = nil;
    SEL seqSel = NSSelectorFromString(@"sequence");
    if ([timelineModule respondsToSelector:seqSel]) {
        sequence = ((id (*)(id, SEL))objc_msgSend)(timelineModule, seqSel);
    }

    // Begin undoable action
    NSString *actionName = @"Disable Audio";
    if (sequence) {
        SEL beginSel = NSSelectorFromString(@"actionBegin:");
        if ([sequence respondsToSelector:beginSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(sequence, beginSel, actionName);
        }
    }

    NSInteger disabledCount = 0;
    for (id clip in selectedAfter) {
        if ([beforeSet containsObject:[NSValue valueWithNonretainedObject:clip]])
            continue; // Not a new clip

        SEL hasSel = NSSelectorFromString(@"hasAudioComponentSources");
        if (![clip respondsToSelector:hasSel]) continue;
        if (!((BOOL (*)(id, SEL))objc_msgSend)(clip, hasSel)) continue;

        // Get all audio component sources (0 = all, not just active)
        SEL acsSel = NSSelectorFromString(@"audioComponentSources:");
        if (![clip respondsToSelector:acsSel]) continue;
        id sources = ((id (*)(id, SEL, unsigned int))objc_msgSend)(clip, acsSel, (unsigned int)0);
        if (![sources isKindOfClass:[NSArray class]]) continue;

        for (id source in (NSArray *)sources) {
            SEL enabledSel = NSSelectorFromString(@"enabled");
            if (![source respondsToSelector:enabledSel]) continue;
            if (!((BOOL (*)(id, SEL))objc_msgSend)(source, enabledSel)) continue;

            SEL setEnabledSel = NSSelectorFromString(@"setEnabled:");
            if ([source respondsToSelector:setEnabledSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(source, setEnabledSel, NO);
                disabledCount++;
            }
        }
    }

    // End undoable action
    if (sequence) {
        SEL endSel = NSSelectorFromString(@"actionEnd:save:error:");
        if ([sequence respondsToSelector:endSel]) {
            ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
                sequence, endSel, actionName, YES, nil);
        }
    }

    if (disabledCount > 0) {
        SpliceKit_log(@"[VideoOnlyKeepsAudio] Disabled %ld audio component sources on new clips",
                      (long)disabledCount);
    }
}

// --- Swizzled edit methods ---
// Each intercepts the video-only variant, calls the "both" variant instead,
// then disables audio on newly-added clips.
static void SpliceKit_swizzled_insertWithSelectedMediaVideo(id self, SEL _cmd, id sender) {
    if (!SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()) {
        ((void (*)(id, SEL, id))sOrigInsertVideo)(self, _cmd, sender);
        return;
    }
    id timeline = SpliceKit_getActiveTimelineModule();
    NSArray *before = SpliceKit_videoOnlyGetSelectedItems(timeline);
    ((void (*)(id, SEL, id))objc_msgSend)(self, NSSelectorFromString(@"insertWithSelectedMedia:"), sender);
    SpliceKit_videoOnlyDisableNewClipAudio(timeline, before);
}

static void SpliceKit_swizzled_appendWithSelectedMediaVideo(id self, SEL _cmd, id sender) {
    if (!SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()) {
        ((void (*)(id, SEL, id))sOrigAppendVideo)(self, _cmd, sender);
        return;
    }
    id timeline = SpliceKit_getActiveTimelineModule();
    NSArray *before = SpliceKit_videoOnlyGetSelectedItems(timeline);
    ((void (*)(id, SEL, id))objc_msgSend)(self, NSSelectorFromString(@"appendWithSelectedMedia:"), sender);
    SpliceKit_videoOnlyDisableNewClipAudio(timeline, before);
}

static void SpliceKit_swizzled_overwriteWithSelectedMediaVideo(id self, SEL _cmd, id sender) {
    if (!SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()) {
        ((void (*)(id, SEL, id))sOrigOverwriteVideo)(self, _cmd, sender);
        return;
    }
    id timeline = SpliceKit_getActiveTimelineModule();
    NSArray *before = SpliceKit_videoOnlyGetSelectedItems(timeline);
    ((void (*)(id, SEL, id))objc_msgSend)(self, NSSelectorFromString(@"overwriteWithSelectedMedia:"), sender);
    SpliceKit_videoOnlyDisableNewClipAudio(timeline, before);
}

static void SpliceKit_swizzled_anchorWithSelectedMediaVideo(id self, SEL _cmd, id sender) {
    if (!SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()) {
        ((void (*)(id, SEL, id))sOrigAnchorVideo)(self, _cmd, sender);
        return;
    }
    id timeline = SpliceKit_getActiveTimelineModule();
    NSArray *before = SpliceKit_videoOnlyGetSelectedItems(timeline);
    ((void (*)(id, SEL, id))objc_msgSend)(self, NSSelectorFromString(@"anchorWithSelectedMedia:"), sender);
    SpliceKit_videoOnlyDisableNewClipAudio(timeline, before);
}

void SpliceKit_installVideoOnlyKeepsAudioDisabled(void) {
    if (sVideoOnlyKeepsAudioInstalled) return;
    if (!SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()) return;

    Class cls = objc_getClass("FFEditActionMgr");
    if (!cls) {
        SpliceKit_log(@"[VideoOnlyKeepsAudio] FFEditActionMgr class not found");
        return;
    }

    struct { SEL sel; IMP *origPtr; IMP newImp; } swizzles[] = {
        { NSSelectorFromString(@"insertWithSelectedMediaVideo:"),
          &sOrigInsertVideo,
          (IMP)SpliceKit_swizzled_insertWithSelectedMediaVideo },
        { NSSelectorFromString(@"appendWithSelectedMediaVideo:"),
          &sOrigAppendVideo,
          (IMP)SpliceKit_swizzled_appendWithSelectedMediaVideo },
        { NSSelectorFromString(@"overwriteWithSelectedMediaVideo:"),
          &sOrigOverwriteVideo,
          (IMP)SpliceKit_swizzled_overwriteWithSelectedMediaVideo },
        { NSSelectorFromString(@"anchorWithSelectedMediaVideo:"),
          &sOrigAnchorVideo,
          (IMP)SpliceKit_swizzled_anchorWithSelectedMediaVideo },
    };

    for (int i = 0; i < 4; i++) {
        Method m = class_getInstanceMethod(cls, swizzles[i].sel);
        if (m && !*swizzles[i].origPtr) {
            *swizzles[i].origPtr = method_setImplementation(m, swizzles[i].newImp);
            SpliceKit_log(@"[VideoOnlyKeepsAudio] Swizzled -[FFEditActionMgr %@]",
                          NSStringFromSelector(swizzles[i].sel));
        }
    }

    sVideoOnlyKeepsAudioInstalled = YES;
    SpliceKit_log(@"[VideoOnlyKeepsAudio] Swizzle installed");
}

#pragma mark - Suppress Auto Import on Device Connect

// When a card, camera, or iOS device mounts while FCP is running, FCP auto-opens
// the Import Media window. This feature suppresses that by swizzling the class
// methods on PEImportOrganizerContainerModule that handle the mount notifications.
//
// We can't swizzle the +startObserving... class methods because they already ran
// at FCP launch (long before our dylib was injected). So instead we swizzle the
// handlers themselves — when enabled, they just log and return without opening
// the import window.
static NSString * const kSpliceKitSuppressAutoImport = @"SpliceKitSuppressAutoImport";
static IMP sOrigVolumeDidMount = NULL;
static IMP sOrigRadVolumeDidMount = NULL;
static BOOL sSuppressAutoImportInstalled = NO;

BOOL SpliceKit_isSuppressAutoImportEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kSpliceKitSuppressAutoImport];
}

void SpliceKit_setSuppressAutoImportEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kSpliceKitSuppressAutoImport];
    if (enabled) {
        SpliceKit_installSuppressAutoImport();
    }
    SpliceKit_log(@"[SuppressAutoImport] %@", enabled ? @"Enabled" : @"Disabled");
}

// Swizzled +[PEImportOrganizerContainerModule volumeDidMount:]
// Handles SD cards, USB drives, and other NSWorkspace volume mount notifications.
static void SpliceKit_swizzled_volumeDidMount(id self, SEL _cmd, id notification) {
    if (SpliceKit_isSuppressAutoImportEnabled()) {
        SpliceKit_log(@"[SuppressAutoImport] Blocked +volumeDidMount: (notification=%@)",
                      [notification name] ?: @"<nil>");
        return;
    }
    ((void (*)(id, SEL, id))sOrigVolumeDidMount)(self, _cmd, notification);
}

// Swizzled +[PEImportOrganizerContainerModule radVolumeDidMount:]
// Handles iOS device / RAD volume mount notifications.
static void SpliceKit_swizzled_radVolumeDidMount(id self, SEL _cmd, id notification) {
    if (SpliceKit_isSuppressAutoImportEnabled()) {
        SpliceKit_log(@"[SuppressAutoImport] Blocked +radVolumeDidMount: (notification=%@)",
                      [notification name] ?: @"<nil>");
        return;
    }
    ((void (*)(id, SEL, id))sOrigRadVolumeDidMount)(self, _cmd, notification);
}

void SpliceKit_installSuppressAutoImport(void) {
    if (sSuppressAutoImportInstalled) return;

    Class cls = objc_getClass("PEImportOrganizerContainerModule");
    if (!cls) {
        SpliceKit_log(@"[SuppressAutoImport] PEImportOrganizerContainerModule class not found");
        return;
    }

    // These are class methods, not instance methods — use object_getClass to get
    // the metaclass so class_getInstanceMethod finds them correctly.
    Class metaCls = object_getClass((id)cls);
    if (!metaCls) {
        SpliceKit_log(@"[SuppressAutoImport] Failed to get metaclass");
        return;
    }

    struct { SEL sel; IMP *origPtr; IMP newImp; } swizzles[] = {
        { NSSelectorFromString(@"volumeDidMount:"),
          &sOrigVolumeDidMount,
          (IMP)SpliceKit_swizzled_volumeDidMount },
        { NSSelectorFromString(@"radVolumeDidMount:"),
          &sOrigRadVolumeDidMount,
          (IMP)SpliceKit_swizzled_radVolumeDidMount },
    };

    BOOL anySwizzled = NO;
    for (int i = 0; i < 2; i++) {
        Method m = class_getInstanceMethod(metaCls, swizzles[i].sel);
        if (m && !*swizzles[i].origPtr) {
            *swizzles[i].origPtr = method_setImplementation(m, swizzles[i].newImp);
            SpliceKit_log(@"[SuppressAutoImport] Swizzled +[PEImportOrganizerContainerModule %@]",
                          NSStringFromSelector(swizzles[i].sel));
            anySwizzled = YES;
        } else if (!m) {
            SpliceKit_log(@"[SuppressAutoImport] Method not found: +%@",
                          NSStringFromSelector(swizzles[i].sel));
        }
    }

    if (!anySwizzled) {
        SpliceKit_log(@"[SuppressAutoImport] No methods were swizzled — will retry on next enable");
        return;
    }

    sSuppressAutoImportInstalled = YES;
    SpliceKit_log(@"[SuppressAutoImport] Swizzle installed");
}

#pragma mark - Default Spatial Conform Type

// FCP defaults to "Fit" (letterbox/pillarbox) when a clip's native resolution
// doesn't match the project. This feature overrides the default to "Fill" or "None"
// for every newly created clip, regardless of how it's added (keyboard edit, drag &
// drop, paste, etc.).
//
// Mechanism: swizzle -[FFHeConformEffect createChannelsInFolder:]. This is called
// when FCP builds a new conform effect — i.e. whenever a new clip is placed on the
// timeline. For clips loaded from an existing project, the archived channel values
// overwrite our modified default after creation, so saved projects are unaffected.
//
// The conform type lives in the _chType ivar (CHChannelEnum) on FFHeConformEffect.
// Its strings array is ["Fit", "Fill", "None"] → int values 0, 1, 2.
static NSString * const kSpliceKitDefaultSpatialConformType = @"SpliceKitDefaultSpatialConformType";
static IMP sOrigCreateChannelsInFolder = NULL;
static BOOL sDefaultConformInstalled = NO;

NSString *SpliceKit_getDefaultSpatialConformType(void) {
    NSString *val = [[NSUserDefaults standardUserDefaults] stringForKey:kSpliceKitDefaultSpatialConformType];
    if (val && ([val isEqualToString:@"fit"] || [val isEqualToString:@"fill"] || [val isEqualToString:@"none"])) {
        return val;
    }
    return @"fit"; // default
}

void SpliceKit_setDefaultSpatialConformType(NSString *value) {
    if (!value) value = @"fit";
    value = [value lowercaseString];
    if (!([value isEqualToString:@"fit"] || [value isEqualToString:@"fill"] || [value isEqualToString:@"none"])) {
        SpliceKit_log(@"[DefaultConform] Invalid value '%@', ignoring (must be fit/fill/none)", value);
        return;
    }
    [[NSUserDefaults standardUserDefaults] setObject:value forKey:kSpliceKitDefaultSpatialConformType];
    if (![value isEqualToString:@"fit"]) {
        SpliceKit_installDefaultSpatialConformType();
    }
    SpliceKit_log(@"[DefaultConform] Set to '%@'", value);
}

// Map string type to CHChannelEnum integer value on FFHeConformEffect._chType.
// The channel's strings array is ["Fit", "Fill", "None"], so: 0 = Fit, 1 = Fill, 2 = None.
static int SpliceKit_conformTypeToInt(NSString *type) {
    if ([type isEqualToString:@"fill"]) return 1;
    if ([type isEqualToString:@"none"]) return 2;
    return 0; // "fit" default
}

// Swizzled -[FFHeConformEffect createChannelsInFolder:]
// Called when FCP builds a new conform effect for a clip. We let the original
// create the channels (including _chType with default "Fit"), then immediately
// override _chType's int value to the user's preference.
static void SpliceKit_swizzled_createChannelsInFolder(id self, SEL _cmd, id folder) {
    // Call original to create all channels normally
    ((void (*)(id, SEL, id))sOrigCreateChannelsInFolder)(self, _cmd, folder);

    NSString *conformType = SpliceKit_getDefaultSpatialConformType();
    if ([conformType isEqualToString:@"fit"]) return; // FCP default, nothing to change

    @try {
        id chType = [self valueForKey:@"_chType"];
        if (!chType) return;

        int targetInt = SpliceKit_conformTypeToInt(conformType);
        SEL setIntSel = NSSelectorFromString(@"setIntValue:");
        if ([chType respondsToSelector:setIntSel]) {
            ((void (*)(id, SEL, int))objc_msgSend)(chType, setIntSel, targetInt);
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[DefaultConform] Exception in createChannelsInFolder: swizzle: %@", e.reason);
    }
}

void SpliceKit_installDefaultSpatialConformType(void) {
    if (sDefaultConformInstalled) return;

    Class cls = objc_getClass("FFHeConformEffect");
    if (!cls) {
        SpliceKit_log(@"[DefaultConform] FFHeConformEffect class not found");
        return;
    }

    SEL sel = NSSelectorFromString(@"createChannelsInFolder:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        SpliceKit_log(@"[DefaultConform] -[FFHeConformEffect createChannelsInFolder:] not found");
        return;
    }

    sOrigCreateChannelsInFolder = method_setImplementation(m, (IMP)SpliceKit_swizzled_createChannelsInFolder);
    sDefaultConformInstalled = YES;
    SpliceKit_log(@"[DefaultConform] Swizzled -[FFHeConformEffect createChannelsInFolder:] (current: %@)",
                  SpliceKit_getDefaultSpatialConformType());
}

#pragma mark - Browser Clip Handlers
//
// Access clips in the event browser (source media, not timeline items).
//

// List clips available in the event browser
// The clips the browser shows for an event. Flexo leaves hidden owned clips out of displayOwnedClips.
static NSArray *SpliceKit_browserClipsInEvent(id event) {
    for (NSString *name in @[@"displayOwnedClips", @"ownedClips", @"childItems", @"items"]) {
        SEL selector = NSSelectorFromString(name);
        if (![event respondsToSelector:selector]) continue;
        id clips = ((id (*)(id, SEL))objc_msgSend)(event, selector);
        if ([clips isKindOfClass:[NSSet class]]) return [(NSSet *)clips allObjects];
        return [clips isKindOfClass:[NSArray class]] ? clips : @[];
    }
    return @[];
}

NSDictionary *SpliceKit_handleBrowserListClips(NSDictionary *params) {
    SpliceKit_QueryPage page;
    NSString *error = SpliceKit_parseQueryPage(params,
        QueryIndex | QueryEvent | QueryClass | QueryName | QueryDuration | QueryHandle, NO, NSUIntegerMax, &page);
    if (error) return @{@"error": error};

    NSString *nameFilter = params[@"name"];
    if (nameFilter && ![nameFilter isKindOfClass:[NSString class]]) return @{@"error": @"name must be a string"};
    nameFilter = nameFilter.lowercaseString;
    NSString *eventFilter = [params[@"event"] isKindOfClass:[NSString class]] ? [params[@"event"] lowercaseString] : nil;
    BOOL needsClipName = nameFilter.length > 0 || (page.fields & QueryName);
    BOOL needsEventName = eventFilter.length > 0 || (page.fields & QueryEvent);
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            // Get active library -> events -> clips
            id libs = SpliceKit_activeLibraries();
            if (![libs isKindOfClass:[NSArray class]] || [(NSArray *)libs count] == 0) {
                result = @{@"error": @"No active library"};
                return;
            }

            id library = [(NSArray *)libs firstObject];

            // Get events from library — events are FFFolder objects
            SEL eventsSel = NSSelectorFromString(@"events");
            if (![library respondsToSelector:eventsSel]) {
                result = @{@"error": @"Library does not respond to events"};
                return;
            }
            id events = ((id (*)(id, SEL))objc_msgSend)(library, eventsSel);
            if (![events isKindOfClass:[NSArray class]] || [(NSArray *)events count] == 0) {
                result = @{@"error": @"No events in library"};
                return;
            }

            NSMutableArray *allClips = [NSMutableArray array];
            NSUInteger clipIndex = 0;
            NSUInteger skip = page.offset;
            for (id event in (NSArray *)events) {
                @autoreleasepool {
                    NSString *eventName = @"";
                    if (needsEventName && [event respondsToSelector:@selector(displayName)]) {
                        eventName = ((id (*)(id, SEL))objc_msgSend)(event, @selector(displayName)) ?: @"";
                    }
                    if (eventFilter.length > 0 && ![[eventName lowercaseString] containsString:eventFilter]) continue;

                    NSArray *clipArray = SpliceKit_browserClipsInEvent(event);
                    NSUInteger clipCount = clipArray.count;
                    if (nameFilter.length == 0 && skip >= clipCount) {
                        skip -= clipCount;
                        clipIndex += clipCount;
                        continue;
                    }
                    NSUInteger first = 0;
                    if (nameFilter.length == 0) {
                        first = skip;
                        clipIndex += skip;
                        skip = 0;
                    }
                    for (NSUInteger i = first; i < clipCount && allClips.count < page.limit; i++) {
                        @autoreleasepool {
                            id clip = clipArray[i];
                            NSUInteger index = clipIndex++;
                            id name = nil;
                            if (needsClipName && [clip respondsToSelector:@selector(displayName)]) {
                                name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName)) ?: @"";
                            }
                            if (nameFilter.length > 0 && (![name isKindOfClass:[NSString class]] ||
                                ![[name lowercaseString] containsString:nameFilter])) continue;
                            if (skip > 0) { skip--; continue; }

                            NSMutableDictionary *info = [NSMutableDictionary dictionary];
                            if (page.fields & QueryIndex) info[@"index"] = @(index);
                            if (page.fields & QueryEvent) info[@"event"] = eventName;
                            if (page.fields & QueryClass) info[@"class"] = NSStringFromClass([clip class]);
                            if ((page.fields & QueryName) && name) info[@"name"] = name;
                            if (page.fields & QueryDuration) {
                                if ([clip respondsToSelector:@selector(duration)]) {
                                    SpliceKit_CMTime d = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(clip, @selector(duration));
                                    info[@"duration"] = SpliceKit_serializeCMTime(d);
                                } else {
                                    SEL rangeSel = @selector(clippedRange);
                                    if (![clip respondsToSelector:rangeSel]) rangeSel = @selector(unclippedRange);
                                    if ([clip respondsToSelector:rangeSel]) {
                                        SpliceKit_CMTimeRange r =
                                            ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(clip, rangeSel);
                                        info[@"duration"] = SpliceKit_serializeCMTime(r.duration);
                                    }
                                }
                            }
                            if (page.fields & QueryHandle) info[@"handle"] = SpliceKit_storeHandle(clip);
                            [allClips addObject:info];
                        }
                    }
                }
                if (allClips.count == page.limit) break;
            }

            result = @{@"clips": allClips, @"count": @(allClips.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to list browser clips"};
}

@protocol SpliceKit_MediaPasteboard
- (instancetype)initWithName:(NSString *)name;
- (BOOL)writeRangesOfMedia:(NSArray *)ranges options:(NSDictionary *)options;
@end

@protocol SpliceKit_PasteboardEditing
- (void)appendWithPasteboard:(NSString *)name trackType:(NSString *)trackType;
- (void)insertWithPasteboard:(NSString *)name backtimed:(BOOL)backtimed trackType:(NSString *)trackType;
- (void)anchorWithPasteboard:(NSString *)name backtimed:(BOOL)backtimed trackType:(NSString *)trackType;
@end

id SpliceKit_mediaRangeObject(id clip, SpliceKit_CMTimeRange range) {
    Class rangeClass = objc_getClass("FigTimeRangeAndObject");
    SEL selector = NSSelectorFromString(@"rangeAndObjectWithRange:andObject:");
    if (!clip || ![(id)rangeClass respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL, SpliceKit_CMTimeRange, id))objc_msgSend)((id)rangeClass, selector, range, clip);
}

// Items in the primary storyline, or the items connected to them.
static NSUInteger SpliceKit_placedItemCount(id timeline, BOOL connected) {
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id primary = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    if (![primary respondsToSelector:@selector(containedItems)]) return 0;
    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems));
    if (!connected) return items.count;

    NSUInteger count = 0;
    SEL anchoredSel = @selector(anchoredItems);
    for (id item in items) {
        if ([item respondsToSelector:anchoredSel]) {
            count += [((id (*)(id, SEL))objc_msgSend)(item, anchoredSel) count];
        }
    }
    return count;
}

// Final Cut Pro extends the storyline with a gap for each clip connected past its end, and rebuilds
// every anchor there each time. Returns the part of that gap needed before the last clip starts;
// Final Cut Pro adds the rest. Invalid when no gap is needed.
static CMTimeRange SpliceKit_gapBeforeLastConnectedClip(id timeline, id primary, NSArray *ranges) {
    SEL clippedSel = @selector(clippedRange), rangeSel = @selector(range);
    CMTime frame = SpliceKit_readEditTime(((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)),
                                          @selector(frameDuration));
    CMTime start = SpliceKit_readEditTime(timeline, @selector(playheadTime));
    if (!CMTIME_IS_NUMERIC(frame) || frame.value <= 0 || !CMTIME_IS_NUMERIC(start) ||
        ![primary respondsToSelector:clippedSel]) return kCMTimeRangeInvalid;
    CMTimeRange storyline = ((CMTimeRange (*)(id, SEL))STRET_MSG)(primary, clippedSel);
    CMTime end = CMTimeRangeGetEnd(storyline);
    if (!CMTIME_IS_NUMERIC(end) || CMTimeCompare(start, storyline.start) < 0 ||
        CMTimeCompare(start, end) > 0) return kCMTimeRangeInvalid;

    // Whole frames, rounded down: a gap that is too short is completed, one too long would remain.
    int64_t frames = 0;
    for (NSUInteger i = 0; i + 1 < ranges.count; i++) {
        if (![ranges[i] respondsToSelector:rangeSel]) return kCMTimeRangeInvalid;
        CMTime duration = ((CMTimeRange (*)(id, SEL))STRET_MSG)(ranges[i], rangeSel).duration;
        frames += CMTimeConvertScale(CMTimeMultiplyByRatio(duration, frame.timescale, (int32_t)frame.value),
                                     1, kCMTimeRoundingMethod_RoundTowardZero).value;
    }
    CMTime gap = CMTimeConvertScale(
        CMTimeSubtract(CMTimeAdd(start, CMTimeMake(frames * frame.value, frame.timescale)), end),
        frame.timescale, kCMTimeRoundingMethod_RoundTowardZero);
    gap.value -= gap.value % frame.value;
    return gap.value > 0 ? CMTimeRangeMake(end, gap) : kCMTimeRangeInvalid;
}

static void SpliceKit_connectPasteboard(id<SpliceKit_PasteboardEditing> editor, NSString *pasteboard,
                                        NSString *trackType, NSArray *ranges, NSUInteger expected) {
    id timeline = editor;
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id primary = [timeline respondsToSelector:@selector(rootItem)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
    SEL gapSel = @selector(insertGap:ofDuration:rootItem:);
    SEL beginSel = @selector(actionBegin:animationHint:deferUpdates:);
    SEL endSel = @selector(actionEnd:save:error:);
    CMTimeRange gap = primary && [sequence respondsToSelector:gapSel] &&
        [sequence respondsToSelector:beginSel] && [sequence respondsToSelector:endSel]
        ? SpliceKit_gapBeforeLastConnectedClip(timeline, primary, ranges) : kCMTimeRangeInvalid;
    if (!CMTIMERANGE_IS_VALID(gap)) {
        [editor anchorWithPasteboard:pasteboard backtimed:NO trackType:trackType];
        return;
    }

    NSString *name = @"Connect to Primary Storyline";
    BOOL placed = NO;
    ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(sequence, beginSel, name, nil, YES);
    @try {
        ((BOOL (*)(id, SEL, CMTime, CMTime, id))objc_msgSend)(sequence, gapSel, gap.start, gap.duration, primary);
        [editor anchorWithPasteboard:pasteboard backtimed:NO trackType:trackType];
        placed = SpliceKit_placedItemCount(timeline, YES) >= expected;
    } @finally {
        ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(sequence, endSel, name, placed, nil);
    }
}

// Place every range with one native edit, so any number of clips is one undo step.
// A private pasteboard leaves the user's clipboard alone.
NSString *SpliceKit_placeMediaRanges(id timeline, NSArray *ranges,
                                            SpliceKit_MediaPlacement placement, NSString *trackType) {
    SEL editSel = placement == SpliceKit_MediaPlacementAppend ? @selector(appendWithPasteboard:trackType:)
        : placement == SpliceKit_MediaPlacementInsert ? @selector(insertWithPasteboard:backtimed:trackType:)
        : @selector(anchorWithPasteboard:backtimed:trackType:);
    if (![timeline respondsToSelector:editSel]) {
        return [NSString stringWithFormat:@"Timeline does not support %@", NSStringFromSelector(editSel)];
    }

    NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
    @try {
        id<SpliceKit_MediaPasteboard> media =
            [(id<SpliceKit_MediaPasteboard>)[objc_getClass("FFPasteboard") alloc] initWithName:pasteboard.name];
        if (![media writeRangesOfMedia:ranges options:nil]) {
            return @"Final Cut Pro could not write the clips to a pasteboard";
        }

        BOOL connected = placement == SpliceKit_MediaPlacementConnect;
        NSUInteger expected = SpliceKit_placedItemCount(timeline, connected) + ranges.count;
        id<SpliceKit_PasteboardEditing> editor = timeline;
        switch (placement) {
            case SpliceKit_MediaPlacementAppend:
                [editor appendWithPasteboard:pasteboard.name trackType:trackType];
                break;
            case SpliceKit_MediaPlacementInsert:
                [editor insertWithPasteboard:pasteboard.name backtimed:NO trackType:trackType];
                break;
            case SpliceKit_MediaPlacementConnect:
                SpliceKit_connectPasteboard(editor, pasteboard.name, trackType, ranges, expected);
                break;
        }
        // An insert inside a clip also splits it, so the count can exceed the expectation.
        if (SpliceKit_spinUntil(0.75, ^BOOL{
            return SpliceKit_placedItemCount(timeline, connected) >= expected;
        })) return nil;

        for (NSWindow *window in NSApp.windows) {
            if (!window.attachedSheet) continue;
            return @"Final Cut Pro is waiting for an answer in a dialog, such as the project settings for a "
                   @"nonstandard video size. Close it, set the project's format, and try again.";
        }
        return @"Final Cut Pro did not add the clips to the timeline";
    } @finally {
        [pasteboard releaseGlobally];
    }
}

// Clips in the order browser.listClips numbers them.
static NSArray *SpliceKit_browserClipsInFirstLibrary(void) {
    NSMutableArray *clips = [NSMutableArray array];
    id libraries = SpliceKit_activeLibraries();
    id library = [libraries isKindOfClass:[NSArray class]] ? [(NSArray *)libraries firstObject] : nil;
    if (![library respondsToSelector:@selector(events)]) return clips;
    for (id event in ((id (*)(id, SEL))objc_msgSend)(library, @selector(events))) {
        [clips addObjectsFromArray:SpliceKit_browserClipsInEvent(event)];
    }
    return clips;
}

static id SpliceKit_resolveBrowserClip(NSDictionary *spec, NSArray * __strong *browserClips) {
    id clip = spec[@"handle"] ? SpliceKit_resolveHandle(spec[@"handle"]) : nil;
    NSNumber *index = spec[@"index"];
    NSString *name = spec[@"name"];
    if (clip || (!index && !name)) return clip;

    if (!*browserClips) *browserClips = SpliceKit_browserClipsInFirstLibrary();
    if (index && index.integerValue >= 0 && index.unsignedIntegerValue < (*browserClips).count) {
        return (*browserClips)[index.unsignedIntegerValue];
    }
    if (!name) return nil;
    for (id candidate in *browserClips) {
        if ([SpliceKit_displayNameForItem(candidate) localizedCaseInsensitiveContainsString:name]) return candidate;
    }
    return nil;
}

// `start` and `end` are optional seconds from the beginning of the clip.
static id SpliceKit_browserMediaRange(id clip, NSDictionary *spec, NSString **outError) {
    SpliceKit_CMTimeRange range = SpliceKit_clipRangeForItem(clip);
    if (range.duration.timescale <= 0 || range.duration.value <= 0) {
        *outError = @"Clip has no media range";
        return nil;
    }
    if (spec[@"start"] || spec[@"end"]) {
        double duration = (double)range.duration.value / range.duration.timescale;
        double start = [spec[@"start"] doubleValue];
        double end = spec[@"end"] ? [spec[@"end"] doubleValue] : duration;
        if (!(start >= 0.0 && end > start && end <= duration + 0.001)) {
            *outError = [NSString stringWithFormat:@"start and end must be within the clip (0 to %.3f seconds)", duration];
            return nil;
        }
        range.duration = SpliceKit_makeCMTimeWithTimescale(MIN(end, duration) - start, range.duration.timescale);
        range.start = SpliceKit_addSecondsToCMTime(range.start, start);
    }
    id mediaRange = SpliceKit_mediaRangeObject(clip, range);
    if (!mediaRange) *outError = @"FigTimeRangeAndObject unavailable";
    return mediaRange;
}

// Place one clip (handle, index or name) or, with `clips`, several in order as one edit.
static NSDictionary *SpliceKit_handleBrowserPlaceClip(NSDictionary *params,
                                                      SpliceKit_MediaPlacement placement,
                                                      NSString *actionName) {
    NSArray *specs = params[@"clips"] ?: @[params ?: @{}];
    if (![specs isKindOfClass:[NSArray class]] || specs.count == 0) {
        return @{@"error": @"clips must be a non-empty array of {handle, index or name, start?, end?}"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Resolve everything first: a bad entry must not leave a partial edit.
            NSMutableArray *ranges = [NSMutableArray arrayWithCapacity:specs.count];
            NSArray *browserClips = nil;
            id firstClip = nil;
            for (NSUInteger i = 0; i < specs.count; i++) {
                NSDictionary *spec = specs[i];
                NSString *error = nil;
                id clip = [spec isKindOfClass:[NSDictionary class]]
                    ? SpliceKit_resolveBrowserClip(spec, &browserClips) : nil;
                id range = clip ? SpliceKit_browserMediaRange(clip, spec, &error) : nil;
                if (!range) {
                    error = error ?: @"Clip not found. Provide handle, index, or name.";
                    result = @{@"error": params[@"clips"]
                        ? [NSString stringWithFormat:@"clips[%lu]: %@", (unsigned long)i, error] : error};
                    return;
                }
                if (!firstClip) firstClip = clip;
                [ranges addObject:range];
            }

            id timelineModule = SpliceKit_getActiveTimelineModule();
            if (!timelineModule) {
                result = @{@"error": @"No active timeline module. Is a project open?"};
                return;
            }
            SpliceKit_sendTimelineSimpleAction(timelineModule, @"deselectAll:");
            SEL rangesSel = @selector(selectedRangesOfMedia);
            if ([timelineModule respondsToSelector:@selector(selectedItems)] &&
                [timelineModule respondsToSelector:rangesSel]) {
                SpliceKit_spinUntil(0.05, ^BOOL{
                    id items = ((id (*)(id, SEL))objc_msgSend)(timelineModule, @selector(selectedItems));
                    id selected = ((id (*)(id, SEL))objc_msgSend)(timelineModule, rangesSel);
                    return [items count] == 0 && [selected count] == 0;
                });
            }

            NSString *error = SpliceKit_placeMediaRanges(timelineModule, ranges, placement, @"all");
            result = error ? @{@"error": error} : @{
                @"status": @"ok",
                @"action": actionName,
                @"clip": SpliceKit_displayNameForItem(firstClip),
                @"count": @(ranges.count),
                @"placementVerified": @YES,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to place browser clip"};
}

// Append clips from the event browser to the timeline
NSDictionary *SpliceKit_handleBrowserAppendClip(NSDictionary *params) {
    return SpliceKit_handleBrowserPlaceClip(params, SpliceKit_MediaPlacementAppend, @"appendToStoryline");
}

// Insert clips from the event browser at the current playhead
NSDictionary *SpliceKit_handleBrowserInsertClip(NSDictionary *params) {
    return SpliceKit_handleBrowserPlaceClip(params, SpliceKit_MediaPlacementInsert, @"insertAtPlayhead");
}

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
    id pathsAny = params[@"paths"];
    NSString *single = [params[@"path"] isKindOfClass:[NSString class]] ? params[@"path"] : nil;
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    if ([pathsAny isKindOfClass:[NSArray class]]) {
        for (id p in (NSArray *)pathsAny) {
            if ([p isKindOfClass:[NSString class]] && [(NSString *)p length]) [paths addObject:p];
        }
    }
    if (single) [paths addObject:single];
    if (paths.count == 0) {
        return @{@"error": @"No paths provided. Pass `paths` (array of absolute file paths) or `path` (single)."};
    }

    NSString *libHint = [params[@"library"] isKindOfClass:[NSString class]] ? params[@"library"] : nil;
    NSString *eventHint = [params[@"event"] isKindOfClass:[NSString class]] ? params[@"event"] : nil;
    NSNumber *manageNum = [params[@"manageFileType"] isKindOfClass:[NSNumber class]] ? params[@"manageFileType"] : nil;
    int manageFileType = manageNum ? [manageNum intValue] : 0;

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

            NSMutableArray *imported = [NSMutableArray array];
            NSMutableArray *skipped = [NSMutableArray array];
            SEL newClipSel = NSSelectorFromString(@"newClipFromURL:manageFileType:");
            SEL addOwnedSel = NSSelectorFromString(@"addOwnedClipsObject:");

            for (NSString *path in paths) {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    [skipped addObject:@{@"path": path, @"reason": @"file not found"}];
                    continue;
                }
                NSURL *url = [NSURL fileURLWithPath:path];
                id clip = nil;
                if ([project respondsToSelector:newClipSel]) {
                    clip = ((id (*)(id, SEL, id, int))objc_msgSend)(project, newClipSel, url, manageFileType);
                }
                if (!clip) {
                    [skipped addObject:@{@"path": path, @"reason": @"newClipFromURL returned nil (unsupported format or invalid source?)"}];
                    continue;
                }
                if ([project respondsToSelector:addOwnedSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(project, addOwnedSel, clip);
                }
                NSString *displayName = nil;
                if ([clip respondsToSelector:@selector(displayName)]) {
                    displayName = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
                }
                NSString *handle = SpliceKit_storeHandle(clip);
                [imported addObject:@{
                    @"path": path,
                    @"handle": handle ?: @"",
                    @"name": displayName ?: @"",
                }];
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

NSDictionary *SpliceKit_handleBrowserConnectClip(NSDictionary *params) {
    return SpliceKit_handleBrowserPlaceClip(params, SpliceKit_MediaPlacementConnect, @"connectAbovePlayhead");
}
