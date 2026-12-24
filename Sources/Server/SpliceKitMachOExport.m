//
//  SpliceKitMachOExport.m
//  Mach-O section and symbol table export, and notification name discovery.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Mach-O Section & Symbol Table Export
//
// Reads raw Mach-O sections (__objc_selrefs, __objc_classrefs) and the symbol
// table from loaded binaries, revealing cross-reference patterns. Falls back to
// runtime APIs for shared-cache frameworks where raw section walking is unsafe.
//

// Enumerate ObjC selector references, class references, and categories for an image
// Helper: check if an image is in the dyld shared cache (unsafe for section/symtab walking)
static BOOL SpliceKit_isInSharedCache(const struct mach_header_64 *header) {
    // MH_DYLIB_IN_CACHE flag (0x80000000) indicates shared cache membership
    return (header->flags & 0x80000000) != 0;
}

NSDictionary *SpliceKit_handleGetImageSections(NSDictionary *params) {
    NSString *binaryName = params[@"binary"];
    if (!binaryName) return @{@"error": @"binary parameter required"};

    uint32_t imageCount = _dyld_image_count();
    const struct mach_header_64 *foundHeader = NULL;
    intptr_t foundSlide = 0;
    NSString *foundPath = nil;

    for (uint32_t i = 0; i < imageCount; i++) {
        const char *imageName = _dyld_get_image_name(i);
        if (!imageName) continue;
        NSString *path = @(imageName);
        NSString *shortName = [path lastPathComponent];
        if ([shortName localizedCaseInsensitiveContainsString:binaryName]
            || [path localizedCaseInsensitiveContainsString:binaryName]) {
            foundHeader = (const struct mach_header_64 *)_dyld_get_image_header(i);
            foundSlide = _dyld_get_image_vmaddr_slide(i);
            foundPath = path;
            break;
        }
    }
    if (!foundHeader) return @{@"error": [NSString stringWithFormat:@"Image not found: %@", binaryName]};

    // Shared cache images have remapped sections — skip unsafe section reads
    BOOL inCache = SpliceKit_isInSharedCache(foundHeader);

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"binary"] = [foundPath lastPathComponent];
    result[@"path"] = foundPath;
    result[@"slide"] = [NSString stringWithFormat:@"0x%lx", (unsigned long)foundSlide];
    result[@"inSharedCache"] = @(inCache);

    if (inCache) {
        // For shared cache images, use ObjC runtime APIs instead of raw section reads
        // Get selectors referenced by classes in this image
        unsigned int classCount = 0;
        const char **classNames = objc_copyClassNamesForImage([foundPath UTF8String], &classCount);
        NSMutableSet *selectors = [NSMutableSet set];
        NSMutableSet *classRefs = [NSMutableSet set];
        if (classNames) {
            for (unsigned int j = 0; j < classCount; j++) {
                Class cls = objc_getClass(classNames[j]);
                if (!cls) continue;
                // Collect selectors from methods
                unsigned int mCount = 0;
                Method *methods = class_copyMethodList(cls, &mCount);
                if (methods) {
                    for (unsigned int m = 0; m < mCount; m++) {
                        [selectors addObject:NSStringFromSelector(method_getName(methods[m]))];
                    }
                    free(methods);
                }
                // Collect superclass name
                Class super = class_getSuperclass(cls);
                if (super) [classRefs addObject:NSStringFromClass(super)];
            }
            free(classNames);
        }
        result[@"selectorRefs"] = [selectors allObjects];
        result[@"selectorRefCount"] = @(selectors.count);
        result[@"classRefs"] = [classRefs allObjects];
        result[@"classRefCount"] = @(classRefs.count);
        result[@"superclassRefs"] = @[];
        result[@"note"] = @"Shared cache image — used ObjC runtime APIs instead of raw section reads";
        return result;
    }

    // Non-cache images: safe to read sections directly
    @try {
        unsigned long selrefsSize = 0;
        SEL *selrefs = (SEL *)getsectiondata(foundHeader, "__DATA_CONST", "__objc_selrefs", &selrefsSize);
        if (!selrefs) selrefs = (SEL *)getsectiondata(foundHeader, "__DATA", "__objc_selrefs", &selrefsSize);
        NSMutableArray *selectorRefs = [NSMutableArray array];
        if (selrefs) {
            unsigned long selCount = selrefsSize / sizeof(SEL);
            for (unsigned long j = 0; j < selCount; j++) {
                @try {
                    NSString *selName = NSStringFromSelector(selrefs[j]);
                    if (selName) [selectorRefs addObject:selName];
                } @catch (NSException *e) { /* skip */ }
            }
        }
        result[@"selectorRefs"] = selectorRefs;
        result[@"selectorRefCount"] = @(selectorRefs.count);

        unsigned long classrefsSize = 0;
        void *classrefsRaw = (void *)getsectiondata(foundHeader, "__DATA_CONST", "__objc_classrefs", &classrefsSize);
        if (!classrefsRaw) classrefsRaw = (void *)getsectiondata(foundHeader, "__DATA", "__objc_classrefs", &classrefsSize);
        NSMutableArray *classRefNames = [NSMutableArray array];
        if (classrefsRaw) {
            void **classrefs = (void **)classrefsRaw;
            unsigned long crCount = classrefsSize / sizeof(void *);
            for (unsigned long j = 0; j < crCount; j++) {
                @try {
                    if (classrefs[j]) {
                        const char *name = class_getName((__bridge Class)classrefs[j]);
                        if (name) [classRefNames addObject:@(name)];
                    }
                } @catch (NSException *e) { /* skip */ }
            }
        }
        result[@"classRefs"] = classRefNames;
        result[@"classRefCount"] = @(classRefNames.count);
        result[@"superclassRefs"] = @[];
    } @catch (NSException *e) {
        result[@"error"] = [NSString stringWithFormat:@"Section read failed: %@", e.reason];
    }

    return result;
}

// Enumerate symbols for the image's live Objective-C methods.
static NSDictionary *SpliceKit_getImageSymbols(NSDictionary *params, SpliceKitRuntimeSnapshot *snapshot) {
    NSString *binaryName = params[@"binary"];
    NSString *filter = params[@"filter"]; // optional name filter
    BOOL demangleSwift = ![params[@"demangle"] isEqual:@NO]; // default YES

    SpliceKitRuntimeImage *foundImage = nil;
    for (SpliceKitRuntimeImage *image in snapshot->images) {
        if (SpliceKit_runtimeImageMatches(image, binaryName)) {
            foundImage = image;
            break;
        }
    }
    intptr_t foundSlide = foundImage ? _dyld_get_image_vmaddr_slide(foundImage->index) : 0;
    const struct mach_header_64 *foundHeader = foundImage
        ? (const struct mach_header_64 *)_dyld_get_image_header(foundImage->index) : NULL;
    if (!SpliceKit_runtimeSnapshotIsCurrent(snapshot)) return nil;
    if (!foundHeader) return @{@"error": [NSString stringWithFormat:@"Image not found: %@", binaryName]};

    // Shared cache images have remapped symbol tables — LC_SYMTAB offsets are invalid
    if (SpliceKit_isInSharedCache(foundHeader)) {
        return @{
            @"binary": foundImage->name,
            @"path": foundImage->path,
            @"inSharedCache": @YES,
            @"symbols": @[],
            @"exportedCount": @0,
            @"swiftDemangledCount": @0,
            @"note": @"Shared cache image — LC_SYMTAB not accessible. Use dladdr per-method instead."
        };
    }

    SpliceKitSwiftDemangler demangler = demangleSwift
        ? (SpliceKitSwiftDemangler)dlsym(RTLD_DEFAULT, "swift_demangle") : NULL;
    NSMutableArray *symbols = [NSMutableArray array];
    CFMutableSetRef seenAddresses = CFSetCreateMutable(NULL, 0, NULL);
    NSUInteger swiftCount = 0;

    for (NSString *className in SpliceKit_runtimeImageClasses(snapshot, foundImage)) {
        Class cls = objc_getClass(className.UTF8String);
        if (!cls) continue;

        // Instance + class methods
        for (int pass = 0; pass < 2; pass++) {
            Class target = (pass == 0) ? cls : object_getClass(cls);
            unsigned int mCount = 0;
            Method *methods = class_copyMethodList(target, &mCount);
            if (!methods) continue;

            for (unsigned int m = 0; m < mCount; m++) {
                IMP imp = method_getImplementation(methods[m]);
                const void *key = (const void *)imp;
                if (CFSetContainsValue(seenAddresses, key)) continue;
                CFSetAddValue(seenAddresses, key);

                SpliceKitRuntimeSymbol *symbol = SpliceKit_runtimeSymbol(snapshot, imp);
                if (!symbol->name || (filter && ![symbol->name localizedCaseInsensitiveContainsString:filter])) {
                    continue;
                }

                NSString *demangled = SpliceKit_runtimeDemangledSymbol(snapshot, symbol, demangler);
                if (demangled) {
                    [symbols addObject:@{
                        @"name": symbol->name, @"address": symbol->address, @"demangled": demangled
                    }];
                    swiftCount++;
                } else {
                    [symbols addObject:@{@"name": symbol->name, @"address": symbol->address}];
                }
            }
            free(methods);
        }
    }
    CFRelease(seenAddresses);

    return @{
        @"binary": foundImage->name,
        @"path": foundImage->path,
        @"slide": [NSString stringWithFormat:@"0x%lx", (unsigned long)foundSlide],
        @"symbols": symbols,
        @"exportedCount": @(symbols.count),
        @"swiftDemangledCount": @(swiftCount)
    };
}

NSDictionary *SpliceKit_handleGetImageSymbols(NSDictionary *params) {
    if (!params[@"binary"]) return @{@"error": @"binary parameter required"};
    return SpliceKit_withRuntimeSnapshot(params, SpliceKit_getImageSymbols);
}

static NSDictionary *SpliceKit_getNotificationNames(NSDictionary *params, SpliceKitRuntimeSnapshot *snapshot) {
    NSString *binaryFilter = params[@"binary"];
    NSMutableArray *notifications = [NSMutableArray array];

    for (SpliceKitRuntimeImage *image in snapshot->images) {
        if (!SpliceKit_runtimeImageMatches(image, binaryFilter)) continue;
        for (NSString *className in SpliceKit_runtimeImageClasses(snapshot, image)) {
            if (![className containsString:@"Notification"]) continue;
            Class cls = objc_getClass(className.UTF8String);
            if (!cls) continue;
            unsigned int mCount = 0;
            Method *methods = class_copyMethodList(cls, &mCount);
            for (unsigned int m = 0; m < mCount; m++) {
                IMP imp = method_getImplementation(methods[m]);
                SpliceKitRuntimeSymbol *symbol = SpliceKit_runtimeSymbol(snapshot, imp);
                if (symbol->name) {
                    [notifications addObject:@{
                        @"symbol": symbol->name,
                        @"selector": NSStringFromSelector(method_getName(methods[m])),
                        @"class": className,
                        @"image": image->name,
                        @"address": symbol->address
                    }];
                }
            }
            free(methods);
        }
    }

    // Also try resolving well-known notification name constants via dlsym
    NSArray *knownPatterns = @[
        @"FFAssetChangeNotification",
        @"FFEffectsChangedNotification",
        @"FFLibraryNameChangedNotification",
        @"FFEffectRegistryChangedNotification",
        @"LKWindowDidChangeFirstResponderNotification",
        @"LKDocumentWasAddedNotification",
        @"LKDocumentWasRemovedNotification",
    ];
    for (NSString *name in knownPatterns) {
        void *sym = dlsym(RTLD_DEFAULT, [name UTF8String]);
        if (sym) {
            @try {
                id obj = *(__unsafe_unretained id *)sym;
                if ([obj isKindOfClass:[NSString class]]) {
                    [notifications addObject:@{
                        @"symbol": name,
                        @"value": (NSString *)obj,
                        @"image": @"(resolved)"
                    }];
                }
            } @catch (NSException *e) { /* skip */ }
        }
    }

    return @{@"notifications": notifications, @"count": @(notifications.count)};
}

NSDictionary *SpliceKit_handleGetNotificationNames(NSDictionary *params) {
    return SpliceKit_withRuntimeSnapshot(params, SpliceKit_getNotificationNames);
}

NSDictionary *SpliceKit_handleDebugGetConfig(NSDictionary *params) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    // 1) TLK debug flags
    NSMutableDictionary *tlkFlags = [NSMutableDictionary dictionary];
    for (NSString *key in SpliceKit_tlkDebugKeys()) {
        tlkFlags[key] = @([defaults boolForKey:key]);
    }

    // 2) CFPreferences debug flags
    NSMutableDictionary *cfFlags = [NSMutableDictionary dictionary];
    NSDictionary *cfKeys = SpliceKit_cfprefsDebugKeys();
    for (NSString *key in cfKeys) {
        Boolean exists = false;
        if ([cfKeys[key] isEqualToString:@"int"]) {
            CFIndex val = CFPreferencesGetAppIntegerValue(
                (__bridge CFStringRef)key, kCFPreferencesCurrentApplication, &exists);
            cfFlags[key] = exists ? @(val) : @"<not set>";
        } else {
            Boolean val = CFPreferencesGetAppBooleanValue(
                (__bridge CFStringRef)key, kCFPreferencesCurrentApplication, &exists);
            cfFlags[key] = exists ? @(val) : @"<not set>";
        }
    }

    // 3) ProAppSupport log settings (via UserDefaults keys LogLevel, LogUI, LogThread, LogCategory)
    NSMutableDictionary *logSettings = [NSMutableDictionary dictionary];
    id logLevelVal = [defaults objectForKey:@"LogLevel"];
    if (logLevelVal) {
        NSInteger level = [logLevelVal integerValue];
        NSArray *names = SpliceKit_logLevelNames();
        logSettings[@"LogLevel"] = (level >= 0 && level < (NSInteger)names.count)
            ? names[level] : [NSString stringWithFormat:@"%ld", (long)level];
    } else {
        logSettings[@"LogLevel"] = @"<not set>";
    }
    logSettings[@"LogUI"] = [defaults objectForKey:@"LogUI"] ? @([defaults boolForKey:@"LogUI"]) : @"<not set>";
    logSettings[@"LogThread"] = [defaults objectForKey:@"LogThread"] ? @([defaults boolForKey:@"LogThread"]) : @"<not set>";
    id logCatVal = [defaults objectForKey:@"LogCategory"];
    if (logCatVal) {
        logSettings[@"LogCategory"] = logCatVal;
    } else {
        logSettings[@"LogCategory"] = @"<not set>";
    }

    // 4) Additional FCP defaults
    NSMutableDictionary *fcpFlags = [NSMutableDictionary dictionary];
    NSArray *fcpKeys = @[@"FFDontCoalesceGaps", @"FFDisableSnapping", @"FFDisableSkimming"];
    for (NSString *key in fcpKeys) {
        id val = [defaults objectForKey:key];
        fcpFlags[key] = val ? @([defaults boolForKey:key]) : @"<not set>";
    }

    return @{
        @"timeline_debug": tlkFlags,
        @"cfpreferences_debug": cfFlags,
        @"proapp_log": logSettings,
        @"fcp_flags": fcpFlags,
        @"available_log_levels": SpliceKit_logLevelNames(),
        @"available_log_categories": SpliceKit_logCategoryNames(),
    };
}

NSDictionary *SpliceKit_handleDebugSetConfig(NSDictionary *params) {
    NSString *key = params[@"key"];
    id value = params[@"value"];

    if (!key) {
        return @{@"error": @"'key' parameter required"};
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    // Check if it's a TLK key
    NSArray *tlkKeys = SpliceKit_tlkDebugKeys();
    if ([tlkKeys containsObject:key]) {
        BOOL boolVal = [value boolValue];
        [defaults setBool:boolVal forKey:key];
        [defaults synchronize];

        // Reload TLK settings live
        Class tlkClass = NSClassFromString(@"TLKUserDefaults");
        if (tlkClass && [tlkClass respondsToSelector:NSSelectorFromString(@"_loadUserDefaults")]) {
            ((void (*)(id, SEL))objc_msgSend)(tlkClass, NSSelectorFromString(@"_loadUserDefaults"));
        }

        return @{@"status": @"ok", @"key": key, @"value": @(boolVal), @"type": @"tlk_debug",
                 @"note": @"TLKUserDefaults reloaded"};
    }

    // Check if it's a CFPreferences key
    NSDictionary *cfKeys = SpliceKit_cfprefsDebugKeys();
    if (cfKeys[key]) {
        if ([cfKeys[key] isEqualToString:@"int"]) {
            CFPreferencesSetAppValue(
                (__bridge CFStringRef)key,
                (__bridge CFPropertyListRef)@([value integerValue]),
                kCFPreferencesCurrentApplication);
        } else {
            CFPreferencesSetAppValue(
                (__bridge CFStringRef)key,
                (__bridge CFPropertyListRef)@([value boolValue]),
                kCFPreferencesCurrentApplication);
        }
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
        return @{@"status": @"ok", @"key": key, @"value": value, @"type": @"cfpreferences",
                 @"note": @"CFPreferences set (may need restart for some flags)"};
    }

    // Check if it's a ProAppSupport log key
    if ([key isEqualToString:@"LogLevel"]) {
        NSArray *names = SpliceKit_logLevelNames();
        NSInteger level = -1;
        if ([value isKindOfClass:[NSString class]]) {
            level = [names indexOfObject:[value lowercaseString]];
            if (level == NSNotFound) level = -1;
        } else {
            level = [value integerValue];
        }
        if (level < 0 || level >= (NSInteger)names.count) {
            return @{@"error": [NSString stringWithFormat:@"Invalid log level. Use one of: %@",
                                [names componentsJoinedByString:@", "]]};
        }
        [defaults setInteger:level forKey:@"LogLevel"];
        [defaults synchronize];
        return @{@"status": @"ok", @"key": @"LogLevel", @"value": names[level],
                 @"rawValue": @(level), @"type": @"proapp_log"};
    }

    if ([key isEqualToString:@"LogUI"]) {
        BOOL boolVal = [value boolValue];
        [defaults setBool:boolVal forKey:@"LogUI"];
        [defaults synchronize];
        SpliceKit_executeOnMainThread(^{
            if (boolVal) [[SpliceKitLogPanel sharedPanel] showPanel];
            else [[SpliceKitLogPanel sharedPanel] hidePanel];
        });
        return @{@"status": @"ok", @"key": @"LogUI", @"value": @(boolVal), @"type": @"proapp_log"};
    }

    if ([key isEqualToString:@"LogThread"]) {
        BOOL boolVal = [value boolValue];
        [defaults setBool:boolVal forKey:@"LogThread"];
        [defaults synchronize];
        return @{@"status": @"ok", @"key": @"LogThread", @"value": @(boolVal), @"type": @"proapp_log"};
    }

    if ([key isEqualToString:@"LogCategory"]) {
        [defaults setObject:value forKey:@"LogCategory"];
        [defaults synchronize];
        return @{@"status": @"ok", @"key": @"LogCategory", @"value": value, @"type": @"proapp_log"};
    }

    // FCP flags
    NSArray *fcpKeys = @[@"FFDontCoalesceGaps", @"FFDisableSnapping", @"FFDisableSkimming"];
    if ([fcpKeys containsObject:key]) {
        BOOL boolVal = [value boolValue];
        [defaults setBool:boolVal forKey:key];
        [defaults synchronize];
        return @{@"status": @"ok", @"key": key, @"value": @(boolVal), @"type": @"fcp_flag"};
    }

    // Allow setting arbitrary keys as a fallback
    if ([value isKindOfClass:[NSNumber class]]) {
        [defaults setObject:value forKey:key];
    } else {
        [defaults setBool:[value boolValue] forKey:key];
    }
    [defaults synchronize];
    return @{@"status": @"ok", @"key": key, @"value": value, @"type": @"custom",
             @"note": @"Set as custom UserDefaults key"};
}

NSDictionary *SpliceKit_handleDebugResetConfig(NSDictionary *params) {
    NSString *scope = params[@"scope"] ?: @"all";
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray *removedKeys = [NSMutableArray array];

    if ([scope isEqualToString:@"tlk"] || [scope isEqualToString:@"all"]) {
        for (NSString *key in SpliceKit_tlkDebugKeys()) {
            [defaults removeObjectForKey:key];
            [removedKeys addObject:key];
        }
        // Reload TLK
        Class tlkClass = NSClassFromString(@"TLKUserDefaults");
        if (tlkClass && [tlkClass respondsToSelector:NSSelectorFromString(@"_loadUserDefaults")]) {
            ((void (*)(id, SEL))objc_msgSend)(tlkClass, NSSelectorFromString(@"_loadUserDefaults"));
        }
    }

    if ([scope isEqualToString:@"cfprefs"] || [scope isEqualToString:@"all"]) {
        for (NSString *key in SpliceKit_cfprefsDebugKeys()) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, kCFPreferencesCurrentApplication);
            [removedKeys addObject:key];
        }
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
    }

    if ([scope isEqualToString:@"log"] || [scope isEqualToString:@"all"]) {
        for (NSString *key in @[@"LogLevel", @"LogUI", @"LogThread", @"LogCategory"]) {
            [defaults removeObjectForKey:key];
            [removedKeys addObject:key];
        }
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitLogPanel sharedPanel] hidePanel];
        });
    }

    [defaults synchronize];
    return @{@"status": @"ok", @"scope": scope, @"removedKeys": removedKeys,
             @"count": @(removedKeys.count)};
}

// The timeline view observes these defaults and reloads synchronously on the thread
// that changes them. Off the main thread that deadlocks with model writes, and leaves
// a CATransaction that lays the timeline out when the worker thread exits.
NSDictionary *SpliceKit_changeDebugDefaults(NSDictionary *(*handler)(NSDictionary *),
                                                   NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{ result = handler(params); });
    return result;
}

// Framerate monitor state
static id sFramerateMonitor = nil;

NSDictionary *SpliceKit_handleDebugStartFramerateMonitor(NSDictionary *params) {
    __block NSDictionary *result = nil;
    float interval = [params[@"interval"] floatValue];
    if (interval <= 0) interval = 2.0;

    dispatch_sync(dispatch_get_main_queue(), ^{
        Class hmdClass = NSClassFromString(@"HMDFramerate");
        if (!hmdClass) {
            result = @{@"error": @"HMDFramerate class not found"};
            return;
        }

        if (sFramerateMonitor) {
            // Stop existing monitor first
            if ([sFramerateMonitor respondsToSelector:NSSelectorFromString(@"stopLogging")]) {
                ((void (*)(id, SEL))objc_msgSend)(sFramerateMonitor, NSSelectorFromString(@"stopLogging"));
            }
            sFramerateMonitor = nil;
        }

        sFramerateMonitor = [[hmdClass alloc] init];
        if (!sFramerateMonitor) {
            result = @{@"error": @"Failed to create HMDFramerate instance"};
            return;
        }

        SEL startSel = NSSelectorFromString(@"startLogging:");
        if ([sFramerateMonitor respondsToSelector:startSel]) {
            ((void (*)(id, SEL, float))objc_msgSend)(sFramerateMonitor, startSel, interval);
            result = @{@"status": @"ok", @"interval": @(interval),
                       @"message": [NSString stringWithFormat:
                                    @"Framerate monitor started (%.1fs interval). Output goes to Console.app / system log.",
                                    interval]};
        } else {
            result = @{@"error": @"HMDFramerate does not respond to startLogging:"};
            sFramerateMonitor = nil;
        }
    });
    return result ?: @{@"error": @"Failed to start framerate monitor"};
}

NSDictionary *SpliceKit_handleDebugStopFramerateMonitor(NSDictionary *params) {
    __block NSDictionary *result = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!sFramerateMonitor) {
            result = @{@"status": @"ok", @"message": @"No framerate monitor running"};
            return;
        }
        if ([sFramerateMonitor respondsToSelector:NSSelectorFromString(@"stopLogging")]) {
            ((void (*)(id, SEL))objc_msgSend)(sFramerateMonitor, NSSelectorFromString(@"stopLogging"));
        }
        sFramerateMonitor = nil;
        result = @{@"status": @"ok", @"message": @"Framerate monitor stopped"};
    });
    return result;
}

NSDictionary *SpliceKit_handleDebugEnablePreset(NSDictionary *params) {
    NSString *preset = params[@"preset"];
    if (!preset) {
        return @{@"error": @"'preset' parameter required",
                 @"available": @[@"timeline_visual", @"timeline_logging",
                                 @"performance", @"render_debug", @"verbose_logging", @"all_off"]};
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray *changed = [NSMutableArray array];

    void (^setKey)(NSString *, BOOL) = ^(NSString *key, BOOL val) {
        [defaults setBool:val forKey:key];
        [changed addObject:@{@"key": key, @"value": @(val)}];
    };

    if ([preset isEqualToString:@"timeline_visual"]) {
        setKey(@"TLKShowItemLaneIndex", YES);
        setKey(@"TLKShowMisalignedEdges", YES);
        setKey(@"TLKShowRenderBar", YES);
        setKey(@"TLKShowHiddenGapItems", YES);
        setKey(@"TLKShowInvalidLayoutRects", YES);
        setKey(@"TLKDebugColorChangedObjects", YES);
    } else if ([preset isEqualToString:@"timeline_logging"]) {
        setKey(@"TLKLogVisibleLayerChanges", YES);
        setKey(@"TLKLogParts", YES);
        setKey(@"TLKLogReloadRequests", YES);
        setKey(@"TLKLogRecyclingLayerChanges", YES);
        setKey(@"TLKLogVisibleRectChanges", YES);
        setKey(@"TLKLogSegmentationStatistics", YES);
    } else if ([preset isEqualToString:@"performance"]) {
        setKey(@"TLKPerformanceMonitorEnabled", YES);
        [defaults setInteger:2 forKey:@"VideoDecoderLogLevelInNLE"];
        [changed addObject:@{@"key": @"VideoDecoderLogLevelInNLE", @"value": @2}];
        [defaults setInteger:2 forKey:@"FrameDropLogLevel"];
        [changed addObject:@{@"key": @"FrameDropLogLevel", @"value": @2}];
    } else if ([preset isEqualToString:@"render_debug"]) {
        setKey(@"DebugKeyItemVideoFilmstripsDisabled", YES);
        setKey(@"DebugKeyItemBackgroundDisabled", YES);
        setKey(@"DebugKeyItemAudioWaveformsDisabled", YES);
        setKey(@"TLKDisableItemContents", YES);
        setKey(@"GPU_LOGGING", YES);
    } else if ([preset isEqualToString:@"verbose_logging"]) {
        [defaults setInteger:0 forKey:@"LogLevel"]; // trace
        [changed addObject:@{@"key": @"LogLevel", @"value": @"trace"}];
        setKey(@"LogUI", YES);
        setKey(@"LogThread", YES);
        setKey(@"EnableScheduledReadAudioLogging", YES);
    } else if ([preset isEqualToString:@"all_off"]) {
        // Turn off all TLK visual/logging flags
        for (NSString *key in SpliceKit_tlkDebugKeys()) {
            [defaults removeObjectForKey:key];
            [changed addObject:@{@"key": key, @"value": @"removed"}];
        }
        // Reset CFPreferences
        for (NSString *key in SpliceKit_cfprefsDebugKeys()) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, kCFPreferencesCurrentApplication);
            [changed addObject:@{@"key": key, @"value": @"removed"}];
        }
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
        // Reset log settings
        for (NSString *key in @[@"LogLevel", @"LogUI", @"LogThread", @"LogCategory"]) {
            [defaults removeObjectForKey:key];
            [changed addObject:@{@"key": key, @"value": @"removed"}];
        }
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitLogPanel sharedPanel] hidePanel];
        });
    } else {
        return @{@"error": [NSString stringWithFormat:@"Unknown preset: %@", preset],
                 @"available": @[@"timeline_visual", @"timeline_logging",
                                 @"performance", @"render_debug", @"verbose_logging", @"all_off"]};
    }

    [defaults synchronize];
    if ([[defaults objectForKey:@"LogUI"] boolValue]) {
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitLogPanel sharedPanel] showPanel];
        });
    }

    // Reload TLK
    Class tlkClass = NSClassFromString(@"TLKUserDefaults");
    if (tlkClass && [tlkClass respondsToSelector:NSSelectorFromString(@"_loadUserDefaults")]) {
        ((void (*)(id, SEL))objc_msgSend)(tlkClass, NSSelectorFromString(@"_loadUserDefaults"));
    }

    return @{@"status": @"ok", @"preset": preset, @"changed": changed, @"count": @(changed.count)};
}
