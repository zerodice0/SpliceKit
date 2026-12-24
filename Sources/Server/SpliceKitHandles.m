//
//  SpliceKitHandles.m
//  Object handles that let clients refer to live ObjC objects, and conversion of
//  ObjC return values to JSON.
//

#import "SpliceKitRuntimeRPCInternal.h"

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

// Transfer the map's hold to an explicit +1 before removing it under the lock.
static CFTypeRef SpliceKit_removeHandleLocked(NSString *handle) {
    id object = sHandleMap[handle];
    if (!object) return NULL;
    CFTypeRef retained = CFBridgingRetain(object);
    [sHandlePointerMap removeObjectForKey:[NSValue valueWithPointer:(__bridge void *)object]];
    [sHandleOrder removeObject:handle];
    [sHandleMap removeObjectForKey:handle];
    return retained;
}

static void SpliceKit_releaseHandleStorageOnMain(CFTypeRef storage) {
    if (!storage) return;
    if ([NSThread isMainThread]) {
        CFRelease(storage);
    } else {
        // Capture only the +1, not a separate ARC reference on the caller's thread.
        SpliceKit_executeOnMainThreadAsync(^{ CFRelease(storage); });
    }
}

NSString *SpliceKit_storeHandle(id object) {
    if (!object) return nil;
    NSValue *pointerKey = [NSValue valueWithPointer:(__bridge void *)object];
    CFTypeRef evicted = NULL;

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
    SpliceKit_releaseHandleStorageOnMain(evicted);
    return handle;
}

id SpliceKit_resolveHandle(NSString *handleId) {
    if (!SpliceKit_runtimeIsKindOfClass(handleId, [NSString class])) return nil;
    os_unfair_lock_lock(&sHandleLock);
    id object = sHandleMap[handleId];
    os_unfair_lock_unlock(&sHandleLock);
    return object;
}

BOOL SpliceKit_removeHandle(NSString *handleId) {
    if (!SpliceKit_runtimeIsKindOfClass(handleId, [NSString class])) return NO;
    os_unfair_lock_lock(&sHandleLock);
    CFTypeRef removed = SpliceKit_removeHandleLocked(handleId);
    os_unfair_lock_unlock(&sHandleLock);
    BOOL found = removed != NULL;
    SpliceKit_releaseHandleStorageOnMain(removed);
    return found;
}

void SpliceKit_releaseHandle(NSString *handleId) {
    SpliceKit_removeHandle(handleId);
}

NSUInteger SpliceKit_clearHandles(void) {
    os_unfair_lock_lock(&sHandleLock);
    NSUInteger count = sHandleMap.count;
    CFTypeRef removed = CFBridgingRetain(sHandleMap);
    sHandleMap = nil;
    sHandlePointerMap = nil;
    sHandleOrder = nil;
    os_unfair_lock_unlock(&sHandleLock);
    SpliceKit_releaseHandleStorageOnMain(removed);
    return count;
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
    __block NSDictionary *result = @{@"error": @"Final Cut Pro did not list the handles"};
    SpliceKit_executeOnMainThread(^{
        os_unfair_lock_lock(&sHandleLock);
        NSDictionary *snapshot = [sHandleMap copy];
        os_unfair_lock_unlock(&sHandleLock);

        NSMutableArray *entries = [NSMutableArray arrayWithCapacity:snapshot.count];
        for (NSString *key in snapshot) {
            id obj = snapshot[key];
            [entries addObject:@{
                @"handle": key,
                @"class": SpliceKit_runtimeClassName(obj) ?: @"<unknown>",
                @"description": SpliceKit_runtimeDescription(obj, 200) ?: @""
            }];
        }
        result = @{@"handles": entries, @"count": @(snapshot.count)};
    });
    return result;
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

static const char *SpliceKit_methodFamilyName(SEL selector) {
    const char *name = sel_getName(selector);
    while (*name == '_') name++;
    return name;
}

NSString *SpliceKit_runtimeLifetimeError(SEL selector, const char *returnType) {
    const char *name = SpliceKit_methodFamilyName(selector);
    if (*returnType == '@' && SpliceKit_matchesMethodFamily(name, "alloc")) {
        return @"Refusing alloc without an initializer; call an initialized factory method instead";
    }
    if (strcmp(name, "dealloc") == 0 || strcmp(name, "release") == 0 || strcmp(name, "retain") == 0 ||
        strcmp(name, "autorelease") == 0 || strcmp(name, ".cxx_destruct") == 0) {
        return @"Refusing to change object ownership through RPC";
    }
    return nil;
}

SpliceKitReturnOwnership SpliceKit_returnOwnership(id target, SEL selector) {
    // Runtime type encodings do not expose ownership attributes; use the ARC naming convention.
    const char *name = SpliceKit_methodFamilyName(selector);
    if (SpliceKit_matchesMethodFamily(name, "init") && !object_isClass(target))
        return SpliceKitReturnFromInit;
    if (SpliceKit_matchesMethodFamily(name, "alloc") ||
        SpliceKit_matchesMethodFamily(name, "new") ||
        SpliceKit_matchesMethodFamily(name, "copy") ||
        SpliceKit_matchesMethodFamily(name, "mutableCopy"))
        return SpliceKitReturnRetained;
    return SpliceKitReturnUnretained;
}

static NSDictionary *SpliceKit_serializeInvocation(NSInvocation *invocation, BOOL returnHandle,
                                                  SpliceKitReturnOwnership ownership, BOOL legacy) {
    NSMethodSignature *signature = invocation.methodSignature;
    const char *retType = SpliceKit_runtimeType(signature.methodReturnType);
    if (*retType == 'v') return @{@"result": @"void"};

    if (*retType == '@') {
        void *rawObject = NULL;
        [invocation getReturnValue:&rawObject];
        // Adopt the method's +1, independently of any reference held by the invocation.
        id object = ownership == SpliceKitReturnUnretained
            ? (__bridge id)rawObject : (__bridge_transfer id)rawObject;
        if (!object) return @{@"result": [NSNull null]};
        NSString *className = SpliceKit_runtimeClassName(object);
        if (returnHandle) {
            return @{@"handle": SpliceKit_storeHandle(object), @"class": className,
                     @"description": SpliceKit_runtimeDescription(object, 500) ?: @""};
        }
        return @{@"result": SpliceKit_runtimeDescription(object, legacy ? NSUIntegerMax : 2000) ?: @"<nil description>",
                 @"class": className};
    }
    if (*retType == 'B' || *retType == 'c') {
        unsigned char value;
        [invocation getReturnValue:&value];
        return @{@"result": @((BOOL)(value != 0))};
    }
    switch (*retType) {
#define RETURN_NUMBER(code, type) \
        case code: { type value; [invocation getReturnValue:&value]; return @{@"result": @(value)}; }
        RETURN_NUMBER('q', long long)
        RETURN_NUMBER('l', int32_t)
        RETURN_NUMBER('i', int)
        RETURN_NUMBER('d', double)
        RETURN_NUMBER('f', float)
        case 'Q':
            if (!legacy) {
                unsigned long long value;
                [invocation getReturnValue:&value];
                return @{@"result": @(value)};
            }
            break;
        case 'L':
            if (!legacy) {
                uint32_t value;
                [invocation getReturnValue:&value];
                return @{@"result": @(value)};
            }
            break;
        default: break;
#undef RETURN_NUMBER
    }
    if (signature.methodReturnLength == sizeof(SpliceKit_CMTime) &&
        (SpliceKit_runtimeIsCMTime(retType) || strcmp(retType, "{?=qiIq}") == 0)) {
        SpliceKit_CMTime value;
        [invocation getReturnValue:&value];
        return @{@"result": SpliceKit_serializeCMTime(value)};
    }
    return @{@"result": legacy ? @"<unknown return type>" : @"<unsupported return type>",
             @"returnType": @(signature.methodReturnType)};
}

id SpliceKit_serializeReturnValue(NSInvocation *invocation, BOOL returnHandle,
                                SpliceKitReturnOwnership ownership) {
    return SpliceKit_serializeInvocation(invocation, returnHandle, ownership, NO);
}

NSDictionary *SpliceKit_serializeLegacyReturnValue(NSInvocation *invocation, SpliceKitReturnOwnership ownership) {
    return SpliceKit_serializeInvocation(invocation, NO, ownership, YES);
}
