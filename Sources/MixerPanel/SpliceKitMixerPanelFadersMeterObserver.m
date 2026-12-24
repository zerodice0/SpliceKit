//
//  SpliceKitMixerPanelFadersMeterObserver.m
//  Receives live meter updates from Final Cut Pro and stores levels by role.
//

#import "SpliceKitMixerPanelInternal.h"

#pragma mark - Meter Observer

// Stores live audio levels per role UID, updated by FCP's metering timer
// Non-static so it can be accessed from the mixer RPC handlers via extern
NSMutableDictionary *sMeterLevels = nil; // roleUID -> @(peakLinear)

static const char kMeterRoleUIDKey = 0; // associated object key

@interface SpliceKitMeterObserver : NSObject
@property (nonatomic, strong) NSString *roleUID;
@end

@implementation SpliceKitMeterObserver

// Called by FCP's FFContext _updateMeters: timer for each registered role.
// Signature: contextMeterUpdate:(uint)channels peakValues:(float*)peaks loudnessValues:(struct*)loudness
// We use NSMethodSignature override to ensure the runtime finds this method.
- (void)contextMeterUpdate:(NSUInteger)channels peakValues:(void *)peaks loudnessValues:(void *)loudness {
    if (!peaks) return;
    if (channels == 0) return;
    float *peakArray = (float *)peaks;
    float maxPeak = 0;
    for (NSUInteger i = 0; i < channels && i < 32; i++) {
        if (peakArray[i] > maxPeak) maxPeak = peakArray[i];
    }
    if (!sMeterLevels) sMeterLevels = [NSMutableDictionary dictionary];
    if (self.roleUID) {
        sMeterLevels[self.roleUID] = @(maxPeak);
    }
}

// Handle any unrecognized selectors gracefully to prevent crashes
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = [super methodSignatureForSelector:sel];
    if (!sig) {
        // Return a void signature for any unknown selector
        sig = [NSMethodSignature signatureWithObjCTypes:"v@:"];
    }
    return sig;
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    // Log the selector FCP is trying to call
    SpliceKit_log(@"[Mixer] MeterObserver forwarded: %@", NSStringFromSelector(invocation.selector));
}

@end
