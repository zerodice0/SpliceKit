// Classifies speech and extracts silent ranges from RMS measurements.

import Foundation

// MARK: - Types

struct SilentRange: Codable {
    let start: Double
    let end: Double
    let duration: Double
}

struct AnalysisResult: Codable {
    let filePath: String
    let totalDuration: Double
    let silentRanges: [SilentRange]
    let analysisRange: AnalysisRange?
    let settings: Settings

    struct AnalysisRange: Codable {
        let start: Double
        let end: Double
    }
    struct Settings: Codable {
        let thresholdDB: Double
        let computedThresholdDB: Double?
        let noiseFloorDB: Double?
        let speechLevelDB: Double?
        let minSilenceDuration: Double
        let padding: Double
        let chunkSizeMs: Double
    }
}

// MARK: - Adaptive threshold using energy variance
//
// The key insight: speech has *varying* energy (words, pauses, emphasis),
// while silence/room tone has *constant* energy. We detect this by computing
// the variance of dB values in a sliding window. High variance = speech.

/// Classify each chunk as speech or silence using sliding window energy variance.
func classifySpeechSilence(
    rmsValues: [(time: Double, rms: Float)],
    windowChunks: Int = 8  // ~0.75s window at 4096/44100
) -> (isSpeech: [Bool], noiseFloorDB: Double, speechDB: Double) {
    let count = rmsValues.count
    guard count > windowChunks else { return (Array(repeating: false, count: count), -96, -96) }

    // Convert to dB for perceptually meaningful variance calculation
    let dbValues = rmsValues.map { $0.rms > 0 ? 20.0 * log10(Double($0.rms)) : -96.0 }

    // Compute sliding window variance of dB values
    var variances = [Double](repeating: 0, count: count)
    let half = windowChunks / 2
    for i in 0..<count {
        let lo = max(0, i - half)
        let hi = min(count - 1, i + half)
        let n = hi - lo + 1
        var sum = 0.0, sumSq = 0.0
        for j in lo...hi {
            sum += dbValues[j]
            sumSq += dbValues[j] * dbValues[j]
        }
        let mean = sum / Double(n)
        variances[i] = sumSq / Double(n) - mean * mean
    }

    // Threshold: chunks with variance above median*0.3 have enough fluctuation to be speech.
    // The 0.5 floor prevents false positives in very quiet content.
    let sortedVar = variances.sorted()
    let medianVar = sortedVar[count / 2]
    let varThreshold = max(medianVar * 0.3, 0.5)

    var isSpeech = variances.map { $0 > varThreshold }

    // Smooth: fill small gaps in speech (< 3 chunks ~ 0.28s) to avoid choppy cuts
    for i in 0..<count {
        if !isSpeech[i] {
            let lookback = max(0, i - 3)
            let lookahead = min(count - 1, i + 3)
            let backSpeech = (lookback..<i).contains(where: { isSpeech[$0] })
            let aheadSpeech = i + 1 <= lookahead && (i+1...lookahead).contains(where: { isSpeech[$0] })
            if backSpeech && aheadSpeech { isSpeech[i] = true }
        }
    }

    // Also mark as speech if the absolute level is well above the noise floor
    let sortedDB = dbValues.sorted()
    let noiseFloor = sortedDB[max(0, count / 10)]      // 10th percentile = noise floor
    let speechLevel = sortedDB[min(count - 1, count * 8 / 10)]  // 80th percentile = speech

    // If a chunk is > noise floor + 70% of dynamic range, it's definitely speech
    let highLevelThreshold = noiseFloor + (speechLevel - noiseFloor) * 0.7
    for i in 0..<count {
        if dbValues[i] > highLevelThreshold { isSpeech[i] = true }
    }

    return (isSpeech, noiseFloor, speechLevel)
}

// MARK: - Find silent ranges from RMS values

/// Convert RMS measurements into discrete silent time ranges.
/// Applies minimum duration filtering and padding to avoid cutting into speech.
func findSilentRanges(
    rmsValues: [(time: Double, rms: Float)],
    thresholdLinear: Float,
    minSilenceDuration: Double,
    padding: Double,
    totalDuration: Double,
    startTime: Double?
) -> [SilentRange] {
    var silentRanges: [SilentRange] = []
    var currentSilenceStart: Double? = nil

    for (time, rms) in rmsValues {
        if rms <= thresholdLinear {
            if currentSilenceStart == nil {
                currentSilenceStart = time
            }
        } else {
            if let silStart = currentSilenceStart {
                let silDuration = time - silStart
                if silDuration >= minSilenceDuration {
                    // Inset by padding to keep a small buffer of silence around cuts
                    let paddedStart = silStart + padding
                    let paddedEnd = time - padding
                    if paddedEnd > paddedStart {
                        silentRanges.append(SilentRange(
                            start: paddedStart, end: paddedEnd,
                            duration: paddedEnd - paddedStart
                        ))
                    }
                }
                currentSilenceStart = nil
            }
        }
    }

    // Handle trailing silence (file ends during a silent period)
    if let silStart = currentSilenceStart {
        let endSeconds = rmsValues.last?.time ?? (startTime ?? 0.0)
        let silDuration = endSeconds - silStart
        if silDuration >= minSilenceDuration {
            let paddedStart = silStart + padding
            let paddedEnd = endSeconds - padding
            if paddedEnd > paddedStart {
                silentRanges.append(SilentRange(
                    start: paddedStart, end: paddedEnd,
                    duration: paddedEnd - paddedStart
                ))
            }
        }
    }

    return silentRanges
}

// MARK: - Main analysis

/// Orchestrates the full analysis pipeline: read audio -> classify -> extract ranges.
func analyzeAudio(
    filePath: String,
    thresholdDB: Double?,  // nil = auto (adaptive mode)
    minSilenceDuration: Double,
    padding: Double,
    startTime: Double?,
    endTime: Double?
) -> AnalysisResult? {
    guard let (rmsValues, totalDuration) = readRMSValues(
        filePath: filePath, startTime: startTime, endTime: endTime
    ) else { return nil }

    guard !rmsValues.isEmpty else {
        fputs("Error: No audio data read\n", stderr)
        return nil
    }

    let sampleRate: Double = 44100.0
    let chunkSize = 4096
    let chunkMs = Double(chunkSize) / sampleRate * 1000.0

    var noiseFloorDB: Double? = nil
    var speechDB: Double? = nil
    var computedDB: Double? = nil
    let effectiveDB: Double
    let silentRanges: [SilentRange]

    if let manualDB = thresholdDB {
        // Fixed threshold mode -- user specified an exact dB level
        let thresholdLinear = Float(pow(10.0, manualDB / 20.0))
        effectiveDB = manualDB
        silentRanges = findSilentRanges(
            rmsValues: rmsValues,
            thresholdLinear: thresholdLinear,
            minSilenceDuration: minSilenceDuration,
            padding: padding,
            totalDuration: totalDuration,
            startTime: startTime
        )
    } else {
        // Adaptive mode: use energy variance to classify speech vs silence
        let (isSpeech, noise, speech) = classifySpeechSilence(rmsValues: rmsValues)
        noiseFloorDB = noise
        speechDB = speech
        // Place the threshold at 35% of the dynamic range above the noise floor
        effectiveDB = noise + (speech - noise) * 0.35
        computedDB = effectiveDB
        fputs("Adaptive: noise=\(String(format: "%.1f", noise)) dB, speech=\(String(format: "%.1f", speech)) dB\n", stderr)

        // Convert boolean classification to time ranges
        var ranges: [SilentRange] = []
        var silenceStart: Double? = nil
        for i in 0..<rmsValues.count {
            let time = rmsValues[i].time
            if !isSpeech[i] {
                if silenceStart == nil { silenceStart = time }
            } else {
                if let start = silenceStart {
                    let dur = time - start
                    if dur >= minSilenceDuration {
                        let ps = start + padding
                        let pe = time - padding
                        if pe > ps { ranges.append(SilentRange(start: ps, end: pe, duration: pe - ps)) }
                    }
                    silenceStart = nil
                }
            }
        }
        // Trailing silence
        if let start = silenceStart, let lastTime = rmsValues.last?.time {
            let dur = lastTime - start
            if dur >= minSilenceDuration {
                let ps = start + padding
                let pe = lastTime - padding
                if pe > ps { ranges.append(SilentRange(start: ps, end: pe, duration: pe - ps)) }
            }
        }
        silentRanges = ranges
    }

    var analysisRange: AnalysisResult.AnalysisRange? = nil
    if let start = startTime {
        analysisRange = .init(start: start, end: endTime ?? totalDuration)
    }

    return AnalysisResult(
        filePath: filePath,
        totalDuration: totalDuration,
        silentRanges: silentRanges,
        analysisRange: analysisRange,
        settings: .init(
            thresholdDB: effectiveDB,
            computedThresholdDB: computedDB,
            noiseFloorDB: noiseFloorDB,
            speechLevelDB: speechDB,
            minSilenceDuration: minSilenceDuration,
            padding: padding,
            chunkSizeMs: chunkMs
        )
    )
}
