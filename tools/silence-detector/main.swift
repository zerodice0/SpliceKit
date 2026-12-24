//
//  silence-detector — Finds silent time ranges in audio/video files.
//
//  Uses AVAssetReader + vDSP (Accelerate) for all-native audio analysis.
//  Two modes:
//    - Fixed threshold: silence = RMS below a given dB level
//    - Adaptive (default): classifies speech vs silence using sliding-window
//      energy variance, so it works across different recording levels.
//
//  SpliceKit uses this to power "delete all silences" in the transcript panel.
//
//  Usage: silence-detector <file> [--threshold auto] [--min-duration 0.5] [--padding 0.08]
//  Output: JSON with silent time ranges to stdout
//

import Foundation

// MARK: - Argument Parsing

var filePath: String?
var thresholdDB: Double? = nil  // nil = auto
var minSilenceDuration = 0.5
var padding = 0.08
var startTime: Double?
var endTime: Double?

var i = 1
let cliArgs = CommandLine.arguments
while i < cliArgs.count {
    let arg = cliArgs[i]
    switch arg {
    case "--threshold":
        i += 1
        if i < cliArgs.count {
            if cliArgs[i] == "auto" {
                thresholdDB = nil
            } else {
                thresholdDB = Double(cliArgs[i])
            }
        }
    case "--min-duration":
        i += 1
        if i < cliArgs.count { minSilenceDuration = Double(cliArgs[i]) ?? 0.5 }
    case "--padding":
        i += 1
        if i < cliArgs.count { padding = Double(cliArgs[i]) ?? 0.08 }
    case "--start":
        i += 1
        if i < cliArgs.count { startTime = Double(cliArgs[i]) }
    case "--end":
        i += 1
        if i < cliArgs.count { endTime = Double(cliArgs[i]) }
    case "--help", "-h":
        print("""
        Usage: silence-detector <file> [options]

        Options:
          --threshold <dB|auto>   RMS threshold in dB, or "auto" for adaptive (default: auto)
          --min-duration <sec>    Minimum silence duration in seconds (default: 0.5)
          --padding <sec>         Padding to keep before/after cuts (default: 0.08)
          --start <sec>           Start analysis at this time (default: file start)
          --end <sec>             End analysis at this time (default: file end)

        Output: JSON to stdout with detected silent time ranges.
        """)
        exit(0)
    default:
        if !arg.hasPrefix("-") {
            filePath = arg
        } else {
            fputs("Unknown option: \(arg)\n", stderr)
            exit(1)
        }
    }
    i += 1
}

guard let path = filePath else {
    fputs("Usage: silence-detector <file> [--threshold auto] [--min-duration 0.5] [--padding 0.08]\n", stderr)
    exit(1)
}

guard FileManager.default.fileExists(atPath: path) else {
    fputs("Error: File not found: \(path)\n", stderr)
    exit(1)
}

guard let result = analyzeAudio(
    filePath: path,
    thresholdDB: thresholdDB,
    minSilenceDuration: minSilenceDuration,
    padding: padding,
    startTime: startTime,
    endTime: endTime
) else {
    exit(1)
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
do {
    let jsonData = try encoder.encode(result)
    print(String(data: jsonData, encoding: .utf8)!)
} catch {
    fputs("Error encoding JSON: \(error)\n", stderr)
    exit(1)
}
