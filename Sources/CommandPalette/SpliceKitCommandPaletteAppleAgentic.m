//
//  SpliceKitCommandPaletteAppleAgentic.m
//  Runs Apple Intelligence tool-calling requests and handles repeated timeline actions.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (AppleAgentic)

#pragma mark - Apple Intelligence+ (Agentic with FoundationModels Tools)
- (NSString *)buildAgenticSwiftScript:(NSString *)query timelineContext:(NSDictionary *)ctx {
    NSString *escaped = [[query stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                          stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    NSString *timelineInfo = @"No timeline info available.";
    if (ctx) {
        double duration = [ctx[@"durationSeconds"] doubleValue];
        double playhead = [ctx[@"playheadSeconds"] doubleValue];
        int fps = [ctx[@"fps"] intValue] ?: 24;
        int clips = [ctx[@"clipCount"] intValue];
        NSString *name = ctx[@"sequenceName"] ?: @"unknown";
        timelineInfo = [NSString stringWithFormat:
            @"Timeline: %.1fs, %d fps, %d clips, playhead at %.1fs, project: %@",
            duration, fps, clips, playhead, name];
    }
    NSString *escapedCtx = [[timelineInfo stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                             stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    // Build a compact Swift script — Apple Intelligence has a small context window
    // so we use minimal tool descriptions and only the most essential tools.
    return [NSString stringWithFormat:@
        "import Foundation\n"
        "import FoundationModels\n"
        "\n"
        "func bridge(_ method: String, _ params: [String: Any] = [:], summarize: ((Any) -> String)? = nil) -> String {\n"
        "    let req: [String: Any] = [\"jsonrpc\":\"2.0\",\"id\":1,\"method\":method,\"params\":params]\n"
        "    guard let d = try? JSONSerialization.data(withJSONObject: req) else { return \"error\" }\n"
        "    var m = d; m.append(0x0a)\n"
        "    let fd = socket(AF_INET, SOCK_STREAM, 0)\n"
        "    guard fd >= 0 else { return \"error\" }\n"
        "    var a = sockaddr_in()\n"
        "    a.sin_family = sa_family_t(AF_INET)\n"
        "    a.sin_port = UInt16(9876).bigEndian\n"
        "    a.sin_addr.s_addr = inet_addr(\"127.0.0.1\")\n"
        "    let ok = withUnsafePointer(to: &a) { p in\n"
        "        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }\n"
        "    }\n"
        "    guard ok == 0 else { close(fd); return \"error\" }\n"
        "    let sent = m.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in\n"
        "        guard let base = buffer.baseAddress else { return false }\n"
        "        var offset = 0\n"
        "        while offset < buffer.count {\n"
        "            let n = write(fd, base.advanced(by: offset), buffer.count - offset)\n"
        "            if n < 0 && errno == EINTR { continue }\n"
        "            if n <= 0 { return false }\n"
        "            offset += n\n"
        "        }\n"
        "        return true\n"
        "    }\n"
        "    guard sent else { close(fd); return \"error: could not send bridge request\" }\n"
        "    var b = [UInt8](repeating: 0, count: 65536)\n"
        "    var r = Data()\n"
        "    while true { let n = read(fd, &b, b.count); if n <= 0 { break }; r.append(contentsOf: b[0..<n]); if r.contains(0x0a) { break } }\n"
        "    close(fd)\n"
        "    guard let j = try? JSONSerialization.jsonObject(with: r) as? [String:Any], let res = j[\"result\"] else {\n"
        "        if let j = try? JSONSerialization.jsonObject(with: r) as? [String:Any], let e = j[\"error\"] as? [String:Any] { return \"error: \\(e[\"message\"] ?? \"\")\" }\n"
        "        return \"error\"\n"
        "    }\n"
        "    if let summarize { return summarize(res) }\n"
        "    guard let rd = try? JSONSerialization.data(withJSONObject: res) else { return \"{}\" }\n"
        "    var s = String(data: rd, encoding: .utf8) ?? \"{}\"\n"
        "    if s.count > 4000 { s = String(s.prefix(3900)) + \"...\" }\n"
        "    return s\n"
        "}\n"
        "\n"
        "// Constrained @Generable enums — model can ONLY output valid values\n"
        "@Generable enum EditAction: String {\n"
        "    // Editing\n"
        "    case blade, bladeAll, delete, cut, copy, paste, undo, redo, joinClips, replaceWithGap, pasteAsConnected, insertGap\n"
        "    // Selection\n"
        "    case selectAll, deselectAll, selectClipAtPlayhead\n"
        "    // Trim\n"
        "    case trimToPlayhead, trimStart, trimEnd, nudgeLeft, nudgeRight, nudgeUp, nudgeDown\n"
        "    // Range\n"
        "    case setRangeStart, setRangeEnd, clearRange\n"
        "    // Markers\n"
        "    case addMarker, addTodoMarker, addChapterMarker, deleteMarker, deleteMarkersInSelection, nextMarker, previousMarker\n"
        "    // Navigation\n"
        "    case nextEdit, previousEdit, addTransition\n"
        "    // Color\n"
        "    case addColorBoard, addColorWheels, addColorCurves, addHueSaturation, addEnhanceLightAndColor, balanceColor, matchColor, addMagneticMask, resetColorBoard\n"
        "    // Audio\n"
        "    case adjustVolumeUp, adjustVolumeDown, detachAudio, volumeMute, addChannelEQ, enhanceAudio, matchAudio, addAudioFadeIn, addAudioFadeOut\n"
        "    // Titles\n"
        "    case addBasicTitle, addBasicLowerThird\n"
        "    // Speed\n"
        "    case retimeNormal, retimeFast2x, retimeFast4x, retimeFast8x, retimeFast20x, retimeSlow50, retimeSlow25, retimeSlow10\n"
        "    case retimeReverse, retimeHold, freezeFrame, retimeBladeSpeed, retimeSpeedRampToZero, retimeSpeedRampFromZero\n"
        "    // Clips\n"
        "    case solo, disable, createCompoundClip, breakApartClipItems, addAdjustmentClip, liftFromPrimaryStoryline, createStoryline, renameClip, openInTimeline, backToParent\n"
        "    // Effects\n"
        "    case removeEffects, pasteEffects, pasteAttributes, autoReframe, showTransformControls, showCropControls\n"
        "    // Captions\n"
        "    case addCaption, splitCaption, resolveOverlaps, importCaptions\n"
        "    // Multicam\n"
        "    case createMulticamClip, switchAngle01, switchAngle02, switchAngle03, switchAngle04\n"
        "    case cutAndSwitchAngle01, cutAndSwitchAngle02\n"
        "    // Rating\n"
        "    case favorite, reject, unrate\n"
        "    // View\n"
        "    case zoomToFit, zoomIn, zoomOut, toggleSnapping, toggleSkimming, toggleInspector, toggleTimelineIndex\n"
        "    case showAudioLanes, enterFullScreen, increaseClipHeight, decreaseClipHeight\n"
        "    // Project\n"
        "    case duplicateProject, snapshotProject, projectProperties, deleteGeneratedFiles, deleteRenderFiles\n"
        "    case newProject, newEvent, importMedia, find, findAndReplaceTitle, revealInFinder\n"
        "    case renderAll, exportXML, analyzeAndFix, recordVoiceover, backgroundTasks\n"
        "    // App\n"
        "    case showPreferences\n"
        "}\n"
        "@Generable enum RepeatAction: String {\n"
        "    case blade, addMarker, addChapterMarker, addTodoMarker\n"
        "}\n"
        "@Generable enum EffectName: String {\n"
        "    case gaussianBlur = \"Gaussian Blur\", sharpen = \"Sharpen\", keyer = \"Green Screen Keyer\", lumaKeyer = \"Luma Keyer\"\n"
        "    case vignette = \"Vignette\", noiseReduction = \"Noise Reduction\", stabilization = \"Stabilization\"\n"
        "    case blackAndWhite = \"Black & White\", sepia = \"Sepia\", agedFilm = \"Aged Film\", filmGrain = \"Film Grain\"\n"
        "    case bloom = \"Bloom\", glow = \"Glow\", pixellate = \"Pixellate\", posterize = \"Posterize\"\n"
        "    case invert = \"Invert\", flipped = \"Flipped\", tiltShift = \"Tilt-Shift\"\n"
        "    case dropShadow = \"Drop Shadow\", letterbox = \"Letterbox\", lensFlare = \"Lens Flare\"\n"
        "    case underwater = \"Underwater\", rollingShutter = \"Rolling Shutter\"\n"
        "}\n"
        "\n"
        "@Generable struct ActArgs { var action: EditAction }\n"
        "@Generable struct SeekArgs { @Guide(description: \"seconds\") var seconds: Double }\n"
        "@Generable struct ClipArgs { @Guide(description: \"max clips\") var limit: Int? }\n"
        "@Generable struct RepeatArgs {\n"
        "    var action: RepeatAction\n"
        "    @Guide(description: \"Interval in seconds\") var interval: Double\n"
        "    @Guide(description: \"Total duration (0 = auto)\") var duration: Double?\n"
        "}\n"
        "@Generable struct FxArgs { var name: EffectName }\n"
        "@Generable struct MenuArgs { @Guide(description: \"Menu path\") var path: [String] }\n"
        "@Generable struct ImportArgs {\n"
        "    @Guide(description: \"A direct .mp4/.mov/.m4v/.webm URL, or a supported provider URL\") var url: String\n"
        "    @Guide(description: \"import_only, insert_at_playhead, or append_to_timeline\") var mode: String?\n"
        "    @Guide(description: \"Optional clip title override\") var title: String?\n"
        "}\n"
        "\n"
        "struct Act: Tool {\n"
        "    let name = \"edit\"\n"
        "    let description = \"Timeline editing action. cut/split = blade. preferences = showPreferences. project settings = projectProperties.\"\n"
        "    func call(arguments: ActArgs) async throws -> String { bridge(\"timeline.action\", [\"action\": arguments.action.rawValue]) }\n"
        "}\n"
        "struct Seek: Tool {\n"
        "    let name = \"seek\"\n"
        "    let description = \"Move playhead to time in seconds\"\n"
        "    func call(arguments: SeekArgs) async throws -> String { bridge(\"playback.seekToTime\", [\"seconds\": arguments.seconds]) }\n"
        "}\n"
        "struct Clips: Tool {\n"
        "    let name = \"clips\"\n"
        "    let description = \"Get timeline clips\"\n"
        "    func call(arguments: ClipArgs) async throws -> String { bridge(\"timeline.getDetailedState\", [\"limit\": arguments.limit ?? 10]) }\n"
        "}\n"
        "struct Repeat: Tool {\n"
        "    let name = \"repeat_action\"\n"
        "    let description = \"Repeat blade/marker at intervals. For: cut/blade/marker every N seconds.\"\n"
        "    func call(arguments: RepeatArgs) async throws -> String {\n"
        "        let interval = arguments.interval\n"
        "        guard interval.isFinite && interval > 0 else { return \"error: interval must be positive and finite\" }\n"
        "        var dur = arguments.duration ?? 0\n"
        "        if dur <= 0 {\n"
        "            let state = bridge(\"timeline.getDetailedState\", [\"limit\": 1]) { res in\n"
        "                let duration = (res as? [String: Any])?[\"duration\"] as? [String: Any]\n"
        "                return String(duration?[\"seconds\"] as? Double ?? 0)\n"
        "            }\n"
        "            dur = Double(state) ?? 0\n"
        "        }\n"
        "        guard dur.isFinite && dur > 0 else { return \"error: could not determine timeline duration\" }\n"
        "        let kind: String?\n"
        "        switch arguments.action {\n"
        "        case .blade: kind = nil\n"
        "        case .addMarker: kind = \"standard\"\n"
        "        case .addChapterMarker: kind = \"chapter\"\n"
        "        case .addTodoMarker: kind = \"todo\"\n"
        "        }\n"
        "        var entries: [Any] = []\n"
        "        var t = interval\n"
        "        while t < dur {\n"
        "            if let kind { entries.append([\"time\": t, \"kind\": kind] as [String: Any]) } else { entries.append(t) }\n"
        "            t += interval\n"
        "        }\n"
        "        let method = kind == nil ? \"timeline.bladeAtTimes\" : \"timeline.addMarkers\"\n"
        "        let key = kind == nil ? \"times\" : \"markers\"\n"
        "        return bridge(method, [key: entries]) { res in\n"
        "            guard let result = res as? [String: Any], let applied = result[\"applied\"] as? Int,\n"
        "                  let count = result[\"count\"] as? Int else { return \"error: invalid batch result\" }\n"
        "            let failed = count - applied\n"
        "            let suffix = failed > 0 ? \" (\\(failed) failed)\" : \"\"\n"
        "            return \"Applied \\(arguments.action.rawValue) \\(applied) times at \\(interval)s intervals\\(suffix)\"\n"
        "        }\n"
        "    }\n"
        "}\n"
        "struct Fx: Tool {\n"
        "    let name = \"effect\"\n"
        "    let description = \"Apply video effect to selected clip\"\n"
        "    func call(arguments: FxArgs) async throws -> String { bridge(\"effects.apply\", [\"name\": arguments.name.rawValue]) }\n"
        "}\n"
        "struct Menu: Tool {\n"
        "    let name = \"menu\"\n"
        "    let description = \"Execute menu command by path. Only if edit tool doesn't have the action.\"\n"
        "    func call(arguments: MenuArgs) async throws -> String { bridge(\"menu.execute\", [\"menuPath\": arguments.path]) }\n"
        "}\n"
        "struct ImportURL: Tool {\n"
        "    let name = \"import_url\"\n"
        "    let description = \"Download a remote media URL, import it into Final Cut Pro, and optionally place it into the timeline\"\n"
        "    func call(arguments: ImportArgs) async throws -> String {\n"
        "        var params: [String: Any] = [\"url\": arguments.url, \"mode\": arguments.mode ?? \"import_only\"]\n"
        "        if let title = arguments.title, !title.isEmpty { params[\"title\"] = title }\n"
        "        return bridge(\"urlImport.import\", params)\n"
        "    }\n"
        "}\n"
        "\n"
        "Task {\n"
        "    do {\n"
        "        let s = LanguageModelSession(tools: [Act(), Seek(), Clips(), Repeat(), Fx(), Menu(), ImportURL()],\n"
        "            instructions: \"You control Final Cut Pro via tools. %@ cut/split means blade NOT delete. For repeating actions at intervals use repeat_action. If the request includes a media URL, use import_url. Always prefer edit tool over menu. Summarize what you did.\")\n"
        "        let r = try await s.respond(to: \"%@\")\n"
        "        print(r.content ?? \"Done.\")\n"
        "    } catch LanguageModelSession.GenerationError.exceededContextWindowSize {\n"
        "        print(\"Error: Context too large\")\n"
        "    } catch { print(\"Error: \\(error.localizedDescription)\") }\n"
        "    exit(0)\n"
        "}\n"
        "dispatchMain()\n",
        escapedCtx, escaped];
}

// Shared repeat pattern handler — returns YES if the pattern was detected and handled
- (BOOL)handleRepeatPatternIfNeeded:(NSString *)query
                         completion:(void(^)(NSString *summary, NSString *error))completion {
    NSString *lq = [query lowercaseString];
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:
        @"(?:cut|blade|split|mark|marker)s?.*ever(?:y)?\\s+(\\d+\\.?\\d*)\\s*(?:sec|s\\b)"
        options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:lq options:0 range:NSMakeRange(0, lq.length)];
    if (!match) return NO;

    NSString *intervalStr = [lq substringWithRange:[match rangeAtIndex:1]];
    double interval = [intervalStr doubleValue];
    if (!isfinite(interval) || interval <= 0) {
        completion(nil, @"Interval must be positive and finite");
        return YES;
    }

    NSString *action = @"blade";
    NSString *kind = nil;
    if ([lq containsString:@"chapter"]) {
        action = @"addChapterMarker";
        kind = @"chapter";
    } else if ([lq containsString:@"todo"]) {
        action = @"addTodoMarker";
        kind = @"todo";
    } else if ([lq containsString:@"mark"]) {
        action = @"addMarker";
        kind = @"standard";
    }

    SpliceKit_log(@"[AI] Intercepted repeat pattern: %@ every %.1fs", action, interval);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self updateGemmaStatus:[NSString stringWithFormat:@"Executing %@ every %.0fs...", action, interval]];

        extern NSDictionary *SpliceKit_handleTimelineGetDetailedState(NSDictionary *params);
        __block double duration = 0;
        SpliceKit_executeOnMainThread(^{
            @try {
                NSDictionary *state = SpliceKit_handleTimelineGetDetailedState(@{@"limit": @(200)});
                duration = [state[@"duration"][@"seconds"] doubleValue];
                if (duration <= 0) {
                    for (NSDictionary *item in state[@"items"]) {
                        double end = [item[@"endTime"][@"seconds"] doubleValue];
                        if (end > duration) duration = end;
                    }
                }
            } @catch (NSException *e) {}
        });
        if (!isfinite(duration) || duration <= 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, @"Could not determine timeline duration");
            });
            return;
        }

        NSMutableArray *entries = [NSMutableArray array];
        for (double t = interval; t < duration; t += interval) {
            NSNumber *time = @(t);
            [entries addObject:kind ? (id)@{@"time": time, @"kind": kind} : time];
        }
        NSString *method = kind ? @"timeline.addMarkers" : @"timeline.bladeAtTimes";
        NSString *key = kind ? @"markers" : @"times";
        NSDictionary *response = SpliceKit_handleRequest(@{@"method": method, @"params": @{key: entries}});
        NSDictionary *result = response[@"result"];
        if (!result) {
            NSString *error = response[@"error"][@"message"] ?: @"No batch result";
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, error);
            });
            return;
        }

        NSInteger applied = [result[@"applied"] integerValue];
        NSInteger failed = [result[@"count"] integerValue] - applied;
        NSString *suffix = failed > 0 ? [NSString stringWithFormat:@" (%ld failed)", (long)failed] : @"";
        NSString *summary = [NSString stringWithFormat:@"Applied %@ %ld times at %.0fs intervals (%.1fs timeline)%@",
                             action, (long)applied, interval, duration, suffix];
        SpliceKit_log(@"[AI] Repeat done: %@", summary);
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(summary, nil);
        });
    });
    return YES;
}

- (void)executeNaturalLanguageAppleAgentic:(NSString *)query
                                completion:(void(^)(NSString *summary, NSString *error))completion {

    // Check for repeat pattern first (model can't reliably loop)
    if ([self handleRepeatPatternIfNeeded:query completion:completion]) return;

    NSDate *totalStart = [NSDate date];
    SpliceKit_log(@"[AppleAI+] ═══ Starting query: \"%@\" ═══", query);

    // Get timeline context
    NSDate *phaseStart = [NSDate date];
    NSDictionary *timelineCtx = [self getTimelineContext];
    SpliceKit_log(@"[AppleAI+] Timeline context: %.1fs | clips=%@ duration=%@s",
                  -[phaseStart timeIntervalSinceNow],
                  timelineCtx[@"clipCount"] ?: @"?",
                  timelineCtx[@"durationSeconds"] ?: @"?");

    // Build script
    phaseStart = [NSDate date];
    NSString *swiftScript = [self buildAgenticSwiftScript:query timelineContext:timelineCtx];
    SpliceKit_log(@"[AppleAI+] Script built: %.3fs (%lu bytes)", -[phaseStart timeIntervalSinceNow], (unsigned long)swiftScript.length);

    // Write to temp file
    NSString *scriptPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_ai_agentic.swift"];
    NSError *writeError = nil;
    [swiftScript writeToFile:scriptPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
    if (writeError) {
        SpliceKit_log(@"[AppleAI+] Failed to write script: %@", writeError.localizedDescription);
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, [NSString stringWithFormat:@"Failed to write script: %@", writeError.localizedDescription]);
        });
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self updateGemmaStatus:@"Launching Apple Intelligence+..."];
        NSDate *swiftStart = [NSDate date];
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/swift"];
        task.arguments = @[scriptPath];

        NSPipe *outputPipe = [NSPipe pipe];
        NSPipe *errorPipe = [NSPipe pipe];
        task.standardOutput = outputPipe;
        task.standardError = errorPipe;

        NSError *launchError = nil;
        [task launchAndReturnError:&launchError];
        if (launchError) {
            SpliceKit_log(@"[AppleAI+] Failed to launch: %@", launchError.localizedDescription);
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, [NSString stringWithFormat:@"Failed to launch: %@", launchError.localizedDescription]);
            });
            return;
        }

        SpliceKit_log(@"[AppleAI+] Swift process launched (pid=%d)", task.processIdentifier);
        [self updateGemmaStatus:@"Apple Intelligence+ thinking..."];
        [task waitUntilExit];
        NSTimeInterval swiftElapsed = -[swiftStart timeIntervalSinceNow];

        NSData *outputData = [outputPipe.fileHandleForReading readDataToEndOfFile];
        NSData *errorData = [errorPipe.fileHandleForReading readDataToEndOfFile];
        NSString *output = [[NSString alloc] initWithData:outputData encoding:NSUTF8StringEncoding];
        NSString *errorOutput = [[NSString alloc] initWithData:errorData encoding:NSUTF8StringEncoding];

        NSTimeInterval totalElapsed = -[totalStart timeIntervalSinceNow];
        SpliceKit_log(@"[AppleAI+] Swift exited: status=%d, elapsed=%.1fs, output=%lu bytes, stderr=%lu bytes",
                      task.terminationStatus, swiftElapsed,
                      (unsigned long)outputData.length, (unsigned long)errorData.length);

        if (task.terminationStatus != 0) {
            SpliceKit_log(@"[AppleAI+] Script failed: %@", errorOutput);
            SpliceKit_log(@"[AppleAI+] ═══ Done: %.1fs total | FAILED ═══", totalElapsed);
            dispatch_async(dispatch_get_main_queue(), ^{
                NSString *errMsg = errorOutput.length > 200 ? [errorOutput substringToIndex:200] : errorOutput;
                completion(nil, [NSString stringWithFormat:@"Apple Intelligence+ failed: %@", errMsg]);
            });
            return;
        }

        NSString *result = [output stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // Treat "null" output as success with no text (model completed tools but didn't summarize)
        if (result.length == 0 || [result isEqualToString:@"null"] || [result isEqualToString:@"(null)"]) {
            result = @"Done.";
        }
        // Strip "Error: " prefix if present
        if ([result hasPrefix:@"Error: "]) {
            SpliceKit_log(@"[AppleAI+] ═══ Done: %.1fs total | ERROR: %@ ═══", totalElapsed, result);
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, result);
            });
            return;
        }

        SpliceKit_log(@"[AppleAI+] ═══ Done: %.1fs total (swift=%.1fs) | OK: %@ ═══",
                      totalElapsed, swiftElapsed,
                      result.length > 200 ? [result substringToIndex:200] : result);

        dispatch_async(dispatch_get_main_queue(), ^{
            completion(result.length > 0 ? result : @"Done.", nil);
        });
    });
}

@end
