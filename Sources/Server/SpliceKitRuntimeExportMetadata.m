//
//  SpliceKitRuntimeExportMetadata.m
//  Exports metadata for loaded images, Objective-C classes, methods, and ivars for IDA Pro.
//

#import "SpliceKitServerInternal.h"

static NSDictionary *SpliceKit_runtimeImageInfo(SpliceKitRuntimeImage *image, NSUInteger classCount) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(image->index);
    const struct mach_header *header = _dyld_get_image_header(image->index);
    return @{
        @"path": image->path,
        @"name": image->name,
        @"index": @(image->index),
        @"baseAddress": [NSString stringWithFormat:@"0x%lx", (unsigned long)header],
        @"slide": [NSString stringWithFormat:@"0x%lx", (unsigned long)slide],
        @"classCount": @(classCount)
    };
}

// Serialize a live method, reusing symbolization for its current IMP.
static NSDictionary *SpliceKit_serializeMethod(Method m, SpliceKitRuntimeSnapshot *snapshot) {
    SEL sel = method_getName(m);
    const char *types = method_getTypeEncoding(m);
    IMP imp = method_getImplementation(m);

    SpliceKitRuntimeSymbol *symbol __attribute__((objc_precise_lifetime)) = SpliceKit_runtimeSymbol(snapshot, imp);
    NSString *selector __attribute__((objc_precise_lifetime)) = NSStringFromSelector(sel);
    NSString *typeEncoding __attribute__((objc_precise_lifetime)) = types ? @(types) : @"";
    id<NSCopying> __unsafe_unretained keys[6] = {@"selector", @"typeEncoding", @"imp"};
    id __unsafe_unretained values[6] = {selector, typeEncoding, symbol->address};
    NSUInteger count = 3;
    if (symbol->image) {
        keys[count] = @"image";
        values[count++] = symbol->image;
    }
    if (symbol->name) {
        keys[count] = @"symbol";
        values[count++] = symbol->name;
    }
    if (symbol->symbolAddress) {
        keys[count] = @"symbolAddr";
        values[count++] = symbol->symbolAddress;
    }
    return [NSDictionary dictionaryWithObjects:values forKeys:keys count:count];
}

// Helper: serialize protocol method declarations
static NSDictionary *SpliceKit_serializeProtocol(Protocol *proto) {
    NSMutableDictionary *protoInfo = [NSMutableDictionary dictionary];
    protoInfo[@"name"] = @(protocol_getName(proto));

    // 4 variants: required/optional x instance/class
    NSString *keys[4] = {@"requiredInstanceMethods", @"requiredClassMethods",
                         @"optionalInstanceMethods", @"optionalClassMethods"};
    BOOL reqVals[4]  = {YES, YES, NO, NO};
    BOOL instVals[4] = {YES, NO, YES, NO};

    for (int v = 0; v < 4; v++) {
        unsigned int mCount = 0;
        struct objc_method_description *descs =
            protocol_copyMethodDescriptionList(proto, reqVals[v], instVals[v], &mCount);
        NSMutableArray *methods = [NSMutableArray arrayWithCapacity:mCount];
        if (descs) {
            for (unsigned int m = 0; m < mCount; m++) {
                [methods addObject:@{
                    @"selector": NSStringFromSelector(descs[m].name),
                    @"typeEncoding": descs[m].types ? @(descs[m].types) : @""
                }];
            }
            free(descs);
        }
        protoInfo[keys[v]] = methods;
    }

    // Protocol inheritance
    unsigned int parentCount = 0;
    Protocol * __unsafe_unretained *parents = protocol_copyProtocolList(proto, &parentCount);
    NSMutableArray *parentNames = [NSMutableArray arrayWithCapacity:parentCount];
    if (parents) {
        for (unsigned int p = 0; p < parentCount; p++) {
            [parentNames addObject:@(protocol_getName(parents[p]))];
        }
        free(parents);
    }
    protoInfo[@"inheritsFrom"] = parentNames;

    // Protocol properties
    unsigned int ppCount = 0;
    objc_property_t *ppList = protocol_copyPropertyList(proto, &ppCount);
    NSMutableArray *protoProps = [NSMutableArray arrayWithCapacity:ppCount];
    if (ppList) {
        for (unsigned int p = 0; p < ppCount; p++) {
            const char *name = property_getName(ppList[p]);
            const char *attrs = property_getAttributes(ppList[p]);
            [protoProps addObject:@{
                @"name": @(name),
                @"attributes": attrs ? @(attrs) : @""
            }];
        }
        free(ppList);
    }
    protoInfo[@"properties"] = protoProps;

    return protoInfo;
}

// Helper: parse ivar layout bitmap into array of strong/weak byte indices
static NSArray *SpliceKit_parseIvarLayout(const uint8_t *layout) {
    if (!layout) return @[];
    NSMutableArray *indices = [NSMutableArray array];
    NSUInteger byteIndex = 0;
    while (*layout != 0) {
        uint8_t skip = (*layout >> 4) & 0x0F;
        uint8_t scan = *layout & 0x0F;
        byteIndex += skip;
        for (uint8_t s = 0; s < scan; s++) {
            [indices addObject:@(byteIndex)];
            byteIndex++;
        }
        layout++;
    }
    return indices;
}

static NSDictionary *SpliceKit_classMetadata(Class cls, SpliceKitRuntimeSnapshot *snapshot) {
    NSString *className = NSStringFromClass(cls);

    // Instance methods with dladdr
    NSMutableArray *instanceMethods = [NSMutableArray array];
    unsigned int mCount = 0;
    Method *mList = class_copyMethodList(cls, &mCount);
    if (mList) {
        for (unsigned int i = 0; i < mCount; i++) {
            [instanceMethods addObject:SpliceKit_serializeMethod(mList[i], snapshot)];
        }
        free(mList);
    }

    // Class methods with dladdr
    NSMutableArray *classMethods = [NSMutableArray array];
    Class metaCls = object_getClass(cls);
    if (metaCls) {
        unsigned int cmCount = 0;
        Method *cmList = class_copyMethodList(metaCls, &cmCount);
        if (cmList) {
            for (unsigned int i = 0; i < cmCount; i++) {
                [classMethods addObject:SpliceKit_serializeMethod(cmList[i], snapshot)];
            }
            free(cmList);
        }
    }

    // Ivars with offsets
    NSMutableArray *ivars = [NSMutableArray array];
    unsigned int iCount = 0;
    Ivar *iList = class_copyIvarList(cls, &iCount);
    if (iList) {
        for (unsigned int i = 0; i < iCount; i++) {
            const char *name = ivar_getName(iList[i]);
            const char *type = ivar_getTypeEncoding(iList[i]);
            ptrdiff_t offset = ivar_getOffset(iList[i]);
            [ivars addObject:@{
                @"name": name ? @(name) : @"<anon>",
                @"type": type ? @(type) : @"?",
                @"offset": @(offset)
            }];
        }
        free(iList);
    }

    // Ivar layout bitmaps (strong/weak reference tracking)
    const uint8_t *strongLayout = class_getIvarLayout(cls);
    const uint8_t *weakLayout = class_getWeakIvarLayout(cls);
    NSArray *strongIndices = SpliceKit_parseIvarLayout(strongLayout);
    NSArray *weakIndices = SpliceKit_parseIvarLayout(weakLayout);

    // Properties with parsed attributes
    NSMutableArray *properties = [NSMutableArray array];
    unsigned int pCount = 0;
    objc_property_t *pList = class_copyPropertyList(cls, &pCount);
    if (pList) {
        for (unsigned int i = 0; i < pCount; i++) {
            const char *name = property_getName(pList[i]);
            const char *rawAttrs = property_getAttributes(pList[i]);

            NSMutableDictionary *propInfo = [NSMutableDictionary dictionary];
            propInfo[@"name"] = @(name);
            propInfo[@"rawAttributes"] = rawAttrs ? @(rawAttrs) : @"";

            // Parse structured attributes
            unsigned int attrCount = 0;
            objc_property_attribute_t *attrList = property_copyAttributeList(pList[i], &attrCount);
            if (attrList) {
                for (unsigned int a = 0; a < attrCount; a++) {
                    NSString *attrName;
                    char code = attrList[a].name[0];
                    switch (code) {
                        case 'T': attrName = @"type"; break;
                        case 'V': attrName = @"backingIvar"; break;
                        case 'S': attrName = @"setter"; break;
                        case 'G': attrName = @"getter"; break;
                        case 'R': attrName = @"readonly"; break;
                        case 'C': attrName = @"copy"; break;
                        case '&': attrName = @"strong"; break;
                        case 'N': attrName = @"nonatomic"; break;
                        case 'W': attrName = @"weak"; break;
                        case 'D': attrName = @"dynamic"; break;
                        default:  attrName = @(attrList[a].name); break;
                    }
                    propInfo[attrName] = (attrList[a].value && attrList[a].value[0])
                        ? @(attrList[a].value) : @YES;
                }
                free(attrList);
            }
            [properties addObject:propInfo];
        }
        free(pList);
    }

    // Protocols with full method declarations
    NSMutableArray *protocols = [NSMutableArray array];
    unsigned int prCount = 0;
    Protocol * __unsafe_unretained *prList = class_copyProtocolList(cls, &prCount);
    if (prList) {
        for (unsigned int i = 0; i < prCount; i++) {
            [protocols addObject:SpliceKit_serializeProtocol(prList[i])];
        }
        free(prList);
    }

    // Superchain
    NSMutableArray *superchain = [NSMutableArray array];
    Class current = class_getSuperclass(cls);
    while (current) {
        [superchain addObject:NSStringFromClass(current)];
        current = class_getSuperclass(current);
    }

    // Instance size
    size_t instanceSize = class_getInstanceSize(cls);

    return @{
        @"name": className,
        @"instanceSize": @(instanceSize),
        @"superchain": superchain,
        @"protocols": protocols,
        @"instanceMethods": instanceMethods,
        @"classMethods": classMethods,
        @"ivars": ivars,
        @"ivarLayout": @{@"strong": strongIndices, @"weak": weakIndices},
        @"properties": properties
    };
}

static NSDictionary *SpliceKit_dumpRuntimeMetadata(NSDictionary *params, SpliceKitRuntimeSnapshot *snapshot) {
    NSString *binaryFilter = params[@"binary"]; // optional: filter to one binary
    BOOL classesOnly = [params[@"classesOnly"] boolValue]; // just class names, no details

    NSMutableArray *images = [NSMutableArray array];
    NSMutableDictionary *classesByImage = [NSMutableDictionary dictionary];

    for (SpliceKitRuntimeImage *image in snapshot->images) {
        if (!SpliceKit_runtimeImageMatches(image, binaryFilter)) continue;
        NSArray<NSString *> *classNames = SpliceKit_runtimeImageClasses(snapshot, image);
        if (classNames.count == 0) continue;

        [images addObject:SpliceKit_runtimeImageInfo(image, classNames.count)];
        if (classesOnly) {
            classesByImage[image->name] = classNames;
            continue;
        }

        NSMutableArray *classData = [NSMutableArray arrayWithCapacity:classNames.count];
        for (NSString *className in classNames) {
            @try {
                Class cls = objc_getClass(className.UTF8String);
                if (!cls) continue;
                NSDictionary *meta = SpliceKit_classMetadata(cls, snapshot);
                [classData addObject:meta];
            } @catch (NSException *e) {
                // Skip problematic classes
                [classData addObject:@{@"name": className, @"error": e.reason ?: @"unknown"}];
            }
        }
        classesByImage[image->name] = classData;
    }

    NSUInteger totalClasses = 0;
    for (NSArray *arr in [classesByImage allValues]) {
        totalClasses += arr.count;
    }

    return @{
        @"images": images,
        @"classes": classesByImage,
        @"imageCount": @(images.count),
        @"totalClasses": @(totalClasses)
    };
}

NSDictionary *SpliceKit_handleDumpRuntimeMetadata(NSDictionary *params) {
    return SpliceKit_withRuntimeSnapshot(params, SpliceKit_dumpRuntimeMetadata);
}

static NSDictionary *SpliceKit_listLoadedImages(NSDictionary *params, SpliceKitRuntimeSnapshot *snapshot) {
    NSString *filter = params[@"filter"];
    NSMutableArray *images = [NSMutableArray array];

    for (SpliceKitRuntimeImage *image in snapshot->images) {
        if (!SpliceKit_runtimeImageMatches(image, filter)) continue;
        NSArray *classNames = SpliceKit_runtimeImageClasses(snapshot, image);
        [images addObject:SpliceKit_runtimeImageInfo(image, classNames.count)];
    }

    return @{@"images": images, @"count": @(images.count)};
}

NSDictionary *SpliceKit_handleListLoadedImages(NSDictionary *params) {
    return SpliceKit_withRuntimeSnapshot(params, SpliceKit_listLoadedImages);
}
