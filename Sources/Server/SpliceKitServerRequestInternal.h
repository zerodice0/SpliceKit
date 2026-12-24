//
//  SpliceKitServerRequestInternal.h
//  Connects JSON-RPC request processing to the listener and built-in routes.
//

#ifndef SpliceKitServerRequestInternal_h
#define SpliceKitServerRequestInternal_h

#import <Foundation/Foundation.h>

NSDictionary *SpliceKit_handleRequest(NSDictionary *request);

#pragma GCC visibility push(hidden)

BOOL SpliceKit_dispatchEditingMethods(NSString *method, NSDictionary *params, NSDictionary *__strong *result);
BOOL SpliceKit_dispatchPanelsMethods(NSString *method, NSDictionary *params, NSDictionary *__strong *result);
BOOL SpliceKit_dispatchAutomationMethods(NSString *method, NSDictionary *params, NSDictionary *__strong *result);

#pragma GCC visibility pop

#endif
