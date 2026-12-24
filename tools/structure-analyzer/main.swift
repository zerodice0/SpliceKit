// structure-analyzer -- Song structure analysis + beat detection.
//
// Analyzes any audio file to detect:
//   - Beats, bars, BPM (same onset algorithm as beat-detector.swift)
//   - Song structure: intro, verse, chorus, bridge, outro, drop
//   - Per-bar energy contour
//   - Drop points (sudden energy spikes)
//
// Uses energy contour + spectral features (via vDSP FFT) to segment
// the song into sections, then labels them by energy level, position,
// and repetition.
//
// Output: JSON with structure, beats, bars, bpm, energy, drops.
// Usage:  structure-analyzer <file_path> [sensitivity] [min_bpm] [max_bpm]

import Foundation
import AVFoundation

// MARK: - Args

guard CommandLine.arguments.count >= 2 else {
    let err: [String: Any] = ["error": "Usage: structure-analyzer <file_path> [sensitivity] [min_bpm] [max_bpm]"]
    print(String(data: try! JSONSerialization.data(withJSONObject: err), encoding: .utf8)!)
    exit(1)
}

let filePath = CommandLine.arguments[1]
let sensitivity = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2]) ?? 0.5 : 0.5
let minBPM = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[3]) ?? 60.0 : 60.0
let maxBPM = CommandLine.arguments.count > 4 ? Double(CommandLine.arguments[4]) ?? 200.0 : 200.0

func outputJSON(_ dict: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

func fail(_ msg: String) -> Never {
    outputJSON(["error": msg])
    exit(1)
}

// MARK: - Read Audio

let fileURL = URL(fileURLWithPath: filePath)
guard FileManager.default.fileExists(atPath: filePath) else { fail("File not found: \(filePath)") }

let asset = AVURLAsset(url: fileURL)
let totalDuration = CMTimeGetSeconds(asset.duration)
guard totalDuration > 0 else { fail("Could not determine audio duration") }
guard let reader = try? AVAssetReader(asset: asset) else { fail("Cannot create asset reader") }

let audioTracks = asset.tracks(withMediaType: .audio)
guard !audioTracks.isEmpty else { fail("No audio tracks in file") }

let sampleRate: Double = 44100.0
let outputSettings: [String: Any] = [
    AVFormatIDKey: kAudioFormatLinearPCM,
    AVLinearPCMBitDepthKey: 32,
    AVLinearPCMIsFloatKey: true,
    AVLinearPCMIsBigEndianKey: false,
    AVLinearPCMIsNonInterleaved: false,
    AVSampleRateKey: sampleRate,
    AVNumberOfChannelsKey: 1
]

let output = AVAssetReaderTrackOutput(track: audioTracks[0], outputSettings: outputSettings)
output.alwaysCopiesSampleData = false
reader.add(output)
guard reader.startReading() else { fail("Could not read audio samples") }

var samples = [Float]()
while let sampleBuffer = output.copyNextSampleBuffer() {
    guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
    var contiguousLength = 0, length = 0
    var dataPointer: UnsafeMutablePointer<Int8>?
    CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: &contiguousLength,
                                totalLengthOut: &length, dataPointerOut: &dataPointer)
    let count = length / MemoryLayout<Float>.stride
    guard let dataPointer, count > 0 else { continue }
    if contiguousLength == length {
        samples.append(contentsOf: UnsafeBufferPointer(
            start: UnsafeRawPointer(dataPointer).assumingMemoryBound(to: Float.self), count: count))
    } else {
        let buffer = [Float](unsafeUninitializedCapacity: count) { storage, initialized in
            if CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: count * MemoryLayout<Float>.stride,
                                          destination: storage.baseAddress!) == kCMBlockBufferNoErr {
                initialized = count
            }
        }
        samples.append(contentsOf: buffer)
    }
    withExtendedLifetime(blockBuffer) {}
}
guard reader.status == .completed else {
    let message = "Could not read audio samples: \(reader.error?.localizedDescription ?? "unknown")"
    fputs("Error: \(message)\n", stderr)
    fail(message)
}
guard !samples.isEmpty else { fail("Could not read audio samples") }

let beatGrid = detectBeats(samples: samples, sampleRate: sampleRate, totalDuration: totalDuration,
                           sensitivity: sensitivity, minBPM: minBPM, maxBPM: maxBPM)
let bars = beatGrid.bars
let beats = beatGrid.beats
let bpm = beatGrid.bpm
let beatInterval = beatGrid.beatInterval
let (sections, normEnergy, maxBarEnergy, drops) = analyzeSections(
    samples: samples, sampleRate: sampleRate, bars: bars, totalDuration: totalDuration
)
let beatStrengths = beatGrid.downbeatStrengths(maxBarEnergy: maxBarEnergy)

// MARK: - Build Output

var structureOut = [[String: Any]]()
for s in sections {
    structureOut.append([
        "label": s.label,
        "start": round(s.startTime * 1000) / 1000,
        "end": round(s.endTime * 1000) / 1000,
        "duration": round((s.endTime - s.startTime) * 1000) / 1000,
        "bars": s.endBar - s.startBar,
        "energy": round(Double(s.meanEnergy) * 1000) / 1000
    ])
}

var energyContour = [[String: Any]]()
for i in 0..<bars.count {
    energyContour.append([
        "bar": i,
        "time": round(bars[i] * 1000) / 1000,
        "energy": round(Double(normEnergy[i]) * 1000) / 1000
    ])
}

let result: [String: Any] = [
    "structure": structureOut,
    "beats": beats.map { round($0 * 1000) / 1000 },
    "bars": bars.map { round($0 * 1000) / 1000 },
    "bpm": round(bpm * 10) / 10,
    "beatInterval": round(beatInterval * 10000) / 10000,
    "beatCount": beats.count,
    "barCount": bars.count,
    "sectionCount": sections.count,
    "duration": round(totalDuration * 1000) / 1000,
    "drops": drops.map { round($0 * 1000) / 1000 },
    "beatStrengths": beatStrengths,
    "energyContour": energyContour,
    "filePath": filePath
]

outputJSON(result)
