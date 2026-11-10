#import <Foundation/Foundation.h>
#import "../../Sources/SpliceKitPluginAPI.h"
NSDictionary *FixtureSnapshot(void);
NSDictionary *FixtureIdentity(NSString *slot, NSError **error);
SpliceKitEventEnqueueResultV2 FixtureEmit(NSString *slot, NSDictionary *payload, NSError **error);
