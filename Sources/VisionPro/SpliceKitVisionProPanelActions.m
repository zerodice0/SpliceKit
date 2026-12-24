//
//  SpliceKitVisionProPanelActions.m
//  Handles client connection and metadata actions and refreshes the panel from the session.
//

#import "SpliceKitVisionProInternal.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static UTType *AimeUTType(void) {
    if (@available(macOS 11.0, *)) {
        return [UTType typeWithFilenameExtension:@"aime"] ?: UTTypeData;
    }
    return nil;
}

@implementation SpliceKitVisionProPanel (SessionActions)

#pragma mark - Actions
- (void)startStopClicked:(id)sender {
    @try {
        SpliceKitVisionPro *vp = [SpliceKitVisionPro shared];
        if (vp.isRunning) {
            [vp stop];
            [self setMessage:@"Stopped."];
        } else {
            NSError *err = nil;
            BOOL ok = [vp startWithDisplayName:self.displayNameField.stringValue error:&err];
            if (ok) [self setMessage:@"Discovery started — Vision Pro devices will appear shortly."];
            else    [self setMessage:[NSString stringWithFormat:@"Failed to start: %@", err.localizedDescription]];
        }
        [self refreshFromModel];
    } @catch (NSException *exception) {
        [self setMessage:exception.reason ?: @"Vision Pro preview failed"];
    }
}

- (void)connectSelectedClicked:(id)sender {
    NSInteger row = self.availableTable.selectedRow;
    if (row < 0 || row >= (NSInteger)self.availableClients.count) {
        [self setMessage:@"Select a discovered device first."];
        return;
    }
    NSString *host = self.availableClients[row];
    NSError *err = nil;
    if (![[SpliceKitVisionPro shared] addClientWithHostName:host error:&err]) {
        [self setMessage:[NSString stringWithFormat:@"Connect failed: %@", err.localizedDescription]];
    } else {
        [self setMessage:[NSString stringWithFormat:@"Connecting to %@…", host]];
    }
}

- (void)disconnectSelectedClicked:(id)sender {
    NSInteger row = self.activeTable.selectedRow;
    if (row < 0 || row >= (NSInteger)self.activeClients.count) {
        [self setMessage:@"Select a connected device first."];
        return;
    }
    NSString *host = self.activeClients[row];
    [[SpliceKitVisionPro shared] removeClientWithHostName:host];
    [self setMessage:[NSString stringWithFormat:@"Disconnected %@.", host]];
}

- (void)manualAddClicked:(id)sender {
    NSString *entry = [self.manualField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (entry.length == 0) {
        [self setMessage:@"Enter a host name (foo.local) or IP address."];
        return;
    }
    SpliceKitVisionPro *vp = [SpliceKitVisionPro shared];
    if (!vp.isRunning) {
        NSError *err = nil;
        if (![vp startWithDisplayName:self.displayNameField.stringValue error:&err]) {
            [self setMessage:[NSString stringWithFormat:@"Failed to start: %@", err.localizedDescription]];
            return;
        }
    }
    NSError *err = nil;
    BOOL isIP = [self looksLikeIPAddress:entry];
    BOOL ok = isIP ? [vp addClientWithIpAddress:entry error:&err]
                   : [vp addClientWithHostName:entry error:&err];
    if (ok) {
        [self setMessage:[NSString stringWithFormat:@"Added %@.", entry]];
        self.manualField.stringValue = @"";
    } else {
        [self setMessage:[NSString stringWithFormat:@"Add failed: %@", err.localizedDescription]];
    }
}

- (BOOL)looksLikeIPAddress:(NSString *)s {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
                               @"^(\\d{1,3}\\.){3}\\d{1,3}$|^[0-9a-fA-F:]+$"
                                                                        options:0 error:nil];
    return [re numberOfMatchesInString:s options:0 range:NSMakeRange(0, s.length)] > 0;
}

- (void)loadAimeClicked:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    if (@available(macOS 11.0, *)) {
        panel.allowedContentTypes = @[ AimeUTType() ];
    }
    panel.allowsMultipleSelection = NO;
    panel.title = @"Load Apple Immersive Metadata Envelope";
    [panel beginSheetModalForWindow:self.panel completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK || panel.URL == nil) return;
        SpliceKitVisionPro *vp = [SpliceKitVisionPro shared];
        if (!vp.isRunning) {
            NSError *startErr = nil;
            if (![vp startWithDisplayName:self.displayNameField.stringValue error:&startErr]) {
                [self setMessage:[NSString stringWithFormat:@"Failed to start: %@", startErr.localizedDescription]];
                return;
            }
        }
        NSError *err = nil;
        BOOL ok = [vp loadAimeFileURL:panel.URL error:&err];
        if (ok) {
            self.loadedAimePath = panel.URL.path;
            self.aimeLabel.stringValue = self.loadedAimePath;
            [self setMessage:@"AIME loaded."];
        } else {
            [self setMessage:[NSString stringWithFormat:@"Load failed: %@", err.localizedDescription]];
        }
    }];
}

- (void)sendAimeClicked:(id)sender {
    SpliceKitVisionPro *vp = [SpliceKitVisionPro shared];
    NSError *err = nil;
    BOOL ok = self.loadedAimePath
        ? [vp sendAimeFileURL:[NSURL fileURLWithPath:self.loadedAimePath] error:&err]
        : [vp sendLoadedAimeWithError:&err];
    [self setMessage:ok ? @"Sent AIME to active clients." :
        [NSString stringWithFormat:@"Send failed: %@", err.localizedDescription]];
}

- (void)exportAimeClicked:(id)sender {
    NSSavePanel *panel = [NSSavePanel savePanel];
    if (@available(macOS 11.0, *)) {
        panel.allowedContentTypes = @[ AimeUTType() ];
    }
    panel.nameFieldStringValue = @"export.aime";
    panel.title = @"Export Apple Immersive Metadata Envelope";
    [panel beginSheetModalForWindow:self.panel completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK || panel.URL == nil) return;
        NSError *err = nil;
        BOOL ok = [[SpliceKitVisionPro shared] exportAimeFileURL:panel.URL error:&err];
        [self setMessage:ok ? [NSString stringWithFormat:@"Exported to %@", panel.URL.path] :
            [NSString stringWithFormat:@"Export failed: %@", err.localizedDescription]];
    }];
}

- (void)cameraFieldCommitted:(id)sender {
    NSString *val = self.cameraField.stringValue;
    [[SpliceKitVisionPro shared] setCurrentCameraId:val.length ? val : nil];
    [self setMessage:val.length ? [NSString stringWithFormat:@"Current camera → %@", val]
                                : @"Current camera cleared."];
}

- (void)refreshFromModel {
    if (!self.panel) return;

    SpliceKitVisionPro *vp = [SpliceKitVisionPro shared];
    NSDictionary *state = [vp stateSnapshot];

    BOOL ivtAvailable = [state[@"ivtAvailable"] boolValue];
    BOOL running = [state[@"isRunning"] boolValue];
    BOOL streaming = [state[@"isStreaming"] boolValue];

    NSString *statusText;
    NSColor *statusColor;
    if (!ivtAvailable) {
        statusText = @"⚠️ ImmersiveVideoToolbox not installed — install Apple Immersive Video Utility.";
        statusColor = [NSColor systemOrangeColor];
    } else if (state[@"lastError"]) {
        statusText = state[@"lastError"];
        statusColor = [NSColor systemOrangeColor];
    } else if (!running) {
        statusText = @"Ready. Press Start Discovery to look for Vision Pro devices.";
        statusColor = [NSColor secondaryLabelColor];
    } else if (streaming) {
        NSUInteger n = [state[@"activeClients"] count];
        statusText = [NSString stringWithFormat:@"● Streaming to %lu headset%@", (unsigned long)n, n == 1 ? @"" : @"s"];
        statusColor = [NSColor systemGreenColor];
    } else {
        NSUInteger n = [state[@"availableClients"] count];
        statusText = [NSString stringWithFormat:@"Discovering… %lu device%@ found", (unsigned long)n, n == 1 ? @"" : @"s"];
        statusColor = [NSColor labelColor];
    }
    self.statusLabel.stringValue = statusText;
    self.statusLabel.textColor = statusColor;

    self.startStopButton.title = running ? @"Stop Discovery" : @"Start Discovery";
    [self.startStopButton setEnabled:ivtAvailable];

    self.availableClients = state[@"availableClients"] ?: @[];
    self.activeClients = state[@"activeClients"] ?: @[];
    [self.availableTable reloadData];
    [self.activeTable reloadData];

    NSString *camId = state[@"currentCameraId"];
    if ([camId isKindOfClass:[NSString class]] && ![self.cameraField.stringValue isEqualToString:camId]) {
        if (!self.cameraField.currentEditor) self.cameraField.stringValue = camId;
    }
    if (self.loadedAimePath.length) self.aimeLabel.stringValue = self.loadedAimePath;

    NSString *lastError = state[@"lastError"];
    if ([lastError isKindOfClass:[NSString class]] && lastError.length) {
        self.messageLabel.stringValue = lastError;
        self.messageLabel.textColor = [NSColor systemRedColor];
    }
}

- (void)setMessage:(NSString *)msg {
    self.messageLabel.textColor = [NSColor secondaryLabelColor];
    self.messageLabel.stringValue = msg ?: @"";
}

@end
