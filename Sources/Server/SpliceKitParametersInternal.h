//
//  SpliceKitParametersInternal.h
//  Effect lookup and editing shared by the params.* and effects.* handlers.
//

#ifndef SpliceKitParametersInternal_h
#define SpliceKitParametersInternal_h

#import "SpliceKitChannelsInternal.h"

#pragma GCC visibility push(hidden)

// A target is an FFEffect, or an FFEffectStack for clip settings such as volume.
id SpliceKit_parameterTarget(NSDictionary *params, NSString **error);
id SpliceKit_parameterRoot(id target);
id SpliceKit_parameterStack(id target);
id SpliceKit_parameterItem(id target);
id SpliceKit_parameterContainer(void);
BOOL SpliceKit_loadEffect(id effect, NSTimeInterval timeout);

// Runs `edit` as one undo step. A returned error cancels it.
NSString *SpliceKit_editParameters(id target, NSString *name, NSString *(^edit)(void));

NSArray *SpliceKit_describeParameters(id target, BOOL includeHidden, CMTime time);

#pragma GCC visibility pop

#endif
