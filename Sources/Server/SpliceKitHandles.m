//
//  SpliceKitHandles.m
//  Object handles that let clients refer to live ObjC objects, and conversion of
//  ObjC return values to JSON.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Object Handle System
//
// JSON can't hold ObjC object pointers, so we assign each object a string handle
// like "obj_42" and keep it alive in this dictionary. The client passes handles
// back in subsequent requests to reference the same object.
//
// Evict the oldest issued handle when the cap is reached. Reusing a handle
// for the same object does not change its issuance order.
//
static os_unfair_lock sHandleLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, id> *sHandleMap = nil;
static NSMutableDictionary<NSValue *, NSString *> *sHandlePointerMap = nil;
static NSMutableOrderedSet<NSString *> *sHandleOrder = nil;
static uint64_t sHandleCounter = 0;

// Identity key for dictionaries that track objects outside the handle map.
NSString *SpliceKit_handlePointerKey(id object) {
    return object ? [NSString stringWithFormat:@"%p", (__bridge void *)object] : nil;
}

// Must hold sHandleLock. The caller keeps the removed object alive across
// unlock: releasing an FCP object can run arbitrary deallocation code.
static id SpliceKit_removeHandleLocked(NSString *handle) {
    id object = sHandleMap[handle];
    if (!object) return nil;
    [sHandlePointerMap removeObjectForKey:[NSValue valueWithPointer:(__bridge void *)object]];
    [sHandleOrder removeObject:handle];
    [sHandleMap removeObjectForKey:handle];
    return object;
}

NSString *SpliceKit_storeHandle(id object) {
    if (!object) return nil;
    NSValue *pointerKey = [NSValue valueWithPointer:(__bridge void *)object];
    __attribute__((objc_precise_lifetime)) id evicted = nil;

    os_unfair_lock_lock(&sHandleLock);
    if (!sHandleMap) {
        sHandleMap = [NSMutableDictionary dictionary];
        sHandlePointerMap = [NSMutableDictionary dictionary];
        sHandleOrder = [NSMutableOrderedSet orderedSet];
    }
    NSString *handle = sHandlePointerMap[pointerKey];
    if (!handle) {
        if (sHandleMap.count >= SPLICEKIT_MAX_HANDLES) {
            evicted = SpliceKit_removeHandleLocked(sHandleOrder.firstObject);
        }
        handle = [NSString stringWithFormat:@"obj_%llu", ++sHandleCounter];
        sHandleMap[handle] = object;
        sHandlePointerMap[pointerKey] = handle;
        [sHandleOrder addObject:handle];
    }
    os_unfair_lock_unlock(&sHandleLock);
    return handle;
}

id SpliceKit_resolveHandle(NSString *handleId) {
    if (!handleId) return nil;
    os_unfair_lock_lock(&sHandleLock);
    id object = sHandleMap[handleId];
    os_unfair_lock_unlock(&sHandleLock);
    return object;
}

BOOL SpliceKit_removeHandle(NSString *handleId) {
    if (!handleId) return NO;
    os_unfair_lock_lock(&sHandleLock);
    __attribute__((objc_precise_lifetime)) id removed = SpliceKit_removeHandleLocked(handleId);
    os_unfair_lock_unlock(&sHandleLock);
    return removed != nil;
}

void SpliceKit_releaseHandle(NSString *handleId) {
    SpliceKit_removeHandle(handleId);
}

NSUInteger SpliceKit_clearHandles(void) {
    os_unfair_lock_lock(&sHandleLock);
    NSDictionary *removed = sHandleMap;
    sHandleMap = nil;
    sHandlePointerMap = nil;
    sHandleOrder = nil;
    os_unfair_lock_unlock(&sHandleLock);
    return removed.count;
}

void SpliceKit_releaseAllHandles(void) {
    SpliceKit_clearHandles();
}

NSUInteger SpliceKit_handleCount(void) {
    os_unfair_lock_lock(&sHandleLock);
    NSUInteger count = sHandleMap.count;
    os_unfair_lock_unlock(&sHandleLock);
    return count;
}

NSDictionary *SpliceKit_listHandles(void) {
    os_unfair_lock_lock(&sHandleLock);
    NSDictionary *snapshot = [sHandleMap copy];
    os_unfair_lock_unlock(&sHandleLock);

    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:snapshot.count];
    for (NSString *key in snapshot) {
        id obj = snapshot[key];
        NSString *description = [obj description] ?: @"";
        [entries addObject:@{
            @"handle": key,
            @"class": NSStringFromClass([obj class]) ?: @"<unknown>",
            @"description": description.length > 200 ? [description substringToIndex:200] : description
        }];
    }
    return @{@"handles": entries, @"count": @(snapshot.count)};
}

NSDictionary *SpliceKit_serializeCMTime(SpliceKit_CMTime t) {
    double seconds = (t.timescale > 0) ? (double)t.value / t.timescale : 0;
    return @{@"value": @(t.value), @"timescale": @(t.timescale), @"seconds": @(seconds)};
}

static BOOL SpliceKit_matchesMethodFamily(const char *selectorName, const char *family) {
    size_t length = strlen(family);
    return strncmp(selectorName, family, length) == 0 &&
        !(selectorName[length] >= 'a' && selectorName[length] <= 'z');
}

SpliceKitReturnOwnership SpliceKit_returnOwnership(id target, SEL selector) {
    // Runtime type encodings do not expose ownership attributes; use the ARC naming convention.
    const char *name = sel_getName(selector);
    while (*name == '_') name++;

    if (SpliceKit_matchesMethodFamily(name, "init") && !object_isClass(target))
        return SpliceKitReturnFromInit;
    if (SpliceKit_matchesMethodFamily(name, "alloc") ||
        SpliceKit_matchesMethodFamily(name, "new") ||
        SpliceKit_matchesMethodFamily(name, "copy") ||
        SpliceKit_matchesMethodFamily(name, "mutableCopy"))
        return SpliceKitReturnRetained;
    return SpliceKitReturnUnretained;
}

// Takes an NSInvocation that's already been invoked and serializes whatever it returned
// into a JSON-safe dictionary. Handles objects, primitives, BOOL, CMTime structs, etc.
// If returnHandle is YES, objects get stored in the handle system instead of stringified.
id SpliceKit_serializeReturnValue(NSInvocation *invocation, BOOL returnHandle,
                                         SpliceKitReturnOwnership ownership) {
    const char *retType = [[invocation methodSignature] methodReturnType];
    if (retType[0] == 'v') return @{@"result": @"void"};

    if (retType[0] == '@') {
        void *rawObject = NULL;
        [invocation getReturnValue:&rawObject];
        // Adopt the method's +1, independently of any reference held by the invocation.
        id retObj = ownership == SpliceKitReturnUnretained
            ? (__bridge id)rawObject : (__bridge_transfer id)rawObject;
        if (!retObj) return @{@"result": [NSNull null]};
        if (returnHandle) {
            NSString *h = SpliceKit_storeHandle(retObj);
            return @{@"handle": h, @"class": NSStringFromClass([retObj class]),
                     @"description": [[retObj description] substringToIndex:
                         MIN((NSUInteger)500, [[retObj description] length])]};
        }
        return @{@"result": [[retObj description] substringToIndex:
                     MIN((NSUInteger)2000, [[retObj description] length])],
                 @"class": NSStringFromClass([retObj class])};
    }
    if (retType[0] == 'B' || retType[0] == 'c') {
        BOOL val; [invocation getReturnValue:&val];
        return @{@"result": @(val)};
    }
    if (retType[0] == 'q' || retType[0] == 'l') {
        long long val; [invocation getReturnValue:&val];
        return @{@"result": @(val)};
    }
    if (retType[0] == 'i') {
        int val; [invocation getReturnValue:&val];
        return @{@"result": @(val)};
    }
    if (retType[0] == 'Q' || retType[0] == 'L') {
        unsigned long long val; [invocation getReturnValue:&val];
        return @{@"result": @(val)};
    }
    if (retType[0] == 'd') {
        double val; [invocation getReturnValue:&val];
        return @{@"result": @(val)};
    }
    if (retType[0] == 'f') {
        float val; [invocation getReturnValue:&val];
        return @{@"result": @(val)};
    }
    // CMTime struct
    if (strstr(retType, "CMTime") || (retType[0] == '{' && strstr(retType, "qiIq"))) {
        SpliceKit_CMTime val;
        if ([[invocation methodSignature] methodReturnLength] == sizeof(SpliceKit_CMTime)) {
            [invocation getReturnValue:&val];
            return @{@"result": SpliceKit_serializeCMTime(val)};
        }
    }
    return @{@"result": @"<unsupported return type>", @"returnType": @(retType)};
}
