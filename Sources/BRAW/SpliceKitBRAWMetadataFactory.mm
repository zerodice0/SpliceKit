//
//  SpliceKitBRAWMetadataFactory.mm
//  Loads the Blackmagic RAW SDK framework and creates its factory.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

typedef IBlackmagicRawFactory *(*SpliceKitBRAWCreateFactoryFn)(void);
typedef IBlackmagicRawFactory *(*SpliceKitBRAWCreateFactoryFromPathFn)(CFStringRef loadPath);

static NSArray<NSDictionary *> *SpliceKitBRAWFrameworkCandidates(void) {
    return @[
        @{
            @"binary": @"/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries/BlackmagicRawAPI.framework/BlackmagicRawAPI",
            @"loadPath": @"/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries",
        },
        @{
            @"binary": @"/Applications/Blackmagic RAW/Blackmagic RAW Player.app/Contents/Frameworks/BlackmagicRawAPI.framework/BlackmagicRawAPI",
            @"loadPath": @"/Applications/Blackmagic RAW/Blackmagic RAW Player.app/Contents/Frameworks",
        },
    ];
}

IBlackmagicRawFactory *SpliceKitBRAWCreateFactory(NSString **frameworkBinaryOut,
                                                         NSString **frameworkLoadPathOut,
                                                         NSString **errorOut) {
    NSMutableArray<NSString *> *attempts = [NSMutableArray array];

    for (NSDictionary *candidate in SpliceKitBRAWFrameworkCandidates()) {
        NSString *binary = candidate[@"binary"];
        NSString *loadPath = candidate[@"loadPath"];

        if (![[NSFileManager defaultManager] fileExistsAtPath:binary]) {
            [attempts addObject:[NSString stringWithFormat:@"%@ (missing)", binary]];
            continue;
        }

        void *image = dlopen(binary.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (!image) {
            const char *message = dlerror();
            [attempts addObject:[NSString stringWithFormat:@"%@ (dlopen failed: %s)",
                                 binary, message ?: "unknown"]];
            continue;
        }

        auto fromPath = (SpliceKitBRAWCreateFactoryFromPathFn)dlsym(image, "CreateBlackmagicRawFactoryInstanceFromPath");
        auto direct = (SpliceKitBRAWCreateFactoryFn)dlsym(image, "CreateBlackmagicRawFactoryInstance");

        IBlackmagicRawFactory *factory = nullptr;
        if (fromPath) {
            factory = fromPath((__bridge CFStringRef)loadPath);
        }
        if (!factory && direct) {
            factory = direct();
        }
        if (!factory) {
            [attempts addObject:[NSString stringWithFormat:@"%@ (factory creation returned null)", binary]];
            continue;
        }

        if (frameworkBinaryOut) *frameworkBinaryOut = binary;
        if (frameworkLoadPathOut) *frameworkLoadPathOut = loadPath;
        return factory;
    }

    if (errorOut) {
        *errorOut = attempts.count > 0
            ? [NSString stringWithFormat:@"Unable to load Blackmagic RAW SDK: %@",
               [attempts componentsJoinedByString:@"; "]]
            : @"Unable to load Blackmagic RAW SDK";
    }
    return nullptr;
}

#endif
