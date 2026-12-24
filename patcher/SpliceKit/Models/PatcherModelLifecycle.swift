// Checks installation and bridge status and manages the patched Final Cut Pro process.

import AppKit

extension PatcherModel {
    private func normalizedAppPath(_ path: String) -> String {
        URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }

    private func syncModdedFCPRunningState() {
        let trackedAppPath = normalizedAppPath(moddedApp)
        let isRunning = NSWorkspace.shared.runningApplications.contains { app in
            if let bundleURL = app.bundleURL {
                return normalizedAppPath(bundleURL.path) == trackedAppPath
            }
            if let launchedFCPRunningApp {
                return app.processIdentifier == launchedFCPRunningApp.processIdentifier
            }
            return false
        }

        if isModdedFCPRunning != isRunning {
            isModdedFCPRunning = isRunning
        }

        if isRunning {
            isLaunchInProgress = false
        } else if isLaunchRequestPending {
            isLaunchInProgress = true
        } else if launchedFCPRunningApp?.isTerminated ?? true {
            isLaunchInProgress = false
            launchedFCPRunningApp = nil
        }
    }

    /// Evaluate install state: is SpliceKit injected? Is it the current build? Is FCP up to date?
    func checkStatus() {
        defer { syncModdedFCPRunningState() }

        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"
        let installedFramework = moddedApp + "/Contents/Frameworks/SpliceKit.framework"

        // Read stock FCP version (also shown on the welcome panel)
        stockFcpVersion = readBundleVersion(sourceApp)
        if fcpVersion.isEmpty { fcpVersion = stockFcpVersion }

        // Q1: Is a modded FCP present with the SpliceKit load command?
        guard FileManager.default.fileExists(atPath: binary) else {
            status = .notInstalled
            bridgeConnected = false
            return
        }
        let otoolResult = shell("otool -L '\(binary)' 2>/dev/null | grep '@rpath/SpliceKit'")
        guard !otoolResult.isEmpty else {
            status = .notInstalled
            bridgeConnected = false
            return
        }

        // Bridge check
        let ps = shell("lsof -i :9876 2>/dev/null | grep LISTEN")
        bridgeConnected = !ps.isEmpty

        // Read modded FCP version
        let moddedVer = readBundleVersion(moddedApp)
        if !moddedVer.isEmpty { fcpVersion = moddedVer }

        // Q2a: Has stock FCP been updated since the modded copy was made?
        if !stockFcpVersion.isEmpty && !moddedVer.isEmpty && stockFcpVersion != moddedVer {
            status = .fcpUpdateAvailable
            return
        }

        // Q2b: Does the installed SpliceKit framework version match this patcher build?
        // Compare metadata instead of the binary bytes: the installed framework is re-signed
        // during patch/update, which changes its on-disk hash even when the code is current.
        let installedFrameworkVersion = readBundleVersion(installedFramework)
        let patcherVersion = currentSpliceKitVersion()
        if !patcherVersion.isEmpty {
            if installedFrameworkVersion.isEmpty || installedFrameworkVersion != patcherVersion {
                status = .updateAvailable
                return
            }
        }

        status = .current
    }

    /// Lightweight poll of the bridge connection state. Runs the `lsof` probe
    /// off the main thread and only updates `bridgeConnected` when it actually
    /// changes, so the StatusPanel's indicator light reflects FCP's live state
    /// without the user having to hit Refresh.
    func pollBridgeStatus() async {
        let connected: Bool = await Task.detached {
            let r = shell("lsof -i :9876 2>/dev/null | grep LISTEN")
            return !r.isEmpty
        }.value

        if connected != bridgeConnected {
            bridgeConnected = connected
        }
        syncModdedFCPRunningState()
    }

    func launch() {
        guard canLaunchFCP else { return }

        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"

        // Pre-flight existence check. canLaunchFCP only inspects patcher state
        // (not patching, not launching, not running) — it does not verify the
        // modded bundle is still on disk. If the user deleted it or the patch
        // never completed, NSWorkspace.openApplication surfaces this as a raw
        // NSCocoaErrorDomain Code 4 ("file doesn't exist") in Sentry with no
        // actionable message. Catch it early with a clear log line instead.
        guard FileManager.default.fileExists(atPath: binary) else {
            appendLog("Cannot launch: modded Final Cut Pro is missing at \(moddedApp). Run the patch again from the Welcome panel.")
            syncModdedFCPRunningState()
            return
        }
        let launchTime = Date()
        let spliceKitLogURL = runtimeLogURL(named: "splicekit.log")
        let spliceKitLogDateBeforeLaunch = fileModificationDate(at: spliceKitLogURL)
        let cloudContentSnapshot = configureCloudContentDefaults(for: moddedApp)

        launchMonitorTask?.cancel()
        launchMonitorTask = nil
        isLaunchRequestPending = true
        isLaunchInProgress = true
        appendLog("Launching modded FCP...")
        appendLog("Launch binary: \(binary)")
        appendLog("CloudContent defaults: \(cloudContentSnapshot)")
        if let previousLogDate = spliceKitLogDateBeforeLaunch {
            appendLog("Existing SpliceKit log mtime before launch: \(iso8601(previousLogDate))")
        } else {
            appendLog("Existing SpliceKit log mtime before launch: none")
        }

        // Launch via LaunchServices (NSWorkspace) rather than Process()/posix_spawn.
        //
        // Why: macOS TCC tracks a "responsible process" for privacy decisions. When a
        // process is spawned via fork+exec, the child inherits its parent's responsible
        // identity. If we launched FCP with Process(), FCP's camera/mic requests would
        // be attributed to the patcher app — and tccd would check the *patcher's*
        // entitlements, not FCP's. That caused silent TCC denials in LiveCam
        // ("Allow Camera…" button did nothing; tccd logged "requires entitlement
        // com.apple.security.device.camera but it is missing for responsible=<patcher>").
        //
        // openApplication(at:) routes through launchd so FCP becomes its own top-level
        // process with no parent responsibility attribution. FCP's own entitlements
        // (added during re-signing) are then what TCC evaluates.
        let appURL = URL(fileURLWithPath: moddedApp)
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true

        isModdedFCPRunning = false
        isLaunchInProgress = true

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] runningApp, error in
            Task { @MainActor in
                guard let self else { return }
                if let error = error {
                    self.isLaunchRequestPending = false
                    self.launchedFCPRunningApp = nil
                    self.isLaunchInProgress = false
                    self.syncModdedFCPRunningState()
                    self.appendLog("Failed to launch Final Cut Pro: \(error.localizedDescription)")
                    PatcherSentry.capture(error: error,
                                          context: "patcher.launch",
                                          extras: ["binary": binary])
                    return
                }
                guard let runningApp else {
                    self.isLaunchRequestPending = false
                    self.isLaunchInProgress = false
                    self.syncModdedFCPRunningState()
                    self.appendLog("Final Cut Pro launched but no NSRunningApplication returned")
                    return
                }
                self.isLaunchRequestPending = false
                self.launchedFCPRunningApp = runningApp
                self.appendLog("Spawned Final Cut Pro pid \(runningApp.processIdentifier)")
                self.observeLaunchedAppTermination(
                    runningApp,
                    launchTime: launchTime,
                    spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
                )
                self.syncModdedFCPRunningState()
            }
        }

        launchMonitorTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled else { return }
            self.checkStatus()
            if self.bridgeConnected {
                self.appendLog("SpliceKit connected on port 9876")
                let diagnostics = self.launchDiagnostics(
                    launchTime: launchTime,
                    spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
                )
                if let first = diagnostics.first {
                    self.appendLog(first)
                }
            } else {
                self.appendLog("Bridge not ready after 12s")
                for line in self.launchDiagnostics(
                    launchTime: launchTime,
                    spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
                ) {
                    self.appendLog(line)
                }
                if self.launchedFCPRunningApp?.isTerminated == false {
                    self.appendLog("Final Cut Pro is still running, but the SpliceKit bridge is not listening yet.")
                }
            }
        }
    }

    func uninstall() {
        appendLog("Removing modded FCP...")
        shell("pkill -f 'Applications/SpliceKit' 2>/dev/null; sleep 1")
        do {
            try FileManager.default.removeItem(atPath: destDir)
            appendLog("Removed \(destDir)")
            status = .notInstalled
            bridgeConnected = false
            isLaunchRequestPending = false
            isLaunchInProgress = false
            isModdedFCPRunning = false
            launchedFCPRunningApp = nil
            if let observer = launchedFCPTerminationObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
                launchedFCPTerminationObserver = nil
            }
            launchMonitorTask?.cancel()
            launchMonitorTask = nil
            currentPanel = .welcome
        } catch {
            appendLog("Error: \(error.localizedDescription)")
        }
    }

    /// Delete the modded FCP and re-patch from the current stock FCP.
    func rebuildModdedApp() {
        guard !isPatching else { return }
        appendLog("Removing old modded FCP for rebuild...")
        shell("pkill -f 'Applications/SpliceKit' 2>/dev/null; sleep 1")
        try? FileManager.default.removeItem(atPath: moddedApp)
        bridgeConnected = false
        isLaunchRequestPending = false
        isLaunchInProgress = false
        isModdedFCPRunning = false
        launchedFCPRunningApp = nil
        if let observer = launchedFCPTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            launchedFCPTerminationObserver = nil
        }
        launchMonitorTask?.cancel()
        launchMonitorTask = nil
        patch()
    }

    /// Observe termination of an FCP instance launched via NSWorkspace.
    ///
    /// Unlike `Process()`, `NSWorkspace.openApplication` does not expose termination
    /// reason or exit status — we can only tell that the app terminated. We log
    /// runtime and re-run launchDiagnostics() so the splicekit.log tail and system
    /// log slice (which *do* capture crash signals) are still surfaced on early exit.
    private func observeLaunchedAppTermination(_ app: NSRunningApplication,
                                                launchTime: Date,
                                                spliceKitLogDateBeforeLaunch: Date?) {
        if let previous = launchedFCPTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(previous)
            launchedFCPTerminationObserver = nil
        }
        let targetPID = app.processIdentifier
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let terminated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  terminated.processIdentifier == targetPID else { return }
            Task { @MainActor in
                self.handleRunningAppTermination(
                    app: terminated,
                    launchTime: launchTime,
                    spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
                )
            }
        }
        launchedFCPTerminationObserver = observer
    }

    private func handleRunningAppTermination(app: NSRunningApplication,
                                              launchTime: Date,
                                              spliceKitLogDateBeforeLaunch: Date?) {
        let runtime = Date().timeIntervalSince(launchTime)
        appendLog(String(format: "Final Cut Pro process %d terminated after %.1fs",
                         app.processIdentifier, runtime))
        if runtime < 90 {
            let diagnostics = launchDiagnostics(
                launchTime: launchTime,
                spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
            )
            for line in diagnostics {
                appendLog(line)
            }

            // Only report to Sentry if there's an actual failure signal. A user
            // quitting FCP within 90s after launching it from the patcher is
            // normal and should not produce a crash event. Real signals:
            //   1. A FCP crash report newer than launchTime exists.
            //   2. The injected dylib never initialized (splicekit.log unchanged).
            //   3. Runtime was extremely short (< 5s) — likely instant exit.
            let hasCrashReport = latestCrashReportURL(after: launchTime) != nil
            let dylibNeverLoaded = diagnostics.contains {
                $0.contains("dylib likely never initialized")
            }
            let cleanShutdown = diagnostics.contains {
                $0.contains("App terminating") || $0.contains("Server socket closed")
            }
            let abnormal = hasCrashReport || dylibNeverLoaded || (runtime < 5 && !cleanShutdown)

            if abnormal {
                PatcherSentry.captureMessage(
                    "Final Cut Pro terminated shortly after launch",
                    level: .error,
                    context: "patcher.launch_termination",
                    extras: [
                        "runtime_seconds": runtime,
                        "has_crash_report": hasCrashReport,
                        "dylib_never_loaded": dylibNeverLoaded,
                        "clean_shutdown": cleanShutdown,
                        "diagnostics": diagnostics
                    ]
                )
            } else {
                appendLog("Skipping Sentry report: no crash report and dylib initialized cleanly (likely user-initiated quit).")
            }
        }
        if launchedFCPRunningApp?.processIdentifier == app.processIdentifier {
            launchedFCPRunningApp = nil
            launchMonitorTask?.cancel()
            launchMonitorTask = nil
        }
        isLaunchRequestPending = false
        if let observer = launchedFCPTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            launchedFCPTerminationObserver = nil
        }
        syncModdedFCPRunningState()
    }

    nonisolated func currentSpliceKitVersion() -> String {
        if let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !shortVersion.isEmpty {
            return shortVersion
        }
        if let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !buildVersion.isEmpty {
            return buildVersion
        }
        return ""
    }
}
