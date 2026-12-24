//
//  SpliceKitVisionProInternal.h
//  Declares the internal Vision Pro session and panel interfaces.
//

#ifndef SpliceKitVisionProInternal_h
#define SpliceKitVisionProInternal_h

#import "SpliceKitVisionPro.h"
#import "SpliceKitVisionProPanel.h"
#import <objc/message.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - objc_msgSend helpers (typed)

// ARC / init-via-cast-pointer note:
//   We intentionally do NOT mark these typedefs with ns_returns_retained. Swift's
//   @objc init returns the same `self` it received from `alloc` (ObjC convention).
//   With ns_returns_retained, ARC skips its assignment-retain and then its
//   assignment-release fires on the SAME pointer the caller now owns, freeing
//   the just-initialized object before we stash it anywhere. The unannotated
//   version does an extra retain/release pair during the assignment — harmless,
//   balances at scope exit, and leaves a valid +1 owned by the caller.
typedef id _Nullable (*MsgSend_id_id)(id, SEL, id);
typedef id _Nullable (*MsgSend_init_id_long)(id, SEL, id, NSInteger);
typedef id _Nullable (*MsgSend_id_id_idp)(id, SEL, id, id _Nullable * _Nullable);
typedef void    (*MsgSend_void)(id, SEL);
typedef void    (*MsgSend_void_id)(id, SEL, id);
typedef id _Nullable (*MsgSend_id_void)(id, SEL);
typedef id _Nullable (*MsgSend_init_buf_buf)(id, SEL, CVPixelBufferRef, CVPixelBufferRef);
typedef void    (*MsgSend_push_frame)(id, SEL, id, CMTime, CMTime);
typedef void    (*MsgSend_void_long)(id, SEL, NSInteger);
typedef char    (*MsgSend_bool_id_idp)(id, SEL, id, id _Nullable * _Nullable);
typedef BOOL    (*MsgSend_BOOL_void)(id, SEL);

#pragma mark - SpliceKitVisionPro
@interface SpliceKitVisionPro () {
    void *_ivtHandle;
    Class _sessionClass;
    Class _ivtSessionClass;
    Class _videoFrameClass;
}
// Use atomic properties for session/ivtSession so a read from the poll timer
// can't tear with a nil-out from another queue. Even with atomic, we still
// load into a local strong ref at the top of pollTick so the session can't be
// released mid-tick while we're calling methods on it.
@property (atomic, strong, nullable) id session;            // IVTMppRemotePreviewSession
@property (atomic, strong, nullable) id ivtSession;         // IVTSession
@property (nonatomic, copy, nullable) NSString *displayName;
@property (nonatomic, strong, nullable) dispatch_source_t pollSource;
@property (nonatomic) BOOL lastIsStreaming;
@property (nonatomic, strong) NSArray<NSString *> *lastAvailable;
@property (nonatomic, strong) NSArray<NSString *> *lastActive;
@property (nonatomic, copy, nullable) NSString *lastErrorMessage;
@property (nonatomic, copy, nullable) NSString *resolvedIvtPath;
@property (nonatomic, strong) dispatch_queue_t pollQueue;

- (void)fillStartError:(NSError * _Nullable * _Nullable)error;
@end

#pragma mark - Panel
@interface SpliceKitVisionProPanel () <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTextField *displayNameField;
@property (nonatomic, strong) NSButton *startStopButton;
@property (nonatomic, strong) NSTableView *availableTable;
@property (nonatomic, strong) NSTableView *activeTable;
@property (nonatomic, strong) NSTextField *manualField;
@property (nonatomic, strong) NSButton *manualAddButton;
@property (nonatomic, strong) NSTextField *aimeLabel;
@property (nonatomic, strong) NSButton *loadAimeButton;
@property (nonatomic, strong) NSButton *sendAimeButton;
@property (nonatomic, strong) NSButton *exportAimeButton;
@property (nonatomic, strong) NSTextField *cameraField;
@property (nonatomic, strong) NSTextField *messageLabel;

@property (nonatomic, strong) NSArray<NSString *> *availableClients;
@property (nonatomic, strong) NSArray<NSString *> *activeClients;
@property (nonatomic, copy) NSString *loadedAimePath;
@end

@interface SpliceKitVisionProPanel (SessionActions)
- (void)startStopClicked:(id)sender;
- (void)connectSelectedClicked:(id)sender;
- (void)disconnectSelectedClicked:(id)sender;
- (void)manualAddClicked:(id)sender;
- (void)loadAimeClicked:(id)sender;
- (void)sendAimeClicked:(id)sender;
- (void)exportAimeClicked:(id)sender;
- (void)cameraFieldCommitted:(id)sender;
- (void)refreshFromModel;
@end

NS_ASSUME_NONNULL_END

#endif
