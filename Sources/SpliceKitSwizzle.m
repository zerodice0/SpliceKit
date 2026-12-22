//
//  SpliceKitSwizzle.m
//  Method swizzling with rollback support.
//
//  We patch a bunch of FCP methods to add features (freeze-extend transitions,
//  adjustment clip drag, pinch-to-zoom, etc). This file provides the low-level
//  swap-and-stash machinery so each feature module doesn't reinvent it.
//
//  The key idea: every swizzle saves the original IMP keyed by "ClassName.selectorName",
//  so we can restore it later if the user toggles a feature off at runtime.
//

#import "SpliceKit.h"
#import <dlfcn.h>
#import <os/lock.h>

// Keeps the original IMP for every method we've replaced.
// Keyed by "ClassName.selectorName" so we can reverse any swizzle cleanly.
static NSMutableDictionary<NSString *, NSValue *> *sOriginalImplementations = nil;
// Some hooks are installed from FCP's own background threads during launch.
static os_unfair_lock sSwizzleLock = OS_UNFAIR_LOCK_INIT;

static void ensureStorage(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sOriginalImplementations = [NSMutableDictionary dictionary];
    });
}

IMP SpliceKit_swizzleMethod(Class cls, SEL selector, IMP newImpl) {
    ensureStorage();

    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        NSLog(@"[SpliceKit] Swizzle FAIL: -%@ not found on %@",
              NSStringFromSelector(selector), NSStringFromClass(cls));
        return NULL;
    }

    // Validate the current IMP resolves to a loaded Mach-O image.
    // If dladdr fails, the implementation pointer may be a trampoline, stub,
    // or point into freed memory — swizzling it would leave the method in a
    // broken state and likely crash when called.
    IMP currentImp = method_getImplementation(method);
    if (currentImp) {
        Dl_info dlInfo;
        if (dladdr((void *)currentImp, &dlInfo) == 0) {
            NSLog(@"[SpliceKit] Swizzle SKIP: -%@ on %@ — IMP %p does not resolve to any loaded image",
                  NSStringFromSelector(selector), NSStringFromClass(cls), (void *)currentImp);
            return NULL;
        }
    }

    NSString *key = [NSString stringWithFormat:@"%@.%@",
                     NSStringFromClass(cls), NSStringFromSelector(selector)];

    // Atomically swap in our implementation and grab the old one
    os_unfair_lock_lock(&sSwizzleLock);
    IMP original = method_setImplementation(method, newImpl);
    sOriginalImplementations[key] = [NSValue valueWithPointer:original];
    os_unfair_lock_unlock(&sSwizzleLock);

    NSLog(@"[SpliceKit] Swizzled: -[%@ %@]",
          NSStringFromClass(cls), NSStringFromSelector(selector));
    return original;
}

BOOL SpliceKit_unswizzleMethod(Class cls, SEL selector) {
    ensureStorage();

    NSString *key = [NSString stringWithFormat:@"%@.%@",
                     NSStringFromClass(cls), NSStringFromSelector(selector)];
    Method method = class_getInstanceMethod(cls, selector);

    os_unfair_lock_lock(&sSwizzleLock);
    NSValue *origVal = sOriginalImplementations[key];
    if (origVal && method) {
        // Put the original implementation back where we found it
        method_setImplementation(method, [origVal pointerValue]);
        [sOriginalImplementations removeObjectForKey:key];
    }
    os_unfair_lock_unlock(&sSwizzleLock);

    if (!origVal) {
        NSLog(@"[SpliceKit] Unswizzle FAIL: no original for -[%@ %@]",
              NSStringFromClass(cls), NSStringFromSelector(selector));
        return NO;
    }

    if (!method) return NO;

    NSLog(@"[SpliceKit] Unswizzled: -[%@ %@]",
          NSStringFromClass(cls), NSStringFromSelector(selector));
    return YES;
}
