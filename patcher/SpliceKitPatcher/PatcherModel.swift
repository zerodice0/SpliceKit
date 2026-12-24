// Copies Final Cut Pro, installs SpliceKit, and re-signs the app with a local identity
// when available or an ad-hoc signature as a fallback.

import SwiftUI
import AppKit

// MARK: - Patcher Logic

enum InstallState: Equatable {
    case notInstalled       // No modded FCP found
    case current            // Installed, framework matches patcher's build
    case updateAvailable    // SpliceKit framework differs from patcher's build
    case fcpUpdateAvailable // Stock FCP version changed since modded copy was made
    case unknown
}

/// Each step in the patching pipeline, shown as a checklist in the UI.
enum PatchStep: String, CaseIterable {
    case checkPrereqs = "Checking prerequisites"
    case copyApp = "Copying Final Cut Pro"
    case buildDylib = "Building SpliceKit dylib"
    case installFramework = "Installing framework"
    case injectDylib = "Injecting into binary"
    case signApp = "Re-signing application"
    case configureDefaults = "Configuring defaults"
    case setupMCP = "Setting up MCP server"
    case done = "Done"
}

@MainActor
class PatcherModel: ObservableObject {
    @Published var status: InstallState = .unknown
    @Published var currentStep: PatchStep?
    @Published var completedSteps: Set<PatchStep> = []
    @Published var log: String = ""
    @Published var isPatching = false
    @Published var isPatchComplete = false
    @Published var errorMessage: String?
    @Published var fcpVersion: String = ""
    @Published var stockFcpVersion: String = ""
    @Published var bridgeConnected = false
    @Published var isUpdateMode = false

    static let standardApp = "/Applications/Final Cut Pro.app"
    static let creatorStudioApp = "/Applications/Final Cut Pro Creator Studio.app"

    @Published var sourceApp: String
    let destDir: String
    var moddedApp: String { destDir + "/" + (sourceApp as NSString).lastPathComponent }
    let repoDir: String

    /// Which FCP editions are installed
    var availableEditions: [(label: String, path: String)] {
        var editions: [(String, String)] = []
        if FileManager.default.fileExists(atPath: Self.standardApp) {
            editions.append(("Final Cut Pro", Self.standardApp))
        }
        if FileManager.default.fileExists(atPath: Self.creatorStudioApp) {
            editions.append(("Final Cut Pro Creator Studio", Self.creatorStudioApp))
        }
        return editions
    }

    var hasBothEditions: Bool { availableEditions.count > 1 }

    func switchEdition(to path: String) {
        sourceApp = path
        fcpVersion = ""
        checkStatus()
    }

    init() {
        // Auto-detect FCP edition: prefer standard, fall back to Creator Studio
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.standardApp) {
            sourceApp = Self.standardApp
        } else if fm.fileExists(atPath: Self.creatorStudioApp) {
            sourceApp = Self.creatorStudioApp
        } else {
            sourceApp = Self.standardApp
        }
        destDir = NSHomeDirectory() + "/Applications/SpliceKit"
        // The app ships a pre-built dylib in Resources/. No source compilation needed.
        repoDir = Bundle.main.resourcePath ?? NSHomeDirectory() + "/Library/Caches/SpliceKit"
        // Defer status check — shell() pumps the run loop via waitUntilExit,
        // which crashes if called during SwiftUI view graph initialization.
        DispatchQueue.main.async { [self] in
            checkStatus()
        }
    }

    /// Evaluate install state: is SpliceKit injected? Is it the current build? Is FCP up to date?
    func checkStatus() {
        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"
        let installedDylib = moddedApp + "/Contents/Frameworks/SpliceKit.framework/Versions/A/SpliceKit"
        let installedPlist = moddedApp + "/Contents/Frameworks/SpliceKit.framework/Versions/A/Resources/Info.plist"

        // Read stock FCP version (also shown on the not-installed card)
        stockFcpVersion = readPlistVersion(sourceApp)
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
        let moddedVer = readPlistVersion(moddedApp)
        if !moddedVer.isEmpty { fcpVersion = moddedVer }

        // Q2a: Has stock FCP been updated since the modded copy was made?
        if !stockFcpVersion.isEmpty && !moddedVer.isEmpty && stockFcpVersion != moddedVer {
            status = .fcpUpdateAvailable
            return
        }

        // Q2b: Does the installed SpliceKit binary match the patcher's build?
        // Try binary hash first (bundled dylib), then fall back to version comparison
        let bundledDylib = (Bundle.main.resourcePath ?? "") + "/SpliceKit"
        if FileManager.default.fileExists(atPath: bundledDylib),
           FileManager.default.fileExists(atPath: installedDylib) {
            let bundledHash = fileHash(bundledDylib)
            let installedHash = fileHash(installedDylib)
            if !bundledHash.isEmpty && !installedHash.isEmpty && bundledHash != installedHash {
                status = .updateAvailable
                return
            }
        } else if FileManager.default.fileExists(atPath: installedPlist) {
            // Fall back to version comparison for dev builds without bundled binary
            let patcherVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            let installedVer = shell("/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' '\(installedPlist)' 2>/dev/null")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !patcherVer.isEmpty && !installedVer.isEmpty && !installedVer.contains("Doesn't Exist") && patcherVer != installedVer {
                status = .updateAvailable
                return
            }
        }

        status = .current
    }

    func patch() {
        guard !isPatching else { return }
        isPatching = true
        isUpdateMode = false
        isPatchComplete = false
        errorMessage = nil
        log = ""
        completedSteps = []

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
                }
            }
            await MainActor.run {
                self.isPatching = false
            }
        }
    }

    func launch() {
        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"
        appendLog("Launching modded FCP...")
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary)
            try? p.run()
        }

        // Wait and check connection
        Task {
            try? await Task.sleep(for: .seconds(12))
            await MainActor.run {
                checkStatus()
                if bridgeConnected {
                    appendLog("SpliceKit connected on port 9876")
                } else {
                    appendLog("Waiting for SpliceKit... (check ~/Library/Logs/SpliceKit/splicekit.log)")
                }
            }
        }
    }

    func uninstall() {
        appendLog("Removing modded FCP...")
        shell("pkill -f SpliceKit 2>/dev/null; sleep 1")
        do {
            try FileManager.default.removeItem(atPath: destDir)
            appendLog("Removed \(destDir)")
            status = .notInstalled
            bridgeConnected = false
        } catch {
            appendLog("Error: \(error.localizedDescription)")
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
                }
            }
            await MainActor.run {
                self.isPatching = false
                self.isUpdateMode = false
            }
        }
    }

    /// Delete the modded FCP and re-patch from the current stock FCP.
    func rebuildModdedApp() {
        guard !isPatching else { return }
        appendLog("Removing old modded FCP for rebuild...")
        shell("pkill -f 'Applications/SpliceKit' 2>/dev/null; sleep 1")
        try? FileManager.default.removeItem(atPath: moddedApp)
        bridgeConnected = false
        patch()
    }

    // MARK: - Helpers

    /// SHA-256 hash of a file on disk.
    nonisolated func fileHash(_ path: String) -> String {
        shell("shasum -a 256 '\(path)' 2>/dev/null | awk '{print $1}'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Read CFBundleShortVersionString from an app bundle's Info.plist.
    private nonisolated func readPlistVersion(_ appPath: String) -> String {
        let ver = shell("/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' '\(appPath)/Contents/Info.plist' 2>/dev/null")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (ver.isEmpty || ver.contains("Doesn't Exist")) ? "" : ver
    }

    /// Run a shell command synchronously; nonisolated for use in background tasks.
    nonisolated func shellResult(_ command: String) -> (output: String, status: Int32) {
        let process = Process()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        try? process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (String(data: data, encoding: .utf8) ?? "", process.terminationStatus)
    }

    @discardableResult
    nonisolated func shell(_ command: String) -> String {
        shellResult(command).output
    }

    // File logging — writes to ~/Library/Logs/SpliceKit/patcher.log
    private static let logFileURL: URL = {
        let logDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SpliceKit")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("patcher.log")
        let prev = logDir.appendingPathComponent("patcher.previous.log")
        try? FileManager.default.removeItem(at: prev)
        try? FileManager.default.moveItem(at: logFile, to: prev)
        FileManager.default.createFile(atPath: logFile.path, contents: nil)
        return logFile
    }()

    private nonisolated func writeLogFile(_ text: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(text)\n"
        if let handle = try? FileHandle(forWritingTo: Self.logFileURL) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8) ?? Data())
            handle.closeFile()
        }
    }

    private func appendLog(_ text: String) {
        log += text + "\n"
        writeLogFile(text)
    }

    nonisolated func logAsync(_ text: String) async {
        writeLogFile(text)
        await MainActor.run { self.log += text + "\n" }
    }

    nonisolated func setStepAsync(_ step: PatchStep) async {
        await MainActor.run { self.currentStep = step }
    }

    nonisolated func completeStepAsync(_ step: PatchStep) async {
        await MainActor.run { self.completedSteps.insert(step) }
    }

    private func setStep(_ step: PatchStep) async {
        currentStep = step
    }

    private func completeStep(_ step: PatchStep) async {
        completedSteps.insert(step)
    }
}

enum PatchError: LocalizedError {
    case msg(String)
    var errorDescription: String? {
        switch self { case .msg(let s): return s }
    }
}
