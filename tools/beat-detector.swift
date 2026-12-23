#!/usr/bin/env swift
// beat-detector.swift -- Standalone audio beat/tempo detection tool.
//
// Reads any audio file via AVAssetReader, converts to mono 44.1kHz PCM,
// detects onsets using energy-based peak picking, estimates BPM from
// inter-onset intervals, and quantizes to a beat grid.
//
// Output: JSON with beats, bars (4-beat groups), sections (16-beat groups), and BPM.
// Usage: beat-detector <file_path> [sensitivity] [min_bpm] [max_bpm]

import Foundation
import AVFoundation

guard CommandLine.arguments.count >= 2 else {
    let err: [String: Any] = ["error": "Usage: beat-detector <file_path> [sensitivity] [min_bpm] [max_bpm]"]
    print(String(data: try! JSONSerialization.data(withJSONObject: err), encoding: .utf8)!)
    exit(1)
}

let filePath = CommandLine.arguments[1]
let sensitivity = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2]) ?? 0.5 : 0.5
let minBPM = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[3]) ?? 60.0 : 60.0
let maxBPM = CommandLine.arguments.count > 4 ? Double(CommandLine.arguments[4]) ?? 200.0 : 200.0

func outputJSON(_ dict: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: dict),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

let fileURL = URL(fileURLWithPath: filePath)
guard FileManager.default.fileExists(atPath: filePath) else {
    outputJSON(["error": "File not found: \(filePath)"])
    exit(1)
}

let asset = AVURLAsset(url: fileURL)
let totalDuration = CMTimeGetSeconds(asset.duration)
guard totalDuration > 0 else {
    outputJSON(["error": "Could not determine audio duration"])
    exit(1)
}

guard let reader = try? AVAssetReader(asset: asset) else {
    outputJSON(["error": "Cannot create asset reader"])
    exit(1)
}

let audioTracks = asset.tracks(withMediaType: .audio)
guard !audioTracks.isEmpty else {
    outputJSON(["error": "No audio tracks in file"])
    exit(1)
}

// Decode audio as mono 32-bit float PCM at 44.1kHz for consistent analysis
let outputSettings: [String: Any] = [
    AVFormatIDKey: kAudioFormatLinearPCM,
    AVLinearPCMBitDepthKey: 32,
    AVLinearPCMIsFloatKey: true,
    AVLinearPCMIsBigEndianKey: false,
    AVLinearPCMIsNonInterleaved: false,
    AVSampleRateKey: 44100,
    AVNumberOfChannelsKey: 1
]

let output = AVAssetReaderTrackOutput(track: audioTracks[0], outputSettings: outputSettings)
output.alwaysCopiesSampleData = false
reader.add(output)
guard reader.startReading() else {
    outputJSON(["error": "Could not read audio samples"])
    exit(1)
}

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
    outputJSON(["error": message])
    exit(1)
}

guard !samples.isEmpty else {
    outputJSON(["error": "Could not read audio samples"])
    exit(1)
}

let sampleCount = samples.count
let sampleRate: Double = 44100.0

// --- Onset detection via energy-based peak picking ---
// Slide a 1024-sample window across the audio, computing RMS energy at each hop.
let hopSize = 512
let windowSize = 1024
let hopDuration = Double(hopSize) / sampleRate

let numFrames = (sampleCount > windowSize) ? (sampleCount - windowSize) / hopSize : 0
guard numFrames >= 10 else {
    outputJSON(["error": "Audio too short for beat detection"])
    exit(1)
}

// Compute RMS energy per window
let energy = samples.withUnsafeBufferPointer { samples in
    [Float](unsafeUninitializedCapacity: numFrames) { energy, initialized in
        nonisolated(unsafe) let input = samples.baseAddress!
        nonisolated(unsafe) let output = energy.baseAddress!
        let framesPerJob = 2048
        let jobCount = (numFrames + framesPerJob - 1) / framesPerJob
        // The buffers outlive the synchronous workers, which write disjoint frame ranges.
        DispatchQueue.concurrentPerform(iterations: jobCount) { job in
            let start = job * framesPerJob
            let end = min(numFrames, start + framesPerJob)
            var frame = start
            // Vectorize across frames, preserving the order of additions within each frame.
            while frame + 4 <= end {
                let p = input + frame * hopSize
                var sum = SIMD4<Float>.zero
                for j in 0..<windowSize {
                    let s = SIMD4(p[j], p[j + hopSize], p[j + 2 * hopSize], p[j + 3 * hopSize])
                    sum += s * s
                }
                for lane in 0..<4 { output[frame + lane] = sqrtf(sum[lane] / Float(windowSize)) }
                frame += 4
            }
            while frame < end {
                let p = input + frame * hopSize
                var sum: Float = 0
                for j in 0..<windowSize { sum += p[j] * p[j] }
                output[frame] = sqrtf(sum / Float(windowSize))
                frame += 1
            }
        }
        initialized = numFrames
    }
}

let avgWindow = max(4, Int(0.5 / hopDuration))

// An onset is a local peak that exceeds the local average by a threshold factor.
// Higher sensitivity = lower threshold = more onsets detected.
let threshold = 1.3 + (1.0 - sensitivity) * 1.0
let minOnsetInterval = 60.0 / maxBPM  // reject onsets closer than the fastest allowed tempo
var onsets = [Double]()
var lastOnsetTime = -999.0

for i in 1..<(numFrames - 1) {
    guard energy[i] > energy[i-1] && energy[i] > energy[i+1] else { continue }
    let t = Double(i * hopSize) / sampleRate
    guard (t - lastOnsetTime) >= minOnsetInterval else { continue }

    let start = max(0, i - avgWindow)
    let end = min(numFrames, i + avgWindow)
    var sum: Float = 0
    for j in start..<end { sum += energy[j] }
    if energy[i] > (sum / Float(end - start)) * Float(threshold) {
        onsets.append(t)
        lastOnsetTime = t
    }
}

guard onsets.count >= 4 else {
    outputJSON(["error": "Could not detect enough beats in audio"])
    exit(1)
}

// --- Tempo estimation ---
// Collect inter-onset intervals, take the median, and average nearby values
// to get a robust beat period estimate.
var intervals = [Double]()
for i in 1..<onsets.count {
    let interval = onsets[i] - onsets[i-1]
    if interval > 0.1 && interval < 2.0 {  // filter out outliers
        intervals.append(interval)
    }
}

var bestInterval = 0.5
if !intervals.isEmpty {
    let sorted = intervals.sorted()
    let median = sorted[sorted.count / 2]
    // Average intervals within 20% of the median for stability
    let nearMedian = sorted.filter { abs($0 - median) / median < 0.2 }
    if !nearMedian.isEmpty {
        bestInterval = nearMedian.reduce(0, +) / Double(nearMedian.count)
    }
}

// Octave-fold the BPM into the requested range (e.g. 120 vs 60 vs 240)
var bpm = 60.0 / bestInterval
while bpm < minBPM && bpm > 0 { bpm *= 2.0 }
while bpm > maxBPM { bpm /= 2.0 }
let beatInterval = 60.0 / bpm

// --- Grid alignment ---
// Try 20 phase offsets and pick the one where onsets land closest to grid lines.
// This aligns the beat grid to the actual transients in the audio.
var bestOffset = 0.0
var bestScore = -1.0
for s in 0..<20 {
    let testOffset = beatInterval * Double(s) / 20.0
    var score = 0.0
    for onset in onsets {
        var dist = (onset - testOffset).truncatingRemainder(dividingBy: beatInterval)
        if dist > beatInterval / 2 { dist = beatInterval - dist }
        score += 1.0 / (1.0 + dist * 20.0)  // inverse-distance weighting
    }
    if score > bestScore {
        bestScore = score
        bestOffset = testOffset
    }
}

// Generate the evenly-spaced beat grid from the aligned offset
var beats = [Double]()
var t = bestOffset
while t < totalDuration {
    beats.append(t)
    t += beatInterval
}

// Bars = every 4 beats (assuming 4/4 time), sections = every 16 beats
var bars = [Double]()
for i in stride(from: 0, to: beats.count, by: 4) {
    bars.append(beats[i])
}

var sections = [Double]()
for i in stride(from: 0, to: beats.count, by: 16) {
    sections.append(beats[i])
}

let result: [String: Any] = [
    "beats": beats,
    "bars": bars,
    "sections": sections,
    "bpm": round(bpm * 10.0) / 10.0,
    "beatInterval": beatInterval,
    "beatCount": beats.count,
    "barCount": bars.count,
    "sectionCount": sections.count,
    "duration": totalDuration,
    "onsetCount": onsets.count,
    "filePath": filePath
]

outputJSON(result)
