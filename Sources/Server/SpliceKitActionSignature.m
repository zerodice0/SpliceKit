//
//  SpliceKitActionSignature.m
//  Checks that a selector named by a caller can be sent the way an action is sent.
//

#import "SpliceKitServerInternal.h"

// A nil object also reads as 0, NO or a null pointer in the same register. A struct does not:
// it is passed by reference or in other registers, so the method would read or write stray memory.
static BOOL SpliceKit_typeFitsRegister(const char *type, const char *allowed) {
    while (*type && strchr("rnNoORV", *type)) type++;
    return *type && strchr(allowed, *type) != NULL;
}

NSString *SpliceKit_actionSignatureError(id target, SEL selector, BOOL allowsTrailingError) {
    NSString *name = NSStringFromSelector(selector);
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature) {
        return [NSString stringWithFormat:@"%@ does not respond to %@", NSStringFromClass([target class]), name];
    }
    NSUInteger count = signature.numberOfArguments - 2;
    BOOL fits = SpliceKit_typeFitsRegister(signature.methodReturnType, "vBcCsSiIlLqQ@#");
    if (count > 0) fits = fits && SpliceKit_typeFitsRegister([signature getArgumentTypeAtIndex:2], "@#BcCsSiIlLqQ");
    if (count == 2) {
        fits = fits && allowsTrailingError && strcmp([signature getArgumentTypeAtIndex:3], "^@") == 0;
    }
    if (fits && count <= 2) return nil;
    return [NSString stringWithFormat:
        @"%@ takes arguments that an action cannot supply. Call it with system.callMethodWithArgs.", name];
}
