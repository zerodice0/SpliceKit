// Detects onsets, aligns the beat grid, and estimates beat strengths.

import Foundation

struct BeatGrid {
    let beats: [Double]
    let bars: [Double]
    let bpm: Double
    let beatInterval: Double
    let hopDuration: Double
    let numFrames: Int
    let energy: [Float]

    // MARK: - Downbeat Strengths

    func downbeatStrengths(maxBarEnergy: Float) -> [[String: Any]] {
        // Estimate onset strength per beat using the energy curve
        var beatStrengths = [[String: Any]]()
        for bi in 0..<beats.count {
            let beatTime = beats[bi]
            let frameIdx = Int(beatTime / hopDuration)
            let strength: Float
            if frameIdx >= 0 && frameIdx < numFrames {
                strength = min(1.0, energy[frameIdx] / (maxBarEnergy > 0 ? maxBarEnergy : 1.0))
            } else {
                strength = 0
            }
            let positionInBar = bi % 4  // 0=downbeat, 1,2,3
            beatStrengths.append([
                "time": round(beatTime * 1000) / 1000,
                "strength": round(Double(strength) * 1000) / 1000,
                "position": positionInBar + 1
            ])
        }
        return beatStrengths
    }
}

// MARK: - Beat Detection (same algorithm as beat-detector.swift)

func detectBeats(samples: [Float], sampleRate: Double, totalDuration: Double,
                 sensitivity: Double, minBPM: Double, maxBPM: Double) -> BeatGrid {
    let sampleCount = samples.count

    let hopSize = 512
    let windowSize = 1024
    let hopDuration = Double(hopSize) / sampleRate

    let numFrames = (sampleCount > windowSize) ? (sampleCount - windowSize) / hopSize : 0
    guard numFrames >= 10 else { fail("Audio too short for analysis") }

    // RMS energy per hop window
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

    // Onset detection
    let threshold = 1.3 + (1.0 - sensitivity) * 1.0
    let minOnsetInterval = 60.0 / maxBPM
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
    guard onsets.count >= 4 else { fail("Could not detect enough beats in audio") }

    // Tempo estimation
    var intervals = [Double]()
    for i in 1..<onsets.count {
        let interval = onsets[i] - onsets[i-1]
        if interval > 0.1 && interval < 2.0 { intervals.append(interval) }
    }

    var bestInterval = 0.5
    if !intervals.isEmpty {
        let sorted = intervals.sorted()
        let median = sorted[sorted.count / 2]
        let nearMedian = sorted.filter { abs($0 - median) / median < 0.2 }
        if !nearMedian.isEmpty {
            bestInterval = nearMedian.reduce(0, +) / Double(nearMedian.count)
        }
    }

    var bpm = 60.0 / bestInterval
    while bpm < minBPM && bpm > 0 { bpm *= 2.0 }
    while bpm > maxBPM { bpm /= 2.0 }
    let beatInterval = 60.0 / bpm

    // Grid alignment
    var bestOffset = 0.0
    var bestScore = -1.0
    for s in 0..<20 {
        let testOffset = beatInterval * Double(s) / 20.0
        var score = 0.0
        for onset in onsets {
            var dist = (onset - testOffset).truncatingRemainder(dividingBy: beatInterval)
            if dist > beatInterval / 2 { dist = beatInterval - dist }
            score += 1.0 / (1.0 + dist * 20.0)
        }
        if score > bestScore {
            bestScore = score
            bestOffset = testOffset
        }
    }

    // Beat grid
    var beats = [Double]()
    var t = bestOffset
    while t < totalDuration { beats.append(t); t += beatInterval }

    // Bars (every 4 beats)
    var bars = [Double]()
    for i in stride(from: 0, to: beats.count, by: 4) { bars.append(beats[i]) }

    guard bars.count >= 2 else { fail("Audio too short for structure analysis") }

    return BeatGrid(beats: beats, bars: bars, bpm: bpm, beatInterval: beatInterval,
                    hopDuration: hopDuration, numFrames: numFrames, energy: energy)
}
