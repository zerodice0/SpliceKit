//
//  SpliceKitRuntimeRPC.m
//  Handles runtime introspection, basic method calls, object handles, and KVC properties.
//

#import "SpliceKitRuntimeRPCInternal.h"
#include <math.h>

#pragma mark - Request Handlers: Runtime Introspection (system.*)
//
// These handlers let clients explore FCP's ObjC runtime: list classes,
// enumerate methods, read ivars, walk inheritance chains. Essential for
// reverse-engineering FCP's private APIs without a debugger attached.
//
NSDictionary *SpliceKit_handleSystemGetClasses(NSDictionary *params) {
    NSString *filter = params[@"filter"];
    NSArray *allClasses = SpliceKit_allLoadedClasses();

    if (filter && filter.length > 0) {
        NSPredicate *predicate = [NSPredicate predicateWithFormat:
                                  @"SELF CONTAINS[cd] %@", filter];
        allClasses = [allClasses filteredArrayUsingPredicate:predicate];
    }

    return @{@"classes": allClasses, @"count": @(allClasses.count)};
}

NSDictionary *SpliceKit_handleSystemGetMethods(NSDictionary *params) {
    NSString *className = params[@"className"];
    if (!className) return @{@"error": @"className required"};

    Class cls = objc_getClass([className UTF8String]);
    if (!cls) return @{@"error": [NSString stringWithFormat:@"Class %@ not found", className]};

    BOOL includeSuper = [params[@"includeSuper"] boolValue];
    NSMutableDictionary *allMethods = [NSMutableDictionary dictionary];

    Class current = cls;
    while (current) {
        NSDictionary *methods = SpliceKit_methodsForClass(current);
        [allMethods addEntriesFromDictionary:methods];
        if (!includeSuper) break;
        current = class_getSuperclass(current);
        if (current == [NSObject class]) break;
    }

    // Also get class methods
    NSMutableDictionary *classMethods = [NSMutableDictionary dictionary];
    Class metaCls = object_getClass(cls);
    if (metaCls) {
        unsigned int count = 0;
        Method *methodList = class_copyMethodList(metaCls, &count);
        if (methodList) {
            for (unsigned int i = 0; i < count; i++) {
                SEL sel = method_getName(methodList[i]);
                NSString *name = NSStringFromSelector(sel);
                const char *types = method_getTypeEncoding(methodList[i]);
                classMethods[name] = @{
                    @"selector": name,
                    @"typeEncoding": types ? @(types) : @"",
                    @"imp": [NSString stringWithFormat:@"0x%lx",
                             (unsigned long)method_getImplementation(methodList[i])]
                };
            }
            free(methodList);
        }
    }

    return @{
        @"className": className,
        @"instanceMethods": allMethods,
        @"classMethods": classMethods,
        @"instanceMethodCount": @(allMethods.count),
        @"classMethodCount": @(classMethods.count)
    };
}

NSDictionary *SpliceKit_handleSystemVersion(NSDictionary *params) {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSOperatingSystemVersion osv = [[NSProcessInfo processInfo] operatingSystemVersion];
    NSString *osStr = [NSString stringWithFormat:@"%ld.%ld.%ld",
                       (long)osv.majorVersion, (long)osv.minorVersion, (long)osv.patchVersion];

    NSMutableDictionary *result = [@{
        @"splicekit_version": @SPLICEKIT_VERSION,
        @"fcp_version": info[@"CFBundleShortVersionString"] ?: @"unknown",
        @"fcp_build": info[@"CFBundleVersion"] ?: @"unknown",
        @"macos_version": osStr,
        @"pid": @(getpid()),
        @"arch": @
#if __arm64__
            "arm64"
#else
            "x86_64"
#endif
        ,
        @"swizzles": SpliceKit_getSwizzleResults(),
    } mutableCopy];

    // Add uptime
    NSTimeInterval uptime = [[NSProcessInfo processInfo] systemUptime];
    result[@"process_uptime_seconds"] = @((int)uptime);

    // Add signing info
    SecStaticCodeRef staticCode = NULL;
    OSStatus codeErr = SecStaticCodeCreateWithPath(
        (__bridge CFURLRef)[[NSBundle mainBundle] bundleURL], kSecCSDefaultFlags, &staticCode);
    if (codeErr == errSecSuccess && staticCode) {
        CFDictionaryRef signingInfo = NULL;
        OSStatus infoErr = SecCodeCopySigningInformation(
            (SecCodeRef)staticCode, kSecCSSigningInformation, &signingInfo);
        if (infoErr == errSecSuccess && signingInfo) {
            NSString *teamID = ((__bridge NSDictionary *)signingInfo)[@"teamid"];
            result[@"signing_team"] = teamID ?: @"ad-hoc";
            CFRelease(signingInfo);
        }
        CFRelease(staticCode);
    }

    return result;
}

NSDictionary *SpliceKit_handleSystemSwizzle(NSDictionary *params) {
    // Swizzle is more complex -- for now just report capability
    return @{@"error": @"Swizzle requires compiled IMP. Use system.callMethod for direct calls."};
}

NSDictionary *SpliceKit_handleSystemGetProperties(NSDictionary *params) {
    NSString *className = params[@"className"];
    if (!className) return @{@"error": @"className required"};

    Class cls = objc_getClass([className UTF8String]);
    if (!cls) return @{@"error": [NSString stringWithFormat:@"Class %@ not found", className]};

    NSMutableArray *properties = [NSMutableArray array];
    unsigned int count = 0;
    objc_property_t *propList = class_copyPropertyList(cls, &count);
    if (propList) {
        for (unsigned int i = 0; i < count; i++) {
            const char *name = property_getName(propList[i]);
            const char *attrs = property_getAttributes(propList[i]);
            [properties addObject:@{
                @"name": @(name),
                @"attributes": @(attrs)
            }];
        }
        free(propList);
    }

    return @{@"className": className, @"properties": properties, @"count": @(count)};
}

NSDictionary *SpliceKit_handleSystemGetProtocols(NSDictionary *params) {
    NSString *className = params[@"className"];
    if (!className) return @{@"error": @"className required"};

    Class cls = objc_getClass([className UTF8String]);
    if (!cls) return @{@"error": [NSString stringWithFormat:@"Class %@ not found", className]};

    NSMutableArray *protocols = [NSMutableArray array];
    unsigned int count = 0;
    Protocol * __unsafe_unretained *protoList = class_copyProtocolList(cls, &count);
    if (protoList) {
        for (unsigned int i = 0; i < count; i++) {
            [protocols addObject:@(protocol_getName(protoList[i]))];
        }
        free(protoList);
    }

    return @{@"className": className, @"protocols": protocols, @"count": @(count)};
}

NSDictionary *SpliceKit_handleSystemGetSuperchain(NSDictionary *params) {
    NSString *className = params[@"className"];
    if (!className) return @{@"error": @"className required"};

    Class cls = objc_getClass([className UTF8String]);
    if (!cls) return @{@"error": [NSString stringWithFormat:@"Class %@ not found", className]};

    NSMutableArray *chain = [NSMutableArray array];
    Class current = cls;
    while (current) {
        [chain addObject:NSStringFromClass(current)];
        current = class_getSuperclass(current);
    }

    return @{@"className": className, @"superchain": chain};
}

NSDictionary *SpliceKit_handleSystemGetIvars(NSDictionary *params) {
    NSString *className = params[@"className"];
    if (!className) return @{@"error": @"className required"};

    Class cls = objc_getClass([className UTF8String]);
    if (!cls) return @{@"error": [NSString stringWithFormat:@"Class %@ not found", className]};

    NSMutableArray *ivars = [NSMutableArray array];
    unsigned int count = 0;
    Ivar *ivarList = class_copyIvarList(cls, &count);
    if (ivarList) {
        for (unsigned int i = 0; i < count; i++) {
            const char *name = ivar_getName(ivarList[i]);
            const char *type = ivar_getTypeEncoding(ivarList[i]);
            ptrdiff_t offset = ivar_getOffset(ivarList[i]);
            [ivars addObject:@{
                @"name": name ? @(name) : @"<anon>",
                @"type": type ? @(type) : @"?",
                @"offset": @(offset)
            }];
        }
        free(ivarList);
    }

    return @{@"className": className, @"ivars": ivars, @"count": @(count)};
}

#pragma mark - Object Handlers
NSDictionary *SpliceKit_handleObjectGet(NSDictionary *params) {
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    if (!handle.length) return @{@"error": @"handle required"};

    __block NSDictionary *result = @{@"error": @"Final Cut Pro did not read the handle"};
    SpliceKit_executeOnMainThread(^{
        id obj = SpliceKit_resolveHandle(handle);
        result = obj ? @{@"handle": handle, @"class": SpliceKit_runtimeClassName(obj),
                         @"description": SpliceKit_runtimeDescription(obj, 500) ?: @"", @"valid": @YES} :
            @{@"error": [NSString stringWithFormat:@"Handle not found: %@", handle]};
    });
    return result;
}

NSDictionary *SpliceKit_handleObjectRelease(NSDictionary *params) {
    BOOL all = [params[@"all"] boolValue];
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    if (!all && !handle.length) return @{@"error": @"handle or all:true required"};

    __block NSDictionary *result = @{@"error": @"Final Cut Pro did not release the handle"};
    SpliceKit_executeOnMainThread(^{
        result = all ? @{@"released": @(SpliceKit_clearHandles())} :
            @{@"handle": handle, @"released": @(SpliceKit_removeHandle(handle))};
    });
    return result;
}

NSDictionary *SpliceKit_handleObjectList(NSDictionary *params) {
    return SpliceKit_listHandles();
}

#pragma mark - KVC Property Access
//
// Key-Value Coding lets clients read/write properties on any ObjC object
// by name, without needing to know the exact selector. Super handy for
// exploring FCP's object graph interactively.
//
NSDictionary *SpliceKit_handleGetProperty(NSDictionary *params) {
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    NSString *key = SpliceKit_jsonString(params[@"key"]);
    BOOL returnHandle = [params[@"returnHandle"] boolValue];
    if (!handle.length || !key.length) return @{@"error": @"handle and key required"};

    __block NSDictionary *result = @{@"error": @"Final Cut Pro did not read the property"};
    SpliceKit_executeOnMainThread(^{
        @try {
            id obj = SpliceKit_resolveHandle(handle);
            if (!obj) { result = @{@"error": @"Handle not found"}; return; }
            if (!SpliceKit_runtimeResponds(obj, @selector(valueForKey:))) {
                result = @{@"error": @"Target does not support Key-Value Coding"};
                return;
            }

            id value = [obj valueForKey:key];
            if (!value) {
                result = @{@"key": key, @"result": [NSNull null]};
            } else if (returnHandle) {
                NSString *h = SpliceKit_storeHandle(value);
                result = @{@"key": key, @"handle": h, @"class": SpliceKit_runtimeClassName(value),
                           @"description": SpliceKit_runtimeDescription(value, 500) ?: @""};
            } else {
                result = @{@"key": key, @"result": SpliceKit_runtimeDescription(value, 2000) ?: @"",
                           @"class": SpliceKit_runtimeClassName(value)};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"KVC error: %@", e.reason]};
        }
    });
    return result;
}

static BOOL SpliceKit_decodeKVCValue(NSDictionary *spec, id *value) {
    NSString *type = spec[@"type"] ? SpliceKit_jsonString(spec[@"type"]) : @"string";
    id raw = spec[@"value"];
    if ([type isEqualToString:@"nil"]) return YES;
    if ([type isEqualToString:@"string"]) {
        *value = SpliceKit_jsonString(raw);
        return *value != nil;
    }
    if ([type isEqualToString:@"handle"]) {
        *value = SpliceKit_resolveHandle(SpliceKit_jsonString(raw));
        return *value != nil;
    }
    NSNumber *number = SpliceKit_jsonNumber(raw);
    if (!number) return NO;
    if ([type isEqualToString:@"int"]) {
        NSNumber *integer = @(number.longLongValue);
        if ([number compare:integer] != NSOrderedSame) integer = @(number.unsignedLongLongValue);
        if ([number compare:integer] != NSOrderedSame) return NO;
        *value = integer;
    } else if ([type isEqualToString:@"double"]) {
        *value = @(number.doubleValue);
    } else if ([type isEqualToString:@"bool"]) {
        *value = @(number.boolValue);
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKit_kvcValueMatchesType(id value, const char *encoding) {
    const char *type = SpliceKit_runtimeType(encoding);
    if (*type == '@') {
        if (!value) return YES;
        if (type[1] == '?') return SpliceKit_runtimeIsKindOfClass(value, objc_lookUpClass("NSBlock"));
        if (type[1] == '"') {
            const char *name = type + 2;
            size_t length = strcspn(name, "<\"");
            if (length) {
                NSString *className = [[NSString alloc] initWithBytes:name length:length encoding:NSUTF8StringEncoding];
                if (!SpliceKit_runtimeIsKindOfClass(value, NSClassFromString(className))) return NO;
            }
        }
        return YES;
    }
    if (*type == '#') return !value || object_isClass(value);
    if (*type && strchr("BcCsSiIlLqQfdD", *type)) {
        return SpliceKit_runtimeIsKindOfClass(value, [NSNumber class]) && isfinite([value doubleValue]);
    }
    if (*type == '{' && SpliceKit_runtimeIsKindOfClass(value, [NSValue class])) {
        return strcmp([value objCType], type) == 0;
    }
    return NO;
}

static BOOL SpliceKit_kvcCanSetValue(id obj, NSString *key, id value, BOOL modelObject) {
    Class cls = object_getClass(obj);
    objc_property_t property = class_getProperty(cls, key.UTF8String);
    BOOL declared = NO;
    if (property) {
        char *type = property_copyAttributeValue(property, "T");
        if (type) {
            BOOL matches = SpliceKit_kvcValueMatchesType(value, type);
            declared = strcmp(SpliceKit_runtimeType(type), "@") != 0;
            free(type);
            if (!matches) return NO;
        }
    }

    NSString *capitalized = [[[key substringToIndex:1] uppercaseString]
        stringByAppendingString:[key substringFromIndex:1]];
    SEL setter = NSSelectorFromString([NSString stringWithFormat:@"set%@:", capitalized]);
    Method method = class_getInstanceMethod(cls, setter);
    if (!method) {
        setter = NSSelectorFromString([NSString stringWithFormat:@"_set%@:", capitalized]);
        method = class_getInstanceMethod(cls, setter);
    }
    if (method) {
        if (method_getNumberOfArguments(method) != 3) return NO;
        char *type = method_copyArgumentType(method, 2);
        BOOL matches = type && SpliceKit_kvcValueMatchesType(value, type);
        BOOL untypedObject = type && strcmp(SpliceKit_runtimeType(type), "@") == 0;
        free(type);
        if (!matches) return NO;
        if (declared || !untypedObject) return YES;
    } else if (SpliceKit_runtimeResponds(cls, @selector(accessInstanceVariablesDirectly)) &&
               ![cls accessInstanceVariablesDirectly]) {
        return declared || !modelObject;
    }

    // Method encodings often erase an object's class; KVC's backing ivar can still declare it.
    for (NSString *name in @[[@"_" stringByAppendingString:key],
                             [@"_is" stringByAppendingString:capitalized],
                             key, [@"is" stringByAppendingString:capitalized]]) {
        Ivar ivar = class_getInstanceVariable(cls, name.UTF8String);
        if (ivar) return SpliceKit_kvcValueMatchesType(value, ivar_getTypeEncoding(ivar));
    }
    return property || !modelObject;
}

static BOOL SpliceKit_isKVCModelObject(id obj) {
    return SpliceKit_runtimeIsKindOfClass(obj, objc_lookUpClass("FFBaseDSObject")) ||
        SpliceKit_runtimeIsKindOfClass(obj, objc_lookUpClass("FFLibraryItem")) ||
        SpliceKit_runtimeIsKindOfClass(obj, objc_lookUpClass("FFLibrary"));
}

static NSString *SpliceKit_setKVCModelProperty(id obj, NSString *key, id value) {
    NSString *(^writeValue)(void) = ^NSString *{
        [obj setValue:value forKey:key];
        return nil;
    };
    NSString *name = @"Set Property";
    id sequence = nil;
    if (SpliceKit_runtimeIsKindOfClass(obj, objc_lookUpClass("FFAnchoredSequence"))) {
        sequence = obj;
    } else if (SpliceKit_runtimeIsKindOfClass(obj, objc_lookUpClass("FFAnchoredObject"))) {
        sequence = SpliceKit_runtimeObjectGetter(obj, @selector(sequence));
    }
    id owner = sequence ?: obj;
    if (sequence) {
        id active = SpliceKit_runtimeObjectGetter(SpliceKit_getActiveTimelineModule(), @selector(sequence));
        if (active == sequence) {
            return SpliceKit_performTimelineEdit(name, ^NSString *(id timeline, id current, id root) {
                return current == sequence ? writeValue() : @"Active project changed";
            });
        }
    } else if (SpliceKit_runtimeIsKindOfClass(obj, objc_lookUpClass("FFEffect"))) {
        owner = SpliceKit_runtimeObjectGetter(obj, @selector(effectStack));
    }

    // Libraries and detached objects have no native edit to join.
    if (!SpliceKit_runtimeObjectGetter(owner, @selector(library)) ||
        !SpliceKit_runtimeResponds(owner, @selector(actionBegin:animationHint:deferUpdates:))) {
        return writeValue();
    }
    return SpliceKit_performLibraryEdit(owner, name, writeValue);
}

NSDictionary *SpliceKit_handleSetProperty(NSDictionary *params) {
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    NSString *key = SpliceKit_jsonString(params[@"key"]);
    if (!handle.length || !key.length) return @{@"error": @"handle and key required"};
    NSDictionary *spec = params[@"value"];
    if (![spec isKindOfClass:[NSDictionary class]]) return @{@"error": @"value must be a typed object"};

    __block NSDictionary *result = @{@"error": @"Final Cut Pro did not set the property"};
    SpliceKit_executeOnMainThread(^{
        @try {
            id obj = SpliceKit_resolveHandle(handle);
            if (!obj) { result = @{@"error": @"Handle not found"}; return; }
            if (!SpliceKit_runtimeResponds(obj, @selector(setValue:forKey:))) {
                result = @{@"error": @"Target does not support Key-Value Coding"};
                return;
            }

            id value = nil;
            if (!SpliceKit_decodeKVCValue(spec, &value)) {
                result = @{@"error": @"Invalid property value, unknown type, or missing handle"};
                return;
            }
            BOOL isModel = SpliceKit_isKVCModelObject(obj);
            if (!SpliceKit_kvcCanSetValue(obj, key, value, isModel)) {
                result = @{@"error": [NSString stringWithFormat:@"Refusing value for %@: incompatible or undeclared property type", key]};
                return;
            }
            if (isModel) {
                NSString *error = SpliceKit_setKVCModelProperty(obj, key, value);
                if (error) { result = @{@"error": error}; return; }
            } else {
                [obj setValue:value forKey:key];
            }
            result = @{@"key": key, @"status": @"ok",
                       @"warning": @"Direct KVC may bypass undo. Use action pattern for undoable edits."};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"KVC error: %@", e.reason]};
        }
    });
    return result;
}
