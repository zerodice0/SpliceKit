//
//  SpliceKitVisionProMetadata.m
//  Manages AIME metadata, camera calibration, and camera selection for Vision Pro preview.
//

#import "SpliceKitVisionProInternal.h"

@implementation SpliceKitVisionPro (Metadata)

#pragma mark - AIME / metadata
- (BOOL)loadAimeFileURL:(NSURL *)aimeURL error:(NSError **)error {
    id ivt = self.ivtSession;
    if (!ivt) { [self fillStartError:error]; return NO; }
    id nsError = nil;
    BOOL ok = ((MsgSend_bool_id_idp)objc_msgSend)(ivt,
                                                  @selector(loadStaticMetadataWithAimeUrl:error:),
                                                  aimeURL, &nsError) != 0;
    if (ok) {
        self.lastErrorMessage = nil;
    } else {
        self.lastErrorMessage = [nsError isKindOfClass:[NSError class]]
            ? [(NSError *)nsError localizedDescription]
            : @"loadAime failed";
        if (error) *error = nsError;
    }
    return ok;
}

- (BOOL)exportAimeFileURL:(NSURL *)aimeURL error:(NSError **)error {
    id ivt = self.ivtSession;
    if (!ivt) { [self fillStartError:error]; return NO; }
    id nsError = nil;
    BOOL ok = ((MsgSend_bool_id_idp)objc_msgSend)(ivt,
                                                  @selector(exportStaticMetadataWithAimeUrl:error:),
                                                  aimeURL, &nsError) != 0;
    if (!ok && error) *error = nsError;
    return ok;
}

- (BOOL)sendAimeFileURL:(NSURL *)aimeURL error:(NSError **)error {
    id session = self.session;
    if (!session) { [self fillStartError:error]; return NO; }
    ((MsgSend_void_id)objc_msgSend)(session, @selector(sendAimeWithUrl:), aimeURL);
    return YES;
}

- (BOOL)sendMaskFileURL:(NSURL *)maskURL error:(NSError **)error {
    id session = self.session;
    if (!session) { [self fillStartError:error]; return NO; }
    ((MsgSend_void_id)objc_msgSend)(session, @selector(sendMaskWithUrl:), maskURL);
    return YES;
}

- (void)setMaxNumberOfClients:(NSInteger)maxClients {
    id session = self.session;
    if (!session) return;
    ((MsgSend_void_long)objc_msgSend)(session, @selector(setMaxNumberOfClients:), maxClients);
}

- (BOOL)sendLoadedAimeWithError:(NSError **)error {
    if (!self.session || !self.ivtSession) { [self fillStartError:error]; return NO; }
    // The Swift API accepts a staticMetadata object via sendAime(staticMetadata:).
    // The @objc bridge only exposes sendAimeWithUrl:, so round-trip through the
    // session's exported aime in a temp file.
    NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"splicekit-vp-%u.aime", arc4random_uniform(UINT32_MAX)]];
    NSURL *tmpURL = [NSURL fileURLWithPath:temp];
    NSError *exportError = nil;
    if (![self exportAimeFileURL:tmpURL error:&exportError]) {
        if (error) *error = exportError;
        return NO;
    }
    BOOL sent = [self sendAimeFileURL:tmpURL error:error];
    [[NSFileManager defaultManager] removeItemAtURL:tmpURL error:NULL];
    return sent;
}

- (BOOL)setCameraCalibrationUSDZForCameraId:(NSString *)cameraId fileURL:(NSURL *)fileURL error:(NSError **)error {
    id ivt = self.ivtSession;
    if (!ivt) { [self fillStartError:error]; return NO; }
    id nsError = nil;
    typedef char (*Fn)(id, SEL, id, id, id *);
    BOOL ok = ((Fn)objc_msgSend)(ivt,
                                 @selector(setCameraCalibrationWithCameraId:usdzFile:error:),
                                 cameraId, fileURL, &nsError) != 0;
    if (!ok && error) *error = nsError;
    return ok;
}

- (BOOL)setCameraCalibrationILPDForCameraId:(NSString *)cameraId fileURL:(NSURL *)fileURL error:(NSError **)error {
    id ivt = self.ivtSession;
    if (!ivt) { [self fillStartError:error]; return NO; }
    id nsError = nil;
    typedef char (*Fn)(id, SEL, id, id, id *);
    BOOL ok = ((Fn)objc_msgSend)(ivt,
                                 @selector(setCameraCalibrationWithCameraId:ilpdUrl:error:),
                                 cameraId, fileURL, &nsError) != 0;
    if (!ok && error) *error = nsError;
    return ok;
}

- (BOOL)setCameraCalibrationJSONForCameraId:(NSString *)cameraId json:(NSString *)json error:(NSError **)error {
    id ivt = self.ivtSession;
    if (!ivt) { [self fillStartError:error]; return NO; }
    id nsError = nil;
    typedef char (*Fn)(id, SEL, id, id, id *);
    BOOL ok = ((Fn)objc_msgSend)(ivt,
                                 @selector(setCameraCalibrationWithCameraId:descriptionJson:error:),
                                 cameraId, json, &nsError) != 0;
    if (!ok && error) *error = nsError;
    return ok;
}

- (BOOL)removeCameraWithId:(NSString *)cameraId {
    id ivt = self.ivtSession;
    if (!ivt) return NO;
    ((MsgSend_void_id)objc_msgSend)(ivt, @selector(removeCameraWithCameraId:), cameraId);
    return YES;
}

- (NSString * _Nullable)currentCameraId {
    id session = self.session;
    if (!session) return nil;
    id result = ((MsgSend_id_void)objc_msgSend)(session, @selector(currentCameraId));
    return [result isKindOfClass:[NSString class]] ? result : nil;
}

- (void)setCurrentCameraId:(NSString * _Nullable)cameraId {
    id session = self.session;
    if (!session) return;
    ((MsgSend_void_id)objc_msgSend)(session, @selector(setCurrentCameraId:), cameraId ?: @"");
}

@end
