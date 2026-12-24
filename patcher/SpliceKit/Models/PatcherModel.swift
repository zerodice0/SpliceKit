// PatcherModel.swift -- Core model for the SpliceKit GUI patcher.
// Drives the wizard-style UI and locates the stock Final Cut Pro application.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Types

enum InstallState: Equatable {
    case notInstalled       // No modded FCP found
    case current            // Installed, framework version matches patcher's build
    case updateAvailable    // SpliceKit framework version differs from patcher's build
    case fcpUpdateAvailable // Stock FCP version changed since modded copy was made
    case unknown
}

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

/// The three panels of the wizard-style patcher UI.
enum WizardPanel: Int {
    case welcome
    case patching
    case complete
}

enum PatchError: LocalizedError {
    case msg(String)
    /// User-prerequisite failure (e.g. Xcode CLT not installed, license not accepted).
    /// Surfaces to the user normally but does NOT report to Sentry — these are
    /// expected setup steps, not SpliceKit bugs.
    case userPrereq(String)
    var errorDescription: String? {
        switch self {
        case .msg(let s): return s
        case .userPrereq(let s): return s
        }
    }
    var isUserPrereq: Bool {
        if case .userPrereq = self { return true }
        return false
    }
}

// MARK: - Patcher Log File
//
// Writes to ~/Library/Logs/SpliceKit/patcher.log so we have a persistent record
// of every patch attempt — even if FCP crashes on launch and the dylib never loads.

private let patcherLogURL: URL = {
    let logDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SpliceKit")
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    let logFile = logDir.appendingPathComponent("patcher.log")
    // Rotate: keep one previous log
    let prev = logDir.appendingPathComponent("patcher.previous.log")
    try? FileManager.default.removeItem(at: prev)
    try? FileManager.default.moveItem(at: logFile, to: prev)
    FileManager.default.createFile(atPath: logFile.path, contents: nil)
    return logFile
}()

private func patcherLogWrite(_ text: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(timestamp)] \(text)\n"
    if let handle = try? FileHandle(forWritingTo: patcherLogURL) {
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8) ?? Data())
        handle.closeFile()
    }
    PatcherSentry.addBreadcrumb(text)
}

// MARK: - Model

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
    @Published var currentPanel: WizardPanel = .welcome
    @Published var isSharingCrashLog = false
    @Published var crashShareMessage: String?
    @Published var isLaunchInProgress = false
    @Published var isModdedFCPRunning = false

    var isLaunchRequestPending = false
    var launchedFCPRunningApp: NSRunningApplication?
    var launchedFCPTerminationObserver: NSObjectProtocol?
    var launchMonitorTask: Task<Void, Never>?

    static let standardApp = "/Applications/Final Cut Pro.app"
    static let creatorStudioApp = "/Applications/Final Cut Pro Creator Studio.app"

    @Published var sourceApp: String   // path to the stock FCP.app
    let destDir: String                // ~/Applications/SpliceKit/
    var moddedApp: String { destDir + "/" + (sourceApp as NSString).lastPathComponent }
    let repoDir: String                // where SpliceKit sources live

    /// Which FCP editions are installed (standard, Creator Studio, or auto-discovered)
    var availableEditions: [(label: String, path: String)] {
        var editions: [(String, String)] = []
        let knownPaths: Set<String> = [Self.standardApp, Self.creatorStudioApp]
        if FileManager.default.fileExists(atPath: Self.standardApp) {
            editions.append(("Final Cut Pro", Self.standardApp))
        }
        if FileManager.default.fileExists(atPath: Self.creatorStudioApp) {
            editions.append(("Final Cut Pro Creator Studio", Self.creatorStudioApp))
        }
        // Include user-browsed or auto-discovered path if not already listed
        if !knownPaths.contains(sourceApp) && FileManager.default.fileExists(atPath: sourceApp + "/Contents/Info.plist") {
            let name = (sourceApp as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
            editions.append((name, sourceApp))
        }
        return editions
    }

    var hasBothEditions: Bool { availableEditions.count > 1 }

    /// True when sourceApp points to an existing FCP bundle (standard path or user-browsed).
    var fcpFound: Bool { FileManager.default.fileExists(atPath: sourceApp + "/Contents/Info.plist") }

    var canLaunchFCP: Bool {
        guard status != .updateAvailable else { return false }
        guard !isPatching else { return false }
        guard !isLaunchInProgress else { return false }
        guard !isModdedFCPRunning else { return false }
        return true
    }

    func switchEdition(to path: String) {
        sourceApp = path
        fcpVersion = ""
        checkStatus()
    }

    /// Open a file browser so the user can locate Final Cut Pro manually.
    func browseForFCP() {
        let panel = NSOpenPanel()
        panel.title = "Locate Final Cut Pro"
        panel.message = "Select your Final Cut Pro application"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        guard panel.runModal() == .OK, let url = panel.url else { return }

        // Validate it's actually Final Cut Pro
        let plistPath = url.appendingPathComponent("Contents/Info.plist").path
        let bundleID = shell("/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' '\(plistPath)' 2>/dev/null")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleName = shell("/usr/libexec/PlistBuddy -c 'Print :CFBundleName' '\(plistPath)' 2>/dev/null")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard bundleID == "com.apple.FinalCut" || bundleName.contains("Final Cut") else {
            errorMessage = "The selected app does not appear to be Final Cut Pro."
            return
        }

        errorMessage = nil
        sourceApp = url.path
        fcpVersion = ""
        checkStatus()
    }

    /// Use Spotlight to find Final Cut Pro anywhere on the system.
    private static func findFCPViaSpotlight() -> String? {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["kMDItemCFBundleIdentifier == 'com.apple.FinalCut'"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let paths = (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n")
            .map(String.init)
        // Prefer paths in /Applications, skip any in ~/Applications/SpliceKit (our modded copy)
        let spliceKitDir = NSHomeDirectory() + "/Applications/SpliceKit"
        return paths.first { $0.hasPrefix("/Applications/") }
            ?? paths.first { !$0.hasPrefix(spliceKitDir) }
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
        // repoDir points to the app bundle's Resources, which contains the pre-built
        // dylib and tools that get copied into the modded FCP during patching.
        repoDir = Bundle.main.resourcePath ?? NSHomeDirectory() + "/Library/Caches/SpliceKit"

        // Defer shell calls -- waitUntilExit pumps the run loop, which crashes
        // if called during SwiftUI view graph initialization.
        DispatchQueue.main.async { [self] in
            // Search for FCP via Spotlight if not at standard paths
            if !fcpFound, let found = Self.findFCPViaSpotlight() {
                sourceApp = found
            }
            checkStatus()
            if status != .notInstalled && status != .unknown {
                currentPanel = .complete
            }
        }
    }

    func appendLog(_ text: String) {
        log += text + "\n"
        patcherLogWrite(text)
    }

    nonisolated func logAsync(_ text: String) async {
        patcherLogWrite(text)
        await MainActor.run { self.log += text + "\n" }
    }
}
