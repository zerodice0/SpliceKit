import os
import platform
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "Sources/Core"
HARNESS = r'''
#import "SpliceKitTemplateCache.h"
#include <sys/stat.h>
#include <time.h>

static NSFileManager *fm;
static unsigned failures;
static unsigned unknown;

static double milliseconds(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
}

static void check(BOOL condition, NSString *kind, NSString *path) {
    if (condition) return;
    if (++failures <= 12) fprintf(stderr, "%s: %s\n", kind.UTF8String, path.UTF8String);
}

static BOOL sameString(NSString *a, NSString *b) {
    return a == b || (a && b && [a compare:b options:NSLiteralSearch] == NSOrderedSame);
}

static BOOL sameDate(NSDate *a, NSDate *b) {
    if (!a || !b) return a == b;
    double x = a.timeIntervalSinceReferenceDate, y = b.timeIntervalSinceReferenceDate;
    return !memcmp(&x, &y, sizeof(x));
}

static BOOL exists(SpliceKitTemplateIndex *index, NSString *path) {
    SpliceKitTemplateAnswer answer = [index existsAtPath:path];
    if (answer != SpliceKitTemplateUnknown) return answer == SpliceKitTemplateYes;
    ++unknown;
    return [fm fileExistsAtPath:path];
}

static NSDate *mtime(SpliceKitTemplateIndex *index, NSString *path) {
    NSDate *value = [index modificationDateAtPath:path];
    if (value) return value;
    ++unknown;
    return [fm attributesOfItemAtPath:path error:NULL][NSFileModificationDate];
}

static NSString *display(SpliceKitTemplateIndex *index, NSString *path) {
    NSString *value = [index displayNameAtPath:path];
    if (value) return value;
    ++unknown;
    return [fm displayNameAtPath:path];
}

static NSArray<NSString *> *displayPaths(NSString *root, NSString *relative) {
    NSString *path = [root stringByAppendingPathComponent:relative];
    NSArray<NSString *> *components = relative.pathComponents;
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithObjects:path,
                                        path.stringByDeletingLastPathComponent, nil];
    if (components.count >= 3) {
        NSString *type = [root stringByAppendingPathComponent:components[0]];
        [paths addObject:[type stringByAppendingPathComponent:components[1]]];
    }
    return paths;
}

static SpliceKitTemplateIndex *compareTree(NSString *root, BOOL prefetch) {
    double start = milliseconds();
    NSArray<NSString *> *expected = [[fm enumeratorAtPath:root] allObjects];
    NSMutableDictionary *expectedDates = [NSMutableDictionary dictionary];
    NSMutableDictionary *expectedNames = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *templates = [NSMutableArray array];
    NSMutableSet<NSString *> *expectedExisting = [NSMutableSet set];
    for (NSString *relative in expected) @autoreleasepool {
        NSString *path = [root stringByAppendingPathComponent:relative];
        if ([fm fileExistsAtPath:path]) [expectedExisting addObject:path];
        if (!SpliceKit_isMotionTemplateExtension(relative.pathExtension)) continue;
        [templates addObject:relative];
        expectedDates[path] = [fm attributesOfItemAtPath:path error:NULL][NSFileModificationDate];
        for (NSString *key in displayPaths(root, relative)) {
            if (!expectedNames[key]) expectedNames[key] = [fm displayNameAtPath:key];
        }
    }
    double foundation = milliseconds() - start;
    start = milliseconds();
    NSString *reason = nil;
    SpliceKitTemplateIndex *index = prefetch ? [[SpliceKitTemplatePrefetch startAtPath:root
        cacheDirectory:nil allowCached:NO] awaitWithReason:&reason cached:NULL] :
        [SpliceKitTemplateIndex buildAtPath:root reason:&reason];
    if (!index) {
        check(NO, @"index rejected root", [NSString stringWithFormat:@"%@ (%@)", root, reason]);
        return nil;
    }
    double build = milliseconds() - start;
    unsigned before = failures;
    unknown = 0;
    NSArray<NSString *> *actual = [[index enumeratorPassing:nil] allObjects];
    check(expected.count == actual.count && actual.count == index.entryCount, @"entry count",
          [NSString stringWithFormat:@"%@ expected %lu got %lu (index %lu)", root, expected.count, actual.count, index.entryCount]);
    for (NSUInteger i = 0; i < MIN(expected.count, actual.count); ++i) {
        if (!sameString(expected[i], actual[i])) {
            check(NO, @"enumeration order", [NSString stringWithFormat:@"expected %@; got %@", expected[i], actual[i]]);
        }
    }
    NSArray<NSString *> *filtered = [[index enumeratorPassing:^BOOL(NSString *extension) {
        return SpliceKit_isMotionTemplateExtension(extension);
    }] allObjects];
    check([filtered isEqualToArray:templates], @"filtered order", root);
    for (NSString *relative in actual) @autoreleasepool {
        NSString *path = [root stringByAppendingPathComponent:relative];
        check(exists(index, path) == [expectedExisting containsObject:path], @"exists", relative);
    }
    for (NSString *relative in templates) @autoreleasepool {
        NSString *path = [root stringByAppendingPathComponent:relative];
        check(sameDate(expectedDates[path], mtime(index, path)), @"mtime bits", relative);
    }
    for (NSString *path in expectedNames) @autoreleasepool {
        check(sameString(expectedNames[path], display(index, path)), @"display name", path);
    }
    printf("%s: %lu entries, %lu templates, %lu display names, %u mismatches, %u fallbacks; "
           "Foundation %.1f ms, indexed %.1f ms (build %.1f ms)\n",
           root.UTF8String, actual.count, templates.count, expectedNames.count, failures - before, unknown,
           foundation, milliseconds() - start, build);
    return index;
}

static void compareSnapshots(SpliceKitTemplateIndex *expected, SpliceKitTemplateIndex *actual, NSString *root) {
    check(expected.entryCount == actual.entryCount, @"snapshot count", root);
    NSArray<NSString *> *paths = [[expected enumeratorPassing:nil] allObjects];
    NSArray<NSString *> *restored = [[actual enumeratorPassing:nil] allObjects];
    check([paths isEqualToArray:restored], @"snapshot order", root);
    for (NSString *relative in paths) @autoreleasepool {
        NSString *path = [root stringByAppendingPathComponent:relative];
        check([expected existsAtPath:path] == [actual existsAtPath:path], @"snapshot exists", relative);
        check(sameDate([expected modificationDateAtPath:path], [actual modificationDateAtPath:path]), @"snapshot mtime", relative);
        check(sameString([expected displayNameAtPath:path], [actual displayNameAtPath:path]), @"snapshot display", relative);
    }
    check([expected matchesTemplatesInIndex:actual bundleExtension:nil], @"template comparison", root);
}

static void exerciseCache(NSString *root, NSString *directory, NSString *expectedMiss, BOOL write) {
    NSString *reason = nil;
    SpliceKitTemplateCache *cache = [[SpliceKitTemplateCache alloc] initWithPath:root directory:directory reason:&reason];
    if (!cache) {
        check(NO, @"cache setup", reason);
        return;
    }
    SpliceKitTemplateIndex *walked = nil;
    double walk = 0;
    if (write) {
        if (![cache captureBeforeWalkWithReason:&reason]) {
            check(NO, @"capture FSEvents watermark", reason);
            return;
        }
        double start = milliseconds();
        walked = [SpliceKitTemplateIndex buildAtPath:root reason:&reason];
        if (!walked) {
            check(NO, @"cache test walk", reason);
            return;
        }
        walk = milliseconds() - start;
        dispatch_group_wait([cache saveIndex:walked], DISPATCH_TIME_FOREVER);
    }
    double start = milliseconds(), history;
    SpliceKitTemplateIndex *read = [cache readWithReason:&reason historyMilliseconds:&history];
    double elapsed = milliseconds() - start;
    if (expectedMiss) {
        check(!read && [reason containsString:expectedMiss], @"cache must reject",
              [NSString stringWithFormat:@"%@ (expected %@, got %@)", root, expectedMiss, reason]);
        return;
    }
    check(read != nil, @"cache must hit", [NSString stringWithFormat:@"%@ (%@)", root, reason]);
    if (read && walked) compareSnapshots(walked, read, root);
    printf("%s: %lu entries; walk %.1f ms; read %.1f ms (disk+decode %.1f ms, history %.1f ms); %s\n",
           root.UTF8String, read.entryCount, walk, elapsed, elapsed - history, history, reason.UTF8String);
}

static void exerciseFixture(NSString *root, NSString *unreadable) {
    SpliceKitTemplateIndex *index = compareTree(root, YES);
    if (!index) return;
    NSMutableData *snapshot = [NSMutableData data];
    check([index appendSnapshotToData:snapshot], @"write snapshot", root);
    SpliceKitTemplateIndex *restored = [SpliceKitTemplateIndex indexAtPath:root fromData:snapshot range:NSMakeRange(0, snapshot.length)];
    check(restored != nil, @"read snapshot", root);
    if (restored) compareSnapshots(index, restored, root);
    NSArray *relativePaths = @[@"Effects.localized/Category.localized/MixedCase.moef",
         @"Effects.localized/Category.localized/MIXEDCASE.moef", @"Effects.localized/missing.moef",
         @"Effects.localized/Category.localized/각.moef", @"Effects.localized/Category.localized/낱.moti",
         @"Effects.localized/Category.localized/낱.moti", @"Effects.localized/Category.localized/._sidecar.moef",
         @"Effects.localized/Category.localized/..", @"Effects.localized//Category.localized",
         @"Effects.localized/Category.localized/", @"FolderLink", @"FolderLink/Category.localized", @"MissingLink"];
    for (NSString *relative in relativePaths) {
        NSString *path = [NSString stringWithFormat:@"%@/%@", root, relative];
        check(exists(index, path) == [fm fileExistsAtPath:path], @"exists", relative);
        if (restored) check([restored existsAtPath:path] == [index existsAtPath:path], @"snapshot fixture lookup", relative);
    }
    for (NSString *relative in @[@"Effects.localized/Category.localized/MIXEDCASE.moef",
            @"Effects.localized/Category.localized/각.moef", @"Effects.localized/Category.localized/..",
            @"Effects.localized//Category.localized", @"Effects.localized/Category.localized/",
            @"FileLink.moef", @"FolderLink", @"FolderLink/Category.localized", @"MissingLink"]) {
        NSString *path = [NSString stringWithFormat:@"%@/%@", root, relative];
        check([index existsAtPath:path] == SpliceKitTemplateUnknown, @"lookup must defer", relative);
    }
    check([index existsAtPath:[root stringByAppendingString:@"-other"]] == SpliceKitTemplateUnknown,
          @"outside root must defer", root);
    check([index existsAtPath:[root stringByAppendingPathComponent:@"Effects.localized/missing.moef"]] == SpliceKitTemplateNo,
          @"definite miss", root);
    check([index existsAtPath:[root stringByAppendingPathComponent:@"Empty"]] == SpliceKitTemplateYes,
          @"exact empty folder hit", root);
    NSString *exact = [root stringByAppendingPathComponent:@"Effects.localized/Category.localized/각.moef"];
    NSDate *date = [index modificationDateAtPath:exact];
    check(date && sameDate(date, [fm attributesOfItemAtPath:exact error:NULL][NSFileModificationDate]),
          @"cached mtime bits", exact);
    exact = [root stringByAppendingPathComponent:@"Effects.localized/Category.localized"];
    check(sameString([index displayNameAtPath:exact], [fm displayNameAtPath:exact]), @"cached localized name", exact);
    check([fm changeCurrentDirectoryPath:root], @"fixture cwd", root);
    for (NSString *relative in @[@"Effects.localized/Category.localized", @"Effects.localized/Category.localized/Dot:Name.moef"]) {
        check(sameString(display(index, relative), [fm displayNameAtPath:relative]), @"relative display name", relative);
    }
    NSString *reason = nil;
    check([SpliceKitTemplateIndex buildAtPath:unreadable reason:&reason] == nil && reason.length,
          @"must reject unreadable descendant", unreadable);
    NSString *unrelated = [root stringByAppendingPathComponent:@"Effects.localized/Category.localized/unrelated.txt"];
    check([fm createFileAtPath:unrelated contents:NSData.data attributes:nil], @"create unrelated fixture file", unrelated);
    SpliceKitTemplateIndex *fresh = [SpliceKitTemplateIndex buildAtPath:root background:YES reason:NULL];
    check(fresh && [index matchesTemplatesInIndex:fresh bundleExtension:nil], @"unrelated change must not rescan", root);
    NSString *preview = [root stringByAppendingPathComponent:@"Effects.localized/Category.localized/small.png"];
    check([fm createFileAtPath:preview contents:NSData.data attributes:nil], @"create fixture preview", preview);
    fresh = [SpliceKitTemplateIndex buildAtPath:root background:YES reason:NULL];
    check(fresh && ![index matchesTemplatesInIndex:fresh bundleExtension:nil], @"new preview must rescan", root);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        fm = NSFileManager.defaultManager;
        if (argc == 4 && !strcmp(argv[1], "--fixture")) {
            exerciseFixture(@(argv[2]), @(argv[3]));
        } else if (argc >= 4 && !strcmp(argv[1], "--cache-write")) {
            exerciseCache(@(argv[2]), @(argv[3]), nil, YES);
        } else if (argc >= 4 && !strcmp(argv[1], "--cache-prefetch")) {
            NSString *reason = nil;
            BOOL cached = NO;
            SpliceKitTemplatePrefetch *prefetch = [SpliceKitTemplatePrefetch startAtPath:@(argv[2])
                                                                        cacheDirectory:@(argv[3]) allowCached:YES];
            check([prefetch awaitWithReason:&reason cached:&cached] != nil && cached, @"prefetch cache hit", reason);
        } else if (argc >= 5 && !strcmp(argv[1], "--cache-reject")) {
            exerciseCache(@(argv[2]), @(argv[3]), @(argv[4]), NO);
        } else if (argc >= 4 && !strcmp(argv[1], "--benchmark-cache")) {
            for (int i = 3; i < argc; ++i) @autoreleasepool { exerciseCache(@(argv[i]), @(argv[2]), nil, YES); }
        } else {
            for (int i = 1; i < argc; ++i) @autoreleasepool { compareTree(@(argv[i]), NO); }
        }
        return failures != 0;
    }
}
'''


def work_directory():
    return tempfile.TemporaryDirectory(prefix="splicekit-template-index-",
                                       dir=os.environ.get("SPLICEKIT_TEMPLATE_TEST_WORKDIR"))


def compile_harness(work):
    source = work / "compare.m"
    executable = work / "compare"
    source.write_text(HARNESS, encoding="utf-8")
    subprocess.run(["clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-mmacosx-version-min=14.0", "-framework", "Foundation", "-framework", "CoreServices", "-I", str(CORE),
                    str(CORE / "SpliceKitTemplateIndex.m"), str(CORE / "SpliceKitTemplateCache.m"),
                    str(source), "-o", str(executable)],
                   check=True, timeout=30)
    return executable


@unittest.skipUnless(platform.system() == "Darwin", "requires macOS getattrlistbulk")
class TemplateIndexTests(unittest.TestCase):
    def test_matches_foundation_on_localized_tree(self):
        if os.geteuid() == 0:
            self.skipTest("root can read mode-000 directories")
        with work_directory() as directory:
            work = Path(directory)
            executable = compile_harness(work)
            tree = work / "Templates.localized"
            base = tree / "Effects.localized/Category.localized"
            base.mkdir(parents=True)
            for name, mtime in [("MixedCase.moef", 1_700_000_000_123_456_789),
                                ("각.moef", 978_307_200_000_000_003),
                                ("낱.moti", 978_307_199_987_654_321),
                                ("Dot:Name.moef", 1_700_000_000_999_999_713),
                                ("Dot.Name.motn", 1_700_000_000_000_000_001),
                                (".DS_Store", 1_700_000_000_000_000_000),
                                ("._sidecar.moef", 1_700_000_000_000_000_000),
                                (".hidden.motr", 1_700_000_000_000_000_000)]:
                path = base / name
                path.touch()
                os.utime(path, ns=(mtime, mtime))
            strings = base / ".localized"
            strings.mkdir()
            (strings / "en.strings").write_text('"Category" = "Localized name";', encoding="utf-8")
            for rel in ("Empty", "Effects.localized/Plain.localized", "Package.app/Inside",
                        "._folder"):
                (tree / rel).mkdir(parents=True)
            (tree / "Package.app/Inside/Package Template.moti").touch()
            (tree / "._folder/Inside.motn").touch()
            (tree / "FolderLink").symlink_to("Effects.localized", target_is_directory=True)
            (tree / "FileLink.moef").symlink_to("Effects.localized/Category.localized/MixedCase.moef")
            (tree / "MissingLink").symlink_to("absent")
            root_link = work / "RootLink"
            root_link.symlink_to(tree, target_is_directory=True)
            refused_root = work / "Unsearchable"
            denied = refused_root / "Denied"
            denied.mkdir(parents=True)
            denied.chmod(0)
            try:
                subprocess.run([executable, "--fixture", root_link, refused_root], check=True, timeout=30)
            finally:
                denied.chmod(0o700)


    def test_disk_cache_checks_identity_integrity_and_fsevents(self):
        with work_directory() as directory:
            work = Path(directory)
            executable = compile_harness(work)
            root = work / "tree"
            templates = root / "Effects.localized" / "Category.localized"
            templates.mkdir(parents=True)
            effect = templates / "Test.moef"
            effect.write_bytes(b"original")
            cache = work / "cache"

            def run(command, *extra, language="en"):
                subprocess.run([executable, command, root, cache, *extra, "-AppleLanguages", f"({language})"],
                               check=True, timeout=15)

            run("--cache-write")
            run("--cache-prefetch")
            cache_file, = cache.glob("*.idx")
            original = cache_file.read_bytes()
            run("--cache-reject", "identity changed", language="fr")

            for label, reason, payload in (
                ("checksum", "checksum mismatch", original[:-1] + bytes([original[-1] ^ 0x80])),
                ("length", "length invalid", original[:-11]),
                ("version", "version incompatible", original[:4] + b"\xff\xff\xff\xff" + original[8:]),
            ):
                with self.subTest(label=label):
                    cache_file.write_bytes(payload)
                    run("--cache-reject", reason)
            cache_file.write_bytes(original)

            preview = templates / "small.png"
            renamed = templates / "Renamed.moef"
            for label, mutate in (
                ("add", lambda: preview.write_bytes(b"thumbnail")),
                ("delete", preview.unlink),
                ("rename", lambda: effect.rename(renamed)),
                ("modify", lambda: renamed.write_bytes(b"changed")),
                ("xattr", lambda: subprocess.run(["xattr", "-w", "com.splicekit.template-cache-test", "set", renamed],
                                                check=True, timeout=5)),
            ):
                with self.subTest(label=label):
                    mutate()
                    run("--cache-reject", "FSEvents reported")
                    run("--cache-write")

if __name__ == "__main__":
    if sys.argv[1:2] == ["--benchmark-cache"] and len(sys.argv) > 2:
        with work_directory() as directory:
            work = Path(directory)
            subprocess.run([compile_harness(work), "--benchmark-cache", work / "cache", *sys.argv[2:]],
                           check=True, timeout=60)
    elif sys.argv[1:2] == ["--compare"] and len(sys.argv) > 2:
        with work_directory() as directory:
            subprocess.run([compile_harness(Path(directory)), *sys.argv[2:]], check=True, timeout=120)
    else:
        unittest.main()
