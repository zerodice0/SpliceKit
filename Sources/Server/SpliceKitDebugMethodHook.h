#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@class SpliceKitDebugMethodHook;

NSString *SpliceKit_debugMethodKey(NSString *className, NSString *selectorName, BOOL classMethod);
NSString *SpliceKit_debugObjectLabel(id object);
void SpliceKit_withoutDebugMethodObservation(dispatch_block_t execute);
SpliceKitDebugMethodHook *SpliceKit_installDebugMethodHook(Class cls, SEL selector, BOOL classMethod,
    void (^observe)(id receiver, id argument), NSMutableDictionary *metadata, NSString **error);
void SpliceKit_removeDebugMethodHook(SpliceKitDebugMethodHook *hook);
