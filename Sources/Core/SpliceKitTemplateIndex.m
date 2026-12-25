#import "SpliceKitTemplateIndex.h"
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

BOOL SpliceKit_isMotionTemplateExtension(NSString *extension) {
    return [extension isEqualToString:@"moef"] || [extension isEqualToString:@"motn"] ||
           [extension isEqualToString:@"moti"] || [extension isEqualToString:@"motr"];
}

static BOOL SpliceKit_cleanAbsolutePath(NSString *path) {
    return [path hasPrefix:@"/"] &&
           ([path isEqualToString:@"/"] || ![path hasSuffix:@"/"]) &&
           ![path containsString:@"//"] && ![path containsString:@"/../"] &&
           ![path containsString:@"/./"] && ![path hasSuffix:@"/.."] && ![path hasSuffix:@"/."] &&
           [path rangeOfString:@"\0" options:NSLiteralSearch].location == NSNotFound;
}

@interface SpliceKitTemplateEntry : NSObject {
@public
    NSString *name, *relativePath, *extension, *displayName;
    fsobj_type_t type;
    BOOL listed;
    struct timespec mtime;
    NSArray<SpliceKitTemplateEntry *> *children;
    NSDictionary<NSString *, SpliceKitTemplateEntry *> *byName;
}
@end
@implementation SpliceKitTemplateEntry
@end
@interface SpliceKitTemplateWalker : NSObject {
@public
    dispatch_group_t jobs;
    atomic_bool failed;
    atomic_ulong entryCount;
    NSString *failure;
    BOOL rootIsLink, background;
}
@end
@implementation SpliceKitTemplateWalker
@end
static void SpliceKit_walkFailed(SpliceKitTemplateWalker *walker, NSString *path, int error) {
    if (!atomic_exchange_explicit(&walker->failed, true, memory_order_relaxed)) {
        walker->failure = [NSString stringWithFormat:@"%@: %s", path, strerror(error)];
    }
}

static dispatch_queue_t SpliceKit_walkLane(BOOL background) {
    enum { laneCount = 8 };
    static struct SpliceKitWalkLanes {
        dispatch_queue_t queues[laneCount];
        dispatch_once_t once;
        atomic_uint next;
    } foreground, utility;
    struct SpliceKitWalkLanes *lanes = background ? &utility : &foreground;
    dispatch_once(&lanes->once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, background ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED, 0);
        for (unsigned i = 0; i < laneCount; ++i) {
            lanes->queues[i] = dispatch_queue_create("com.splicekit.template-walk", attr);
        }
    });
    return lanes->queues[atomic_fetch_add_explicit(&lanes->next, 1, memory_order_relaxed) % laneCount];
}

static SpliceKitTemplateEntry *SpliceKit_bulkEntry(const char *record, uint32_t size, int *error) {
    // Bulk records pack fixed fields on four-byte boundaries, including timespec.
    attribute_set_t returned;
    attrreference_t nameRef;
    fsobj_type_t objType;
    struct timespec mtime;
    const uint32_t wanted = ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME;
    if (size < sizeof(uint32_t) + sizeof(returned)) return nil;
    const char *field = record + sizeof(uint32_t);
    memcpy(&returned, field, sizeof(returned));
    field += sizeof(returned);
    if (returned.commonattr & ATTR_CMN_ERROR) {
        uint32_t itemError;
        if (record + size - field < (ptrdiff_t)sizeof(itemError)) return nil;
        memcpy(&itemError, field, sizeof(itemError));
        if (itemError) {
            *error = (int)itemError;
            return nil;
        }
        field += sizeof(itemError);
    }
    if ((returned.commonattr & wanted) != wanted ||
        record + size - field < (ptrdiff_t)(sizeof(nameRef) + sizeof(objType) + sizeof(mtime))) return nil;
    memcpy(&nameRef, field, sizeof(nameRef));
    memcpy(&objType, field + sizeof(nameRef), sizeof(objType));
    memcpy(&mtime, field + sizeof(nameRef) + sizeof(objType), sizeof(mtime));
    const size_t fixedSize = sizeof(nameRef) + sizeof(objType) + sizeof(mtime);
    if (nameRef.attr_dataoffset < (ptrdiff_t)fixedSize || nameRef.attr_dataoffset > record + size - field ||
        nameRef.attr_length < 2 || nameRef.attr_length > record + size - field - nameRef.attr_dataoffset) return nil;
    const char *bytes = field + nameRef.attr_dataoffset;
    if (bytes[nameRef.attr_length - 1] != '\0') return nil;
    NSString *name = [[NSString alloc] initWithBytes:bytes length:nameRef.attr_length - 1
                                          encoding:NSUTF8StringEncoding];
    if (!name || objType == VNON) return nil;
    SpliceKitTemplateEntry *entry = [SpliceKitTemplateEntry new];
    entry->name = name;
    entry->type = objType;
    entry->mtime = mtime;
    return entry;
}

static BOOL SpliceKit_prepareListedEntry(SpliceKitTemplateEntry *entry, SpliceKitTemplateEntry *parent) {
    // Foundation suppresses regular AppleDouble sidecars, but lists .DS_Store and ._ directories/links.
    if (entry->type == VREG && [entry->name hasPrefix:@"._"]) return NO;
    if (entry->type == VDIR) {
        entry->relativePath = parent->relativePath ?
            [parent->relativePath stringByAppendingPathComponent:entry->name] : entry->name;
    }
    entry->extension = entry->name.pathExtension;
    return entry->listed = YES;
}

static void SpliceKit_walkDirectory(SpliceKitTemplateWalker *walker, SpliceKitTemplateEntry *parent,
                                   NSString *path, NSUInteger depth) {
    if (atomic_load_explicit(&walker->failed, memory_order_relaxed)) return;
    const char *filePath = depth ? path.UTF8String : path.fileSystemRepresentation;
    int fd = open(filePath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (depth ? O_NOFOLLOW : 0));
    if (fd < 0) {
        SpliceKit_walkFailed(walker, path, errno);
        return;
    }
    if (!depth) {
        struct stat linkInfo, targetInfo;
        if (lstat(filePath, &linkInfo) || fstat(fd, &targetInfo)) {
            SpliceKit_walkFailed(walker, path, errno);
            close(fd);
            return;
        }
        walker->rootIsLink = S_ISLNK(linkInfo.st_mode);
        parent->mtime = targetInfo.st_mtimespec;
    }
    // A readable but unsearchable directory cannot answer child lookups.
    if (faccessat(fd, ".", X_OK, AT_EACCESS)) {
        SpliceKit_walkFailed(walker, path, errno);
        close(fd);
        return;
    }
    struct attrlist attrs = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME |
                      ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME,
    };
    _Alignas(8) char buffer[64 * 1024];
    NSMutableArray<SpliceKitTemplateEntry *> *children = [NSMutableArray array];
    NSMutableDictionary<NSString *, SpliceKitTemplateEntry *> *byName = [NSMutableDictionary dictionary];
    for (;;) {
        int count = getattrlistbulk(fd, &attrs, buffer, sizeof(buffer), 0);
        if (count < 0) {
            SpliceKit_walkFailed(walker, path, errno);
            close(fd);
            return;
        }
        if (!count) break;
        size_t offset = 0;
        for (int i = 0; i < count; ++i) {
            uint32_t size = 0;
            if (sizeof(buffer) - offset >= sizeof(size)) memcpy(&size, buffer + offset, sizeof(size));
            int error = EIO;
            SpliceKitTemplateEntry *entry = size <= sizeof(buffer) - offset ?
                SpliceKit_bulkEntry(buffer + offset, size, &error) : nil;
            if (!entry || byName[entry->name]) {
                SpliceKit_walkFailed(walker, path, error);
                close(fd);
                return;
            }
            offset += size;
            [children addObject:entry];
            byName[entry->name] = entry;
        }
    }
    close(fd);
    parent->children = children;
    parent->byName = byName;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSUInteger listed = 0;
    BOOL needsDisplayName = depth == 2; // FCP takes the category from the second path component.
    for (SpliceKitTemplateEntry *entry in children) {
        if (!SpliceKit_prepareListedEntry(entry, parent)) continue;
        ++listed;
        if (entry->type == VDIR) {
            NSString *childPath = [path stringByAppendingPathComponent:entry->name];
            dispatch_group_async(walker->jobs, SpliceKit_walkLane(walker->background), ^{
                @autoreleasepool { SpliceKit_walkDirectory(walker, entry, childPath, depth + 1); }
            });
        }
        if (SpliceKit_isMotionTemplateExtension(entry->extension)) {
            // Use the real API: localized names, Finder flags and colon translation are not lexical.
            if (entry->type != VDIR) {
                entry->displayName = [fm displayNameAtPath:[path stringByAppendingPathComponent:entry->name]];
            }
            needsDisplayName = YES;
        }
    }
    if (needsDisplayName || SpliceKit_isMotionTemplateExtension(parent->extension)) {
        parent->displayName = [fm displayNameAtPath:path];
    }
    atomic_fetch_add_explicit(&walker->entryCount, listed, memory_order_relaxed);
}

@interface SpliceKitTemplateEnumerator : NSDirectoryEnumerator<NSString *>
- (instancetype)initWithRoot:(SpliceKitTemplateEntry *)root path:(NSString *)path
                    passing:(BOOL (^)(NSString *))predicate;
@end

@implementation SpliceKitTemplateEnumerator {
    NSString *_rootPath;
    NSMutableArray<SpliceKitTemplateEntry *> *_parents;
    NSMutableData *_positions;
    NSString *_currentPath;
    SpliceKitTemplateEntry *_current;
    NSUInteger _level;
    BOOL _descend;
    BOOL (^_predicate)(NSString *);
}

- (instancetype)initWithRoot:(SpliceKitTemplateEntry *)root path:(NSString *)path
                    passing:(BOOL (^)(NSString *))predicate {
    if ((self = [super init])) {
        _rootPath = path;
        _parents = [NSMutableArray arrayWithObject:root];
        _positions = [NSMutableData dataWithLength:sizeof(NSUInteger)];
        _predicate = [predicate copy];
    }
    return self;
}

- (NSString *)nextObject {
    while (_parents.count) {
        if (_descend) {
            [_parents addObject:_current];
            [_positions increaseLengthBy:sizeof(NSUInteger)];
            _descend = NO;
        }
        NSUInteger level = _parents.count;
        NSUInteger *position = (NSUInteger *)_positions.mutableBytes + level - 1;
        SpliceKitTemplateEntry *parent = _parents.lastObject;
        NSArray<SpliceKitTemplateEntry *> *children = parent->children;
        if (*position == children.count) {
            [_parents removeLastObject];
            _positions.length -= sizeof(NSUInteger);
            continue;
        }
        _current = children[(*position)++];
        if (!_current->listed) continue;
        _descend = _current->children.count != 0;
        if (_predicate && !_predicate(_current->extension)) continue;
        _level = level;
        _currentPath = _current->relativePath ?: (parent->relativePath ?
            [parent->relativePath stringByAppendingPathComponent:_current->name] : _current->name);
        return _currentPath;
    }
    _currentPath = nil;
    _current = nil;
    _level = 0;
    return nil;
}

- (NSUInteger)level { return _level; }
- (void)skipDescendants { _descend = NO; }
- (NSDictionary *)directoryAttributes { return [NSFileManager.defaultManager attributesOfItemAtPath:_rootPath error:NULL]; }
- (NSDictionary *)fileAttributes {
    if (!_currentPath) return nil;
    NSString *path = [_rootPath stringByAppendingPathComponent:_currentPath];
    return [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
}
@end

// Both supported architectures use this little-endian layout. The cache versions it.
typedef struct {
    int64_t seconds;
    uint32_t nanoseconds, childCount;
    uint16_t nameLength, displayLength;
    uint8_t type, rootIsLink;
    uint16_t reserved;
} SpliceKitSnapshotEntry;
_Static_assert(sizeof(SpliceKitSnapshotEntry) == 24, "template snapshot layout");
static BOOL SpliceKit_encodeTemplateEntry(NSMutableData *out, SpliceKitTemplateEntry *entry, BOOL rootIsLink) {
    const char *name = entry->name.UTF8String, *display = entry->displayName.UTF8String;
    size_t nameLength = name ? strlen(name) : 0;
    size_t displayLength = [entry->displayName lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (nameLength > UINT16_MAX || displayLength >= UINT16_MAX || (!display && entry->displayName) ||
        entry->children.count > UINT32_MAX) return NO;
    SpliceKitSnapshotEntry record = { entry->mtime.tv_sec, (uint32_t)entry->mtime.tv_nsec,
        (uint32_t)entry->children.count, (uint16_t)nameLength, display ? (uint16_t)displayLength : UINT16_MAX,
        (uint8_t)entry->type, rootIsLink, 0 };
    [out appendBytes:&record length:sizeof(record)];
    if (nameLength) [out appendBytes:name length:nameLength];
    if (displayLength) [out appendBytes:display length:displayLength];
    for (SpliceKitTemplateEntry *child in entry->children) {
        if (!SpliceKit_encodeTemplateEntry(out, child, NO)) return NO;
    }
    return YES;
}

static SpliceKitTemplateEntry *SpliceKit_decodeTemplateEntry(const char **cursor, const char *end,
    SpliceKitTemplateEntry *parent, NSUInteger depth, NSUInteger *count, BOOL *rootIsLink) {
    SpliceKitSnapshotEntry record;
    if (depth > PATH_MAX / 2 || end - *cursor < (ptrdiff_t)sizeof(record)) return nil;
    memcpy(&record, *cursor, sizeof(record));
    *cursor += sizeof(record);
    size_t displayLength = record.displayLength == UINT16_MAX ? 0 : record.displayLength;
    size_t stringsLength = record.nameLength + displayLength;
    if (stringsLength > (size_t)(end - *cursor) || record.reserved || record.rootIsLink > 1 ||
        record.nanoseconds >= NSEC_PER_SEC || record.type <= VNON || record.type > VBAD ||
        record.childCount > ((size_t)(end - *cursor) - stringsLength) / sizeof(record) ||
        (record.type != VDIR && record.childCount) ||
        (parent ? (!record.nameLength || record.rootIsLink) : (record.nameLength || record.type != VDIR))) return nil;
    SpliceKitTemplateEntry *entry = [SpliceKitTemplateEntry new];
    entry->type = record.type;
    entry->mtime = (struct timespec){ record.seconds, record.nanoseconds };
    if (parent) {
        const char *name = *cursor;
        if (memchr(name, '/', record.nameLength) || memchr(name, 0, record.nameLength) ||
            (name[0] == '.' && (record.nameLength == 1 || (record.nameLength == 2 && name[1] == '.')))) return nil;
        entry->name = [[NSString alloc] initWithBytes:name length:record.nameLength encoding:NSUTF8StringEncoding];
        if (!entry->name) return nil;
        if (SpliceKit_prepareListedEntry(entry, parent)) ++*count;
    } else {
        *rootIsLink = record.rootIsLink;
    }
    if (record.displayLength != UINT16_MAX) {
        entry->displayName = [[NSString alloc] initWithBytes:*cursor + record.nameLength length:displayLength
                                                  encoding:NSUTF8StringEncoding];
        if (!entry->displayName) return nil;
    }
    *cursor += stringsLength;
    if (record.childCount) {
        NSMutableArray *children = [[NSMutableArray alloc] initWithCapacity:record.childCount];
        NSMutableDictionary *byName = [[NSMutableDictionary alloc] initWithCapacity:record.childCount];
        for (uint32_t i = 0; i < record.childCount; ++i) {
            SpliceKitTemplateEntry *child = SpliceKit_decodeTemplateEntry(cursor, end, entry, depth + 1, count, rootIsLink);
            if (!child || byName[child->name]) return nil;
            byName[child->name] = child;
            [children addObject:child];
        }
        entry->children = children;
        entry->byName = byName;
    }
    return entry;
}
static BOOL SpliceKit_sameString(NSString *a, NSString *b) { return a == b || [a isEqualToString:b]; }
static BOOL SpliceKit_sameTemplateEntry(SpliceKitTemplateEntry *a, SpliceKitTemplateEntry *b, BOOL subtree) {
    if (!a || !b) return a == b;
    if (a->type != b->type || a->mtime.tv_sec != b->mtime.tv_sec || a->mtime.tv_nsec != b->mtime.tv_nsec ||
        !SpliceKit_sameString(a->displayName, b->displayName)) return NO;
    if (!subtree) return YES;
    if (a->children.count != b->children.count) return NO;
    for (NSUInteger i = 0; i < a->children.count; ++i) {
        SpliceKitTemplateEntry *left = a->children[i], *right = b->children[i];
        if (![left->name isEqualToString:right->name] || !SpliceKit_sameTemplateEntry(left, right, YES)) return NO;
    }
    return YES;
}

@implementation SpliceKitTemplateIndex {
    NSString *_path, *_prefix;
    SpliceKitTemplateEntry *_root;
    BOOL _rootIsLink;
}

+ (instancetype)buildAtPath:(NSString *)path reason:(NSString **)reason {
    return [self buildAtPath:path background:NO reason:reason];
}

+ (instancetype)buildAtPath:(NSString *)path background:(BOOL)background reason:(NSString **)reason {
    if (!SpliceKit_cleanAbsolutePath(path)) {
        if (reason) *reason = @"not a clean absolute path";
        return nil;
    }
    SpliceKitTemplateWalker *walker = [SpliceKitTemplateWalker new];
    atomic_init(&walker->failed, false);
    atomic_init(&walker->entryCount, 0);
    walker->jobs = dispatch_group_create();
    walker->background = background;
    SpliceKitTemplateEntry *root = [SpliceKitTemplateEntry new];
    root->type = VDIR;
    dispatch_group_async(walker->jobs, SpliceKit_walkLane(background), ^{
        @autoreleasepool { SpliceKit_walkDirectory(walker, root, path, 0); }
    });
    dispatch_group_wait(walker->jobs, DISPATCH_TIME_FOREVER);
    if (walker->failure) {
        if (reason) *reason = walker->failure;
        return nil;
    }
    return [[self alloc] initWithPath:path root:root rootIsLink:walker->rootIsLink
                              count:atomic_load_explicit(&walker->entryCount, memory_order_relaxed)];
}

- (instancetype)initWithPath:(NSString *)path root:(SpliceKitTemplateEntry *)root
                  rootIsLink:(BOOL)rootIsLink count:(NSUInteger)count {
    if ((self = [super init])) {
        _root = root;
        _path = [path copy];
        _prefix = [path isEqualToString:@"/"] ? path : [path stringByAppendingString:@"/"];
        _rootIsLink = rootIsLink;
        _entryCount = count;
    }
    return self;
}

- (NSDirectoryEnumerator<NSString *> *)enumeratorPassing:(BOOL (^)(NSString *))predicate {
    return [[SpliceKitTemplateEnumerator alloc] initWithRoot:_root path:_path passing:predicate];
}

- (SpliceKitTemplateEntry *)entryAtPath:(NSString *)path answer:(SpliceKitTemplateAnswer *)answer {
    if (answer) *answer = SpliceKitTemplateUnknown;
    if (!SpliceKit_cleanAbsolutePath(path)) return nil;
    if ([path isEqualToString:_path]) {
        if (!_rootIsLink && answer) *answer = SpliceKitTemplateYes;
        return _rootIsLink ? nil : _root;
    }
    if ([path rangeOfString:_prefix options:NSAnchoredSearch | NSLiteralSearch].location != 0) return nil;
    SpliceKitTemplateEntry *entry = _root;
    for (NSString *component in [[path substringFromIndex:_prefix.length] componentsSeparatedByString:@"/"]) {
        SpliceKitTemplateEntry *next = entry->byName[component];
        if (!next) {
            if (answer) {
                // Filesystems may resolve a different case or normalization than the literal key.
                for (NSString *name in entry->byName) {
                    if ([name compare:component options:NSCaseInsensitiveSearch] == NSOrderedSame) return nil;
                }
                *answer = SpliceKitTemplateNo;
            }
            return nil;
        }
        if (next->type == VLNK) return nil;
        entry = next;
    }
    if (answer) *answer = SpliceKitTemplateYes;
    return entry;
}

- (SpliceKitTemplateAnswer)existsAtPath:(NSString *)path {
    SpliceKitTemplateAnswer answer;
    [self entryAtPath:path answer:&answer];
    return answer;
}
- (NSDate *)modificationDateAtPath:(NSString *)path {
    SpliceKitTemplateEntry *entry = [self entryAtPath:path answer:NULL];
    if (!entry) return nil;
    // Subtract the epoch before adding the fractional seconds, as Foundation does.
    double seconds = (double)(entry->mtime.tv_sec - (time_t)NSTimeIntervalSince1970);
    return [NSDate dateWithTimeIntervalSinceReferenceDate:seconds + entry->mtime.tv_nsec / 1e9];
}
- (NSString *)displayNameAtPath:(NSString *)path {
    // A relative path is resolved by Foundation against the process cwd, not this root.
    SpliceKitTemplateEntry *entry = [self entryAtPath:path answer:NULL];
    return entry ? entry->displayName : nil;
}

- (BOOL)appendSnapshotToData:(NSMutableData *)data { return SpliceKit_encodeTemplateEntry(data, _root, _rootIsLink); }
+ (instancetype)indexAtPath:(NSString *)path fromData:(NSData *)data range:(NSRange)range {
    if (!SpliceKit_cleanAbsolutePath(path) || range.location > data.length ||
        !range.length || range.length > data.length - range.location) return nil;
    const char *cursor = (const char *)data.bytes + range.location;
    const char *end = cursor + range.length;
    NSUInteger count = 0;
    BOOL rootIsLink = NO;
    SpliceKitTemplateEntry *root = SpliceKit_decodeTemplateEntry(&cursor, end, nil, 0, &count, &rootIsLink);
    if (!root || cursor != end) return nil;
    return [[self alloc] initWithPath:path root:root rootIsLink:rootIsLink count:count];
}

- (BOOL)matchesTemplatesInIndex:(SpliceKitTemplateIndex *)other bundleExtension:(BOOL (^)(NSString *))isBundle {
    BOOL (^passes)(NSString *) = ^BOOL(NSString *extension) {
        return SpliceKit_isMotionTemplateExtension(extension) || (isBundle && isBundle(extension));
    };
    NSDirectoryEnumerator *left = [self enumeratorPassing:passes], *right = [other enumeratorPassing:passes];
    for (NSString *relative; (relative = left.nextObject);) @autoreleasepool {
        if (![relative isEqualToString:right.nextObject]) return NO;
        NSString *path = [_path stringByAppendingPathComponent:relative];
        if (!SpliceKit_sameTemplateEntry([self entryAtPath:path answer:NULL], [other entryAtPath:path answer:NULL],
                                       isBundle && isBundle(relative.pathExtension))) return NO;
        NSString *parent = path.stringByDeletingLastPathComponent;
        if (!SpliceKit_sameString([self displayNameAtPath:parent], [other displayNameAtPath:parent])) return NO;
        NSArray *parts = relative.pathComponents;
        if (parts.count > 2) {
            NSString *category = [[_path stringByAppendingPathComponent:parts[0]] stringByAppendingPathComponent:parts[1]];
            if (!SpliceKit_sameString([self displayNameAtPath:category], [other displayNameAtPath:category])) return NO;
        }
        NSString *large = [parent stringByAppendingPathComponent:@"large.png"];
        NSString *small = [parent stringByAppendingPathComponent:@"small.png"];
        NSString *alternate = [path.stringByDeletingPathExtension stringByAppendingPathExtension:@"png"];
        if ([self existsAtPath:large] != [other existsAtPath:large] ||
            [self existsAtPath:small] != [other existsAtPath:small] ||
            [self existsAtPath:alternate] != [other existsAtPath:alternate]) return NO;
    }
    return right.nextObject == nil;
}
@end
