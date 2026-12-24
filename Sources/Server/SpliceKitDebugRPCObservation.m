//
//  SpliceKitDebugRPCObservation.m
//  Implements method tracing, KVO watches, and notification observation.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitDebugMethodHook.h"
#import <math.h>
#import <stdatomic.h>

static dispatch_queue_t SpliceKit_debugEventQueue(void) {
    static dispatch_once_t once;
    static dispatch_queue_t queue;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.splicekit.debug.events", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static _Thread_local BOOL sInsideObservation;

static id SpliceKit_debugObservedValue(id value, NSUInteger limit) {
    if (!value || value == NSNull.null) return @"nil";
    for (Class cls = object_getClass(value); cls; cls = class_getSuperclass(cls)) {
        if (cls == NSString.class) {
            NSString *text = value;
            if (text.length > limit) {
                NSRange last = [text rangeOfComposedCharacterSequenceAtIndex:limit];
                return [text substringToIndex:last.location];
            }
            return [text copy];
        }
        if (cls == NSNumber.class) {
            if (isfinite([value doubleValue])) return [value copy];
            break;
        }
    }
    return @(object_getClassName(value));
}

static void SpliceKit_publishDebugObservation(NSDictionary *event) {
    static atomic_uint outstanding;
    unsigned count = atomic_load_explicit(&outstanding, memory_order_relaxed);
    do {
        if (count >= 512) return;
    } while (!atomic_compare_exchange_weak_explicit(&outstanding, &count, count + 1,
                                                     memory_order_relaxed, memory_order_relaxed));
    dispatch_async(SpliceKit_debugEventQueue(), ^{
        SpliceKit_withoutDebugMethodObservation(^{
            sInsideObservation = YES;
            @try { SpliceKit_broadcastEvent(event); }
            @catch (NSException *exception) { /* A bad event must not escape its worker. */ }
            @finally {
                sInsideObservation = NO;
                atomic_fetch_sub_explicit(&outstanding, 1, memory_order_relaxed);
            }
        });
    });
}

#pragma mark - Method tracing

static NSMutableDictionary<NSString *, SpliceKitDebugMethodHook *> *sActiveTraces;
static NSMutableArray<NSDictionary *> *sTraceLog;
static const NSUInteger kMaxTraceLogEntries = 500;

NSDictionary *SpliceKit_handleDebugTraceMethod(NSDictionary *params) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sActiveTraces = [NSMutableDictionary new];
        sTraceLog = [NSMutableArray new];
    });
    NSString *act = params[@"action"] ?: @"add";
    if ([act isEqualToString:@"getLog"]) {
        NSUInteger limit = params[@"limit"] ? [params[@"limit"] unsignedIntegerValue] : 50;
        __block NSDictionary *result;
        SpliceKit_withoutDebugMethodObservation(^{
            @synchronized (sTraceLog) {
                NSUInteger total = sTraceLog.count, count = MIN(limit, total);
                result = @{@"log": [sTraceLog subarrayWithRange:NSMakeRange(0, count)],
                           @"count": @(count), @"total": @(total)};
            }
        });
        return result;
    }
    if ([act isEqualToString:@"clearLog"]) {
        SpliceKit_withoutDebugMethodObservation(^{
            @synchronized (sTraceLog) { [sTraceLog removeAllObjects]; }
        });
        return @{@"status": @"ok", @"message": @"Trace log cleared"};
    }

    @synchronized (sActiveTraces) {
        if ([act isEqualToString:@"list"]) {
            NSArray *keys = sActiveTraces.allKeys;
            return @{@"traces": keys, @"count": @(keys.count)};
        }
        if ([act isEqualToString:@"removeAll"]) {
            NSArray *keys = sActiveTraces.allKeys;
            for (SpliceKitDebugMethodHook *hook in sActiveTraces.objectEnumerator) {
                SpliceKit_removeDebugMethodHook(hook);
            }
            [sActiveTraces removeAllObjects];
            return @{@"status": @"ok", @"removed": keys, @"count": @(keys.count)};
        }

        NSString *className = SpliceKit_jsonString(params[@"className"]);
        NSString *selectorName = SpliceKit_jsonString(params[@"selector"]);
        if (!className.length || !selectorName.length) {
            return @{@"error": @"className and selector parameters required"};
        }
        BOOL classMethod = [params[@"classMethod"] boolValue];
        NSString *key = SpliceKit_debugMethodKey(className, selectorName, classMethod);
        if ([act isEqualToString:@"remove"]) {
            SpliceKitDebugMethodHook *hook = sActiveTraces[key];
            if (!hook) return @{@"error": [NSString stringWithFormat:@"No trace active for %@", key]};
            SpliceKit_removeDebugMethodHook(hook);
            [sActiveTraces removeObjectForKey:key];
            return @{@"status": @"ok", @"removed": key};
        }
        if (![act isEqualToString:@"add"]) return @{@"error": @"Unknown trace action"};
        if (sActiveTraces[key]) return @{@"error": @"Trace already active for method"};
        Class cls = NSClassFromString(className);
        if (!cls) return @{@"error": [NSString stringWithFormat:@"Class not found: %@", className]};
        BOOL logStack = [params[@"logStack"] boolValue];
        BOOL logArgs = !params[@"logArgs"] || [params[@"logArgs"] boolValue];
        NSMutableDictionary *metadata = [NSMutableDictionary new];
        NSString *error = nil;
        SpliceKitDebugMethodHook *hook = SpliceKit_installDebugMethodHook(cls, NSSelectorFromString(selectorName),
            classMethod, ^(id receiver, id argument) {
                NSMutableDictionary *entry = [@{@"class": className, @"selector": selectorName,
                    @"timestamp": @(NSDate.date.timeIntervalSince1970),
                    @"selfClass": @(object_getClassName(receiver)), @"self": SpliceKit_debugObjectLabel(receiver)} mutableCopy];
                if (logStack) {
                    NSArray *stack = NSThread.callStackSymbols;
                    entry[@"callStack"] = stack.count > 15 ? [stack subarrayWithRange:NSMakeRange(0, 15)] : stack;
                }
                if (logArgs && argument) entry[@"firstArg"] = SpliceKit_debugObservedValue(argument, 200);
                @synchronized (sTraceLog) {
                    [sTraceLog insertObject:entry atIndex:0];
                    if (sTraceLog.count > kMaxTraceLogEntries) [sTraceLog removeLastObject];
                }
                SpliceKit_publishDebugObservation(@{@"type": @"trace", @"data": entry});
            }, metadata, &error);
        if (!hook) return @{@"error": error};
        sActiveTraces[key] = hook;
        return @{@"status": @"ok", @"tracing": key, @"argCount": metadata[@"argCount"], @"mode": @"swizzle"};
    }
}

#pragma mark - Property and notification observation

// Registrations and their targets are owned by the main thread. Callbacks can run on any thread.
static NSMutableDictionary<NSString *, id> *sActiveWatches;
static NSMutableDictionary<NSString *, id> *sNotificationObservers;
static char sWatchContext;

@interface SpliceKitKVOObserver : NSObject
@property (nonatomic, copy) NSString *watchKey;
@property (nonatomic, copy) NSString *keyPath;
@property (nonatomic, strong) id target;
@end

@implementation SpliceKitKVOObserver
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change context:(void *)context {
    if (context != &sWatchContext || sInsideObservation) return;
    sInsideObservation = YES;
    @try {
        NSDictionary *event = @{@"type": @"watch", @"watchKey": self.watchKey, @"keyPath": keyPath,
            @"objectClass": @(object_getClassName(object)),
            @"oldValue": SpliceKit_debugObservedValue(change[NSKeyValueChangeOldKey], 200),
            @"newValue": SpliceKit_debugObservedValue(change[NSKeyValueChangeNewKey], 200),
            @"timestamp": @(NSDate.date.timeIntervalSince1970)};
        SpliceKit_publishDebugObservation(event);
    } @catch (NSException *exception) { /* Skip only the event that could not be captured. */ }
    @finally { sInsideObservation = NO; }
}
@end

static void SpliceKit_removeDebugWatch(NSString *key, SpliceKitKVOObserver *observer) {
    [observer.target removeObserver:observer forKeyPath:observer.keyPath context:&sWatchContext];
    [sActiveWatches removeObjectForKey:key];
}

static NSDictionary *SpliceKit_updateDebugWatches(NSDictionary *params) {
    if (!sActiveWatches) sActiveWatches = [NSMutableDictionary new];
    NSString *act = params[@"action"] ?: @"add";

    if ([act isEqualToString:@"list"]) {
        NSMutableArray *watches = [NSMutableArray array];
        for (NSString *key in sActiveWatches) {
            SpliceKitKVOObserver *obs = sActiveWatches[key];
            [watches addObject:@{@"key": key, @"keyPath": obs.keyPath,
                                 @"targetClass": @(object_getClassName(obs.target))}];
        }
        return @{@"watches": watches, @"count": @(watches.count)};
    }
    if ([act isEqualToString:@"removeAll"]) {
        NSArray *keys = sActiveWatches.allKeys;
        for (NSString *key in keys) SpliceKit_removeDebugWatch(key, sActiveWatches[key]);
        return @{@"status": @"ok", @"removed": @(keys.count)};
    }
    if ([act isEqualToString:@"remove"]) {
        NSString *watchKey = SpliceKit_jsonString(params[@"watchKey"]);
        if (!watchKey.length) return @{@"error": @"watchKey parameter required"};
        SpliceKitKVOObserver *obs = sActiveWatches[watchKey];
        if (!obs) return @{@"error": [NSString stringWithFormat:@"No watch found for %@", watchKey]};
        SpliceKit_removeDebugWatch(watchKey, obs);
        return @{@"status": @"ok", @"removed": watchKey};
    }
    if (![act isEqualToString:@"add"]) return @{@"error": @"Unknown watch action"};

    NSString *keyPath = SpliceKit_jsonString(params[@"keyPath"]);
    if (!keyPath.length) return @{@"error": @"keyPath parameter required"};
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    NSString *className = SpliceKit_jsonString(params[@"className"]);
    if (!handle.length && !className.length) return @{@"error": @"handle or className required"};
    id target = handle ? SpliceKit_resolveHandle(handle) : SpliceKit_resolveTarget(params);
    if (!target) return @{@"error": [NSString stringWithFormat:@"Could not resolve target for %@", handle ?: className]};
    Class cls = object_getClass(target);
    if (!class_respondsToSelector(cls, @selector(addObserver:forKeyPath:options:context:)) ||
        !class_respondsToSelector(cls, @selector(removeObserver:forKeyPath:context:))) {
        return @{@"error": @"Target does not support key-value observing"};
    }
    NSString *targetClass = @(object_getClassName(target));
    NSString *watchKey = [NSString stringWithFormat:@"%@.%@", handle ?: targetClass, keyPath];
    if (sActiveWatches[watchKey]) return @{@"error": [NSString stringWithFormat:@"Already watching %@", watchKey]};

    SpliceKitKVOObserver *observer = [SpliceKitKVOObserver new];
    observer.watchKey = watchKey;
    observer.keyPath = keyPath;
    observer.target = target;
    [target addObserver:observer forKeyPath:keyPath
                options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld context:&sWatchContext];
    sActiveWatches[watchKey] = observer;
    return @{@"status": @"ok", @"watching": watchKey, @"targetClass": targetClass};
}

NSDictionary *SpliceKit_handleDebugWatch(NSDictionary *params) {
    __block NSDictionary *result;
    SpliceKit_executeOnMainThread(^{ result = SpliceKit_updateDebugWatches(params); });
    return result ?: @{@"error": @"Could not update watches on the main thread"};
}

static void SpliceKit_observeDebugNotification(NSNotification *note, BOOL logObject) {
    if (sInsideObservation) return;
    sInsideObservation = YES;
    @try {
        NSMutableDictionary *event = [@{@"type": @"notification", @"name": note.name ?: @"unknown",
            @"timestamp": @(NSDate.date.timeIntervalSince1970)} mutableCopy];
        id object = note.object;
        if (object) {
            event[@"objectClass"] = @(object_getClassName(object));
            if (logObject) event[@"object"] = SpliceKit_debugObservedValue(object, 300);
        }
        NSDictionary *userInfo = note.userInfo;
        if (userInfo) {
            NSMutableDictionary *info = [NSMutableDictionary dictionaryWithCapacity:userInfo.count];
            [userInfo enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
                NSString *name = SpliceKit_jsonString(key);
                if (name) info[name] = SpliceKit_debugObservedValue(value, 200);
            }];
            event[@"userInfo"] = info;
        }
        SpliceKit_publishDebugObservation(event);
    } @catch (NSException *exception) { /* Skip only the event that could not be captured. */ }
    @finally { sInsideObservation = NO; }
}

static NSDictionary *SpliceKit_updateDebugNotifications(NSDictionary *params) {
    if (!sNotificationObservers) sNotificationObservers = [NSMutableDictionary new];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    NSString *act = params[@"action"] ?: @"add";

    if ([act isEqualToString:@"list"]) {
        return @{@"observers": sNotificationObservers.allKeys, @"count": @(sNotificationObservers.count)};
    }
    if ([act isEqualToString:@"removeAll"]) {
        for (id observer in sNotificationObservers.objectEnumerator) [center removeObserver:observer];
        [sNotificationObservers removeAllObjects];
        return @{@"status": @"ok", @"message": @"All notification observers removed"};
    }
    NSString *name = SpliceKit_jsonString(params[@"name"]);
    if (!name.length) return @{@"error": @"name parameter required"};
    id observer = sNotificationObservers[name];
    if ([act isEqualToString:@"remove"]) {
        if (!observer) return @{@"error": [NSString stringWithFormat:@"No observer for %@", name]};
        [center removeObserver:observer];
        [sNotificationObservers removeObjectForKey:name];
        return @{@"status": @"ok", @"removed": name};
    }
    if (![act isEqualToString:@"add"]) return @{@"error": @"Unknown notification observation action"};
    if (observer) return @{@"status": @"ok", @"message": @"Already observing", @"name": name};

    NSString *notificationName = [name isEqualToString:@"*"] ? nil : name;
    BOOL logObject = [params[@"logObject"] boolValue];
    sNotificationObservers[name] = [center addObserverForName:notificationName object:nil queue:nil
        usingBlock:^(NSNotification *note) { SpliceKit_observeDebugNotification(note, logObject); }];
    return @{@"status": @"ok", @"observing": name};
}

NSDictionary *SpliceKit_handleDebugObserveNotification(NSDictionary *params) {
    __block NSDictionary *result;
    SpliceKit_executeOnMainThread(^{ result = SpliceKit_updateDebugNotifications(params); });
    return result ?: @{@"error": @"Could not update notification observers on the main thread"};
}
