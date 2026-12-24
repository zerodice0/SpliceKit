//
//  SpliceKitEffectBrowserUI.m
//  Installs hooks that turn effect drops on empty timeline space into adjustment clips.
//

#import "SpliceKitEffectBrowserUIInternal.h"
#import <stdatomic.h>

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
enum { EffectDragIdle, EffectDragPending, EffectDragInstalled };
static atomic_int sEffectDragInstallState;
static NSInteger sEffectDragInstallAttempts = 0;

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
        NSString *previousEffectID = sEffectDragKeyWindowSelectedEffectID;
        @try {
            sEffectDragKeyWindowSelectedEffectID = effectID.length ? effectID : nil;
            ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, adjSel, nil);
            return 1;
        } @catch (NSException *e) {
            SpliceKit_log(@"[EffectDrag] Could not create adjustment clip: %@", e.reason);
            return 0;
        } @finally {
            sEffectDragKeyWindowSelectedEffectID = previousEffectID;
            SpliceKit_clearDraggedEffectState();
        }
    }

fallback:
    if (!sOrigTLKPerformDragOp) {
        return 0;
    }
    return ((char (*)(id, SEL, id))sOrigTLKPerformDragOp)(self, _cmd, draggingInfo);
}

static BOOL SpliceKit_scheduleEffectDragInstallRetry(void) {
    if (sEffectDragInstallAttempts >= 30) {
        if (sEffectDragInstallAttempts == 30) {
            SpliceKit_log(@"[EffectDrag] Giving up on swizzle install after %ld attempts",
                          (long)sEffectDragInstallAttempts);
            sEffectDragInstallAttempts++;
        }
        return NO;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        sEffectDragInstallAttempts++;
        atomic_store(&sEffectDragInstallState, EffectDragIdle);
        SpliceKit_installEffectDragSwizzlesNow();
    });
    return YES;
}

void SpliceKit_installEffectDragSwizzlesNow(void) {
    // Use async dispatch to avoid deadlocking the bridge when the main thread
    // is busy (e.g., loading CompressorKit during startup). The swizzles will
    // be installed on the next main thread run loop iteration.
    int expected = EffectDragIdle;
    if (!atomic_compare_exchange_strong(&sEffectDragInstallState, &expected, EffectDragPending)) return;
    SpliceKit_executeOnMainThreadAsync(^{
        __block BOOL retryScheduled = NO;
        __block BOOL installed = NO;
        @try {
            SpliceKit_safeInstall("EffectDragSwizzles", ^{
                Class tlmClass = Nil;
                Class tlkClass = Nil;

                id activeModule = SpliceKit_getActiveTimelineModule();
                if (activeModule) {
                    tlmClass = [activeModule class];
                    SEL tvSel = NSSelectorFromString(@"timelineView");
                    if ([activeModule respondsToSelector:tvSel]) {
                        id timelineView = ((id (*)(id, SEL))objc_msgSend)(activeModule, tvSel);
                        tlkClass = [timelineView class];
                    }
                }

                if (!tlmClass) tlmClass = objc_lookUpClass("FFAnchoredTimelineModule");
                if (!tlkClass) tlkClass = objc_lookUpClass("TLKTimelineView");
                if (!tlmClass || !tlkClass) {
                    retryScheduled = SpliceKit_scheduleEffectDragInstallRetry();
                    return;
                }

                SEL valSel = @selector(_validateEffectsDrop:onItem:atIndex:);
                Method valMethod = class_getInstanceMethod(tlmClass, valSel);
                if (!sOrigValidateEffectsDrop && valMethod) {
                    sOrigValidateEffectsDrop = method_getImplementation(valMethod);
                    method_setImplementation(valMethod, (IMP)SpliceKit_swizzled_validateEffectsDrop);
                    SpliceKit_log(@"[EffectDrag] Swizzled -[%@ _validateEffectsDrop:onItem:atIndex:]",
                                  NSStringFromClass(tlmClass));
                }

                Method perfMethod = class_getInstanceMethod(tlkClass, @selector(performDragOperation:));
                if (!sOrigTLKPerformDragOp && perfMethod) {
                    sOrigTLKPerformDragOp = method_getImplementation(perfMethod);
                    method_setImplementation(perfMethod, (IMP)SpliceKit_swizzled_TLKPerformDragOp);
                    SpliceKit_log(@"[EffectDrag] Swizzled -[%@ performDragOperation:]",
                                  NSStringFromClass(tlkClass));
                }

                Method keyWindowActiveModuleMethod =
                    class_getInstanceMethod([NSApplication class], @selector(keyWindowActiveModule));
                if (!sOrigKeyWindowActiveModule && keyWindowActiveModuleMethod) {
                    sOrigKeyWindowActiveModule = method_getImplementation(keyWindowActiveModuleMethod);
                    method_setImplementation(keyWindowActiveModuleMethod, (IMP)SpliceKit_swizzled_keyWindowActiveModule);
                    SpliceKit_log(@"[EffectDrag] Swizzled -[NSApplication keyWindowActiveModule]");
                }

                if (!sOrigValidateEffectsDrop || !sOrigTLKPerformDragOp || !sOrigKeyWindowActiveModule) {
                    retryScheduled = SpliceKit_scheduleEffectDragInstallRetry();
                } else {
                    installed = YES;
                    sEffectDragInstallAttempts = 0;
                }
            });
        } @finally {
            if (!retryScheduled) atomic_store(&sEffectDragInstallState, installed ? EffectDragInstalled : EffectDragIdle);
        }
    });
}

void SpliceKit_installEffectDragAsAdjustmentClip(void) {
    if (!SpliceKit_isEffectDragAsAdjustmentClipEnabled()) {
        SpliceKit_log(@"[EffectDrag] Install skipped because option is disabled");
        return;
    }
    SpliceKit_installEffectDragSwizzlesNow();
}
