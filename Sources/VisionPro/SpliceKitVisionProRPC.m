//
//  SpliceKitVisionProRPC.m
//  Dispatches RPC requests for Vision Pro preview.
//

#import "SpliceKitVisionPro.h"

#pragma mark - RPC dispatch
static NSDictionary *vpErrorDict(NSError *err, NSString *fallback) {
    return @{ @"error": err.localizedDescription ?: fallback ?: @"unknown error" };
}

NSDictionary *SpliceKit_handleVisionPro(NSString *method, NSDictionary *params) {
    SpliceKitVisionPro *vp = [SpliceKitVisionPro shared];

    if ([method isEqualToString:@"visionpro.status"]) {
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.start"]) {
        NSString *name = params[@"displayName"];
        NSError *err = nil;
        BOOL ok = [vp startWithDisplayName:name error:&err];
        if (!ok) return vpErrorDict(err, @"start failed");
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.stop"]) {
        [vp stop];
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.listClients"]) {
        return @{
            @"available": [vp availableClientNames],
            @"active":    [vp activeClientNames],
        };
    }
    if ([method isEqualToString:@"visionpro.addClient"]) {
        NSString *host = params[@"host"];
        NSString *ip = params[@"ip"];
        NSError *err = nil;
        BOOL ok = NO;
        if (ip.length) ok = [vp addClientWithIpAddress:ip error:&err];
        else if (host.length) ok = [vp addClientWithHostName:host error:&err];
        else return @{ @"error": @"visionpro.addClient requires {host} or {ip}" };
        if (!ok) return vpErrorDict(err, @"addClient failed");
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.removeClient"]) {
        NSString *host = params[@"host"];
        NSString *ip = params[@"ip"];
        if (ip.length) [vp removeClientWithIpAddress:ip];
        else if (host.length) [vp removeClientWithHostName:host];
        else return @{ @"error": @"visionpro.removeClient requires {host} or {ip}" };
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.loadAime"]) {
        NSString *path = params[@"path"];
        if (!path.length) return @{ @"error": @"visionpro.loadAime requires {path}" };
        NSError *err = nil;
        BOOL ok = [vp loadAimeFileURL:[NSURL fileURLWithPath:path] error:&err];
        if (!ok) return vpErrorDict(err, @"loadAime failed");
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.sendAime"]) {
        NSString *path = params[@"path"];
        NSError *err = nil;
        BOOL ok;
        if (path.length) ok = [vp sendAimeFileURL:[NSURL fileURLWithPath:path] error:&err];
        else             ok = [vp sendLoadedAimeWithError:&err];
        if (!ok) return vpErrorDict(err, @"sendAime failed");
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.exportAime"]) {
        NSString *path = params[@"path"];
        if (!path.length) return @{ @"error": @"visionpro.exportAime requires {path}" };
        NSError *err = nil;
        BOOL ok = [vp exportAimeFileURL:[NSURL fileURLWithPath:path] error:&err];
        if (!ok) return vpErrorDict(err, @"exportAime failed");
        return @{ @"path": path };
    }
    if ([method isEqualToString:@"visionpro.setCurrentCamera"]) {
        NSString *cameraId = params[@"cameraId"];
        [vp setCurrentCameraId:cameraId];
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.setCameraCalibration"]) {
        NSString *cameraId = params[@"cameraId"];
        NSString *usdz = params[@"usdzPath"];
        NSString *ilpd = params[@"ilpdPath"];
        NSString *json = params[@"json"];
        if (!cameraId.length) return @{ @"error": @"visionpro.setCameraCalibration requires {cameraId}" };
        NSError *err = nil;
        BOOL ok = NO;
        if (usdz.length) ok = [vp setCameraCalibrationUSDZForCameraId:cameraId fileURL:[NSURL fileURLWithPath:usdz] error:&err];
        else if (ilpd.length) ok = [vp setCameraCalibrationILPDForCameraId:cameraId fileURL:[NSURL fileURLWithPath:ilpd] error:&err];
        else if (json.length) ok = [vp setCameraCalibrationJSONForCameraId:cameraId json:json error:&err];
        else return @{ @"error": @"provide one of {usdzPath, ilpdPath, json}" };
        if (!ok) return vpErrorDict(err, @"setCameraCalibration failed");
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.removeCamera"]) {
        NSString *cameraId = params[@"cameraId"];
        if (!cameraId.length) return @{ @"error": @"visionpro.removeCamera requires {cameraId}" };
        [vp removeCameraWithId:cameraId];
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.sendMask"]) {
        NSString *path = params[@"path"];
        if (!path.length) return @{ @"error": @"visionpro.sendMask requires {path}" };
        NSError *err = nil;
        BOOL ok = [vp sendMaskFileURL:[NSURL fileURLWithPath:path] error:&err];
        if (!ok) return vpErrorDict(err, @"sendMask failed");
        return [vp stateSnapshot];
    }
    if ([method isEqualToString:@"visionpro.setMaxClients"]) {
        NSNumber *n = params[@"max"];
        if (![n isKindOfClass:[NSNumber class]]) return @{ @"error": @"visionpro.setMaxClients requires {max: int}" };
        [vp setMaxNumberOfClients:n.integerValue];
        return [vp stateSnapshot];
    }
    return @{ @"error": [NSString stringWithFormat:@"unknown visionpro method: %@", method] };
}
