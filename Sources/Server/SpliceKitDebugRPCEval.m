//
//  SpliceKitDebugRPCEval.m
//  Evaluates Objective-C expressions for debug.eval.
//

#import "SpliceKitServerInternal.h"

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

    NSMethodSignature *sig = [target methodSignatureForSelector:selector];
    if (!sig) {
        if (errorOut) {
            *errorOut = [NSString stringWithFormat:@"%@ has no signature for %@",
                         NSStringFromClass([target class]), NSStringFromSelector(selector)];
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

    const char *returnType = sig.methodReturnType;
    switch (returnType[0]) {
        case '@':
        case '#':
            return ((id (*)(id, SEL))objc_msgSend)(target, selector);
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
    NSString *targetHandle = params[@"target"];
    BOOL storeResult = [params[@"storeResult"] boolValue];

    if (chain && chain.count > 0) {
        __block NSDictionary *result = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id obj = nil;
                if (targetHandle) {
                    obj = SpliceKit_resolveHandle(targetHandle);
                    if (!obj) { result = @{@"error": @"Handle not found"}; return; }
                } else {
                    // Start from NSApp
                    obj = ((id (*)(id, SEL))objc_msgSend)(
                        objc_getClass("NSApplication"), @selector(sharedApplication));
                }

                NSMutableArray *steps = [NSMutableArray array];
                for (NSString *step in chain) {
                    if (!obj) {
                        [steps addObject:@{@"step": step, @"result": @"nil"}];
                        break;
                    }
                    SEL sel = NSSelectorFromString(step);
                    if (![obj respondsToSelector:sel]) {
                        // Try KVC
                        @try {
                            obj = [obj valueForKey:step];
                        } @catch (NSException *e) {
                            [steps addObject:@{@"step": step, @"error": e.reason ?: @"KVC failed"}];
                            obj = nil;
                            break;
                        }
                    } else {
                        NSString *invokeError = nil;
                        obj = SpliceKit_debugEvalInvokeZeroArgSelector(obj, sel, &invokeError);
                        if (!obj && invokeError) {
                            [steps addObject:@{@"step": step, @"error": invokeError}];
                            break;
                        }
                    }
                    NSString *desc = obj ? [obj description] : @"nil";
                    if (desc.length > 500) desc = [desc substringToIndex:500];
                    [steps addObject:@{
                        @"step": step,
                        @"class": obj ? NSStringFromClass([obj class]) : @"nil",
                        @"value": desc
                    }];
                }

                NSMutableDictionary *res = [NSMutableDictionary dictionary];
                res[@"steps"] = steps;
                if (obj) {
                    NSString *desc = [obj description];
                    if (desc.length > 2000) desc = [desc substringToIndex:2000];
                    res[@"result"] = desc;
                    res[@"resultClass"] = NSStringFromClass([obj class]);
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
    NSString *expression = params[@"expression"];
    if (!expression) return @{@"error": @"expression or chain parameter required"};

    // Parse dot-separated chain: "NSApp.delegate._targetLibrary.displayName"
    NSArray *parts = [expression componentsSeparatedByString:@"."];
    if (parts.count < 1) return @{@"error": @"Empty expression"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id obj = nil;
            NSString *first = parts[0];

            // Resolve starting object
            if ([first isEqualToString:@"NSApp"]) {
                obj = ((id (*)(id, SEL))objc_msgSend)(
                    objc_getClass("NSApplication"), @selector(sharedApplication));
            } else if ([first hasPrefix:@"obj_"]) {
                obj = SpliceKit_resolveHandle(first);
            } else {
                Class cls = NSClassFromString(first);
                if (cls) {
                    // Try common singleton accessors
                    for (NSString *acc in @[@"sharedInstance", @"shared", @"defaultManager"]) {
                        SEL s = NSSelectorFromString(acc);
                        if ([cls respondsToSelector:s]) {
                            obj = ((id (*)(id, SEL))objc_msgSend)(cls, s);
                            break;
                        }
                    }
                    if (!obj) obj = (id)cls; // Use class itself
                }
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
                if ([obj respondsToSelector:sel]) {
                    NSString *invokeError = nil;
                    obj = SpliceKit_debugEvalInvokeZeroArgSelector(obj, sel, &invokeError);
                    if (!obj && invokeError) {
                        result = @{@"error": invokeError};
                        return;
                    }
                } else {
                    @try { obj = [obj valueForKey:prop]; }
                    @catch (NSException *e) {
                        result = @{@"error": [NSString stringWithFormat:@"%@ does not respond to %@", NSStringFromClass([obj class]), prop]};
                        return;
                    }
                }
            }

            NSMutableDictionary *res = [NSMutableDictionary dictionary];
            if (obj) {
                NSString *desc = [obj description];
                if (desc.length > 2000) desc = [desc substringToIndex:2000];
                res[@"result"] = desc;
                res[@"class"] = NSStringFromClass([obj class]);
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
