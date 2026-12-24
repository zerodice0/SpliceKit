//
//  SpliceKitBreakpoints.m
//  Pauses a hooked call without blocking the RPC control channel.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitDebugMethodHook.h"
#import "../PluginV2/SpliceKitPluginV2Connection.h"
#import <math.h>

@interface SpliceKitBreakpoint : NSObject
@property(nonatomic, strong) NSMutableDictionary *info;
@property(nonatomic, strong) NSObject *token;
@property(nonatomic, strong) SpliceKitDebugMethodHook *hook;
@property(nonatomic, strong) SpliceKitConnectionV2 *owner;
@property(nonatomic) NSInteger hits;
@end
@implementation SpliceKitBreakpoint
@end

@interface SpliceKitBreakpointHit : NSObject
@property(nonatomic, strong) SpliceKitBreakpoint *breakpoint;
@property(nonatomic, strong) id receiver;
@property(nonatomic, strong) NSDictionary *state;
@property(nonatomic, strong) dispatch_semaphore_t resume;
@end
@implementation SpliceKitBreakpointHit
@end

static NSMutableDictionary<NSString *, SpliceKitBreakpoint *> *sBreakpoints;
static NSMutableArray<SpliceKitBreakpointHit *> *sHits;
static NSString *sStepClass;
static SpliceKitConnectionV2 *sStepOwner;
static const int64_t kPauseTimeout = 30LL * NSEC_PER_SEC;

// All mutations of breakpoint configuration, counters, and hits take this same lock.
static void SpliceKit_resumeBreakpointHit(NSUInteger index) {
    SpliceKitBreakpointHit *hit = sHits[index];
    [sHits removeObjectAtIndex:index];
    dispatch_semaphore_signal(hit.resume);
}

static void SpliceKit_clearBreakpointStep(void) {
    sStepClass = nil;
    sStepOwner = nil;
}

static void SpliceKit_removeBreakpoint(NSString *key) {
    SpliceKit_removeDebugMethodHook(sBreakpoints[key].hook);
    [sBreakpoints removeObjectForKey:key];
}

static void SpliceKit_breakpointClientClosed(SpliceKitConnectionV2 *owner) {
    @synchronized (sBreakpoints) {
        for (NSString *key in sBreakpoints.allKeys) {
            if (sBreakpoints[key].owner == owner) SpliceKit_removeBreakpoint(key);
        }
        for (NSUInteger i = sHits.count; i > 0; i--) {
            if (sHits[i - 1].breakpoint.owner == owner) SpliceKit_resumeBreakpointHit(i - 1);
        }
        if (sStepOwner == owner) SpliceKit_clearBreakpointStep();
    }
}

static void SpliceKit_breakpointHit(NSString *key, NSObject *token, NSString *selectorName,
                                   id receiver, id argument) {
    if (SpliceKit_getRPCWaitStatus() != SpliceKitRPCWaitInactive ||
        SpliceKit_isMainThreadInRPCDispatch() || SpliceKitV2CurrentRequestConnection()) return;

    SpliceKitBreakpoint *bp;
    NSString *condition;
    NSString *receiverClass = @(object_getClassName(receiver));
    @synchronized (sBreakpoints) {
        bp = sBreakpoints[key];
        if (bp.token != token || ![bp.info[@"enabled"] boolValue] ||
            (sStepClass && ![sStepClass isEqualToString:receiverClass])) return;
        condition = bp.info[@"condition"];
    }
    if (condition.length) {
        @try {
            id value = [receiver valueForKeyPath:condition];
            if (!value || ([value respondsToSelector:@selector(boolValue)] && ![value boolValue])) return;
        } @catch (NSException *exception) { /* An unreadable condition still allows inspection. */ }
    }
    @synchronized (sBreakpoints) {
        if (sBreakpoints[key] != bp || ![bp.info[@"enabled"] boolValue]) return;
        NSInteger limit = [bp.info[@"hitCount"] integerValue];
        if (bp.hits < limit && ++bp.hits < limit) return;
    }

    NSArray *stack = NSThread.callStackSymbols;
    if (stack.count > 20) stack = [stack subarrayWithRange:NSMakeRange(0, 20)];
    NSMutableDictionary *state = [@{@"breakpoint": key, @"selector": selectorName,
        @"timestamp": @(NSDate.date.timeIntervalSince1970), @"callStack": stack,
        @"threadName": NSThread.currentThread.name ?: @"(unnamed)", @"isMainThread": @(NSThread.isMainThread),
        @"selfClass": receiverClass, @"self": SpliceKit_debugObjectLabel(receiver)} mutableCopy];
    if (argument) {
        state[@"firstArgClass"] = @(object_getClassName(argument));
        state[@"firstArg"] = SpliceKit_debugObjectLabel(argument);
    }
    SpliceKitBreakpointHit *hit = [SpliceKitBreakpointHit new];
    hit.breakpoint = bp;
    hit.receiver = receiver;
    hit.state = state;
    hit.resume = dispatch_semaphore_create(0);
    @synchronized (sBreakpoints) {
        if (sBreakpoints[key] != bp || ![bp.info[@"enabled"] boolValue] ||
            (sStepClass && ![sStepClass isEqualToString:receiverClass])) return;
        SpliceKit_clearBreakpointStep();
        [sHits addObject:hit];
        if ([bp.info[@"oneShot"] boolValue]) SpliceKit_removeBreakpoint(key);
    }

    @try {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            SpliceKit_withoutDebugMethodObservation(^{
                @try {
                    @synchronized (sBreakpoints) {
                        if (![sHits containsObject:hit]) return;
                    }
                    // The stopped call may itself hold the handle registry lock.
                    NSString *selfHandle = SpliceKit_storeHandle(receiver);
                    NSString *argHandle = argument ? SpliceKit_storeHandle(argument) : nil;
                    @synchronized (sBreakpoints) {
                        if (![sHits containsObject:hit]) return;
                        state[@"selfHandle"] = selfHandle;
                        if (argHandle) state[@"firstArgHandle"] = argHandle;
                    }
                    SpliceKit_broadcastEvent(@{@"type": @"breakpoint.hit", @"data": state});
                } @catch (NSException *exception) { /* The pause still has a deadline. */ }
            });
        });
        dispatch_semaphore_wait(hit.resume, dispatch_time(DISPATCH_TIME_NOW, kPauseTimeout));
    } @finally {
        @synchronized (sBreakpoints) { [sHits removeObjectIdenticalTo:hit]; }
    }
}

static NSDictionary *SpliceKit_inspectBreakpointSelf(NSDictionary *params, id receiver) {
    NSString *keyPath = SpliceKit_jsonString(params[@"keyPath"]);
    if (!keyPath.length) return @{@"error": @"keyPath parameter required"};
    @try {
        id value = [receiver valueForKeyPath:keyPath];
        NSString *desc = value ? [value description] : @"nil";
        if (desc.length > 2000) desc = [desc substringToIndex:2000];
        NSMutableDictionary *result = [@{@"keyPath": keyPath, @"value": desc ?: @"nil",
            @"class": value ? @(object_getClassName(value)) : @"nil"} mutableCopy];
        if (value && [params[@"storeResult"] boolValue]) result[@"handle"] = SpliceKit_storeHandle(value);
        return result;
    } @catch (NSException *exception) {
        return @{@"error": [NSString stringWithFormat:@"KVC failed: %@", exception.reason]};
    }
}

NSDictionary *SpliceKit_handleDebugBreakpoint(NSDictionary *params) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sBreakpoints = [NSMutableDictionary new];
        sHits = [NSMutableArray new];
    });

    NSString *act = params[@"action"] ?: @"add";
    if ([act isEqualToString:@"inspectSelf"]) {
        id receiver;
        @synchronized (sBreakpoints) { receiver = sHits.firstObject.receiver; }
        return receiver ? SpliceKit_inspectBreakpointSelf(params, receiver) : @{@"error": @"Not paused at a breakpoint"};
    }

    @synchronized (sBreakpoints) {
        if ([act isEqualToString:@"continue"] || [act isEqualToString:@"step"]) {
            BOOL step = [act isEqualToString:@"step"];
            SpliceKitBreakpointHit *hit = sHits.firstObject;
            if (!hit) {
                if (!step) SpliceKit_clearBreakpointStep();
                return @{@"error": @"Not paused at a breakpoint"};
            }
            SpliceKit_clearBreakpointStep();
            if (step) {
                sStepClass = hit.state[@"selfClass"];
                sStepOwner = hit.breakpoint.owner;
            }
            NSString *message = step ? [NSString stringWithFormat:@"Stepping — will break on next call to %@", sStepClass]
                                      : @"Execution resumed";
            SpliceKit_resumeBreakpointHit(0);
            return @{@"status": @"ok", @"message": message};
        }
        if ([act isEqualToString:@"inspect"]) {
            if (!sHits.count) return @{@"paused": @NO, @"message": @"Not paused at a breakpoint"};
            NSMutableDictionary *result = [sHits.firstObject.state mutableCopy];
            result[@"paused"] = @YES;
            return result;
        }
        if ([act isEqualToString:@"list"]) {
            NSMutableArray *list = [NSMutableArray arrayWithCapacity:sBreakpoints.count];
            for (NSString *key in sBreakpoints) {
                NSMutableDictionary *info = [sBreakpoints[key].info mutableCopy];
                info[@"key"] = key;
                [list addObject:info];
            }
            return @{@"breakpoints": list, @"count": @(list.count), @"paused": sHits.count ? @YES : @NO};
        }
        if ([act isEqualToString:@"removeAll"]) {
            NSArray *keys = sBreakpoints.allKeys;
            for (NSString *key in keys) SpliceKit_removeBreakpoint(key);
            SpliceKit_clearBreakpointStep();
            while (sHits.count) SpliceKit_resumeBreakpointHit(sHits.count - 1);
            return @{@"status": @"ok", @"removed": keys, @"count": @(keys.count)};
        }

        NSString *className = SpliceKit_jsonString(params[@"className"]);
        NSString *selectorName = SpliceKit_jsonString(params[@"selector"]);
        if (!className.length || !selectorName.length) {
            return @{@"error": @"className and selector parameters required"};
        }
        BOOL classMethod = [params[@"classMethod"] boolValue];
        NSString *key = SpliceKit_debugMethodKey(className, selectorName, classMethod);
        SpliceKitBreakpoint *bp = sBreakpoints[key];
        BOOL remove = [act isEqualToString:@"remove"];
        BOOL enable = [act isEqualToString:@"enable"], disable = [act isEqualToString:@"disable"];
        if (remove || enable || disable) {
            if (!bp) return @{@"error": [NSString stringWithFormat:@"No breakpoint at %@", key]};
            if (remove) SpliceKit_removeBreakpoint(key);
            else bp.info[@"enabled"] = @(enable);
            if (remove || disable) {
                for (NSUInteger i = sHits.count; i > 0; i--) {
                    if (sHits[i - 1].breakpoint == bp) SpliceKit_resumeBreakpointHit(i - 1);
                }
            }
            NSString *resultKey = remove ? @"removed" : (enable ? @"enabled" : @"disabled");
            return @{@"status": @"ok", resultKey: key};
        }
        if (![act isEqualToString:@"add"]) return @{@"error": @"Unknown breakpoint action"};
        if (bp) return @{@"status": @"ok", @"message": @"Breakpoint already set", @"key": key};

        Class cls = NSClassFromString(className);
        if (!cls) return @{@"error": [NSString stringWithFormat:@"Class not found: %@", className]};
        NSString *condition = SpliceKit_jsonString(params[@"condition"]);
        if (params[@"condition"] && !condition) return @{@"error": @"condition must be a string key path"};
        NSNumber *hitCount = SpliceKit_jsonNumber(params[@"hitCount"]);
        double count = hitCount.doubleValue;
        if (params[@"hitCount"] && (!hitCount || count < 1 || count >= (double)NSIntegerMax || trunc(count) != count)) {
            return @{@"error": @"hitCount must be a positive integer"};
        }
        SpliceKitConnectionV2 *owner = SpliceKitV2CurrentRequestConnection();
        if (owner && !SpliceKitV2SetDisconnectHook(owner, ^(SpliceKitConnectionV2 *closed) {
            SpliceKit_withoutDebugMethodObservation(^{ SpliceKit_breakpointClientClosed(closed); });
        })) return @{@"error": @"Breakpoint connection closed"};

        bp = [SpliceKitBreakpoint new];
        bp.owner = owner;
        NSObject *token = [NSObject new];
        bp.token = token;
        bp.info = [@{@"className": className, @"selector": selectorName, @"enabled": @YES,
            @"timestamp": NSDate.date.description, @"installed": @YES, @"mode": @"swizzle"} mutableCopy];
        if (classMethod) bp.info[@"classMethod"] = @YES;
        if (condition) bp.info[@"condition"] = condition;
        if (hitCount) bp.info[@"hitCount"] = hitCount;
        if ([params[@"oneShot"] boolValue]) bp.info[@"oneShot"] = @YES;
        NSString *error = nil;
        bp.hook = SpliceKit_installDebugMethodHook(cls, NSSelectorFromString(selectorName), classMethod,
            ^(id receiver, id argument) { SpliceKit_breakpointHit(key, token, selectorName, receiver, argument); },
            bp.info, &error);
        if (!bp.hook) return @{@"error": error};
        sBreakpoints[key] = bp;
        return @{@"status": @"ok", @"breakpoint": key, @"argCount": bp.info[@"argCount"], @"mode": @"swizzle"};
    }
}
