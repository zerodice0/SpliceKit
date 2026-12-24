//
//  SpliceKitDebugRPCEval.m
//  Evaluates Objective-C expressions for debug.eval.
//

#import "SpliceKitRuntimeRPCInternal.h"

#pragma mark - Debug: Expression Evaluation
//
// Replaces lldb's `po` command. Walks ObjC property chains like
// "NSApp.delegate._targetLibrary.displayName" and returns the result.
//
static id SpliceKit_debugEvalInvokeZeroArgSelector(id target, SEL selector, NSString **errorOut) {
    if (!target || !selector) {
        if (errorOut) *errorOut = @"Missing target or selector";
        return nil;
    }

    NSMethodSignature *sig = SpliceKit_runtimeResponds(target, @selector(methodSignatureForSelector:))
        ? [target methodSignatureForSelector:selector] : nil;
    if (!sig) {
        if (errorOut) {
            *errorOut = [NSString stringWithFormat:@"%@ has no signature for %@",
                         SpliceKit_runtimeClassName(target), NSStringFromSelector(selector)];
        }
        return nil;
    }

    if (sig.numberOfArguments != 2) {
        if (errorOut) {
            *errorOut = [NSString stringWithFormat:@"%@ expects arguments and cannot be used in debug.eval",
                         NSStringFromSelector(selector)];
        }
        return nil;
    }

    const char *returnType = SpliceKit_runtimeType(sig.methodReturnType);
    NSString *lifetimeError = SpliceKit_runtimeLifetimeError(selector, returnType);
    if (lifetimeError) {
        if (errorOut) *errorOut = lifetimeError;
        return nil;
    }
    switch (returnType[0]) {
        case '@':
            switch (SpliceKit_returnOwnership(target, selector)) {
                case SpliceKitReturnFromInit: return ((SpliceKitInitSend)objc_msgSend)(target, selector);
                case SpliceKitReturnRetained: return ((SpliceKitRetainedSend)objc_msgSend)(target, selector);
                case SpliceKitReturnUnretained: return ((id (*)(id, SEL))objc_msgSend)(target, selector);
            }
            __builtin_unreachable();
        case '#':
            return ((Class (*)(id, SEL))objc_msgSend)(target, selector);
        case 'v':
            ((void (*)(id, SEL))objc_msgSend)(target, selector);
            return @"<void>";
        case 'B':
            return @(((BOOL (*)(id, SEL))objc_msgSend)(target, selector));
        case 'c':
            return @(((char (*)(id, SEL))objc_msgSend)(target, selector));
        case 'C':
            return @(((unsigned char (*)(id, SEL))objc_msgSend)(target, selector));
        case 's':
            return @(((short (*)(id, SEL))objc_msgSend)(target, selector));
        case 'S':
            return @(((unsigned short (*)(id, SEL))objc_msgSend)(target, selector));
        case 'i':
            return @(((int (*)(id, SEL))objc_msgSend)(target, selector));
        case 'I':
            return @(((unsigned int (*)(id, SEL))objc_msgSend)(target, selector));
        case 'l':
            return @(((long (*)(id, SEL))objc_msgSend)(target, selector));
        case 'L':
            return @(((unsigned long (*)(id, SEL))objc_msgSend)(target, selector));
        case 'q':
            return @(((long long (*)(id, SEL))objc_msgSend)(target, selector));
        case 'Q':
            return @(((unsigned long long (*)(id, SEL))objc_msgSend)(target, selector));
        case 'f':
            return @(((float (*)(id, SEL))objc_msgSend)(target, selector));
        case 'd':
            return @(((double (*)(id, SEL))objc_msgSend)(target, selector));
        case ':': {
            SEL value = ((SEL (*)(id, SEL))objc_msgSend)(target, selector);
            return value ? NSStringFromSelector(value) : @"(null selector)";
        }
        case '*': {
            const char *value = ((const char *(*)(id, SEL))objc_msgSend)(target, selector);
            return value ? [NSString stringWithUTF8String:value] : @"(null cstring)";
        }
        case '^': {
            void *value = ((void *(*)(id, SEL))objc_msgSend)(target, selector);
            return [NSString stringWithFormat:@"%p", value];
        }
        default:
            if (errorOut) {
                *errorOut = [NSString stringWithFormat:@"%@ returns unsupported type '%s' for debug.eval",
                             NSStringFromSelector(selector), returnType];
            }
            return nil;
    }
}

// debug.eval - Evaluate an ObjC expression chain in FCP's process
// {"method":"debug.eval","params":{"expression":"[NSApp delegate]"}}
// {"method":"debug.eval","params":{"expression":"[[NSApp delegate] _targetLibrary]","storeResult":true}}
// {"method":"debug.eval","params":{"target":"obj_1","chain":["sequence","primaryObject","containedItems","count"]}}
NSDictionary *SpliceKit_handleDebugEval(NSDictionary *params) {
    // Mode 1: KVC chain evaluation
    NSArray *chain = params[@"chain"];
    NSString *targetHandle = SpliceKit_jsonString(params[@"target"]);
    BOOL storeResult = [params[@"storeResult"] boolValue];
    if (chain && ![chain isKindOfClass:[NSArray class]]) return @{@"error": @"chain must be an array"};
    if (params[@"target"] && !targetHandle.length) return @{@"error": @"target must be a handle"};

    if (chain.count > 0) {
        __block NSDictionary *result = @{@"error": @"Final Cut Pro did not evaluate the chain"};
        SpliceKit_executeOnMainThread(^{
            @try {
                id obj = nil;
                if (targetHandle) {
                    obj = SpliceKit_resolveHandle(targetHandle);
                    if (!obj) { result = @{@"error": @"Handle not found"}; return; }
                } else {
                    obj = [NSApplication sharedApplication];
                }

                NSMutableArray *steps = [NSMutableArray array];
                for (NSString *step in chain) {
                    if (!SpliceKit_jsonString(step).length) {
                        result = @{@"error": @"chain steps must be nonempty strings"};
                        return;
                    }
                    if (!obj) {
                        [steps addObject:@{@"step": step, @"result": @"nil"}];
                        break;
                    }
                    SEL sel = NSSelectorFromString(step);
                    if (SpliceKit_runtimeResponds(obj, @selector(respondsToSelector:)) &&
                        [obj respondsToSelector:sel]) {
                        NSString *invokeError = nil;
                        obj = SpliceKit_debugEvalInvokeZeroArgSelector(obj, sel, &invokeError);
                        if (invokeError) {
                            result = @{@"error": invokeError};
                            return;
                        }
                    } else if (SpliceKit_runtimeResponds(obj, @selector(valueForKey:))) {
                        @try {
                            obj = [obj valueForKey:step];
                        } @catch (NSException *e) {
                            [steps addObject:@{@"step": step, @"error": e.reason ?: @"KVC failed"}];
                            obj = nil;
                            break;
                        }
                    } else {
                        result = @{@"error": @"Target does not support Objective-C method lookup or Key-Value Coding"};
                        return;
                    }
                    [steps addObject:@{
                        @"step": step,
                        @"class": SpliceKit_runtimeClassName(obj) ?: @"nil",
                        @"value": SpliceKit_runtimeDescription(obj, 500) ?: @"nil"
                    }];
                }

                NSMutableDictionary *res = [NSMutableDictionary dictionary];
                res[@"steps"] = steps;
                if (obj) {
                    res[@"result"] = SpliceKit_runtimeDescription(obj, 2000) ?: @"";
                    res[@"resultClass"] = SpliceKit_runtimeClassName(obj);
                    if (storeResult) {
                        res[@"handle"] = SpliceKit_storeHandle(obj);
                    }
                } else {
                    res[@"result"] = @"nil";
                }
                result = res;
            } @catch (NSException *e) {
                result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        return result;
    }

    // Mode 2: Simple selector-chain expression like "[NSApp delegate]" or "NSApp.delegate._targetLibrary"
    NSString *expression = SpliceKit_jsonString(params[@"expression"]);
    if (!expression.length) return @{@"error": @"expression or chain parameter required"};

    NSArray *parts = [expression componentsSeparatedByString:@"."];
    __block NSDictionary *result = @{@"error": @"Final Cut Pro did not evaluate the expression"};
    SpliceKit_executeOnMainThread(^{
        @try {
            id obj = nil;
            NSString *first = parts[0];

            // Resolve starting object
            if ([first isEqualToString:@"NSApp"]) {
                obj = [NSApplication sharedApplication];
            } else if ([first hasPrefix:@"obj_"]) {
                obj = SpliceKit_resolveHandle(first);
            } else {
                Class cls = NSClassFromString(first);
                if (cls) obj = SpliceKit_runtimeSingleton(cls, NO) ?: (id)cls;
            }

            if (!obj) {
                result = @{@"error": [NSString stringWithFormat:@"Could not resolve: %@", first]};
                return;
            }

            // Walk remaining chain
            for (NSUInteger i = 1; i < parts.count; i++) {
                NSString *prop = parts[i];
                if (!obj) { result = @{@"error": [NSString stringWithFormat:@"nil at step %@", prop]}; return; }

                SEL sel = NSSelectorFromString(prop);
                if (SpliceKit_runtimeResponds(obj, @selector(respondsToSelector:)) &&
                    [obj respondsToSelector:sel]) {
                    NSString *invokeError = nil;
                    obj = SpliceKit_debugEvalInvokeZeroArgSelector(obj, sel, &invokeError);
                    if (!obj && invokeError) {
                        result = @{@"error": invokeError};
                        return;
                    }
                } else if (SpliceKit_runtimeResponds(obj, @selector(valueForKey:))) {
                    @try { obj = [obj valueForKey:prop]; }
                    @catch (NSException *e) {
                        result = @{@"error": [NSString stringWithFormat:@"%@ does not respond to %@", SpliceKit_runtimeClassName(obj), prop]};
                        return;
                    }
                } else {
                    result = @{@"error": @"Target does not support Objective-C method lookup or Key-Value Coding"};
                    return;
                }
            }

            NSMutableDictionary *res = [NSMutableDictionary dictionary];
            if (obj) {
                res[@"result"] = SpliceKit_runtimeDescription(obj, 2000) ?: @"";
                res[@"class"] = SpliceKit_runtimeClassName(obj);
                if (storeResult) {
                    res[@"handle"] = SpliceKit_storeHandle(obj);
                }
            } else {
                res[@"result"] = @"nil";
            }
            result = res;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}
