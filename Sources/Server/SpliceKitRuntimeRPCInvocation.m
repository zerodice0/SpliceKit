//
//  SpliceKitRuntimeRPCInvocation.m
//  Resolves Objective-C targets and invokes methods with typed arguments.
//

#import "SpliceKitRuntimeRPCInternal.h"
#include <math.h>
#include <stdbool.h>

id SpliceKit_runtimeObjectGetter(id object, SEL selector) {
    Method method = class_getInstanceMethod(object_getClass(object), selector);
    if (!method || method_getNumberOfArguments(method) != 2) return nil;
    char type[16] = {0};
    method_getReturnType(method, type, sizeof(type));
    if (*SpliceKit_runtimeType(type) != '@') return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL SpliceKit_canInvoke(id target) {
    return SpliceKit_runtimeResponds(target, @selector(respondsToSelector:)) &&
        SpliceKit_runtimeResponds(target, @selector(methodSignatureForSelector:));
}

id SpliceKit_runtimeSingleton(Class cls, BOOL extended) {
    const SEL accessors[] = {
        @selector(sharedInstance), @selector(shared), @selector(defaultManager),
        @selector(sharedDocumentController), @selector(sharedApplication),
    };
    if (!SpliceKit_runtimeResponds(cls, @selector(respondsToSelector:))) return nil;
    NSUInteger count = extended ? sizeof(accessors) / sizeof(accessors[0]) : 3;
    for (NSUInteger i = 0; i < count; i++) {
        if ([cls respondsToSelector:accessors[i]]) {
            return SpliceKit_runtimeObjectGetter(cls, accessors[i]);
        }
    }
    return nil;
}

id SpliceKit_resolveTarget(NSDictionary *params) {
    NSString *name = SpliceKit_jsonString(params[@"target"] ?: params[@"className"]);
    if (!name.length) return nil;
    id target;
    if ([name hasPrefix:@"obj_"]) {
        target = SpliceKit_resolveHandle(name);
    } else {
        Class cls = objc_getClass(name.UTF8String);
        if (!cls) return nil;
        target = [params[@"classMethod"] boolValue] ? (id)cls : SpliceKit_runtimeSingleton(cls, YES);
    }
    return SpliceKit_canInvoke(target) ? target : nil;
}

static BOOL SpliceKit_setNumberArgument(NSInvocation *inv, NSUInteger index, char code,
                                       NSString *type, NSNumber *number) {
    if (!number) return NO;
    if ([type isEqualToString:@"double"] || [type isEqualToString:@"float"]) {
        if (code == 'f') {
            float value = number.floatValue;
            if (!isfinite(value)) return NO;
            [inv setArgument:&value atIndex:index];
            return YES;
        }
        if (code == 'd') {
            double value = number.doubleValue;
            [inv setArgument:&value atIndex:index];
            return YES;
        }
        return NO;
    }

    if ([type isEqualToString:@"bool"]) number = @(number.boolValue);
    // Round-trip the exact type rather than silently wrapping out-of-range values.
    switch (code) {
#define SET_INTEGER(code, ctype, accessor) \
        case code: { \
            ctype value = (ctype)number.accessor; \
            if ([number compare:@(value)] != NSOrderedSame) return NO; \
            [inv setArgument:&value atIndex:index]; \
            return YES; \
        }
        SET_INTEGER('B', bool, boolValue)
        SET_INTEGER('c', signed char, charValue)
        SET_INTEGER('C', unsigned char, unsignedCharValue)
        SET_INTEGER('s', short, shortValue)
        SET_INTEGER('S', unsigned short, unsignedShortValue)
        SET_INTEGER('i', int, intValue)
        SET_INTEGER('I', unsigned int, unsignedIntValue)
        SET_INTEGER('l', int32_t, intValue)
        SET_INTEGER('L', uint32_t, unsignedIntValue)
        SET_INTEGER('q', long long, longLongValue)
        SET_INTEGER('Q', unsigned long long, unsignedLongLongValue)
#undef SET_INTEGER
        default: return NO;
    }
}

static NSString *SpliceKit_setInvocationArgument(NSInvocation *inv, NSUInteger index, id spec,
                                                NSMutableArray **heldHandles) {
    const char *sigType = SpliceKit_runtimeType([inv.methodSignature getArgumentTypeAtIndex:index]);
    NSDictionary *arg = [spec isKindOfClass:[NSDictionary class]] ? spec : nil;
    NSString *type = arg[@"type"] ? SpliceKit_jsonString(arg[@"type"]) : @"nil";
    id raw = arg[@"value"];
    char code = *sigType;
    if (arg && type.length) {
        if ([type isEqualToString:@"nil"] || [type isEqualToString:@"sender"]) {
            BOOL sender = [type isEqualToString:@"sender"];
            if (code == '@' || (!sender && code && strchr("#*^:", code))) {
                void *value = NULL;
                [inv setArgument:&value atIndex:index];
                return nil;
            }
        } else if ([type isEqualToString:@"string"]) {
            NSString *value = SpliceKit_jsonString(raw);
            if (value && code == '@' && sigType[1] != '?') {
                [inv setArgument:&value atIndex:index];
                return nil;
            }
            if (value && code == '*') {
                const char *bytes = value.UTF8String;
                if (bytes) {
                    [inv setArgument:&bytes atIndex:index];
                    return nil;
                }
            }
        } else if ([type isEqualToString:@"handle"] && (code == '@' || code == '#')) {
            NSString *handle = SpliceKit_jsonString(raw);
            if (handle) {
                id object = SpliceKit_resolveHandle(handle);
                if (!object) return [NSString stringWithFormat:@"Handle not found: %@", handle];
                BOOL matches = code == '#' ? object_isClass(object) :
                    sigType[1] != '?' || SpliceKit_runtimeIsKindOfClass(object, objc_lookUpClass("NSBlock"));
                if (matches) {
                    if (!*heldHandles) *heldHandles = [NSMutableArray array];
                    [*heldHandles addObject:object];
                    [inv setArgument:&object atIndex:index];
                    return nil;
                }
            }
        } else if ([type isEqualToString:@"selector"] && code == ':') {
            NSString *name = SpliceKit_jsonString(raw);
            if (name.length) {
                SEL selector = NSSelectorFromString(name);
                [inv setArgument:&selector atIndex:index];
                return nil;
            }
        } else if ([type isEqualToString:@"cmtime"] && SpliceKit_runtimeIsCMTime(sigType) &&
                   [raw isKindOfClass:[NSDictionary class]]) {
            NSUInteger size = 0;
            NSGetSizeAndAlignment(sigType, &size, NULL);
            NSNumber *ticks = SpliceKit_jsonNumber(raw[@"value"]);
            NSNumber *scale = SpliceKit_jsonNumber(raw[@"timescale"]);
            int64_t value = ticks.longLongValue;
            int32_t timescale = scale.intValue;
            if (size == sizeof(CMTime) && ticks && scale && timescale > 0 &&
                [ticks compare:@(value)] == NSOrderedSame && [scale compare:@(timescale)] == NSOrderedSame) {
                CMTime time = CMTimeMake(value, timescale);
                [inv setArgument:&time atIndex:index];
                return nil;
            }
        } else if ([type isEqualToString:@"int"] || [type isEqualToString:@"bool"] ||
                   [type isEqualToString:@"float"] || [type isEqualToString:@"double"]) {
            if (SpliceKit_setNumberArgument(inv, index, code, type, SpliceKit_jsonNumber(raw))) return nil;
        }
    }
    return [NSString stringWithFormat:@"Refusing %@ argument %lu: type '%@' or its value does not match '%s'",
            NSStringFromSelector(inv.selector), (unsigned long)(index - 2), type ?: @"unknown", sigType];
}

static NSDictionary *SpliceKit_invokeMethod(id target, NSString *name, NSArray *args, BOOL returnHandle, BOOL legacy) {
    if (!SpliceKit_canInvoke(target)) {
        return @{@"error": @"Target does not support Objective-C method lookup"};
    }

    SEL selector = NSSelectorFromString(name);
    NSMethodSignature *sig = !legacy || [target respondsToSelector:selector]
        ? [target methodSignatureForSelector:selector] : nil;
    if (!sig || sig.numberOfArguments < 2) {
        return @{@"error": [NSString stringWithFormat:@"%@ does not respond to %@",
                            SpliceKit_runtimeClassName(target), name]};
    }
    const char *returnType = SpliceKit_runtimeType(sig.methodReturnType);
    NSString *lifetimeError = SpliceKit_runtimeLifetimeError(selector, returnType);
    if (lifetimeError) return @{@"error": lifetimeError};
    NSUInteger expected = sig.numberOfArguments - 2;
    if (args.count != expected) {
        return @{@"error": [NSString stringWithFormat:@"Expected %lu args for %@, got %lu",
                            (unsigned long)expected, name, (unsigned long)args.count]};
    }

    // There is no supported non-NULL error: out parameter for these selectors.
    if (selector == @selector(actionTrimDuration:forEdits:isDelta:error:) ||
        selector == @selector(operationTrimDuration:forEdits:isDelta:error:)) {
        return @{@"error": [NSString stringWithFormat:
            @"Refusing %@ with nil error: pointer; this selector is known to crash Final Cut "
            @"when the trim is constrained. Use a safe wrapper instead.", name]};
    }

    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.target = target;
    inv.selector = selector;
    // A plugin can release a handle between argument lookup and retainArguments.
    __attribute__((objc_precise_lifetime)) NSMutableArray *heldHandles = nil;
    for (NSUInteger i = 0; i < args.count; i++) {
        NSString *error = SpliceKit_setInvocationArgument(inv, i + 2, args[i], &heldHandles);
        if (error) return @{@"error": error};
    }
    [inv retainArguments];

    SpliceKitReturnOwnership ownership = *returnType == '@'
        ? SpliceKit_returnOwnership(target, selector) : SpliceKitReturnUnretained;
    if (ownership == SpliceKitReturnFromInit) {
        // NSInvocation does not supply the +1 receiver consumed by an initializer.
        (void)CFBridgingRetain(target);
    }
    [inv invoke];
    return legacy ? SpliceKit_serializeLegacyReturnValue(inv, ownership) :
        SpliceKit_serializeReturnValue(inv, returnHandle, ownership);
}

static NSDictionary *SpliceKit_handleRuntimeInvocation(NSDictionary *params, BOOL legacy) {
    NSString *targetName = SpliceKit_jsonString(legacy ? params[@"className"] :
                                              (params[@"target"] ?: params[@"className"]));
    NSString *selectorName = SpliceKit_jsonString(params[@"selector"]);
    if (!targetName.length || !selectorName.length) {
        return @{@"error": legacy ? @"className and selector required" : @"target and selector required"};
    }

    NSArray *args = legacy ? @[] : (params[@"args"] ?: @[]);
    if (![args isKindOfClass:[NSArray class]]) return @{@"error": @"args must be an array"};
    BOOL returnHandle = !legacy && [params[@"returnHandle"] boolValue];

    __block NSDictionary *result = @{@"error": @"Final Cut Pro did not start the invocation"};
    SpliceKit_executeOnMainThread(^{
        @try {
            id target;
            if (legacy) {
                Class cls = objc_getClass(targetName.UTF8String);
                if (!cls) {
                    result = @{@"error": [NSString stringWithFormat:@"Class %@ not found", targetName]};
                    return;
                }
                target = [params[@"classMethod"] boolValue] ? (id)cls : SpliceKit_runtimeSingleton(cls, NO);
                if (!target) {
                    result = @{@"error": @"Cannot get instance. Use classMethod:true or provide an instance path"};
                    return;
                }
            } else {
                target = SpliceKit_resolveTarget(params);
                if (!target) {
                    result = @{@"error": [NSString stringWithFormat:@"Cannot resolve target for invocation: %@", targetName]};
                    return;
                }
            }
            result = SpliceKit_invokeMethod(target, selectorName, args, returnHandle, legacy);
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@ - %@", e.name, e.reason]};
        }
    });
    return result;
}

NSDictionary *SpliceKit_handleCallMethodWithArgs(NSDictionary *params) {
    return SpliceKit_handleRuntimeInvocation(params, NO);
}

NSDictionary *SpliceKit_handleSystemCallMethod(NSDictionary *params) {
    return SpliceKit_handleRuntimeInvocation(params, YES);
}
