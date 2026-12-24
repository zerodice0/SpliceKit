//
//  SpliceKitRuntimeRPCInvocation.m
//  Resolves Objective-C targets and invokes methods with typed arguments.
//

#import "SpliceKitServerInternal.h"

#pragma mark - system.callMethodWithArgs
//
// The swiss army knife — call any ObjC method on any class/instance with
// typed arguments. This is what makes SpliceKit powerful enough to do
// anything FCP can do, even things we didn't anticipate.
//

// Figure out what object the caller wants to talk to.
// Could be a handle ("obj_42"), a class name for a class method,
// or a class name that we try to resolve to a singleton instance.
id SpliceKit_resolveTarget(NSDictionary *params) {
    NSString *target = params[@"target"] ?: params[@"className"];
    BOOL isClassMethod = [params[@"classMethod"] boolValue];

    if ([target hasPrefix:@"obj_"]) {
        return SpliceKit_resolveHandle(target);
    }

    Class cls = objc_getClass([target UTF8String]);
    if (!cls) return nil;

    if (isClassMethod) return (id)cls;

    // No explicit instance — try common singleton patterns
    for (NSString *sel in @[@"sharedInstance", @"shared", @"defaultManager",
                            @"sharedDocumentController", @"sharedApplication"]) {
        if ([cls respondsToSelector:NSSelectorFromString(sel)]) {
            return ((id (*)(id, SEL))objc_msgSend)((id)cls, NSSelectorFromString(sel));
        }
    }
    return nil;
}

// Safety valve: some FCP selectors crash if you pass nil for their error: parameter.
// We learned this the hard way — actionTrimDuration:forEdits:isDelta:error: crashes
// FCP when the trim is rejected and error: is NULL (it tries to write through the
// null pointer). Rather than letting callers accidentally nuke FCP, we block these
// known-bad combinations upfront.
static BOOL SpliceKit_isKnownUnsafeNilErrorSelector(NSString *selectorName, NSArray *args,
                                                    NSString **reason) {
    if (![selectorName isKindOfClass:[NSString class]]) return NO;
    if (![args isKindOfClass:[NSArray class]] || args.count == 0) return NO;

    static NSSet<NSString *> *unsafeSelectors = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        unsafeSelectors = [NSSet setWithArray:@[
            @"actionTrimDuration:forEdits:isDelta:error:",
            @"operationTrimDuration:forEdits:isDelta:error:"
        ]];
    });

    if (![unsafeSelectors containsObject:selectorName]) return NO;

    NSDictionary *lastArg = [args.lastObject isKindOfClass:[NSDictionary class]] ? args.lastObject : nil;
    NSString *lastType = [lastArg[@"type"] isKindOfClass:[NSString class]] ? lastArg[@"type"] : @"nil";
    if (![lastType isEqualToString:@"nil"]) return NO;

    if (reason) {
        *reason = [NSString stringWithFormat:
                   @"Refusing %@ with nil error: pointer; this selector is known to crash Final Cut "
                   @"when the trim is constrained. Use a safe wrapper instead.",
                   selectorName];
    }
    return YES;
}

static BOOL SpliceKit_signatureExpectsObject(const char *sigType) {
    return sigType && sigType[0] == '@';
}

static BOOL SpliceKit_rejectScalarForObjectArgument(const char *sigType,
                                                    NSString *selectorName,
                                                    NSUInteger argIdx,
                                                    NSString *type,
                                                    NSDictionary **result) {
    if (!SpliceKit_signatureExpectsObject(sigType)) return NO;
    if (result) {
        *result = @{@"error": [NSString stringWithFormat:
            @"Refusing %@ argument %lu: caller supplied scalar type '%@' but selector expects an object",
            selectorName ?: @"selector",
            (unsigned long)(argIdx - 2),
            type ?: @"unknown"]};
    }
    return YES;
}

NSDictionary *SpliceKit_handleCallMethodWithArgs(NSDictionary *params) {
    NSString *targetName = params[@"target"] ?: params[@"className"];
    NSString *selectorName = params[@"selector"];
    NSArray *args = params[@"args"] ?: @[];
    BOOL returnHandle = [params[@"returnHandle"] boolValue];

    if (!targetName || !selectorName)
        return @{@"error": @"target and selector required"};

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id target = SpliceKit_resolveTarget(params);
            if (!target) {
                result = @{@"error": [NSString stringWithFormat:@"Cannot resolve target: %@", targetName]};
                return;
            }

            SEL selector = NSSelectorFromString(selectorName);
            NSMethodSignature *sig = [target methodSignatureForSelector:selector];
            if (!sig) {
                result = @{@"error": [NSString stringWithFormat:@"%@ does not respond to %@",
                            targetName, selectorName]};
                return;
            }

            NSUInteger expectedArgs = [sig numberOfArguments] - 2;
            if (args.count != expectedArgs) {
                result = @{@"error": [NSString stringWithFormat:
                    @"Expected %lu args for %@, got %lu",
                    (unsigned long)expectedArgs, selectorName, (unsigned long)args.count]};
                return;
            }

            NSString *unsafeReason = nil;
            if (SpliceKit_isKnownUnsafeNilErrorSelector(selectorName, args, &unsafeReason)) {
                result = @{@"error": unsafeReason ?: @"Unsafe selector invocation blocked"};
                return;
            }

            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:target];
            [inv setSelector:selector];
            [inv retainArguments];

            // Set arguments
            for (NSUInteger i = 0; i < args.count; i++) {
                NSDictionary *arg = args[i];
                NSString *type = arg[@"type"] ?: @"nil";
                NSUInteger argIdx = i + 2;
                const char *sigType = [sig getArgumentTypeAtIndex:argIdx];

                if ([type isEqualToString:@"string"]) {
                    NSString *val = [arg[@"value"] description];
                    // setArgument: blindly memcpy's sigof(arg) bytes from the
                    // source pointer, so the layout of `val` must match the
                    // selector's expected ObjC type encoding. If the selector
                    // wants a C-string (`*` / `r*`) and we pass &NSString*, the
                    // callee later strlen()s the NSString's isa as if it were
                    // a char* and crashes deep inside _platform_strlen.
                    // See APPLE-MACOS-K.
                    if (sigType[0] == '*' || (sigType[0] == 'r' && sigType[1] == '*')) {
                        const char *cstr = [val UTF8String] ?: "";
                        [inv setArgument:&cstr atIndex:argIdx];
                    } else {
                        [inv setArgument:&val atIndex:argIdx];
                    }
                } else if ([type isEqualToString:@"int"]) {
                    if (SpliceKit_rejectScalarForObjectArgument(sigType, selectorName, argIdx, type, &result)) return;
                    long long val = [arg[@"value"] longLongValue];
                    if (sigType[0] == 'i') { int v = (int)val; [inv setArgument:&v atIndex:argIdx]; }
                    else if (sigType[0] == 'q') { [inv setArgument:&val atIndex:argIdx]; }
                    else if (sigType[0] == 'Q') { unsigned long long v = (unsigned long long)val; [inv setArgument:&v atIndex:argIdx]; }
                    else { [inv setArgument:&val atIndex:argIdx]; }
                } else if ([type isEqualToString:@"double"]) {
                    if (SpliceKit_rejectScalarForObjectArgument(sigType, selectorName, argIdx, type, &result)) return;
                    double val = [arg[@"value"] doubleValue];
                    if (sigType[0] == 'f') { float v = (float)val; [inv setArgument:&v atIndex:argIdx]; }
                    else { [inv setArgument:&val atIndex:argIdx]; }
                } else if ([type isEqualToString:@"float"]) {
                    if (SpliceKit_rejectScalarForObjectArgument(sigType, selectorName, argIdx, type, &result)) return;
                    float val = [arg[@"value"] floatValue];
                    [inv setArgument:&val atIndex:argIdx];
                } else if ([type isEqualToString:@"bool"]) {
                    if (SpliceKit_rejectScalarForObjectArgument(sigType, selectorName, argIdx, type, &result)) return;
                    BOOL val = [arg[@"value"] boolValue];
                    [inv setArgument:&val atIndex:argIdx];
                } else if ([type isEqualToString:@"nil"] || [type isEqualToString:@"sender"]) {
                    id val = nil;
                    [inv setArgument:&val atIndex:argIdx];
                } else if ([type isEqualToString:@"handle"]) {
                    id val = SpliceKit_resolveHandle(arg[@"value"]);
                    if (!val) {
                        result = @{@"error": [NSString stringWithFormat:
                            @"Handle not found: %@", arg[@"value"]]};
                        return;
                    }
                    [inv setArgument:&val atIndex:argIdx];
                } else if ([type isEqualToString:@"cmtime"]) {
                    NSDictionary *tv = arg[@"value"];
                    SpliceKit_CMTime t = {
                        .value = [tv[@"value"] longLongValue],
                        .timescale = [tv[@"timescale"] intValue],
                        .flags = 1, .epoch = 0
                    };
                    [inv setArgument:&t atIndex:argIdx];
                } else if ([type isEqualToString:@"selector"]) {
                    SEL val = NSSelectorFromString(arg[@"value"]);
                    [inv setArgument:&val atIndex:argIdx];
                } else {
                    // Default: try as object (NSNull -> nil, otherwise wrap)
                    id val = nil;
                    [inv setArgument:&val atIndex:argIdx];
                }
            }

            SpliceKitReturnOwnership ownership = [sig methodReturnType][0] == '@'
                ? SpliceKit_returnOwnership(target, selector) : SpliceKitReturnUnretained;
            if (ownership == SpliceKitReturnFromInit) {
                // NSInvocation does not supply the +1 receiver consumed by an initializer.
                (void)CFBridgingRetain(target);
            }
            [inv invoke];
            result = SpliceKit_serializeReturnValue(inv, returnHandle, ownership);
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@ - %@",
                        e.name, e.reason]};
        }
    });

    return result;
}
