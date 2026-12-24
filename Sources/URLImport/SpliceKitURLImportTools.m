//
//  SpliceKitURLImportTools.m
//  Locates the external download and media tools used by URL import.
//

#import "SpliceKitURLImportInternal.h"

static NSString *SpliceKitURLImportToolsDirectory(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/SpliceKit/tools"];
}

static void SpliceKitURLImportAddExecutableCandidate(NSMutableOrderedSet<NSString *> *candidates,
                                                     NSString *path) {
    NSString *trimmed = [SpliceKitURLImportTrimmedString(path) stringByStandardizingPath];
    if (trimmed.length > 0) [candidates addObject:trimmed];
}

static NSString *SpliceKitURLImportExecutablePath(NSArray<NSString *> *candidates) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) return path;
    }
    return nil;
}

static NSString *SpliceKitURLImportExecutablePathFromLoginShell(NSString *name) {
    NSString *trimmedName = SpliceKitURLImportTrimmedString(name);
    if (trimmedName.length == 0) return nil;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableOrderedSet<NSString *> *shells = [NSMutableOrderedSet orderedSet];
    NSString *preferredShell = [NSProcessInfo processInfo].environment[@"SHELL"];
    if ([fm isExecutableFileAtPath:preferredShell]) {
        [shells addObject:[preferredShell stringByStandardizingPath]];
    }
    for (NSString *candidate in @[@"/bin/zsh", @"/bin/bash", @"/bin/sh"]) {
        if ([fm isExecutableFileAtPath:candidate]) [shells addObject:candidate];
    }

    NSString *command = [NSString stringWithFormat:@"command -v %@ 2>/dev/null || which %@ 2>/dev/null",
                         trimmedName, trimmedName];
    for (NSString *shellPath in shells) {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:shellPath];
        task.arguments = @[@"-lc", command];

        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        task.standardError = pipe;

        NSError *launchError = nil;
        if (![task launchAndReturnError:&launchError]) {
            continue;
        }

        [task waitUntilExit];
        NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
        NSString *output = SpliceKitURLImportStringFromData(data);
        NSArray<NSString *> *lines = [output componentsSeparatedByCharactersInSet:
            [NSCharacterSet newlineCharacterSet]];
        for (NSString *line in lines) {
            NSString *resolved = [SpliceKitURLImportTrimmedString(line) stringByStandardizingPath];
            if ([fm isExecutableFileAtPath:resolved]) return resolved;
        }
    }

    return nil;
}

static NSString *SpliceKitURLImportDependencyPath(NSString *toolName,
                                                  NSString *overrideEnvVar) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableOrderedSet<NSString *> *candidates = [NSMutableOrderedSet orderedSet];
    NSString *home = NSHomeDirectory();
    NSString *tools = SpliceKitURLImportToolsDirectory();

    SpliceKitURLImportAddExecutableCandidate(candidates,
        [NSProcessInfo processInfo].environment[overrideEnvVar]);
    SpliceKitURLImportAddExecutableCandidate(candidates,
        [tools stringByAppendingPathComponent:toolName]);

    NSString *processPath = [NSProcessInfo processInfo].environment[@"PATH"];
    for (NSString *directory in [processPath componentsSeparatedByString:@":"]) {
        NSString *trimmed = SpliceKitURLImportTrimmedString(directory);
        if (trimmed.length == 0) continue;
        SpliceKitURLImportAddExecutableCandidate(candidates,
            [trimmed stringByAppendingPathComponent:toolName]);
    }

    for (NSString *directory in @[
        [home stringByAppendingPathComponent:@".local/bin"],
        [home stringByAppendingPathComponent:@".pyenv/shims"],
        [home stringByAppendingPathComponent:@".asdf/shims"],
        [home stringByAppendingPathComponent:@".nix-profile/bin"],
        @"/nix/var/nix/profiles/default/bin",
        @"/opt/homebrew/bin",
        @"/usr/local/bin",
        @"/opt/local/bin",
        @"/usr/bin",
    ]) {
        SpliceKitURLImportAddExecutableCandidate(candidates,
            [directory stringByAppendingPathComponent:toolName]);
    }

    NSString *resolvedFromShell = SpliceKitURLImportExecutablePathFromLoginShell(toolName);
    if ([fm isExecutableFileAtPath:resolvedFromShell]) {
        SpliceKitURLImportAddExecutableCandidate(candidates, resolvedFromShell);
    }

    return SpliceKitURLImportExecutablePath(candidates.array);
}

NSString *SpliceKitURLImportYTDLPPath(void) {
    return SpliceKitURLImportDependencyPath(@"yt-dlp", @"SPLICEKIT_YTDLP_PATH");
}

NSString *SpliceKitURLImportFFmpegPath(void) {
    return SpliceKitURLImportDependencyPath(@"ffmpeg", @"SPLICEKIT_FFMPEG_PATH");
}

NSString *SpliceKitURLImportFFprobePath(void) {
    return SpliceKitURLImportDependencyPath(@"ffprobe", @"SPLICEKIT_FFPROBE_PATH");
}
