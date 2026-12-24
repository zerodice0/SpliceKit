#ifndef SpliceKitRuntimeRPCInternal_h
#define SpliceKitRuntimeRPCInternal_h

#import "SpliceKitServerInternal.h"
#include <string.h>

static inline BOOL SpliceKit_runtimeResponds(id object, SEL selector) {
    Class cls = object_getClass(object);
    return cls && class_respondsToSelector(cls, selector);
}

static inline BOOL SpliceKit_runtimeIsKindOfClass(id object, Class expected) {
    if (!expected) return NO;
    for (Class cls = object_getClass(object); cls; cls = class_getSuperclass(cls)) {
        if (cls == expected) return YES;
    }
    return NO;
}

static inline NSString *SpliceKit_runtimeClassName(id object) {
    if (!object) return nil;
    Class cls = SpliceKit_runtimeResponds(object, @selector(class)) ? [object class] : Nil;
    return NSStringFromClass(cls ?: (object_isClass(object) ? (Class)object : object_getClass(object)));
}

static inline NSString *SpliceKit_runtimeDescription(id object, NSUInteger limit) {
    NSString *text = SpliceKit_runtimeResponds(object, @selector(description)) ? [object description] : nil;
    if (!SpliceKit_runtimeIsKindOfClass(text, [NSString class])) return nil;
    return text.length > limit ? [text substringToIndex:limit] : text;
}

static inline const char *SpliceKit_runtimeType(const char *type) {
    while (*type && strchr("rnNoORV", *type)) type++;
    return type;
}

static inline BOOL SpliceKit_runtimeIsCMTime(const char *type) {
    return strcmp(type, @encode(CMTime)) == 0;
}

#pragma GCC visibility push(hidden)
id SpliceKit_runtimeObjectGetter(id object, SEL selector);
id SpliceKit_runtimeSingleton(Class cls, BOOL extended);
NSString *SpliceKit_runtimeLifetimeError(SEL selector, const char *returnType);
NSDictionary *SpliceKit_serializeLegacyReturnValue(NSInvocation *invocation, SpliceKitReturnOwnership ownership);
#pragma GCC visibility pop

#endif
