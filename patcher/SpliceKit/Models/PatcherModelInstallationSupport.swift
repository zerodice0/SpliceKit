// Deploys tools, applies defaults, and tracks installation progress.

import CoreFoundation
import Foundation

extension PatcherModel {
    func deployTools(to toolsDir: String,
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

    nonisolated func setStepAsync(_ step: PatchStep) async {
        PatcherSentry.addBreadcrumb(step.rawValue,
                                    category: "patch.step",
                                    data: ["step": step.rawValue])
        await MainActor.run { self.currentStep = step }
    }

    nonisolated func completeStepAsync(_ step: PatchStep) async {
        PatcherSentry.addBreadcrumb("Completed \(step.rawValue)",
                                    category: "patch.step",
                                    data: ["step": step.rawValue, "status": "completed"])
        await MainActor.run { _ = self.completedSteps.insert(step) }
    }
}
