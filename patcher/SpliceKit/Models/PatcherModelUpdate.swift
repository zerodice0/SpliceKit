// Updates the SpliceKit framework in an existing Final Cut Pro copy.

import Foundation

extension PatcherModel {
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
}
