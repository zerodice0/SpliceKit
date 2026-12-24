//
//  SpliceKitSwizzle.m
//  Method swizzling with rollback support.
//
//  We patch a bunch of FCP methods to add features (freeze-extend transitions,
//  adjustment clip drag, pinch-to-zoom, etc). This file provides the low-level
//  swap-and-stash machinery so each feature module doesn't reinvent it.
//
//  The key idea: every swizzle saves the IMP it replaced keyed by "ClassName.selectorName",
//  so we can restore it later if the user toggles a feature off at runtime.
//

#import "SpliceKit.h"
#import <dlfcn.h>
#import <os/lock.h>

// Every hook on a method, oldest first, as @[hook, the IMP it replaced].
static NSMutableDictionary<NSString *, NSMutableArray<NSArray<NSValue *> *> *> *sHooks = nil;
// Some hooks are installed from FCP's own background threads during launch.
static os_unfair_lock sSwizzleLock = OS_UNFAIR_LOCK_INIT;

static void ensureStorage(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sHooks = [NSMutableDictionary dictionary];
    });
}

IMP SpliceKit_swizzleMethod(Class cls, SEL selector, IMP newImpl) {
    ensureStorage();

    NSString *key = [NSString stringWithFormat:@"%@.%@",
                     NSStringFromClass(cls), NSStringFromSelector(selector)];
    os_unfair_lock_lock(&sSwizzleLock);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        os_unfair_lock_unlock(&sSwizzleLock);
        NSLog(@"[SpliceKit] Swizzle FAIL: -%@ not found on %@",
              NSStringFromSelector(selector), NSStringFromClass(cls));
        return NULL;
    }

    // Validate the current IMP resolves to a loaded Mach-O image.
    // If dladdr fails, the implementation pointer may be a trampoline, stub,
    // or point into freed memory — swizzling it would leave the method in a
    // broken state and likely crash when called.
    IMP currentImp = method_getImplementation(method);
    // Different hooks chain. The same hook twice would call itself forever.
    NSValue *hook = [NSValue valueWithPointer:newImpl];
    BOOL installed = currentImp == newImpl;
    for (NSArray<NSValue *> *entry in sHooks[key]) installed = installed || [entry[0] isEqual:hook];
    if (installed) {
        os_unfair_lock_unlock(&sSwizzleLock);
        return NULL;
    }

    Dl_info dlInfo;
    if (!currentImp || dladdr((void *)currentImp, &dlInfo) == 0) {
        os_unfair_lock_unlock(&sSwizzleLock);
        NSLog(@"[SpliceKit] Swizzle SKIP: -%@ on %@ — IMP %p does not resolve to any loaded image",
              NSStringFromSelector(selector), NSStringFromClass(cls), (void *)currentImp);
        return NULL;
    }

    // Add an override instead of modifying the superclass's method.
    IMP original = currentImp;
    if (!class_addMethod(cls, selector, newImpl, method_getTypeEncoding(method))) {
        original = method_setImplementation(method, newImpl);
    }
    if (!sHooks[key]) sHooks[key] = [NSMutableArray array];
    [sHooks[key] addObject:@[hook, [NSValue valueWithPointer:original]]];
    os_unfair_lock_unlock(&sSwizzleLock);

    NSLog(@"[SpliceKit] Swizzled: -[%@ %@]",
          NSStringFromClass(cls), NSStringFromSelector(selector));
    return original;
}

BOOL SpliceKit_unswizzleMethod(Class cls, SEL selector) {
    ensureStorage();

    NSString *key = [NSString stringWithFormat:@"%@.%@",
                     NSStringFromClass(cls), NSStringFromSelector(selector)];
    os_unfair_lock_lock(&sSwizzleLock);
    Method method = class_getInstanceMethod(cls, selector);
    NSValue *origVal = sHooks[key].lastObject[1];
    if (origVal && method) {
        // Put the original implementation back where we found it
        method_setImplementation(method, [origVal pointerValue]);
        [sHooks[key] removeLastObject];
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
