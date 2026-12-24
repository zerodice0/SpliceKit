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

typedef id _Nullable (*MsgSend_init_id_long)(id __attribute__((ns_consumed)), SEL, id, NSInteger)
    __attribute__((ns_returns_retained));
typedef void    (*MsgSend_void)(id, SEL);
typedef void    (*MsgSend_void_id)(id, SEL, id);
typedef id _Nullable (*MsgSend_id_void)(id, SEL);
typedef id _Nullable (*MsgSend_init_buf_buf)(id __attribute__((ns_consumed)), SEL, CVPixelBufferRef, CVPixelBufferRef)
    __attribute__((ns_returns_retained));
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
@property (atomic, strong, nullable) id session;            // IVTMppRemotePreviewSession
@property (atomic, strong, nullable) id ivtSession;         // IVTSession
@property (atomic, copy, nullable) NSString *displayName;
@property (nonatomic, strong, nullable) dispatch_source_t pollSource; // Main thread only
@property (atomic) BOOL lastIsStreaming;
@property (atomic, copy) NSArray<NSString *> *lastAvailable;
@property (atomic, copy) NSArray<NSString *> *lastActive;
@property (atomic, copy, nullable) NSString *lastErrorMessage;
@property (atomic, copy, nullable) NSString *resolvedIvtPath;

- (BOOL)startSessionWithDisplayName:(nullable NSString *)displayName error:(NSError * _Nullable * _Nullable)error;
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
