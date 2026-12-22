#import "../../Sources/SpliceKitPluginAPI.h"

static SpliceKitPluginAPI gLegacy;
static SpliceKitPluginHostV2 gHost;
static SpliceKitPluginOwnerV2 *gOwner;
static NSString *gPrefix;
static NSUInteger gCalls;
static long long gTotal;

BOOL SpliceKitPlugin_initV2(const SpliceKitPluginAPI *legacy,
                           const SpliceKitPluginHostV2 *host,
                           SpliceKitPluginOwnerV2 *owner, NSError **error) {
    gLegacy = *legacy;
    gHost = *host;
    gOwner = owner;
    gPrefix = [NSString stringWithUTF8String:legacy->pluginId];
    NSInteger salt = 37;
    NSMutableDictionary *metadata = [@{@"readOnly": @NO, @"copyMarker": @"registered"} mutableCopy];
    legacy->registerMethod([gPrefix stringByAppendingString:@".accumulate"],
        ^NSDictionary *(NSDictionary *params) {
            NSNumber *value = [params[@"value"] isKindOfClass:NSNumber.class] ? params[@"value"] : @0;
            gTotal += value.longLongValue;
            gCalls++;
            return @{@"total": @(gTotal), @"calls": @(gCalls),
                     @"checksum": @(gTotal * 3 + salt), @"paramsCount": @(params.count)};
        }, metadata);
    metadata[@"copyMarker"] = @"mutated-after-registration";
    legacy->registerMethod([gPrefix stringByAppendingString:@".scalarError"],
        ^NSDictionary *(NSDictionary *params) { return @{@"error": @"ordinary failure"}; }, @{});
    legacy->registerMethod([gPrefix stringByAppendingString:@".dictionaryError"],
        ^NSDictionary *(NSDictionary *params) {
            return @{@"error": @{@"code": @23, @"message": @"ordinary dictionary failure"}};
        }, @{});
    legacy->registerMethod([gPrefix stringByAppendingString:@".retire"],
        ^NSDictionary *(NSDictionary *params) {
            gLegacy.unregisterMethod([gPrefix stringByAppendingString:@".retire"]);
            gLegacy.registerMethod([gPrefix stringByAppendingString:@".spawned"],
                ^NSDictionary *(NSDictionary *child) {
                    return @{@"derived": @(gTotal * 7 + salt)};
                }, @{@"readOnly": @YES});
            return @{@"retiredAtTotal": @(gTotal)};
        }, @{@"readOnly": @NO});
    legacy->registerMethod([gPrefix stringByAppendingString:@".transportPayload"],
        ^NSDictionary *(NSDictionary *params) {
            NSString *pattern = @"0123456789abcdef";
            return @{@"payload": [@"" stringByPaddingToLength:[params[@"size"] unsignedIntegerValue]
                                                  withString:pattern startingAtIndex:0]};
        }, @{@"readOnly": @YES});
    legacy->registerMethod([gPrefix stringByAppendingString:@".transportUnserializable"],
        ^NSDictionary *(NSDictionary *params) { return @{@"value": [NSSet setWithObject:@"not JSON"]}; },
        @{@"readOnly": @YES});
    NSString *owned = [gPrefix stringByAppendingString:@".owned"];
    if (!host->registerMainRequestMethod(owner, owned,
        ^NSDictionary *(NSDictionary *params, SpliceKitRequestContextV2 *context) {
            NSError *identityError = nil;
            NSDictionary *identity = gHost.copyRequestIdentity(gOwner, context, &identityError);
            return identity ? @{@"route": @"owned", @"identity": identity} : @{@"error": @(identityError.code)};
        }, @{@"readOnly": @YES}, error)) return NO;
    legacy->registerMethod(owned, ^NSDictionary *(NSDictionary *params) {
        return @{@"route": @"forbidden-legacy-overwrite"};
    }, @{});
    legacy->unregisterMethod(owned);
    return YES;
}
