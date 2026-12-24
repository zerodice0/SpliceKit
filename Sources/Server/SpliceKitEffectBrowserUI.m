//
//  SpliceKitEffectBrowserUI.m
//  Dragging effects as adjustment clips, and favorites in the effect browser.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Effect Drag as Adjustment Clip

// When a video filter is dragged from the Effects Browser to empty timeline space
// (above/below clips), create an adjustment clip with that effect instead of rejecting.
// connectAdjustmentClip: gives us the right drop placement, but during a drag the
// active-browser selection is unreliable, so we capture the dragged effect ID
// ourselves and apply/rename the new clip after it is created.
static NSString * const kSpliceKitEffectDragAsAdjustmentClip = @"SpliceKitEffectDragAsAdjustmentClip";
static BOOL sEffectDropOnEmptySpace = NO;
static IMP sOrigValidateEffectsDrop = NULL;
static IMP sOrigTLKPerformDragOp = NULL;
static IMP sOrigKeyWindowActiveModule = NULL;
static NSString *sDraggedEffectID = nil;
static NSString *sDraggedEffectName = nil;
static NSString *sEffectDragKeyWindowSelectedEffectID = nil;
static BOOL sEffectDragInstallRetryScheduled = NO;
static NSInteger sEffectDragInstallAttempts = 0;

static void SpliceKit_scheduleEffectDragInstallRetry(void);

@interface SpliceKitEffectDragModuleProxy : NSProxy {
    id _target;
}
+ (instancetype)proxyWithTarget:(id)target;
- (id)selectedEffectID;
@end

@implementation SpliceKitEffectDragModuleProxy

+ (instancetype)proxyWithTarget:(id)target {
    SpliceKitEffectDragModuleProxy *proxy = [SpliceKitEffectDragModuleProxy alloc];
    proxy->_target = target;
    return proxy;
}

- (id)selectedEffectID {
    return sEffectDragKeyWindowSelectedEffectID;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    if (selector == @selector(selectedEffectID)) {
        return [NSMethodSignature signatureWithObjCTypes:"@@:"];
    }
    return _target ? [_target methodSignatureForSelector:selector]
                   : [NSObject instanceMethodSignatureForSelector:@selector(init)];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    if (_target) {
        [invocation invokeWithTarget:_target];
    }
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    return aSelector == @selector(selectedEffectID) || [_target respondsToSelector:aSelector];
}

- (Class)class {
    return _target ? [_target class] : [NSObject class];
}

- (BOOL)isKindOfClass:(Class)aClass {
    return _target ? [_target isKindOfClass:aClass] : [super isKindOfClass:aClass];
}

- (NSString *)description {
    return _target ? [_target description] : @"<SpliceKitEffectDragModuleProxy>";
}

@end

static id SpliceKit_swizzled_keyWindowActiveModule(id self, SEL _cmd) {
    id original = sOrigKeyWindowActiveModule
        ? ((id (*)(id, SEL))sOrigKeyWindowActiveModule)(self, _cmd)
        : nil;

    if (sEffectDragKeyWindowSelectedEffectID.length > 0) {
        return [SpliceKitEffectDragModuleProxy proxyWithTarget:original];
    }

    return original;
}

static void SpliceKit_clearDraggedEffectState(void) {
    sEffectDropOnEmptySpace = NO;
    sDraggedEffectID = nil;
    sDraggedEffectName = nil;
}

BOOL SpliceKit_isEffectDragAsAdjustmentClipEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id storedValue = [defaults objectForKey:kSpliceKitEffectDragAsAdjustmentClip];
    if (!storedValue) {
        return YES;
    }
    return [defaults boolForKey:kSpliceKitEffectDragAsAdjustmentClip];
}

void SpliceKit_setEffectDragAsAdjustmentClipEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kSpliceKitEffectDragAsAdjustmentClip];
    if (enabled) {
        SpliceKit_log(@"[EffectDrag] Enabled");
        SpliceKit_installEffectDragAsAdjustmentClip();
    } else {
        SpliceKit_log(@"[EffectDrag] Disabled");
        sEffectDragKeyWindowSelectedEffectID = nil;
        SpliceKit_clearDraggedEffectState();
    }
}

static Class SpliceKit_findLoadedClassNamed(const char *wantedName) {
    if (!wantedName) return Nil;

    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return Nil;

    Class foundClass = Nil;
    for (unsigned int i = 0; i < classCount; i++) {
        const char *className = class_getName(classes[i]);
        if (className && strcmp(className, wantedName) == 0) {
            foundClass = classes[i];
            break;
        }
    }

    free(classes);
    return foundClass;
}

static NSArray *SpliceKit_effectDragSelectedItems(id timelineModule) {
    if (!timelineModule) return nil;

    SEL selSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if (![timelineModule respondsToSelector:selSel]) return nil;

    id selected = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timelineModule, selSel, NO, NO);
    return [selected isKindOfClass:[NSArray class]] ? [(NSArray *)selected copy] : nil;
}

static NSArray *SpliceKit_effectDragContainedItems(id timelineModule) {
    if (!timelineModule) return nil;

    SEL seqSel = NSSelectorFromString(@"sequence");
    id sequence = [timelineModule respondsToSelector:seqSel]
        ? ((id (*)(id, SEL))objc_msgSend)(timelineModule, seqSel)
        : nil;
    if (!sequence) return nil;

    id itemsSource = nil;
    if ([sequence respondsToSelector:@selector(primaryObject)]) {
        id primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        if (primaryObj && [primaryObj respondsToSelector:@selector(containedItems)]) {
            itemsSource = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
        }
    }
    if (!itemsSource && [sequence respondsToSelector:@selector(containedItems)]) {
        itemsSource = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(containedItems));
    }

    return [itemsSource isKindOfClass:[NSArray class]] ? [(NSArray *)itemsSource copy] : nil;
}

static NSSet *SpliceKit_effectDragPointerSet(NSArray *objects) {
    NSMutableSet *result = [NSMutableSet setWithCapacity:objects.count];
    for (id object in objects) {
        if (object) {
            [result addObject:[NSValue valueWithNonretainedObject:object]];
        }
    }
    return result;
}

static BOOL SpliceKit_effectDragLooksLikeAdjustmentClip(id clip) {
    if (!clip) return NO;

    NSString *className = NSStringFromClass([clip class]) ?: @"";
    if ([className localizedCaseInsensitiveContainsString:@"adjust"]) {
        return YES;
    }

    if ([clip respondsToSelector:@selector(displayName)]) {
        id name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
        if ([name isKindOfClass:[NSString class]] &&
            [(NSString *)name localizedCaseInsensitiveContainsString:@"adjustment"]) {
            return YES;
        }
    }

    return NO;
}

static void SpliceKit_effectDragExtractEffectInfo(
    id pasteboard, id timelineModule, NSString **outEffectID, NSString **outEffectName)
{
    NSString *effectID = nil;
    NSString *effectName = nil;

    if (pasteboard && timelineModule) {
        SEL seqSel = NSSelectorFromString(@"sequence");
        id sequence = [timelineModule respondsToSelector:seqSel]
            ? ((id (*)(id, SEL))objc_msgSend)(timelineModule, seqSel)
            : nil;
        SEL newMediaSel = NSSelectorFromString(@"newMediaWithSequence:fromURL:options:");
        if (sequence && [pasteboard respondsToSelector:newMediaSel]) {
            id items = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
                pasteboard, newMediaSel, sequence, nil, nil);
            for (id item in items) {
                id object = item;
                SEL objectSel = NSSelectorFromString(@"object");
                if ([item respondsToSelector:objectSel]) {
                    id inner = ((id (*)(id, SEL))objc_msgSend)(item, objectSel);
                    if (inner) object = inner;
                }
                if ([object respondsToSelector:@selector(effectID)]) {
                    id resolvedEffectID = ((id (*)(id, SEL))objc_msgSend)(object, @selector(effectID));
                    if ([resolvedEffectID isKindOfClass:[NSString class]] &&
                        [(NSString *)resolvedEffectID length] > 0) {
                        effectID = resolvedEffectID;
                        break;
                    }
                }
            }
        }
    }

    if (effectID) {
        Class ffEffect = objc_getClass("FFEffect");
        if (ffEffect && [ffEffect respondsToSelector:@selector(displayNameForEffectID:)]) {
            id displayName = ((id (*)(id, SEL, id))objc_msgSend)(
                (id)ffEffect, @selector(displayNameForEffectID:), effectID);
            if ([displayName isKindOfClass:[NSString class]] && [(NSString *)displayName length] > 0) {
                effectName = displayName;
            }
        }
    }

    if (outEffectID) *outEffectID = effectID;
    if (outEffectName) *outEffectName = effectName;
}

id SpliceKit_effectDragVideoEffectsTarget(id clip) {
    if (!clip) return nil;

    SEL veSel = NSSelectorFromString(@"videoEffects");
    if ([clip respondsToSelector:veSel]) {
        id videoEffects = ((id (*)(id, SEL))objc_msgSend)(clip, veSel);
        if (videoEffects) return videoEffects;
    }

    SEL toolSel = NSSelectorFromString(@"representedToolObject");
    if ([clip respondsToSelector:toolSel]) {
        id toolObj = ((id (*)(id, SEL))objc_msgSend)(clip, toolSel);
        if (toolObj && [toolObj respondsToSelector:veSel]) {
            return ((id (*)(id, SEL))objc_msgSend)(toolObj, veSel);
        }
    }

    return nil;
}

static BOOL SpliceKit_effectDragClipHasEffectID(id clip, NSString *effectID) {
    if (!clip || effectID.length == 0) return NO;

    SEL effectsSel = NSSelectorFromString(@"effects");
    if (![clip respondsToSelector:effectsSel]) return NO;

    id effects = ((id (*)(id, SEL))objc_msgSend)(clip, effectsSel);
    if (![effects isKindOfClass:[NSArray class]]) return NO;

    for (id effect in (NSArray *)effects) {
        if ([effect respondsToSelector:@selector(effectID)]) {
            id existingID = ((id (*)(id, SEL))objc_msgSend)(effect, @selector(effectID));
            if ([existingID isKindOfClass:[NSString class]] &&
                [(NSString *)existingID isEqualToString:effectID]) {
                return YES;
            }
        }
    }

    return NO;
}

static id SpliceKit_effectDragFindCreatedClip(
    id timelineModule, NSArray *itemsBefore, NSArray *selectedBefore)
{
    NSSet *selectedBeforePointers = SpliceKit_effectDragPointerSet(selectedBefore ?: @[]);
    NSArray *selectedAfter = SpliceKit_effectDragSelectedItems(timelineModule) ?: @[];

    id firstNewSelected = nil;
    for (id item in selectedAfter) {
        if (![selectedBeforePointers containsObject:[NSValue valueWithNonretainedObject:item]]) {
            if (SpliceKit_effectDragLooksLikeAdjustmentClip(item)) {
                return item;
            }
            if (!firstNewSelected) firstNewSelected = item;
        }
    }

    NSSet *beforePointers = SpliceKit_effectDragPointerSet(itemsBefore ?: @[]);
    NSArray *itemsAfter = SpliceKit_effectDragContainedItems(timelineModule) ?: @[];
    id firstNewItem = nil;
    for (id item in itemsAfter) {
        if (![beforePointers containsObject:[NSValue valueWithNonretainedObject:item]]) {
            if (SpliceKit_effectDragLooksLikeAdjustmentClip(item)) {
                return item;
            }
            if (!firstNewItem) firstNewItem = item;
        }
    }

    if (firstNewSelected) return firstNewSelected;
    if (firstNewItem) return firstNewItem;

    if ([selectedAfter respondsToSelector:@selector(firstObject)]) {
        return [selectedAfter firstObject];
    }
    return nil;
}

// Swizzled -[FFAnchoredTimelineModule _validateEffectsDrop:onItem:atIndex:]
// Original rejects drops when item is the root (empty space). We accept those
// for video filters so the user gets a green "+" cursor.
static unsigned long long SpliceKit_swizzled_validateEffectsDrop(
    id self, SEL _cmd, id pasteboard, id item, long long index)
{
    unsigned long long result = ((unsigned long long (*)(id, SEL, id, id, long long))
        sOrigValidateEffectsDrop)(self, _cmd, pasteboard, item, index);

    if (!SpliceKit_isEffectDragAsAdjustmentClipEnabled()) {
        SpliceKit_clearDraggedEffectState();
        return result;
    }

    if (result != 0) {
        // Original accepted (drop on a valid clip) — normal behavior
        SpliceKit_clearDraggedEffectState();
        return result;
    }

    // Original rejected. Check if this is a video filter over empty space.
    SEL hasTypeSel = NSSelectorFromString(@"hasEffectsWithType:");
    if (![pasteboard respondsToSelector:hasTypeSel]) {
        SpliceKit_clearDraggedEffectState();
        return 0;
    }
    BOOL hasVideoFilter = ((BOOL (*)(id, SEL, id))objc_msgSend)(
        pasteboard, hasTypeSel, @"effect.video.filter");
    if (!hasVideoFilter) {
        SpliceKit_clearDraggedEffectState();
        return 0;
    }

    // Check if item is the root item (empty timeline space)
    SEL rootSel = NSSelectorFromString(@"rootItem");
    if (![self respondsToSelector:rootSel]) {
        SpliceKit_clearDraggedEffectState();
        return 0;
    }
    id rootItem = ((id (*)(id, SEL))objc_msgSend)(self, rootSel);
    if (item != rootItem) {
        SpliceKit_clearDraggedEffectState();
        return 0;
    }

    NSString *effectID = nil;
    NSString *effectName = nil;
    SpliceKit_effectDragExtractEffectInfo(pasteboard, self, &effectID, &effectName);

    // Accept the drop — we'll create an adjustment clip in performDragOperation:
    sEffectDropOnEmptySpace = YES;
    sDraggedEffectID = [effectID copy];
    sDraggedEffectName = [effectName copy];
    SpliceKit_log(@"[EffectDrag] Accepting empty-space drop for %@ (%@) at index %lld",
                  sDraggedEffectName ?: @"<unknown effect>",
                  sDraggedEffectID ?: @"<no effect id>",
                  index);
    return 1; // NSDragOperationCopy
}

// Swizzled -[TLKTimelineView performDragOperation:]
// Intercepts the drop before FCP's normal handling. When our flag is set,
// temporarily overrides NSApp.keyWindowActiveModule.selectedEffectID so
// connectAdjustmentClip: takes FCP's normal "effect browser selection" path.
static char SpliceKit_swizzled_TLKPerformDragOp(id self, SEL _cmd, id draggingInfo) {
    if (!SpliceKit_isEffectDragAsAdjustmentClipEnabled()) {
        SpliceKit_clearDraggedEffectState();
        goto fallback;
    }

    if (sEffectDropOnEmptySpace) {
        id timelineModule = SpliceKit_getActiveTimelineModule();
        if (!timelineModule) {
            SpliceKit_clearDraggedEffectState();
            goto fallback;
        }

        NSString *effectID = [sDraggedEffectID copy];
        NSString *effectName = [sDraggedEffectName copy];
        if (effectID.length == 0) {
            id handlerPb = nil;
            @try { handlerPb = [timelineModule valueForKey:@"handlerPasteboard"]; } @catch (NSException *e) {}
            SpliceKit_effectDragExtractEffectInfo(handlerPb, timelineModule, &effectID, &effectName);
        }

        SpliceKit_log(@"[EffectDrag] Creating adjustment clip with effect: %@ (%@)",
                      effectName ?: @"<none>", effectID ?: @"<none>");

        // Step 1: Create the adjustment clip at the validated drop position.
        SEL adjSel = NSSelectorFromString(@"connectAdjustmentClip:");
        if (![timelineModule respondsToSelector:adjSel]) {
            SpliceKit_clearDraggedEffectState();
            goto fallback;
        }
        if (effectID.length > 0) {
            sEffectDragKeyWindowSelectedEffectID = [effectID copy];
        }
        ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, adjSel, nil);
        sEffectDragKeyWindowSelectedEffectID = nil;

        // FCP's native path should have applied the effect and set the clip name.
        SpliceKit_clearDraggedEffectState();
        return 1; // YES — drop handled
    }

fallback:
    if (!sOrigTLKPerformDragOp) {
        return 0;
    }
    return ((char (*)(id, SEL, id))sOrigTLKPerformDragOp)(self, _cmd, draggingInfo);
}

static void SpliceKit_scheduleEffectDragInstallRetry(void) {
    if ((sOrigValidateEffectsDrop && sOrigTLKPerformDragOp) || sEffectDragInstallRetryScheduled) {
        return;
    }
    if (sEffectDragInstallAttempts >= 30) {
        if (sEffectDragInstallAttempts == 30) {
            SpliceKit_log(@"[EffectDrag] Giving up on swizzle install after %ld attempts",
                          (long)sEffectDragInstallAttempts);
            sEffectDragInstallAttempts++;
        }
        return;
    }

    sEffectDragInstallRetryScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        sEffectDragInstallRetryScheduled = NO;
        sEffectDragInstallAttempts++;
        SpliceKit_installEffectDragSwizzlesNow();
    });
}

void SpliceKit_installEffectDragSwizzlesNow(void) {
    // Use async dispatch to avoid deadlocking the bridge when the main thread
    // is busy (e.g., loading CompressorKit during startup). The swizzles will
    // be installed on the next main thread run loop iteration.
    if (sOrigValidateEffectsDrop && sOrigTLKPerformDragOp) return; // Already installed
    SpliceKit_executeOnMainThreadAsync(^{
        // Wrap in safeInstall — the getActiveTimelineModule() call can crash on
        // platforms where the editor container class layout has changed.
        SpliceKit_safeInstall("EffectDragSwizzles", ^{
            if (sOrigValidateEffectsDrop && sOrigTLKPerformDragOp) {
                sEffectDragInstallRetryScheduled = NO;
                return;
            }

            Class tlmClass = Nil;
            Class tlkClass = Nil;

            id activeModule = SpliceKit_getActiveTimelineModule();
            if (activeModule) {
                tlmClass = [activeModule class];
                SEL tvSel = NSSelectorFromString(@"timelineView");
                if ([activeModule respondsToSelector:tvSel]) {
                    id timelineView = ((id (*)(id, SEL))objc_msgSend)(activeModule, tvSel);
                    if (timelineView) {
                        tlkClass = [timelineView class];
                    }
                }
            }

            if (!tlmClass) tlmClass = SpliceKit_findLoadedClassNamed("FFAnchoredTimelineModule");
            if (!tlkClass) tlkClass = SpliceKit_findLoadedClassNamed("TLKTimelineView");

            if (!tlmClass || !tlkClass) {
                if (sEffectDragInstallAttempts == 0) {
                    SpliceKit_log(@"[EffectDrag] Timeline classes not available yet; waiting to install swizzles");
                }
                SpliceKit_scheduleEffectDragInstallRetry();
                return;
            }

            SEL valSel = NSSelectorFromString(@"_validateEffectsDrop:onItem:atIndex:");
            Method valMethod = class_getInstanceMethod(tlmClass, valSel);
            if (!sOrigValidateEffectsDrop && valMethod) {
                sOrigValidateEffectsDrop = method_setImplementation(
                    valMethod, (IMP)SpliceKit_swizzled_validateEffectsDrop);
                SpliceKit_log(@"[EffectDrag] Swizzled -[%@ _validateEffectsDrop:onItem:atIndex:]",
                              NSStringFromClass(tlmClass));
            }

            SEL perfSel = @selector(performDragOperation:);
            Method perfMethod = class_getInstanceMethod(tlkClass, perfSel);
            if (!sOrigTLKPerformDragOp && perfMethod) {
                sOrigTLKPerformDragOp = method_setImplementation(
                    perfMethod, (IMP)SpliceKit_swizzled_TLKPerformDragOp);
                SpliceKit_log(@"[EffectDrag] Swizzled -[%@ performDragOperation:]",
                              NSStringFromClass(tlkClass));
            }

            Class appClass = [NSApplication class];
            SEL keyWindowActiveModuleSel = NSSelectorFromString(@"keyWindowActiveModule");
            Method keyWindowActiveModuleMethod = class_getInstanceMethod(appClass, keyWindowActiveModuleSel);
            if (!sOrigKeyWindowActiveModule && keyWindowActiveModuleMethod) {
                sOrigKeyWindowActiveModule = method_setImplementation(
                    keyWindowActiveModuleMethod, (IMP)SpliceKit_swizzled_keyWindowActiveModule);
                SpliceKit_log(@"[EffectDrag] Swizzled -[NSApplication keyWindowActiveModule]");
            }

            if (!sOrigValidateEffectsDrop || !sOrigTLKPerformDragOp || !sOrigKeyWindowActiveModule) {
                SpliceKit_log(@"[EffectDrag] Waiting for swizzles: validate=%@ perform=%@ keyWindowActiveModule=%@",
                              sOrigValidateEffectsDrop ? @"ok" : @"missing",
                              sOrigTLKPerformDragOp ? @"ok" : @"missing",
                              sOrigKeyWindowActiveModule ? @"ok" : @"missing");
                SpliceKit_scheduleEffectDragInstallRetry();
                return;
            }

            sEffectDragInstallRetryScheduled = NO;
            sEffectDragInstallAttempts = 0;
        });
    });
}

void SpliceKit_installEffectDragAsAdjustmentClip(void) {
    if (!SpliceKit_isEffectDragAsAdjustmentClipEnabled()) {
        SpliceKit_log(@"[EffectDrag] Install skipped because option is disabled");
        return;
    }
    SpliceKit_log(@"[EffectDrag] Scheduling install");
    SpliceKit_executeOnMainThreadAsync(^{
        SpliceKit_installEffectDragSwizzlesNow();
    });
}

#pragma mark - Effect Browser Favorites (context menu)

// Swizzle -[FFEffectLibraryItemView menu] to add "Add to Favorites" / "Remove from Favorites"
// This uses FCP's built-in favorites API (FFEffect favoriteEffectIDs:video:filterUnregisteredEffects:)
static IMP sOrigEffectLibraryItemViewMenu = NULL;
static BOOL sEffectFavoritesSwizzleInstalled = NO;

static id SpliceKit_swizzled_effectLibraryItemViewMenu(id self, SEL _cmd) {
    // Call original
    id menu = ((id (*)(id, SEL))sOrigEffectLibraryItemViewMenu)(self, _cmd);

    @try {
        // Get the effect item and its effectID
        id effectItem = ((id (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(@"effectItem"));
        if (!effectItem) return menu;

        id effectID = ((id (*)(id, SEL))objc_msgSend)(effectItem, NSSelectorFromString(@"effectID"));
        if (!effectID) return menu;

        // Create menu if nil (consumer UI returns nil)
        if (!menu) {
            Class menuClass = NSClassFromString(@"LKMenu") ?: [NSMenu class];
            menu = [[menuClass alloc] initWithTitle:@""];
        }

        // Determine effect type (video or audio) for the favorites API
        Class ffEffectClass = NSClassFromString(@"FFEffect");
        if (!ffEffectClass) return menu;

        SEL typeSel = @selector(effectTypeForEffectID:);
        id effectType = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffectClass, typeSel, effectID);

        BOOL isAudio = effectType && [effectType isEqualToString:@"effect.audio.effect"];
        BOOL isVideo = effectType && ([effectType isEqualToString:@"effect.video.filter"] ||
                       [effectType isEqualToString:@"effect.video.transition"] ||
                       [effectType isEqualToString:@"effect.video.title"] ||
                       [effectType isEqualToString:@"effect.video.generator"]);

        if (!isAudio && !isVideo) return menu;

        // Check if already favorited
        NSArray *favorites = ((id (*)(id, SEL, BOOL, BOOL, BOOL))objc_msgSend)(
            (id)ffEffectClass, NSSelectorFromString(@"favoriteEffectIDs:video:filterUnregisteredEffects:"),
            NO, isVideo, NO);
        BOOL isFavorite = [favorites containsObject:effectID];

        // Add separator before our items
        if ([menu numberOfItems] > 0) {
            [menu addItem:[NSMenuItem separatorItem]];
        }

        // Add the favorite/unfavorite menu item
        if (isFavorite) {
            NSString *title = isAudio ? @"Remove from Audio Favorites" : @"Remove from Favorites";
            SEL action = isAudio
                ? NSSelectorFromString(@"removeFavoriteAudioEffect:")
                : NSSelectorFromString(@"removeFavoriteVideoEffect:");
            [menu addItemWithTitle:title action:action keyEquivalent:@""];
        } else {
            NSString *title = isAudio ? @"Add to Audio Favorites" : @"Add to Favorites";
            SEL action = isAudio
                ? NSSelectorFromString(@"addFavoriteAudioEffect:")
                : NSSelectorFromString(@"addFavoriteVideoEffect:");
            [menu addItemWithTitle:title action:action keyEquivalent:@""];
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Favorites] Exception in menu swizzle: %@", e.reason);
    }

    return menu;
}

void SpliceKit_installEffectFavoritesSwizzle(void) {
    if (sEffectFavoritesSwizzleInstalled) return;

    SpliceKit_executeOnMainThread(^{
        if (sEffectFavoritesSwizzleInstalled) return;

        // Try multiple class name variants — FCP may use different names across versions
        const char *classNames[] = {
            "FFEffectLibraryItemView",
            "Flexo.FFEffectLibraryItemView",
            "_TtC5Flexo25FFEffectLibraryItemView",
            NULL
        };

        Class cls = Nil;
        for (int i = 0; classNames[i] != NULL; i++) {
            cls = objc_getClass(classNames[i]);
            if (cls) break;
        }

        // Brute-force search through all loaded classes
        if (!cls) {
            unsigned int classCount = 0;
            Class *allClasses = objc_copyClassList(&classCount);
            if (allClasses) {
                for (unsigned int i = 0; i < classCount; i++) {
                    const char *name = class_getName(allClasses[i]);
                    if (name && strstr(name, "EffectLibraryItemView")) {
                        SpliceKit_log(@"[Favorites] Found candidate class: %s", name);
                        cls = allClasses[i];
                        break;
                    }
                }
                free(allClasses);
            }
        }

        if (!cls) {
            static int retryCount = 0;
            if (retryCount < 15) {
                retryCount++;
                if (retryCount <= 2) {
                    SpliceKit_log(@"[Favorites] EffectLibraryItemView not found, retrying... (%d)", retryCount);
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        SpliceKit_installEffectFavoritesSwizzle();
                    });
            } else {
                SpliceKit_log(@"[Favorites] EffectLibraryItemView never loaded after %d attempts", retryCount);
            }
            return;
        }

        SEL menuSel = @selector(menu);
        Method menuMethod = class_getInstanceMethod(cls, menuSel);
        if (!menuMethod) {
            SpliceKit_log(@"[Favorites] -[%s menu] not found", class_getName(cls));
            return;
        }

        sOrigEffectLibraryItemViewMenu = method_setImplementation(
            menuMethod, (IMP)SpliceKit_swizzled_effectLibraryItemViewMenu);
        sEffectFavoritesSwizzleInstalled = YES;
        SpliceKit_log(@"[Favorites] Swizzled -[%s menu] for favorites context menu", class_getName(cls));

        // Swizzle add/remove favorite methods to refresh the view after changes
        NSArray *favSelNames = @[
            @"addFavoriteVideoEffect:",
            @"removeFavoriteVideoEffect:",
            @"addFavoriteAudioEffect:",
            @"removeFavoriteAudioEffect:",
        ];
        for (NSString *selName in favSelNames) {
            SEL favSel = NSSelectorFromString(selName);
            Method favMethod = class_getInstanceMethod(cls, favSel);
            if (!favMethod) continue;
            IMP origFav = method_getImplementation(favMethod);
            method_setImplementation(favMethod,
                imp_implementationWithBlock(^(id self_, id sender) {
                    // Call original
                    ((void (*)(id, SEL, id))origFav)(self_, favSel, sender);

                    // Refresh: rebuild arrangedItems from fresh favorites, then updateFilter
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                        dispatch_get_main_queue(), ^{
                        @try {
                            // Get this effect's type
                            id effectItem = ((id (*)(id, SEL))objc_msgSend)(self_, NSSelectorFromString(@"effectItem"));
                            if (!effectItem) return;
                            id effID = ((id (*)(id, SEL))objc_msgSend)(effectItem, NSSelectorFromString(@"effectID"));
                            if (!effID) return;
                            Class ffEffect = NSClassFromString(@"FFEffect");
                            id effType = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, @selector(effectTypeForEffectID:), effID);

                            // Walk up to find collection view -> module
                            NSView *v = self_;
                            while (v) {
                                if ([NSStringFromClass([v class]) containsString:@"EffectLibraryCollectionView"]) {
                                    SEL tSel = NSSelectorFromString(@"targetModules");
                                    if (![v respondsToSelector:tSel]) break;
                                    for (id mod in ((id (*)(id, SEL))objc_msgSend)(v, tSel)) {
                                        if (![mod respondsToSelector:NSSelectorFromString(@"updateFilter")]) continue;

                                        // Rebuild arrangedItems with fresh favorites for this type
                                        if (effType && ffEffect) {
                                            BOOL isVideo = ![effType isEqualToString:@"effect.audio.effect"];
                                            NSArray *favIDs = ((id (*)(id, SEL, BOOL, BOOL, BOOL))objc_msgSend)(
                                                (id)ffEffect, NSSelectorFromString(@"favoriteEffectIDs:video:filterUnregisteredEffects:"),
                                                NO, isVideo, YES);
                                            Class itemClass = NSClassFromString(@"FFBKEffectLibraryItem");
                                            if (itemClass) {
                                                NSMutableArray *fresh = [NSMutableArray array];
                                                for (id fid in favIDs) {
                                                    id ft = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, @selector(effectTypeForEffectID:), fid);
                                                    if (!ft || ![ft isEqualToString:effType]) continue;
                                                    id item = ((id (*)(id, SEL, id))objc_msgSend)(
                                                        ((id (*)(id, SEL))objc_msgSend)((id)itemClass, @selector(alloc)),
                                                        NSSelectorFromString(@"initWithEffectID:"), fid);
                                                    if (item) [fresh addObject:item];
                                                }
                                                ((void (*)(id, SEL, id))objc_msgSend)(mod, NSSelectorFromString(@"setArrangedItems:"), fresh);
                                            }
                                        }

                                        ((void (*)(id, SEL))objc_msgSend)(mod, NSSelectorFromString(@"updateFilter"));
                                        break;
                                    }
                                    break;
                                }
                                v = [v superview];
                            }
                        } @catch (NSException *e) {
                            SpliceKit_log(@"[Favorites] Refresh exception: %@", e.reason);
                        }
                    });
                }));
        }
        SpliceKit_log(@"[Favorites] Swizzled add/remove favorite methods for auto-refresh");

        // Also swizzle masterSubitems to inject "Favorites" category in sidebar
        Class folderClass = objc_getClass("FFBKEffectLibraryFolder");
        if (!folderClass) folderClass = SpliceKit_findLoadedClassNamed("FFBKEffectLibraryFolder");
        if (folderClass) {
            // Create a runtime subclass for the Favorites folder
            Class favFolderClass = objc_allocateClassPair(folderClass, "SpliceKitFavoritesFolder", 0);
            if (favFolderClass) {
                // Override -items to return favorited effects
                IMP itemsImp = imp_implementationWithBlock(^id(id self_) {
                    @try {
                        Class ffEffect = NSClassFromString(@"FFEffect");
                        Class itemClass = NSClassFromString(@"FFBKEffectLibraryItem");
                        if (!ffEffect || !itemClass) {
                            SpliceKit_log(@"[Favorites] items: missing classes");
                            return @[];
                        }

                        // Get effect type from this folder
                        id effType = ((id (*)(id, SEL))objc_msgSend)(self_, NSSelectorFromString(@"effectType"));
                        BOOL isVideo = !(effType && [effType isEqualToString:@"effect.audio.effect"]);

                        NSArray *favIDs = ((id (*)(id, SEL, BOOL, BOOL, BOOL))objc_msgSend)(
                            (id)ffEffect, NSSelectorFromString(@"favoriteEffectIDs:video:filterUnregisteredEffects:"),
                            NO, isVideo, YES);

                        // Filter to only favorites matching this tab's effect type
                        SEL typeSel = @selector(effectTypeForEffectID:);
                        NSMutableArray *items = [NSMutableArray array];
                        for (id effectID in favIDs) {
                            id thisType = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, typeSel, effectID);
                            if (!thisType || ![thisType isEqualToString:effType]) continue;

                            id item = ((id (*)(id, SEL))objc_msgSend)((id)itemClass, @selector(alloc));
                            item = ((id (*)(id, SEL, id))objc_msgSend)(item, NSSelectorFromString(@"initWithEffectID:"), effectID);
                            if (item) {
                                [items addObject:item];
                            }
                        }
                        return items;
                    } @catch (NSException *e) {
                        SpliceKit_log(@"[Favorites] Exception in favorites items: %@", e.reason);
                        return @[];
                    }
                });
                class_addMethod(favFolderClass, NSSelectorFromString(@"items"),
                    itemsImp, "@@:");

                // Override -detailSubitems to return same as items (used by syncToEffectFolder:)
                IMP detailImp = imp_implementationWithBlock(^id(id self_) {
                    return ((id (*)(id, SEL))objc_msgSend)(self_, NSSelectorFromString(@"items"));
                });
                class_addMethod(favFolderClass, NSSelectorFromString(@"detailSubitems"),
                    detailImp, "@@:");

                // Override -itemDisplayName to return "★ Favorites"
                IMP nameImp = imp_implementationWithBlock(^id(id self_) {
                    return @"\u2605 Favorites";
                });
                class_addMethod(favFolderClass, NSSelectorFromString(@"itemDisplayName"),
                    nameImp, "@@:");

                // Override -drawAsTopLevel to return NO (shows as regular sidebar row)
                IMP topLevelImp = imp_implementationWithBlock(^BOOL(id self_) {
                    return NO;
                });
                class_addMethod(favFolderClass, NSSelectorFromString(@"drawAsTopLevel"),
                    topLevelImp, "B@:");

                // Override -hasMasterSubitems to return NO
                IMP noSubImp = imp_implementationWithBlock(^BOOL(id self_) {
                    return NO;
                });
                class_addMethod(favFolderClass, NSSelectorFromString(@"hasMasterSubitems"),
                    noSubImp, "B@:");

                objc_registerClassPair(favFolderClass);
                SpliceKit_log(@"[Favorites] Created SpliceKitFavoritesFolder runtime class");
            }

            // Swizzle masterSubitems to inject favorites folder at position 0
            SEL masterSel = NSSelectorFromString(@"masterSubitems");
            Method masterMethod = class_getInstanceMethod(folderClass, masterSel);
            if (masterMethod) {
                static IMP sOrigMasterSubitems = NULL;
                sOrigMasterSubitems = method_setImplementation(masterMethod,
                    imp_implementationWithBlock(^id(id self_) {
                        NSMutableArray *result = [((id (*)(id, SEL))sOrigMasterSubitems)(self_, masterSel) mutableCopy];

                        @try {
                            // Only inject at the top-level (not in subcategory folders)
                            id effType = ((id (*)(id, SEL))objc_msgSend)(self_, NSSelectorFromString(@"effectType"));
                            BOOL isSubAll = ((BOOL (*)(id, SEL))objc_msgSend)(self_, NSSelectorFromString(@"isSubcategoryAll"));
                            BOOL isSubNew = ((BOOL (*)(id, SEL))objc_msgSend)(self_, NSSelectorFromString(@"isSubcategoryNew"));
                            id genre = ((id (*)(id, SEL))objc_msgSend)(self_, NSSelectorFromString(@"genre"));

                            if (isSubAll || isSubNew || genre) return result;

                            // Check if there are any favorites for this specific effect type
                            Class ffEffect = NSClassFromString(@"FFEffect");
                            BOOL isVideo = !(effType && [effType isEqualToString:@"effect.audio.effect"]);
                            NSArray *favIDs = ((id (*)(id, SEL, BOOL, BOOL, BOOL))objc_msgSend)(
                                (id)ffEffect, NSSelectorFromString(@"favoriteEffectIDs:video:filterUnregisteredEffects:"),
                                NO, isVideo, YES);

                            // Filter to only favorites matching this tab's type
                            SEL typeSel = @selector(effectTypeForEffectID:);
                            NSUInteger matchCount = 0;
                            for (id fid in favIDs) {
                                id ft = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, typeSel, fid);
                                if (ft && [ft isEqualToString:effType]) matchCount++;
                            }

                            if (matchCount > 0) {
                                Class favClass = objc_getClass("SpliceKitFavoritesFolder");
                                if (favClass) {
                                    id favFolder = ((id (*)(id, SEL))objc_msgSend)((id)favClass, @selector(alloc));
                                    favFolder = ((id (*)(id, SEL, id, id, BOOL, BOOL))objc_msgSend)(
                                        favFolder,
                                        NSSelectorFromString(@"initWithEffectType:genre:isSubcategoryAll:isSubcategoryNew:"),
                                        effType, nil, YES, NO);
                                    if (favFolder) {
                                        [result insertObject:favFolder atIndex:0];
                                    }
                                }
                            }
                        } @catch (NSException *e) {
                            SpliceKit_log(@"[Favorites] Exception injecting favorites folder: %@", e.reason);
                        }

                        return result;
                    }));
                SpliceKit_log(@"[Favorites] Swizzled -[FFBKEffectLibraryFolder masterSubitems] for sidebar");
            }
        }
    });
}
