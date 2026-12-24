//
//  SpliceKitOTIOMenu.m
//  Runs the OpenTimelineIO import and export actions in FCP's File menu.
//

#import "SpliceKitInternal.h"

@implementation SpliceKitMenuController (OTIO)

#pragma mark - OpenTimelineIO Import / Export
- (void)exportOTIO:(id)sender {
    // Step 1: Export FCPXML from FCP to a temp file
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *tmpFcpxml = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_otio_menu_export.fcpxml"];
        NSDictionary *exportResult = SpliceKit_handleFCPXMLExport(@{@"path": tmpFcpxml});
        if (exportResult[@"error"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSAlert *alert = [[NSAlert alloc] init];
                alert.messageText = @"Export Failed";
                alert.informativeText = [NSString stringWithFormat:@"Could not export timeline: %@", exportResult[@"error"]];
                alert.alertStyle = NSAlertStyleWarning;
                [alert addButtonWithTitle:@"OK"];
                [alert runModal];
            });
            return;
        }

        // Step 2: Show save panel on main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            NSSavePanel *panel = [NSSavePanel savePanel];
            panel.title = @"Export Timeline (OpenTimelineIO)";
            panel.nameFieldStringValue = @"Timeline.otio";
            panel.allowedContentTypes = @[
                [UTType typeWithFilenameExtension:@"otio"],
                [UTType typeWithFilenameExtension:@"otioz"],
                [UTType typeWithFilenameExtension:@"otiod"],
                [UTType typeWithFilenameExtension:@"fcpxml"],
                [UTType typeWithFilenameExtension:@"fcpxmld"],
                [UTType typeWithFilenameExtension:@"edl"],
                [UTType typeWithFilenameExtension:@"aaf"],
            ];
            panel.allowsOtherFileTypes = YES;

            if ([panel runModal] != NSModalResponseOK || !panel.URL) {
                [[NSFileManager defaultManager] removeItemAtPath:tmpFcpxml error:nil];
                return;
            }

            NSString *outPath = panel.URL.path;
            NSString *ext = outPath.pathExtension.lowercaseString;

            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSFileManager *fm = [NSFileManager defaultManager];

                if ([ext isEqualToString:@"fcpxml"] || [ext isEqualToString:@"fcpxmld"]) {
                    NSError *fileErr = nil;
                    [fm removeItemAtPath:outPath error:nil];

                    if ([ext isEqualToString:@"fcpxml"]) {
                        [fm copyItemAtPath:tmpFcpxml toPath:outPath error:&fileErr];
                    } else {
                        NSString *infoPath = [outPath stringByAppendingPathComponent:@"Info.fcpxml"];
                        [fm createDirectoryAtPath:outPath withIntermediateDirectories:YES attributes:nil error:&fileErr];
                        if (!fileErr) {
                            [fm copyItemAtPath:tmpFcpxml toPath:infoPath error:&fileErr];
                        }
                    }

                    [fm removeItemAtPath:tmpFcpxml error:nil];

                    if (fileErr) {
                        SpliceKit_log(@"[OTIO] Export error: %@", fileErr.localizedDescription);
                        dispatch_async(dispatch_get_main_queue(), ^{
                            NSAlert *alert = [[NSAlert alloc] init];
                            alert.messageText = @"Export Failed";
                            alert.informativeText = fileErr.localizedDescription ?: @"Could not write the exported file.";
                            alert.alertStyle = NSAlertStyleWarning;
                            [alert addButtonWithTitle:@"OK"];
                            [alert runModal];
                        });
                    } else {
                        SpliceKit_log(@"[OTIO] Exported to %@ (%@)", outPath, ext.uppercaseString);
                    }
                    return;
                }

                // Step 3: Convert FCPXML → target format using Python/OTIO
                NSString *pyScript =
                    @"import sys\n"
                    @"import opentimelineio as otio\n"
                    @"\n"
                    @"def pick_fcpx_adapter():\n"
                    @"    preferred = ('fcpxml', 'fcpx_xml')\n"
                    @"    try:\n"
                    @"        available = set(otio.adapters.available_adapter_names())\n"
                    @"    except Exception:\n"
                    @"        available = set()\n"
                    @"    for name in preferred:\n"
                    @"        if name in available:\n"
                    @"            return name\n"
                    @"    return preferred[0]\n"
                    @"\n"
                    @"src_path, dst_path = sys.argv[1:3]\n"
                    @"with open(src_path, 'r', encoding='utf-8') as fh:\n"
                    @"    result = otio.adapters.read_from_string(fh.read(), pick_fcpx_adapter())\n"
                    @"timeline = result\n"
                    @"if hasattr(result, '__iter__') and not isinstance(result, otio.schema.Timeline):\n"
                    @"    for item in result:\n"
                    @"        if isinstance(item, otio.schema.Timeline):\n"
                    @"            timeline = item\n"
                    @"            break\n"
                    @"otio.adapters.write_to_file(timeline, dst_path)\n"
                    @"print('OK')\n";

                NSTask *task = [[NSTask alloc] init];
                task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
                task.arguments = @[@"python3", @"-c", pyScript, tmpFcpxml, outPath];
                NSPipe *outPipe = [NSPipe pipe];
                NSPipe *errPipe = [NSPipe pipe];
                task.standardOutput = outPipe;
                task.standardError = errPipe;

                NSError *err = nil;
                [task launchAndReturnError:&err];
                if (err) {
                    SpliceKit_log(@"[OTIO] Export launch error: %@", err);
                    [[NSFileManager defaultManager] removeItemAtPath:tmpFcpxml error:nil];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        NSAlert *alert = [[NSAlert alloc] init];
                        alert.messageText = @"Export Failed";
                        alert.informativeText = [NSString stringWithFormat:@"Could not launch Python: %@", err.localizedDescription];
                        [alert addButtonWithTitle:@"OK"];
                        [alert runModal];
                    });
                    return;
                }
                [task waitUntilExit];

                NSString *stdoutStr = [[NSString alloc] initWithData:[outPipe.fileHandleForReading readDataToEndOfFile] encoding:NSUTF8StringEncoding];
                NSString *stderrStr = [[NSString alloc] initWithData:[errPipe.fileHandleForReading readDataToEndOfFile] encoding:NSUTF8StringEncoding];

                [[NSFileManager defaultManager] removeItemAtPath:tmpFcpxml error:nil];

                if (task.terminationStatus != 0 || ![stdoutStr containsString:@"OK"]) {
                    SpliceKit_log(@"[OTIO] Export error: %@", stderrStr);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        NSAlert *alert = [[NSAlert alloc] init];
                        alert.messageText = @"Export Failed";
                        alert.informativeText = stderrStr.length > 0 ? stderrStr : @"Unknown error during OTIO conversion";
                        alert.alertStyle = NSAlertStyleWarning;
                        [alert addButtonWithTitle:@"OK"];
                        [alert runModal];
                    });
                } else {
                    SpliceKit_log(@"[OTIO] Exported to %@ (%@)", outPath, ext.uppercaseString);
                }
            });
        });
    });
}

- (void)importOTIO:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Import Timeline (OpenTimelineIO)";
    panel.allowedContentTypes = @[
        [UTType typeWithFilenameExtension:@"otio"],
        [UTType typeWithFilenameExtension:@"otioz"],
        [UTType typeWithFilenameExtension:@"otiod"],
        [UTType typeWithFilenameExtension:@"edl"],
        [UTType typeWithFilenameExtension:@"aaf"],
        [UTType typeWithFilenameExtension:@"fcpxml"],
        [UTType typeWithFilenameExtension:@"fcpxmld"],
    ];
    panel.allowsOtherFileTypes = YES;
    panel.allowsMultipleSelection = NO;

    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;

    NSString *inPath = panel.URL.path;
    NSString *ext = inPath.pathExtension.lowercaseString;

    // .fcpxml/.fcpxmld files → import directly into the active library.
    if ([ext isEqualToString:@"fcpxml"] || [ext isEqualToString:@"fcpxmld"]) {
        NSString *openPath = inPath;
        if ([ext isEqualToString:@"fcpxmld"]) {
            openPath = [inPath stringByAppendingPathComponent:@"Info.fcpxml"];
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *readErr = nil;
            NSString *fcpxmlStr = [NSString stringWithContentsOfFile:openPath
                                                             encoding:NSUTF8StringEncoding
                                                                error:&readErr];
            if (!fcpxmlStr) {
                SpliceKit_log(@"[OTIO] Import read error: %@", readErr.localizedDescription);
                return;
            }
            NSDictionary *importResult = SpliceKit_handleFCPXMLImport(@{
                @"xml": fcpxmlStr,
                @"internal": @YES
            });
            if (importResult[@"error"]) {
                SpliceKit_log(@"[OTIO] Import error: %@", importResult[@"error"]);
            } else {
                SpliceKit_log(@"[OTIO] Imported %@ from %@", ext.uppercaseString, inPath);
            }
        });
        return;
    }

    // .otio files → native ObjC conversion to FCPXML, then direct import.
    if ([ext isEqualToString:@"otio"]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *fcpxmlStr = SpliceKit_otioToFCPXML(inPath);
            if (!fcpxmlStr) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSAlert *alert = [[NSAlert alloc] init];
                    alert.messageText = @"Import Failed";
                    alert.informativeText = @"Could not convert .otio to FCPXML. Check the log for details.";
                    alert.alertStyle = NSAlertStyleWarning;
                    [alert addButtonWithTitle:@"OK"];
                    [alert runModal];
                });
                return;
            }

            SpliceKit_log(@"[OTIO] Converted %@ → FCPXML (%lu bytes)",
                          inPath.lastPathComponent, (unsigned long)fcpxmlStr.length);
            NSDictionary *importResult = SpliceKit_handleFCPXMLImport(@{
                @"xml": fcpxmlStr,
                @"internal": @YES
            });
            if (importResult[@"error"]) {
                SpliceKit_log(@"[OTIO] Import error: %@", importResult[@"error"]);
            } else {
                SpliceKit_log(@"[OTIO] Imported .otio from %@", inPath);
            }
        });
        return;
    }

    // Other OTIO formats (.otioz/.otiod/.edl/.aaf) → Python/OTIO conversion to FCPXML, then import
    if ([ext isEqualToString:@"otioz"] ||
        [ext isEqualToString:@"otiod"] ||
        [ext isEqualToString:@"edl"] ||
        [ext isEqualToString:@"aaf"]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_otio_import.fcpxml"];
            NSString *pyScript =
                @"import sys\n"
                @"import opentimelineio as otio\n"
                @"\n"
                @"def pick_fcpx_adapter():\n"
                @"    preferred = ('fcpxml', 'fcpx_xml')\n"
                @"    try:\n"
                @"        available = set(otio.adapters.available_adapter_names())\n"
                @"    except Exception:\n"
                @"        available = set()\n"
                @"    for name in preferred:\n"
                @"        if name in available:\n"
                @"            return name\n"
                @"    return preferred[0]\n"
                @"\n"
                @"src_path, dst_path = sys.argv[1:3]\n"
                @"result = otio.adapters.read_from_file(src_path)\n"
                @"timeline = result\n"
                @"if hasattr(result, '__iter__') and not isinstance(result, otio.schema.Timeline):\n"
                @"    for item in result:\n"
                @"        if isinstance(item, otio.schema.Timeline):\n"
                @"            timeline = item\n"
                @"            break\n"
                @"xml = otio.adapters.write_to_string(timeline, pick_fcpx_adapter())\n"
                @"with open(dst_path, 'w', encoding='utf-8') as fh:\n"
                @"    fh.write(xml)\n"
                @"print('OK')\n";

            NSTask *task = [[NSTask alloc] init];
            task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
            task.arguments = @[@"python3", @"-c", pyScript, inPath, tmpPath];
            NSPipe *outPipe = [NSPipe pipe];
            NSPipe *errPipe = [NSPipe pipe];
            task.standardOutput = outPipe;
            task.standardError = errPipe;

            NSError *launchErr = nil;
            [task launchAndReturnError:&launchErr];
            if (launchErr) {
                SpliceKit_log(@"[OTIO] Import launch error: %@", launchErr.localizedDescription);
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSAlert *alert = [[NSAlert alloc] init];
                    alert.messageText = @"Import Failed";
                    alert.informativeText = launchErr.localizedDescription ?: @"Could not launch Python for OTIO import.";
                    alert.alertStyle = NSAlertStyleWarning;
                    [alert addButtonWithTitle:@"OK"];
                    [alert runModal];
                });
                return;
            }

            [task waitUntilExit];
            NSString *stdoutStr = [[NSString alloc] initWithData:[outPipe.fileHandleForReading readDataToEndOfFile] encoding:NSUTF8StringEncoding];
            NSString *stderrStr = [[NSString alloc] initWithData:[errPipe.fileHandleForReading readDataToEndOfFile] encoding:NSUTF8StringEncoding];

            if (task.terminationStatus != 0 || ![stdoutStr containsString:@"OK"]) {
                [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
                SpliceKit_log(@"[OTIO] Import conversion error: %@", stderrStr);
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSAlert *alert = [[NSAlert alloc] init];
                    alert.messageText = @"Import Failed";
                    alert.informativeText = stderrStr.length > 0 ? stderrStr : @"Unknown error during OTIO conversion";
                    alert.alertStyle = NSAlertStyleWarning;
                    [alert addButtonWithTitle:@"OK"];
                    [alert runModal];
                });
                return;
            }

            NSURL *fcpxmlURL = [NSURL fileURLWithPath:tmpPath];
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSWorkspace sharedWorkspace] openURLs:@[fcpxmlURL]
                               withApplicationAtURL:[[NSBundle mainBundle] bundleURL]
                                      configuration:[NSWorkspaceOpenConfiguration configuration]
                                  completionHandler:^(NSRunningApplication *app, NSError *openErr) {
                    if (openErr) {
                        SpliceKit_log(@"[OTIO] Import error: %@", openErr.localizedDescription);
                    } else {
                        SpliceKit_log(@"[OTIO] Imported %@ from %@", ext.uppercaseString, inPath);
                    }
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC),
                        dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
                        [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
                    });
                }];
            });
        });
        return;
    }

    // Unsupported format
    SpliceKit_log(@"[OTIO] Unsupported format: .%@", ext);
}

@end
