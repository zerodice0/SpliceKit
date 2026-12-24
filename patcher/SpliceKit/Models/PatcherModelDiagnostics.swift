// Collects launch diagnostics and shares crash reports and logs with support.

import AppKit

extension PatcherModel {
    /// Bundle the newest Final Cut Pro crash report together with SpliceKit's
    /// own patcher and runtime logs into a single filebin.net bin, then copy
    /// the shareable bin URL to the clipboard. Used by the "Share Logs" button
    /// on the status panel so users can hand one link to support.
    func shareLatestCrashLog() {
        guard !isSharingCrashLog else { return }
        isSharingCrashLog = true
        crashShareMessage = "Uploading logs..."
        errorMessage = nil

        Task {
            let result = await uploadSupportLogs()
            await MainActor.run {
                self.isSharingCrashLog = false
                switch result {
                case .success(let shareURL):
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(shareURL, forType: .string)
                    self.crashShareMessage = "Copied to clipboard: \(shareURL)"
                case .failure(let error):
                    self.crashShareMessage = nil
                    self.errorMessage = "Log share failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private nonisolated func uploadSupportLogs() async -> Result<String, Error> {
        var files: [(url: URL, name: String)] = []

        if let crashURL = latestFCPCrashReportURL() {
            files.append((crashURL, crashURL.lastPathComponent))
        }

        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SpliceKit")
        let logNames = ["splicekit.log", "splicekit.previous.log",
                        "patcher.log", "patcher.previous.log"]
        for name in logNames {
            let url = logsDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                files.append((url, name))
            }
        }

        guard !files.isEmpty else {
            return .failure(PatchError.msg("No crash report or SpliceKit logs found to share."))
        }

        let bin = randomBinID()
        var uploadedCount = 0
        var lastError: Error?

        for file in files {
            let data: Data
            do {
                data = try Data(contentsOf: file.url)
            } catch {
                lastError = error
                continue
            }
            let encoded = file.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.name
            guard let uploadURL = URL(string: "https://filebin.net/\(bin)/\(encoded)") else {
                continue
            }
            var request = URLRequest(url: uploadURL)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(file.name, forHTTPHeaderField: "Filename")
            request.timeoutInterval = 120
            do {
                let (_, response) = try await URLSession.shared.upload(for: request, from: data)
                guard let http = response as? HTTPURLResponse else {
                    lastError = PatchError.msg("Invalid response from filebin.net.")
                    continue
                }
                guard (200...299).contains(http.statusCode) else {
                    lastError = PatchError.msg("filebin.net returned HTTP \(http.statusCode) for \(file.name).")
                    continue
                }
                uploadedCount += 1
            } catch {
                lastError = error
            }
        }

        if uploadedCount == 0 {
            return .failure(lastError ?? PatchError.msg("Upload failed."))
        }
        return .success("https://filebin.net/\(bin)")
    }

    private nonisolated func latestFCPCrashReportURL() -> URL? {
        let fm = FileManager.default
        var newest: (url: URL, modified: Date)?
        for directory in diagnosticReportDirectories() {
            guard let urls = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls {
                let filename = url.lastPathComponent
                guard filename.hasPrefix("Final Cut Pro"),
                      ["ips", "crash", "txt"].contains(url.pathExtension.lowercased()),
                      let modified = fileModificationDate(at: url) else {
                    continue
                }
                if newest == nil || modified > newest!.modified {
                    newest = (url, modified)
                }
            }
        }
        return newest?.url
    }

    private nonisolated func diagnosticReportDirectories() -> [URL] {
        let fm = FileManager.default
        let roots = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports"),
            URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")
        ]

        var directories: [URL] = []
        for root in roots {
            directories.append(root)
            directories.append(root.appendingPathComponent("Retired", isDirectory: true))
        }
        return directories.filter { fm.fileExists(atPath: $0.path) }
    }

    private nonisolated func randomBinID() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var id = "splicekit-"
        for _ in 0..<16 { id.append(alphabet.randomElement()!) }
        return id
    }

    nonisolated func runtimeLogURL(named name: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SpliceKit")
            .appendingPathComponent(name)
    }

    nonisolated func fileModificationDate(at url: URL) -> Date? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]) else {
            return nil
        }
        return values.contentModificationDate
    }

    nonisolated func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private nonisolated func tailOfTextFile(_ url: URL, maxCharacters: Int = 1200) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        if text.count <= maxCharacters {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let start = text.index(text.endIndex, offsetBy: -maxCharacters)
        return String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated func latestCrashReportURL(after launchTime: Date) -> URL? {
        let fm = FileManager.default
        var newestReport: (url: URL, modified: Date)?
        for directory in diagnosticReportDirectories() {
            guard let urls = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls {
                let filename = url.lastPathComponent
                guard filename.hasPrefix("Final Cut Pro"),
                      ["ips", "crash", "txt"].contains(url.pathExtension.lowercased()),
                      let modified = fileModificationDate(at: url),
                      modified >= launchTime.addingTimeInterval(-5) else {
                    continue
                }
                if newestReport == nil || modified > newestReport!.modified {
                    newestReport = (url, modified)
                }
            }
        }
        return newestReport?.url
    }

    private nonisolated func summarizeCrashReport(at url: URL) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "Unable to read crash report."
        }

        let interestingPrefixes = [
            "Process:",
            "Path:",
            "Identifier:",
            "Version:",
            "Date/Time:",
            "Launch Time:",
            "Exception Type:",
            "Termination Reason:",
            "Triggered by Thread:",
            "Thread ",
            "Binary Images:"
        ]
        let keywords = ["CloudContent", "CloudKit", "ImagePlayground", "SIGTRAP", "SpliceKit"]
        var matches: [String] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if interestingPrefixes.contains(where: { line.hasPrefix($0) }) ||
                keywords.contains(where: { line.localizedCaseInsensitiveContains($0) }) {
                matches.append(line)
            }
            if matches.count >= 20 {
                break
            }
        }

        if matches.isEmpty {
            return String(text.prefix(1200)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return matches.joined(separator: "\n")
    }

    func launchDiagnostics(launchTime: Date,
                                   spliceKitLogDateBeforeLaunch: Date?) -> [String] {
        var lines: [String] = []
        let logURL = runtimeLogURL(named: "splicekit.log")
        if let modified = fileModificationDate(at: logURL) {
            lines.append("SpliceKit log mtime after launch check: \(iso8601(modified))")
            let freshnessBaseline = spliceKitLogDateBeforeLaunch ?? launchTime
            if modified <= freshnessBaseline {
                lines.append("SpliceKit log did not change after launch. The injected dylib likely never initialized on this run.")
            } else {
                lines.append("SpliceKit log changed after launch. The injected dylib initialized on this run.")
            }
            if let tail = tailOfTextFile(logURL), !tail.isEmpty {
                lines.append("SpliceKit log tail:\n\(tail)")
            }
        } else {
            lines.append("SpliceKit log not found at \(logURL.path)")
        }

        if let crashURL = latestCrashReportURL(after: launchTime) {
            lines.append("Latest Final Cut Pro crash report: \(crashURL.path)")
            lines.append("Crash summary:\n\(summarizeCrashReport(at: crashURL))")
        } else {
            lines.append("No Final Cut Pro crash report newer than the launch time was found.")
        }

        return lines
    }
}
