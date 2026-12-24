// Installs and updates the framework in the standalone patcher.

import Foundation

extension PatcherModel {
    // MARK: - Patch Steps

    nonisolated func runPatch() async throws {
        // Step 1: Prerequisites
        await setStepAsync(.checkPrereqs)
        if shell("xcode-select -p 2>/dev/null").isEmpty {
            await logAsync("Xcode Command Line Tools not found. Installing...")
            shell("xcode-select --install 2>/dev/null")
            throw PatchError.msg("Xcode Command Line Tools are required.\n\nAn installer window should have appeared. Please complete the installation, then click \"Patch Final Cut Pro\" again.")
        }
        await logAsync("Xcode tools: OK")

        let sourceApp = await MainActor.run { self.sourceApp }
        let fcpVersion = await MainActor.run { self.fcpVersion }
        let repoDir = await MainActor.run { self.repoDir }
        let destDir = await MainActor.run { self.destDir }
        let moddedApp = await MainActor.run { self.moddedApp }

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

        // Step 3: Use pre-built dylib from app bundle
        await setStepAsync(.buildDylib)
        let buildDir = NSTemporaryDirectory() + "SpliceKit_build"
        shell("mkdir -p '\(buildDir)'")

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

        let whisperBin = buildDir + "/whisper-transcriber"
        let bundledWhisper = (Bundle.main.resourcePath ?? "") + "/tools/whisper-transcriber"
        if FileManager.default.fileExists(atPath: bundledWhisper) {
            shell("cp '\(bundledWhisper)' '\(whisperBin)'")
        }

        await completeStepAsync(.buildDylib)

        // Step 4: Create macOS framework bundle (Versions/A + symlinks)
        await setStepAsync(.installFramework)
        let fwDir = moddedApp + "/Contents/Frameworks/SpliceKit.framework"
        shell("""
            rm -rf '\(fwDir)'
            mkdir -p '\(fwDir)/Versions/A/Resources'
            cp '\(buildDir)/SpliceKit' '\(fwDir)/Versions/A/SpliceKit'
            cd '\(fwDir)/Versions' && ln -sfn A Current
            cd '\(fwDir)' && ln -sfn Versions/Current/SpliceKit SpliceKit
            cd '\(fwDir)' && ln -sfn Versions/Current/Resources Resources
            """)
        let patcherVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.splicekit.SpliceKit</string>
            <key>CFBundleName</key><string>SpliceKit</string>
            <key>CFBundleVersion</key><string>\(patcherVersion)</string>
            <key>CFBundlePackageType</key><string>FMWK</string>
            <key>CFBundleExecutable</key><string>SpliceKit</string>
            </dict></plist>
            """
        try plist.write(toFile: fwDir + "/Versions/A/Resources/Info.plist", atomically: true, encoding: .utf8)

        // Deploy tools to ~/Applications/SpliceKit/tools/
        let toolsDir = destDir + "/tools"
        shell("mkdir -p '\(toolsDir)'")
        if FileManager.default.fileExists(atPath: silenceBin) {
            shell("cp '\(silenceBin)' '\(toolsDir)/silence-detector'")
        }
        if FileManager.default.fileExists(atPath: parakeetBin) {
            shell("cp '\(parakeetBin)' '\(toolsDir)/parakeet-transcriber'")
        }
        // Also deploy parakeet-transcriber into the framework Resources so it's found first
        if FileManager.default.fileExists(atPath: parakeetBin) {
            shell("cp '\(parakeetBin)' '\(fwDir)/Versions/A/Resources/parakeet-transcriber'")
        }
        if FileManager.default.fileExists(atPath: whisperBin) {
            shell("cp '\(whisperBin)' '\(toolsDir)/whisper-transcriber'")
            shell("cp '\(whisperBin)' '\(fwDir)/Versions/A/Resources/whisper-transcriber'")
        }

        await logAsync("Framework installed")
        await completeStepAsync(.installFramework)

        // Step 5: Patch the Mach-O binary so dyld loads SpliceKit on launch
        await setStepAsync(.injectDylib)
        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"
        let alreadyInjected = shell("otool -L '\(binary)' 2>/dev/null | grep SpliceKit")
        if alreadyInjected.isEmpty {
            let insertDylib = "/tmp/splicekit_insert_dylib"
            if !FileManager.default.isExecutableFile(atPath: insertDylib) {
                await logAsync("Building insert_dylib tool...")
                let buildResult = shellResult("""
                    cd /tmp && rm -rf _insert_dylib_build && mkdir _insert_dylib_build && cd _insert_dylib_build && \
                    curl -fLsS https://github.com/tyilo/insert_dylib/archive/refs/heads/master.zip -o insert_dylib.zip && \
                    unzip -qo insert_dylib.zip && \
                    clang -o '\(insertDylib)' insert_dylib-master/insert_dylib/main.c -framework Foundation && \
                    cd /tmp && rm -rf _insert_dylib_build
                    """)
                guard buildResult.status == 0, FileManager.default.isExecutableFile(atPath: insertDylib) else {
                    throw PatchError.msg("Failed to build insert_dylib:\n\(buildResult.output)")
                }
            }
            let injectResult = shellResult("'\(insertDylib)' --inplace --all-yes '@rpath/SpliceKit.framework/Versions/A/SpliceKit' '\(binary)' 2>&1")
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

        // Step 6: Re-sign
        await setStepAsync(.signApp)

        // Sign only the components we modified (SpliceKit framework and the main
        // app binary).  Apple's own frameworks must keep their original signatures
        // or internal integrity checks (e.g. ProAppSupport +[PCApp isiMovie])
        // will abort on launch. We only re-sign the wrapper and SpliceKit.
        var signIdentity = preferredSigningIdentity() ?? "-"
        if signIdentity == "-" {
            await logAsync("No local codesigning identity found; using ad-hoc signature (higher risk of macOS launch/security blocks)")
        } else {
            await logAsync("Using signing identity: \(signIdentity)")
        }

        await logAsync("Signing SpliceKit framework and app bundle...")
        let entitlements = buildDir + "/entitlements.plist"
        let entPlist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>com.apple.security.app-sandbox</key><false/>
            <key>com.apple.security.cs.disable-library-validation</key><true/>
            <key>com.apple.security.cs.allow-dyld-environment-variables</key><true/>
            <key>com.apple.security.get-task-allow</key><true/>
            <key>com.apple.security.device.microphone</key><true/>
            <key>com.apple.security.device.audio-input</key><true/>
            </dict></plist>
            """
        try entPlist.write(toFile: entitlements, atomically: true, encoding: .utf8)

        shell("/usr/libexec/PlistBuddy -c \"Set :NSSpeechRecognitionUsageDescription 'SpliceKit uses speech recognition for transcript editing and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null || /usr/libexec/PlistBuddy -c \"Add :NSSpeechRecognitionUsageDescription string 'SpliceKit uses speech recognition for transcript editing and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null")
        shell("/usr/libexec/PlistBuddy -c \"Set :NSMicrophoneUsageDescription 'SpliceKit uses the microphone for LiveCam capture and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null || /usr/libexec/PlistBuddy -c \"Add :NSMicrophoneUsageDescription string 'SpliceKit uses the microphone for LiveCam capture and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null")

        // Only sign the SpliceKit framework (ours) and the main app bundle.
        // Leave all Apple frameworks, plugins, and helpers with their original
        // Apple signatures intact.
        let quotedIdentity = shellQuote(signIdentity)
        var signResult = shellResult("""
            codesign --force --sign \(quotedIdentity) '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
            codesign --force --sign \(quotedIdentity) --entitlements '\(entitlements)' '\(moddedApp)' 2>&1
            """)
        if signResult.status != 0 && signIdentity != "-" {
            await logAsync("Developer signing failed; retrying with ad-hoc signature (higher risk of macOS launch/security blocks)")
            if !signResult.output.isEmpty {
                await logAsync(String(signResult.output.suffix(400)))
            }
            signIdentity = "-"
            signResult = shellResult("""
                codesign --force --sign - '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
                codesign --force --sign - --entitlements '\(entitlements)' '\(moddedApp)' 2>&1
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
            // With mixed signatures (Apple + ad-hoc) the top-level verify may
            // report issues, but the app can still launch if library validation
            // is disabled via entitlements.  Log instead of failing.
            await logAsync("Signature note: \(verify)")
        }
        await completeStepAsync(.signApp)

        // Step 7: Skip FCP's first-launch cloud content download dialog
        await setStepAsync(.configureDefaults)
        shell("defaults write com.apple.FinalCut CloudContentFirstLaunchCompleted -bool true 2>/dev/null")
        shell("defaults write com.apple.FinalCut FFCloudContentDisabled -bool true 2>/dev/null")
        await logAsync("CloudContent defaults configured")
        await completeStepAsync(.configureDefaults)

        // Step 8: MCP
        await setStepAsync(.setupMCP)
        let mcpServer = repoDir + "/mcp/server.py"
        if FileManager.default.fileExists(atPath: mcpServer) {
            await logAsync("MCP server: \(mcpServer)")
        }
        await completeStepAsync(.setupMCP)

        await setStepAsync(.done)
        await logAsync("\nPatching complete! You can now launch the modded FCP.")
    }

    /// Update path: rebuild framework + tools, re-sign. Skips FCP copy and dylib injection.
    nonisolated func runUpdate() async throws {
        let repoDir = await MainActor.run { self.repoDir }
        let moddedApp = await MainActor.run { self.moddedApp }
        let destDir = await MainActor.run { self.destDir }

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
        let whisperBin = buildDir + "/whisper-transcriber"
        let bundledWhisper = (Bundle.main.resourcePath ?? "") + "/tools/whisper-transcriber"
        if FileManager.default.fileExists(atPath: bundledWhisper) {
            shell("cp '\(bundledWhisper)' '\(whisperBin)'")
        }
        await completeStepAsync(.buildDylib)

        // Install framework (overwrite existing binary)
        await setStepAsync(.installFramework)
        let fwDir = moddedApp + "/Contents/Frameworks/SpliceKit.framework"
        shell("cp '\(buildDir)/SpliceKit' '\(fwDir)/Versions/A/SpliceKit'")

        let patcherVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.splicekit.SpliceKit</string>
            <key>CFBundleName</key><string>SpliceKit</string>
            <key>CFBundleVersion</key><string>\(patcherVersion)</string>
            <key>CFBundlePackageType</key><string>FMWK</string>
            <key>CFBundleExecutable</key><string>SpliceKit</string>
            </dict></plist>
            """
        try plist.write(toFile: fwDir + "/Versions/A/Resources/Info.plist", atomically: true, encoding: .utf8)

        // Deploy tools
        let toolsDir = destDir + "/tools"
        shell("mkdir -p '\(toolsDir)'")
        if FileManager.default.fileExists(atPath: silenceBin) {
            shell("cp '\(silenceBin)' '\(toolsDir)/silence-detector'")
        }
        if FileManager.default.fileExists(atPath: parakeetBin) {
            shell("cp '\(parakeetBin)' '\(toolsDir)/parakeet-transcriber'")
            shell("cp '\(parakeetBin)' '\(fwDir)/Versions/A/Resources/parakeet-transcriber'")
        }
        if FileManager.default.fileExists(atPath: whisperBin) {
            shell("cp '\(whisperBin)' '\(toolsDir)/whisper-transcriber'")
            shell("cp '\(whisperBin)' '\(fwDir)/Versions/A/Resources/whisper-transcriber'")
        }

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
            </dict></plist>
            """
        try entPlist.write(toFile: entitlements, atomically: true, encoding: .utf8)

        let quotedIdentity = shellQuote(signIdentity)
        var signResult = shellResult("""
            codesign --force --sign \(quotedIdentity) '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
            codesign --force --sign \(quotedIdentity) --entitlements '\(entitlements)' '\(moddedApp)' 2>&1
            """)
        if signResult.status != 0 && signIdentity != "-" {
            await logAsync("Developer signing failed; retrying with ad-hoc signature (higher risk of macOS launch/security blocks)")
            if !signResult.output.isEmpty {
                await logAsync(String(signResult.output.suffix(400)))
            }
            signIdentity = "-"
            signResult = shellResult("""
                codesign --force --sign - '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
                codesign --force --sign - --entitlements '\(entitlements)' '\(moddedApp)' 2>&1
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

        await completeStepAsync(.configureDefaults)
        await completeStepAsync(.setupMCP)

        await setStepAsync(.done)
        await logAsync("\nSpliceKit updated! You can now launch Final Cut Pro.")
    }

    private nonisolated func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated func preferredSigningIdentity() -> String? {
        let output = shell("/usr/bin/security find-identity -v -p codesigning 2>/dev/null")
        let identities = output
            .split(separator: "\n")
            .compactMap { line -> (hash: String, label: String)? in
                let parts = line.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
                guard parts.count >= 3,
                      let firstQuote = line.firstIndex(of: "\""),
                      let lastQuote = line.lastIndex(of: "\""),
                      firstQuote != lastQuote else {
                    return nil
                }
                return (
                    hash: String(parts[1]),
                    label: String(line[line.index(after: firstQuote)..<lastQuote])
                )
            }

        if let identity = identities.first(where: { $0.label.hasPrefix("Apple Development:") }) {
            return identity.hash
        }
        if let identity = identities.first(where: { $0.label.hasPrefix("Developer ID Application:") }) {
            return identity.hash
        }
        return identities.first?.hash
    }
}
