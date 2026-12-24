//
//  SpliceKitLaunchSupport.m
//  Recovers from signals during hook installation and exposes Sound Isolation after launch.
//

#import "SpliceKitInternal.h"

// ---------------------------------------------------------------------------
// Safe install wrapper — catches SIGSEGV/SIGBUS during feature install so a
// single broken swizzle doesn't bring down the whole process.
//
// Uses sigsetjmp/siglongjmp: set a recovery point, temporarily swap the signal
// handler, call the install function.  If it crashes, the handler longjmps back,
// logs which feature failed, and startup continues with the next one.
//
// Only used during startup on the main thread.  Thread identity is checked in
// the handler so a stray crash on another thread still hits the normal path.
// ---------------------------------------------------------------------------
static sigjmp_buf sSafeInstallJmpBuf;
static pthread_t  sSafeInstallThread;
static volatile sig_atomic_t sSafeInstallActive = 0;

static void SpliceKit_safeInstallHandler(int sig, siginfo_t *info, void *ctx) {
    if (sSafeInstallActive && pthread_equal(pthread_self(), sSafeInstallThread)) {
        sSafeInstallActive = 0;
        siglongjmp(sSafeInstallJmpBuf, sig);
    }
    // Not our context — preserve the log before the default crash handler runs.
    SpliceKit_flushLogOnFatalSignal(sig);
    signal(sig, SIG_DFL);
    raise(sig);
}

static void SpliceKit_reportInstallException(const char *featureName, NSException *exception) {
    SpliceKit_log(@"[SafeInstall] %s threw %@: %@", featureName ?: "unknown", exception.name, exception.reason);
    NSString *feature = featureName ? [NSString stringWithUTF8String:featureName] : nil;
    SpliceKit_sentryCaptureException(exception, @"runtime.safe_install.exception",
                                    @{@"feature": feature ?: @"unknown"});
}

// Use normal ObjC unwinding for installers that don't need legacy signal recovery.
void SpliceKit_guardInstall(const char *featureName, dispatch_block_t block) {
    @try {
        block();
    } @catch (NSException *exception) {
        SpliceKit_reportInstallException(featureName, exception);
    }
}

BOOL SpliceKit_safeInstall(const char *featureName, void (^block)(void)) {
    NSString *feature = featureName ? [NSString stringWithUTF8String:featureName] : @"unknown";
    struct sigaction sa, prevSEGV, prevBUS;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = SpliceKit_safeInstallHandler;
    sa.sa_flags     = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);

    sigaction(SIGSEGV, &sa, &prevSEGV);
    sigaction(SIGBUS,  &sa, &prevBUS);

    sSafeInstallThread = pthread_self();
    sSafeInstallActive = 1;

    int sig = sigsetjmp(sSafeInstallJmpBuf, 1);
    if (sig == 0) {
        // Normal path — attempt the install
        @try {
            block();
        } @catch (NSException *e) {
            sSafeInstallActive = 0;
            sigaction(SIGSEGV, &prevSEGV, NULL);
            sigaction(SIGBUS,  &prevBUS,  NULL);
            SpliceKit_reportInstallException(featureName, e);
            return NO;
        }
        sSafeInstallActive = 0;
        sigaction(SIGSEGV, &prevSEGV, NULL);
        sigaction(SIGBUS,  &prevBUS,  NULL);
        return YES;
    } else {
        // Crash recovery — handler did siglongjmp back here.
        // Unblock the signal (blocked automatically during handler execution).
        sigset_t unblock;
        sigemptyset(&unblock);
        sigaddset(&unblock, SIGSEGV);
        sigaddset(&unblock, SIGBUS);
        pthread_sigmask(SIG_UNBLOCK, &unblock, NULL);

        sigaction(SIGSEGV, &prevSEGV, NULL);
        sigaction(SIGBUS,  &prevBUS,  NULL);
        SpliceKit_log(@"[SafeInstall] %s crashed (signal %d) — feature auto-disabled",
                      featureName, sig);
        SpliceKit_sentryCaptureMessage([NSString stringWithFormat:@"Safe install crashed for %s (signal %d)",
                                        featureName, sig],
                                       @"runtime.safe_install.signal",
                                       @{@"feature": feature, @"signal": @(sig)});
        return NO;
    }
}

// FCP registers Apple's AUSoundIsolation AU but hides it in the UI. Re-apply
// the visibility override after launch once the effect registry is ready so the
// effect browser can surface it on every startup.
static NSString *SpliceKit_soundIsolationEffectID(void) {
    Class effectStackClass = objc_getClass("FFEffectStack");
    SEL voiceIsolationSel = NSSelectorFromString(@"voiceIsolationEffectID");
    if (effectStackClass && [effectStackClass respondsToSelector:voiceIsolationSel]) {
        id effectID = ((id (*)(id, SEL))objc_msgSend)(effectStackClass, voiceIsolationSel);
        if ([effectID isKindOfClass:[NSString class]] && [effectID length] > 0) {
            return effectID;
        }
    }

    Class auEffectClass = objc_getClass("FFAudioUnitEffect");
    SEL identifierSel = NSSelectorFromString(@"effectIdentifierForType:subType:manufacturer:");
    if (auEffectClass && [auEffectClass respondsToSelector:identifierSel]) {
        id effectID = ((id (*)(id, SEL, unsigned int, unsigned int, unsigned int))objc_msgSend)(
            auEffectClass, identifierSel, 1635083896U, 1987012979U, 1634758764U);
        if ([effectID isKindOfClass:[NSString class]] && [effectID length] > 0) {
            return effectID;
        }
    }

    return @"AudioUnit: 0x61756678766f69736170706c";
}

static BOOL SpliceKit_tryUnhideSoundIsolationNow(void) {
    Class ffEffectClass = objc_getClass("FFEffect");
    if (!ffEffectClass) {
        SpliceKit_log(@"SoundIsolation unhide: FFEffect class not available yet");
        return NO;
    }

    SEL ensureSel = NSSelectorFromString(@"ensureEffectsRegistered");
    if ([ffEffectClass respondsToSelector:ensureSel]) {
        ((void (*)(id, SEL))objc_msgSend)(ffEffectClass, ensureSel);
    }

    NSString *effectID = SpliceKit_soundIsolationEffectID();
    if (effectID.length == 0) {
        SpliceKit_log(@"SoundIsolation unhide: could not resolve effect ID");
        return NO;
    }

    SEL registeredSel = NSSelectorFromString(@"effectIDIsRegistered:");
    if (![ffEffectClass respondsToSelector:registeredSel]) {
        SpliceKit_log(@"SoundIsolation unhide: FFEffect is missing effectIDIsRegistered:");
        return NO;
    }

    BOOL isRegistered = ((BOOL (*)(id, SEL, id))objc_msgSend)(ffEffectClass, registeredSel, effectID);
    if (!isRegistered) {
        SpliceKit_log(@"SoundIsolation unhide: %@ not registered yet", effectID);
        return NO;
    }

    SEL propertiesSel = NSSelectorFromString(@"propertiesForEffect:");
    NSDictionary *beforeProps = nil;
    if ([ffEffectClass respondsToSelector:propertiesSel]) {
        beforeProps = ((id (*)(id, SEL, id))objc_msgSend)(ffEffectClass, propertiesSel, effectID);
    }

    BOOL wasHidden = [beforeProps[@"FFEffectProperty_HiddenInUI"] boolValue];
    SEL updateHiddenSel = NSSelectorFromString(@"updatePropertyHiddenInUI:onEffectIDs:");
    if (![ffEffectClass respondsToSelector:updateHiddenSel]) {
        SpliceKit_log(@"SoundIsolation unhide: FFEffect is missing updatePropertyHiddenInUI:onEffectIDs:");
        return NO;
    }

    BOOL updated = ((BOOL (*)(id, SEL, BOOL, id))objc_msgSend)(
        ffEffectClass, updateHiddenSel, NO, @[effectID]);

    NSDictionary *afterProps = nil;
    if ([ffEffectClass respondsToSelector:propertiesSel]) {
        afterProps = ((id (*)(id, SEL, id))objc_msgSend)(ffEffectClass, propertiesSel, effectID);
    }

    BOOL isHidden = [afterProps[@"FFEffectProperty_HiddenInUI"] boolValue];
    if (!updated && isHidden) {
        SpliceKit_log(@"SoundIsolation unhide: update call failed for %@", effectID);
        return NO;
    }

    SpliceKit_log(@"SoundIsolation unhide: %@ hidden=%@ -> %@",
                  effectID,
                  wasHidden ? @"YES" : @"NO",
                  isHidden ? @"hidden" : @"visible");
    return !isHidden;
}

void SpliceKit_scheduleSoundIsolationUnhideAttempt(NSUInteger attempt) {
    const NSUInteger kMaxAttempts = 20;
    if (attempt >= kMaxAttempts) {
        SpliceKit_log(@"SoundIsolation unhide: giving up after %lu attempts",
                      (unsigned long)attempt);
        return;
    }

    NSTimeInterval delay = (attempt == 0) ? 0.25 : 1.0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [NSThread sleepForTimeInterval:delay];
        __block BOOL success = NO;
        __block BOOL didThrow = NO;
        @try {
            SpliceKit_executeOnMainThread(^{
                @try {
                    success = SpliceKit_tryUnhideSoundIsolationNow();
                } @catch (NSException *e) {
                    didThrow = YES;
                    SpliceKit_log(@"SoundIsolation unhide attempt %lu threw %@: %@",
                                  (unsigned long)attempt, e.name, e.reason);
                }
            });
        } @catch (NSException *e) {
            didThrow = YES;
            SpliceKit_log(@"SoundIsolation unhide dispatch %lu threw %@: %@",
                          (unsigned long)attempt, e.name, e.reason);
        }
        if (!success) {
            SpliceKit_scheduleSoundIsolationUnhideAttempt(attempt + 1);
        }
    });
}
