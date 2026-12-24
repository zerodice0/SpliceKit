// Installs and updates SpliceKit, including patch prerequisites and bundled tools.

import CoreFoundation
import Foundation

extension PatcherModel {
    func patch() {
        guard !isPatching else { return }
        isPatching = true
        isUpdateMode = false
        isPatchComplete = false
        errorMessage = nil
        log = ""
        completedSteps = []
        currentPanel = .patching

        Task.detached { [self] in
            do {
                try await self.runPatch()
                await MainActor.run {
                    self.isPatchComplete = true
                    self.status = .current
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.appendLog("ERROR: \(error.localizedDescription)")
                    if (error as? PatchError)?.isUserPrereq == true {
                        // User prerequisite (e.g. Xcode CLT) — surfaced to the user
                        // but not a SpliceKit bug, so don't pollute Sentry.
                        self.appendLog("Skipping Sentry report: user-prerequisite failure.")
                    } else {
                        PatcherSentry.capture(error: error,
                                              context: "patch.run",
                                              extras: ["current_step": self.currentStep?.rawValue ?? "unknown"])
                    }
                }
            }
            await MainActor.run {
                self.isPatching = false
            }
        }
    }

    /// In-place framework update: rebuild dylib + tools, re-sign. No FCP re-copy needed.
    func updateSpliceKit() {
        guard !isPatching else { return }
        isPatching = true
        isUpdateMode = true
        isPatchComplete = false
        errorMessage = nil
        log = ""
        completedSteps = []
        currentPanel = .patching

        Task.detached { [self] in
            do {
                try await self.runUpdate()
                await MainActor.run {
                    self.isPatchComplete = true
                    self.status = .current
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.appendLog("ERROR: \(error.localizedDescription)")
                    PatcherSentry.capture(error: error,
                                          context: "patch.update",
                                          extras: ["current_step": self.currentStep?.rawValue ?? "unknown"])
                }
            }
            await MainActor.run {
                self.isPatching = false
                self.isUpdateMode = false
            }
        }
    }

    // MARK: - Patch Steps

    private nonisolated func runPatch() async throws {
        // Step 1: Prerequisites
        await setStepAsync(.checkPrereqs)

        let sourceApp = await MainActor.run { self.sourceApp }
        let fcpVersion = await MainActor.run { self.fcpVersion }
        let repoDir = await MainActor.run { self.repoDir }
        let destDir = await MainActor.run { self.destDir }
        let moddedApp = await MainActor.run { self.moddedApp }

        try await verifyCommandLineToolsReady(repoDir: repoDir)

        guard FileManager.default.fileExists(atPath: sourceApp) else {
            throw PatchError.msg("Final Cut Pro not found at \(sourceApp)")
        }
        await logAsync("FCP \(fcpVersion): OK")

        await completeStepAsync(.checkPrereqs)

        // Step 2: Copy FCP bundle, preserve MAS receipt, strip quarantine xattrs
        await setStepAsync(.copyApp)
        if !FileManager.default.fileExists(atPath: moddedApp) {
            await logAsync("Copying FCP (~6GB, please wait)...")
            let r = shell("mkdir -p '\(destDir)' && cp -R '\(sourceApp)' '\(moddedApp)' 2>&1")
            if !FileManager.default.fileExists(atPath: moddedApp) {
                throw PatchError.msg("Copy failed: \(r)")
            }
            shell("mkdir -p '\(moddedApp)/Contents/_MASReceipt' && cp '\(sourceApp)/Contents/_MASReceipt/receipt' '\(moddedApp)/Contents/_MASReceipt/' 2>/dev/null")
            shell("xattr -cr '\(moddedApp)' 2>/dev/null")
            await logAsync("Copied to \(destDir)")
        } else {
            await logAsync("Using existing copy")
        }
        await completeStepAsync(.copyApp)

        // Step 3: Build dylib and companion tools (prefers pre-built from app bundle)
        await setStepAsync(.buildDylib)
        let buildDir = NSTemporaryDirectory() + "SpliceKit_build"
        shell("mkdir -p '\(buildDir)'")

        // Use pre-built dylib from app bundle
        let bundledDylib = (Bundle.main.resourcePath ?? "") + "/SpliceKit"
        guard FileManager.default.fileExists(atPath: bundledDylib) else {
            throw PatchError.msg("Pre-built SpliceKit dylib not found in app bundle. Please re-download the patcher app.")
        }
        await logAsync("Using pre-built SpliceKit dylib")
        shell("cp '\(bundledDylib)' '\(buildDir)/SpliceKit'")

        // Copy pre-built tools from app bundle
        let silenceBin = buildDir + "/silence-detector"
        let bundledSilence = (Bundle.main.resourcePath ?? "") + "/tools/silence-detector"
        if FileManager.default.fileExists(atPath: bundledSilence) {
            shell("cp '\(bundledSilence)' '\(silenceBin)'")
        }

        let parakeetBin = buildDir + "/parakeet-transcriber"
        let bundledParakeet = (Bundle.main.resourcePath ?? "") + "/tools/parakeet-transcriber"
        if FileManager.default.fileExists(atPath: bundledParakeet) {
            shell("cp '\(bundledParakeet)' '\(parakeetBin)'")
        }

        await completeStepAsync(.buildDylib)

        // Step 4: Create macOS framework bundle (Versions/A + symlinks)
        await setStepAsync(.installFramework)
        let fwDir = moddedApp + "/Contents/Frameworks/SpliceKit.framework"
        let resourcesDir = fwDir + "/Versions/A/Resources"
        shell("""
            rm -rf '\(fwDir)'
            mkdir -p '\(resourcesDir)'
            cp '\(buildDir)/SpliceKit' '\(fwDir)/Versions/A/SpliceKit'
            cd '\(fwDir)/Versions' && ln -sfn A Current
            cd '\(fwDir)' && ln -sfn Versions/Current/SpliceKit SpliceKit
            cd '\(fwDir)' && ln -sfn Versions/Current/Resources Resources
            """)
        // Belt-and-suspenders: shell mkdir occasionally fails silently (sandbox,
        // permissions, weird path), and the plist.write below then fails with
        // NSCocoaErrorDomain Code 4 (no such file or directory) — see APPLE-MACOS-18.
        // Re-create with FileManager so we get a clear, throwable error if it
        // genuinely can't be created.
        if !FileManager.default.fileExists(atPath: resourcesDir) {
            try FileManager.default.createDirectory(atPath: resourcesDir,
                                                     withIntermediateDirectories: true)
        }
        let currentVersion = currentSpliceKitVersion()
        let patcherVersion = currentVersion.isEmpty ? "0.0.0" : currentVersion
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.splicekit.SpliceKit</string>
            <key>CFBundleName</key><string>SpliceKit</string>
            <key>CFBundleShortVersionString</key><string>\(patcherVersion)</string>
            <key>CFBundleVersion</key><string>\(patcherVersion)</string>
            <key>CFBundlePackageType</key><string>FMWK</string>
            <key>CFBundleExecutable</key><string>SpliceKit</string>
            </dict></plist>
            """
        try plist.write(toFile: resourcesDir + "/Info.plist", atomically: true, encoding: .utf8)
        if let sentryConfig = Bundle.main.url(forResource: "SpliceKitSentryConfig", withExtension: "plist") {
            shell("cp '\(sentryConfig.path)' '\(resourcesDir)/SpliceKitSentryConfig.plist'")
        }

        // Install BRAW plugin bundles into FCP.app/Contents/PlugIns/
        // Without these, FCP has no registered VideoToolbox decoder or
        // MediaToolbox format reader for .braw files — drag/drop and Import
        // Media both silently fail. The bundles were staged into our app
        // Resources by bundle_resources.sh.
        let brawBundleSource = (Bundle.main.resourcePath ?? "") + "/BRAWPlugins"
        if FileManager.default.fileExists(atPath: brawBundleSource) {
            let moddedPlugIns = moddedApp + "/Contents/PlugIns"
            let moddedCodecs = moddedPlugIns + "/Codecs"
            let moddedFormatReaders = moddedPlugIns + "/FormatReaders"
            shell("mkdir -p '\(moddedCodecs)' '\(moddedFormatReaders)'")
            let decoderSource = brawBundleSource + "/Codecs/SpliceKitBRAWDecoder.bundle"
            let readerSource = brawBundleSource + "/FormatReaders/SpliceKitBRAWImport.bundle"
            if FileManager.default.fileExists(atPath: decoderSource) {
                shell("rm -rf '\(moddedCodecs)/SpliceKitBRAWDecoder.bundle'")
                shell("cp -R '\(decoderSource)' '\(moddedCodecs)/SpliceKitBRAWDecoder.bundle'")
                await logAsync("Installed SpliceKitBRAWDecoder.bundle")
            }
            if FileManager.default.fileExists(atPath: readerSource) {
                shell("rm -rf '\(moddedFormatReaders)/SpliceKitBRAWImport.bundle'")
                shell("cp -R '\(readerSource)' '\(moddedFormatReaders)/SpliceKitBRAWImport.bundle'")
                await logAsync("Installed SpliceKitBRAWImport.bundle")
            }
        } else {
            await logAsync("WARNING: BRAW plugin bundles missing from patcher Resources")
        }

        // Deploy tools
        let toolsDir = NSHomeDirectory() + "/Applications/SpliceKit/tools"
        await deployTools(to: toolsDir, silenceBin: silenceBin, parakeetBin: parakeetBin)

        await logAsync("Framework installed")
        await completeStepAsync(.installFramework)

        // Step 5: Patch the Mach-O binary so dyld loads SpliceKit on launch
        await setStepAsync(.injectDylib)
        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"
        let alreadyInjected = shell("otool -L '\(binary)' 2>/dev/null | grep '@rpath/SpliceKit'")
        if alreadyInjected.isEmpty {
            let insertDylib = try await ensureInsertDylibTool(repoDir: repoDir)
            let injectResult = shellResult("\(shellQuote(insertDylib)) --inplace --all-yes '@rpath/SpliceKit.framework/Versions/A/SpliceKit' '\(binary)' 2>&1")
            guard injectResult.status == 0 else {
                throw PatchError.msg("insert_dylib failed:\n\(injectResult.output)")
            }
            let loadCommand = shell("otool -L '\(binary)' 2>/dev/null | grep '@rpath/SpliceKit.framework/Versions/A/SpliceKit'")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !loadCommand.isEmpty else {
                throw PatchError.msg("insert_dylib reported success, but the SpliceKit load command is still missing from the patched Final Cut Pro binary.")
            }
            await logAsync("Injected LC_LOAD_DYLIB: \(loadCommand)")
        } else {
            await logAsync("Already injected (skipping)")
        }
        await completeStepAsync(.injectDylib)

        // Step 6: Re-sign the wrapper and SpliceKit.framework only.
        // Apple frameworks keep their original signatures to avoid integrity check failures.
        await setStepAsync(.signApp)
        var signIdentity = preferredSigningIdentity() ?? "-"
        if signIdentity == "-" {
            await logAsync("No local codesigning identity found; using ad-hoc signature (higher risk of macOS launch/security blocks)")
        } else {
            await logAsync("Using signing identity: \(signIdentity)")
        }
        let entitlements = buildDir + "/entitlements.plist"
        let entPlist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>com.apple.security.app-sandbox</key><false/>
            <key>com.apple.security.cs.disable-library-validation</key><true/>
            <key>com.apple.security.cs.allow-dyld-environment-variables</key><true/>
            <key>com.apple.security.get-task-allow</key><true/>
            <key>com.apple.security.device.camera</key><true/>
            <key>com.apple.security.device.microphone</key><true/>
            <key>com.apple.security.device.audio-input</key><true/>
            </dict></plist>
            """
        try entPlist.write(toFile: entitlements, atomically: true, encoding: .utf8)

        shell("/usr/libexec/PlistBuddy -c \"Set :NSSpeechRecognitionUsageDescription 'SpliceKit uses speech recognition for transcript editing and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null || /usr/libexec/PlistBuddy -c \"Add :NSSpeechRecognitionUsageDescription string 'SpliceKit uses speech recognition for transcript editing and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null")
        shell("/usr/libexec/PlistBuddy -c \"Set :NSCameraUsageDescription 'SpliceKit LiveCam uses the camera for native webcam recording inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null || /usr/libexec/PlistBuddy -c \"Add :NSCameraUsageDescription string 'SpliceKit LiveCam uses the camera for native webcam recording inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null")
        shell("/usr/libexec/PlistBuddy -c \"Set :NSMicrophoneUsageDescription 'SpliceKit uses the microphone for LiveCam capture and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null || /usr/libexec/PlistBuddy -c \"Add :NSMicrophoneUsageDescription string 'SpliceKit uses the microphone for LiveCam capture and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null")

        let quotedIdentity = shellQuote(signIdentity)
        // Sign inside-out: any nested SpliceKit plug-in bundles → framework → app.
        let signSpliceKitBundles: (String) -> String = { ident in
            let bundlePaths = [
                moddedApp + "/Contents/PlugIns/Codecs/SpliceKitBRAWDecoder.bundle",
                moddedApp + "/Contents/PlugIns/Codecs/SpliceKitVP9Decoder.bundle",
                moddedApp + "/Contents/PlugIns/FormatReaders/SpliceKitBRAWImport.bundle",
                moddedApp + "/Contents/PlugIns/FormatReaders/SpliceKitMKVImport.bundle"
            ]
            let parts = bundlePaths
                .filter { FileManager.default.fileExists(atPath: $0) }
                .map { "codesign --force --options runtime --sign \(ident) '\($0)' 2>&1" }
            return parts.isEmpty ? "true" : parts.joined(separator: " && ")
        }
        // Strip extended attributes immediately before signing. Steps between
        // bundle copy and sign — insert_dylib rewriting the Mach-O, PlistBuddy
        // edits to Info.plist, file copies from quarantined sources — can leave
        // com.apple.FinderInfo or resource forks behind that trigger codesign's
        // "resource fork, Finder information, or similar detritus not allowed"
        // rejection.
        var signResult = shellResult("""
            (xattr -cr '\(moddedApp)' 2>/dev/null || true) && \
            \(signSpliceKitBundles(quotedIdentity)) && \
            codesign --force --options runtime --sign \(quotedIdentity) '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
            codesign --force --options runtime --sign \(quotedIdentity) --entitlements '\(entitlements)' '\(moddedApp)' 2>&1
            """)
        if signResult.status != 0 && signIdentity != "-" {
            await logAsync("Developer signing failed; retrying with ad-hoc signature (higher risk of macOS launch/security blocks)")
            if !signResult.output.isEmpty {
                await logAsync(String(signResult.output.suffix(400)))
            }
            signIdentity = "-"
            signResult = shellResult("""
                (xattr -cr '\(moddedApp)' 2>/dev/null || true) && \
                \(signSpliceKitBundles("-")) && \
                codesign --force --options runtime --sign - '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
                codesign --force --options runtime --sign - --entitlements '\(entitlements)' '\(moddedApp)' 2>&1
                """)
        }
        guard signResult.status == 0 else {
            throw PatchError.msg("Signing failed:\n\(signResult.output)")
        }
        if signIdentity == "-" {
            await logAsync("Applied ad-hoc signature")
        } else {
            await logAsync("Applied signature: \(signIdentity)")
        }

        let verify = shell("codesign --verify --verbose '\(moddedApp)' 2>&1")
        if verify.contains("valid") || verify.contains("satisfies") {
            await logAsync("Signature verified")
        } else {
            await logAsync("Signature note: \(verify)")
        }
        await completeStepAsync(.signApp)

        // Step 7: Skip FCP's first-launch cloud content download dialog
        await setStepAsync(.configureDefaults)
        let cloudContentSnapshot = configureCloudContentDefaults(for: moddedApp)
        await logAsync("CloudContent defaults configured: \(cloudContentSnapshot)")
        await completeStepAsync(.configureDefaults)

        // Step 8: MCP
        await setStepAsync(.setupMCP)
        let mcpServer = repoDir + "/mcp/server.py"
        if FileManager.default.fileExists(atPath: mcpServer) {
            await logAsync("MCP server: \(mcpServer)")
        }
        await completeStepAsync(.setupMCP)

        // Post-patch diagnostics — verify everything a user would need for bug reports
        await logAsync("\n--- Post-Patch Diagnostics ---")
        let osv = ProcessInfo.processInfo.operatingSystemVersion
        await logAsync("macOS: \(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion)")
        let fcpInfo = NSDictionary(contentsOfFile: moddedApp + "/Contents/Info.plist")
        await logAsync("FCP: \(fcpInfo?["CFBundleShortVersionString"] ?? "?") (build \(fcpInfo?["CFBundleVersion"] ?? "?"))")
        await logAsync("SpliceKit patcher: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?")")
        await logAsync("Signing identity used: \(signIdentity)")

        // Verify load command injection
        let otoolOut = shell("otool -L '\(moddedApp)/Contents/MacOS/Final Cut Pro' 2>&1 | grep -i splice")
        if otoolOut.isEmpty {
            await logAsync("WARNING: SpliceKit load command NOT found in binary (dylib will NOT load)")
        } else {
            await logAsync("Load command: \(otoolOut.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        // Verify framework binary exists
        let fwBinary = moddedApp + "/Contents/Frameworks/SpliceKit.framework/Versions/A/SpliceKit"
        if FileManager.default.fileExists(atPath: fwBinary) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: fwBinary)
            let size = (attrs?[.size] as? Int) ?? 0
            await logAsync("Framework binary: exists (\(size) bytes)")
        } else {
            await logAsync("WARNING: Framework binary NOT found at \(fwBinary)")
        }

        // Verify framework signature
        let fwVerify = shell("codesign -dvv '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1")
        for line in fwVerify.components(separatedBy: "\n") where line.contains("Authority=") || line.contains("TeamIdentifier=") || line.contains("Signature=") {
            await logAsync("Framework signing: \(line.trimmingCharacters(in: .whitespaces))")
        }

        // Verify app entitlements
        let entOut = shell("codesign -d --entitlements - '\(moddedApp)' 2>&1")
        let entKeys = ["app-sandbox", "disable-library-validation", "allow-dyld-environment-variables", "get-task-allow", "icloud-services"]
        for key in entKeys {
            let found = entOut.contains(key)
            await logAsync("Entitlement \(key): \(found ? "present" : "MISSING")")
        }

        await logAsync("Log saved to: ~/Library/Logs/SpliceKit/patcher.log")
        await logAsync("--- End Diagnostics ---")

        await setStepAsync(.done)
        await logAsync("\nSetup complete! You can now launch the enhanced Final Cut Pro.")
    }

    /// Update path: rebuild framework + tools, re-sign. Skips FCP copy and dylib injection.
    private nonisolated func runUpdate() async throws {
        let repoDir = await MainActor.run { self.repoDir }
        let moddedApp = await MainActor.run { self.moddedApp }

        // Mark skipped steps as complete
        await completeStepAsync(.checkPrereqs)
        await completeStepAsync(.copyApp)

        // Build dylib
        await setStepAsync(.buildDylib)
        let buildDir = NSTemporaryDirectory() + "SpliceKit_build"
        shell("mkdir -p '\(buildDir)'")

        // Use pre-built dylib from app bundle
        let bundledDylib = (Bundle.main.resourcePath ?? "") + "/SpliceKit"
        guard FileManager.default.fileExists(atPath: bundledDylib) else {
            throw PatchError.msg("Pre-built SpliceKit dylib not found in app bundle. Please re-download the patcher app.")
        }
        await logAsync("Using pre-built SpliceKit dylib")
        shell("cp '\(bundledDylib)' '\(buildDir)/SpliceKit'")

        // Copy pre-built tools from app bundle
        let silenceBin = buildDir + "/silence-detector"
        let bundledSilence = (Bundle.main.resourcePath ?? "") + "/tools/silence-detector"
        if FileManager.default.fileExists(atPath: bundledSilence) {
            shell("cp '\(bundledSilence)' '\(silenceBin)'")
        }

        let parakeetBin = buildDir + "/parakeet-transcriber"
        let bundledParakeet = (Bundle.main.resourcePath ?? "") + "/tools/parakeet-transcriber"
        if FileManager.default.fileExists(atPath: bundledParakeet) {
            shell("cp '\(bundledParakeet)' '\(parakeetBin)'")
        }
        await completeStepAsync(.buildDylib)

        // Install framework (overwrite existing binary)
        await setStepAsync(.installFramework)
        let fwDir = moddedApp + "/Contents/Frameworks/SpliceKit.framework"
        let resourcesDir = fwDir + "/Versions/A/Resources"
        shell("""
            rm -rf '\(fwDir)'
            mkdir -p '\(resourcesDir)'
            cp '\(buildDir)/SpliceKit' '\(fwDir)/Versions/A/SpliceKit'
            cd '\(fwDir)/Versions' && ln -sfn A Current
            cd '\(fwDir)' && ln -sfn Versions/Current/SpliceKit SpliceKit
            cd '\(fwDir)' && ln -sfn Versions/Current/Resources Resources
            """)
        if !FileManager.default.fileExists(atPath: resourcesDir) {
            try FileManager.default.createDirectory(atPath: resourcesDir,
                                                     withIntermediateDirectories: true)
        }

        let currentVersion = currentSpliceKitVersion()
        let patcherVersion = currentVersion.isEmpty ? "0.0.0" : currentVersion
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.splicekit.SpliceKit</string>
            <key>CFBundleName</key><string>SpliceKit</string>
            <key>CFBundleShortVersionString</key><string>\(patcherVersion)</string>
            <key>CFBundleVersion</key><string>\(patcherVersion)</string>
            <key>CFBundlePackageType</key><string>FMWK</string>
            <key>CFBundleExecutable</key><string>SpliceKit</string>
            </dict></plist>
            """
        try plist.write(toFile: resourcesDir + "/Info.plist", atomically: true, encoding: .utf8)
        if let sentryConfig = Bundle.main.url(forResource: "SpliceKitSentryConfig", withExtension: "plist") {
            shell("cp '\(sentryConfig.path)' '\(resourcesDir)/SpliceKitSentryConfig.plist'")
        }

        // Refresh BRAW plugin bundles on upgrade. Same reasoning as fresh
        // install — FCP needs the VT decoder + FormatReader bundles in
        // PlugIns/ for .braw files to be recognized and playable.
        let brawBundleSource = (Bundle.main.resourcePath ?? "") + "/BRAWPlugins"
        if FileManager.default.fileExists(atPath: brawBundleSource) {
            let moddedPlugIns = moddedApp + "/Contents/PlugIns"
            let moddedCodecs = moddedPlugIns + "/Codecs"
            let moddedFormatReaders = moddedPlugIns + "/FormatReaders"
            shell("mkdir -p '\(moddedCodecs)' '\(moddedFormatReaders)'")
            let decoderSource = brawBundleSource + "/Codecs/SpliceKitBRAWDecoder.bundle"
            let readerSource = brawBundleSource + "/FormatReaders/SpliceKitBRAWImport.bundle"
            if FileManager.default.fileExists(atPath: decoderSource) {
                shell("rm -rf '\(moddedCodecs)/SpliceKitBRAWDecoder.bundle'")
                shell("cp -R '\(decoderSource)' '\(moddedCodecs)/SpliceKitBRAWDecoder.bundle'")
                await logAsync("Updated SpliceKitBRAWDecoder.bundle")
            }
            if FileManager.default.fileExists(atPath: readerSource) {
                shell("rm -rf '\(moddedFormatReaders)/SpliceKitBRAWImport.bundle'")
                shell("cp -R '\(readerSource)' '\(moddedFormatReaders)/SpliceKitBRAWImport.bundle'")
                await logAsync("Updated SpliceKitBRAWImport.bundle")
            }
        }

        // Deploy tools
        let toolsDir = NSHomeDirectory() + "/Applications/SpliceKit/tools"
        await deployTools(to: toolsDir, silenceBin: silenceBin, parakeetBin: parakeetBin)

        await logAsync("Framework updated")
        await completeStepAsync(.installFramework)

        // Skip inject (load command already present)
        await completeStepAsync(.injectDylib)

        // Re-sign
        await setStepAsync(.signApp)
        var signIdentity = preferredSigningIdentity() ?? "-"
        if signIdentity == "-" {
            await logAsync("No local codesigning identity found; using ad-hoc signature (higher risk of macOS launch/security blocks)")
        } else {
            await logAsync("Using signing identity: \(signIdentity)")
        }
        let entitlements = buildDir + "/entitlements.plist"
        let entPlist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>com.apple.security.app-sandbox</key><false/>
            <key>com.apple.security.cs.disable-library-validation</key><true/>
            <key>com.apple.security.cs.allow-dyld-environment-variables</key><true/>
            <key>com.apple.security.get-task-allow</key><true/>
            <key>com.apple.security.device.camera</key><true/>
            <key>com.apple.security.device.microphone</key><true/>
            <key>com.apple.security.device.audio-input</key><true/>
            </dict></plist>
            """
        try entPlist.write(toFile: entitlements, atomically: true, encoding: .utf8)

        let quotedIdentity = shellQuote(signIdentity)
        // Sign inside-out: any nested SpliceKit plug-in bundles → framework → app.
        let signSpliceKitBundles: (String) -> String = { ident in
            let bundlePaths = [
                moddedApp + "/Contents/PlugIns/Codecs/SpliceKitBRAWDecoder.bundle",
                moddedApp + "/Contents/PlugIns/Codecs/SpliceKitVP9Decoder.bundle",
                moddedApp + "/Contents/PlugIns/FormatReaders/SpliceKitBRAWImport.bundle",
                moddedApp + "/Contents/PlugIns/FormatReaders/SpliceKitMKVImport.bundle"
            ]
            let parts = bundlePaths
                .filter { FileManager.default.fileExists(atPath: $0) }
                .map { "codesign --force --options runtime --sign \(ident) '\($0)' 2>&1" }
            return parts.isEmpty ? "true" : parts.joined(separator: " && ")
        }
        // Strip extended attributes immediately before signing. Steps between
        // bundle copy and sign — insert_dylib rewriting the Mach-O, PlistBuddy
        // edits to Info.plist, file copies from quarantined sources — can leave
        // com.apple.FinderInfo or resource forks behind that trigger codesign's
        // "resource fork, Finder information, or similar detritus not allowed"
        // rejection.
        var signResult = shellResult("""
            (xattr -cr '\(moddedApp)' 2>/dev/null || true) && \
            \(signSpliceKitBundles(quotedIdentity)) && \
            codesign --force --options runtime --sign \(quotedIdentity) '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
            codesign --force --options runtime --sign \(quotedIdentity) --entitlements '\(entitlements)' '\(moddedApp)' 2>&1
            """)
        if signResult.status != 0 && signIdentity != "-" {
            await logAsync("Developer signing failed; retrying with ad-hoc signature (higher risk of macOS launch/security blocks)")
            if !signResult.output.isEmpty {
                await logAsync(String(signResult.output.suffix(400)))
            }
            signIdentity = "-"
            signResult = shellResult("""
                (xattr -cr '\(moddedApp)' 2>/dev/null || true) && \
                \(signSpliceKitBundles("-")) && \
                codesign --force --options runtime --sign - '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
                codesign --force --options runtime --sign - --entitlements '\(entitlements)' '\(moddedApp)' 2>&1
                """)
        }
        guard signResult.status == 0 else {
            throw PatchError.msg("Signing failed:\n\(signResult.output)")
        }
        if signIdentity == "-" {
            await logAsync("Applied ad-hoc signature")
        } else {
            await logAsync("Applied signature: \(signIdentity)")
        }

        let verify = shell("codesign --verify --verbose '\(moddedApp)' 2>&1")
        if verify.contains("valid") || verify.contains("satisfies") {
            await logAsync("Signature verified")
        } else {
            await logAsync("Signature note: \(verify)")
        }
        await completeStepAsync(.signApp)

        await setStepAsync(.configureDefaults)
        let cloudContentSnapshot = configureCloudContentDefaults(for: moddedApp)
        await logAsync("CloudContent defaults configured: \(cloudContentSnapshot)")
        await completeStepAsync(.configureDefaults)
        await completeStepAsync(.setupMCP)

        // Post-update diagnostics
        await logAsync("\n--- Post-Update Diagnostics ---")
        let osv = ProcessInfo.processInfo.operatingSystemVersion
        await logAsync("macOS: \(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion)")
        let fcpInfo = NSDictionary(contentsOfFile: moddedApp + "/Contents/Info.plist")
        await logAsync("FCP: \(fcpInfo?["CFBundleShortVersionString"] ?? "?") (build \(fcpInfo?["CFBundleVersion"] ?? "?"))")
        await logAsync("SpliceKit patcher: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?")")
        await logAsync("Signing identity used: \(signIdentity)")

        let otoolOut = shell("otool -L '\(moddedApp)/Contents/MacOS/Final Cut Pro' 2>&1 | grep -i splice")
        if otoolOut.isEmpty {
            await logAsync("WARNING: SpliceKit load command NOT found in binary")
        } else {
            await logAsync("Load command: \(otoolOut.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let fwBinary = moddedApp + "/Contents/Frameworks/SpliceKit.framework/Versions/A/SpliceKit"
        if FileManager.default.fileExists(atPath: fwBinary) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: fwBinary)
            let size = (attrs?[.size] as? Int) ?? 0
            await logAsync("Framework binary: exists (\(size) bytes)")
        } else {
            await logAsync("WARNING: Framework binary NOT found")
        }

        let entOut = shell("codesign -d --entitlements - '\(moddedApp)' 2>&1")
        let entKeys = ["app-sandbox", "disable-library-validation", "allow-dyld-environment-variables", "get-task-allow"]
        for key in entKeys {
            await logAsync("Entitlement \(key): \(entOut.contains(key) ? "present" : "MISSING")")
        }

        await logAsync("Log saved to: ~/Library/Logs/SpliceKit/patcher.log")
        await logAsync("--- End Diagnostics ---")

        await setStepAsync(.done)
        await logAsync("\nSpliceKit updated! You can now launch Final Cut Pro.")
    }

    private func deployTools(to toolsDir: String,
                             silenceBin: String,
                             parakeetBin: String) async {
        shell("mkdir -p \(shellQuote(toolsDir))")
        if FileManager.default.fileExists(atPath: silenceBin) {
            shell("cp \(shellQuote(silenceBin)) \(shellQuote(toolsDir + "/silence-detector"))")
        }
        if FileManager.default.fileExists(atPath: parakeetBin) {
            shell("cp \(shellQuote(parakeetBin)) \(shellQuote(toolsDir + "/parakeet-transcriber"))")
        }

        for toolName in ["yt-dlp", "ffmpeg"] {
            if let resolved = resolveExecutable(named: toolName) {
                shell("ln -sf \(shellQuote(resolved)) \(shellQuote(toolsDir + "/\(toolName)"))")
                await logAsync("Linked \(toolName) -> \(resolved)")
            } else {
                await logAsync("WARNING: \(toolName) not found. URL import for hosted video may need it linked manually later.")
            }
        }
    }

    private nonisolated func ensureInsertDylibTool(repoDir: String) async throws -> String {
        let bundledTool = repoDir + "/tools/insert_dylib"
        if FileManager.default.isExecutableFile(atPath: bundledTool) {
            await logAsync("Using bundled insert_dylib tool")
            return bundledTool
        }

        let cachedTool = "/tmp/splicekit_insert_dylib"
        if FileManager.default.isExecutableFile(atPath: cachedTool) {
            await logAsync("Using cached insert_dylib tool")
            return cachedTool
        }

        await logAsync("Bundled insert_dylib tool missing; building fallback...")
        let clangCheck = shellResult("xcrun clang --version 2>&1")
        guard clangCheck.status == 0 else {
            if clangCheck.output.localizedCaseInsensitiveContains("license") {
                throw PatchError.msg("""
                Xcode's license has not been accepted, and this patcher build is missing its bundled insert_dylib helper.

                Please run this once in Terminal, then retry:
                sudo xcodebuild -license
                """)
            }
            throw PatchError.msg("Unable to run clang to build insert_dylib:\n\(clangCheck.output)")
        }

        await logAsync("Building insert_dylib fallback tool...")
        let buildResult = shellResult("""
            cd /tmp && rm -rf _insert_dylib_build && mkdir _insert_dylib_build && cd _insert_dylib_build && \
            curl -fLsS https://github.com/tyilo/insert_dylib/archive/refs/heads/master.zip -o insert_dylib.zip && \
            unzip -qo insert_dylib.zip && \
            clang -o \(shellQuote(cachedTool)) insert_dylib-master/insert_dylib/main.c -framework Foundation && \
            cd /tmp && rm -rf _insert_dylib_build
            """)
        guard buildResult.status == 0, FileManager.default.isExecutableFile(atPath: cachedTool) else {
            throw PatchError.msg("Failed to build insert_dylib:\n\(buildResult.output)")
        }
        return cachedTool
    }

    private nonisolated func verifyCommandLineToolsReady(repoDir: String) async throws {
        let selectedPath = shell("xcode-select -p 2>/dev/null")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedPath.isEmpty else {
            await logAsync("Xcode Command Line Tools not found. Installing...")
            shell("xcode-select --install 2>/dev/null")
            throw PatchError.userPrereq("""
            Xcode Command Line Tools are required.

            An installer window should have appeared. Please complete the installation, then click Retry.
            """)
        }

        let otoolCheck = shellResult("xcrun --find otool 2>&1")
        guard otoolCheck.status == 0 else {
            let output = otoolCheck.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if output.localizedCaseInsensitiveContains("license") {
                throw PatchError.userPrereq("""
                Xcode Command Line Tools are installed, but the Xcode license has not been accepted.

                Please run this once in Terminal, then retry:
                sudo xcodebuild -license
                """)
            }
            shell("xcode-select --install 2>/dev/null")
            throw PatchError.userPrereq("""
            Xcode Command Line Tools are installed, but required developer tools are not available.

            Please complete or repair the Command Line Tools installation, then click Retry.

            \(output)
            """)
        }

        let bundledInsertDylib = repoDir + "/tools/insert_dylib"
        let cachedInsertDylib = "/tmp/splicekit_insert_dylib"
        if !FileManager.default.isExecutableFile(atPath: bundledInsertDylib) &&
            !FileManager.default.isExecutableFile(atPath: cachedInsertDylib) {
            let clangCheck = shellResult("xcrun clang --version 2>&1")
            guard clangCheck.status == 0 else {
                if clangCheck.output.localizedCaseInsensitiveContains("license") {
                    throw PatchError.userPrereq("""
                    Xcode Command Line Tools are installed, but the Xcode license has not been accepted.

                    Please run this once in Terminal, then retry:
                    sudo xcodebuild -license
                    """)
                }
                throw PatchError.msg("Unable to run clang to build insert_dylib:\n\(clangCheck.output)")
            }
        }

        await logAsync("Xcode tools: OK")
    }

    // MARK: - Helpers

    // Shell helpers, bundle reading, and signing identity are in ShellHelpers.swift

    private nonisolated func cloudContentDefaultsDomain(for bundlePath: String) -> String {
        let bundleID = readBundleIdentifier(bundlePath)
        return bundleID.isEmpty ? "com.apple.FinalCut" : bundleID
    }

    nonisolated func configureCloudContentDefaults(for bundlePath: String) -> String {
        let domain = cloudContentDefaultsDomain(for: bundlePath)
        CFPreferencesSetAppValue("CloudContentFirstLaunchCompleted" as CFString,
                                 kCFBooleanTrue,
                                 domain as CFString)
        CFPreferencesSetAppValue("FFCloudContentDisabled" as CFString,
                                 kCFBooleanTrue,
                                 domain as CFString)
        CFPreferencesAppSynchronize(domain as CFString)
        return cloudContentDefaultsSnapshot(for: domain)
    }

    private nonisolated func cloudContentDefaultsSnapshot(for domain: String) -> String {
        let firstLaunch = preferenceValueString(forKey: "CloudContentFirstLaunchCompleted", domain: domain)
        let disabled = preferenceValueString(forKey: "FFCloudContentDisabled", domain: domain)
        return "\(domain): CloudContentFirstLaunchCompleted=\(firstLaunch) FFCloudContentDisabled=\(disabled)"
    }

    private nonisolated func preferenceValueString(forKey key: String, domain: String) -> String {
        let value = CFPreferencesCopyAppValue(key as CFString, domain as CFString)
        if let bool = value as? Bool {
            return bool ? "true" : "false"
        }
        if let value {
            return String(describing: value)
        }
        return "unset"
    }

    private nonisolated func setStepAsync(_ step: PatchStep) async {
        PatcherSentry.addBreadcrumb(step.rawValue,
                                    category: "patch.step",
                                    data: ["step": step.rawValue])
        await MainActor.run { self.currentStep = step }
    }

    private nonisolated func completeStepAsync(_ step: PatchStep) async {
        PatcherSentry.addBreadcrumb("Completed \(step.rawValue)",
                                    category: "patch.step",
                                    data: ["step": step.rawValue, "status": "completed"])
        await MainActor.run { _ = self.completedSteps.insert(step) }
    }
}
