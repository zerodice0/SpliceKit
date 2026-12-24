// Extracts bar features and identifies sections and drops.

import Foundation
import Accelerate

struct BarFeatures {
    var energy: Float
    var centroid: Float

    func distance(to other: BarFeatures) -> Float {
        let de = energy - other.energy
        let dc = centroid - other.centroid
        return sqrtf(de * de + dc * dc)
    }
}

struct Section {
    var startBar: Int
    var endBar: Int          // exclusive
    var startTime: Double
    var endTime: Double
    var meanEnergy: Float
    var meanCentroid: Float
    var label: String = ""
    var group: Int = -1      // repetition group
}

// Cosine similarity between section feature vectors
func sectionSimilarity(_ a: Section, _ b: Section) -> Float {
    let dot = a.meanEnergy * b.meanEnergy + a.meanCentroid * b.meanCentroid
    let magA = sqrtf(a.meanEnergy * a.meanEnergy + a.meanCentroid * a.meanCentroid)
    let magB = sqrtf(b.meanEnergy * b.meanEnergy + b.meanCentroid * b.meanCentroid)
    guard magA > 0 && magB > 0 else { return 0 }
    return dot / (magA * magB)
}

func analyzeSections(samples: [Float], sampleRate: Double, bars: [Double], totalDuration: Double)
    -> (sections: [Section], normEnergy: [Float], maxBarEnergy: Float, drops: [Double]) {
    let sampleCount = samples.count

    // MARK: - Per-Bar Energy Contour

    let barStarts = bars.map { Int($0 * sampleRate) }

    // Compute RMS energy for each bar-length window without changing the reduction order.
    let barEnergy = samples.withUnsafeBufferPointer { samples in
        [Float](unsafeUninitializedCapacity: bars.count) { energy, initialized in
            nonisolated(unsafe) let input = samples.baseAddress!
            nonisolated(unsafe) let output = energy.baseAddress!
            let barsPerJob = 16
            let jobCount = (barStarts.count + barsPerJob - 1) / barsPerJob
            DispatchQueue.concurrentPerform(iterations: jobCount) { job in
                let start = job * barsPerJob
                let end = min(barStarts.count, start + barsPerJob)
                for bi in start..<end {
                    let barStart = barStarts[bi]
                    let barEnd = bi + 1 < barStarts.count ? min(sampleCount, barStarts[bi + 1]) : sampleCount
                    guard barEnd > barStart else {
                        output[bi] = 0
                        continue
                    }
                    var sum: Float = 0
                    for j in barStart..<barEnd { sum += input[j] * input[j] }
                    output[bi] = sqrtf(sum / Float(barEnd - barStart))
                }
            }
            initialized = barStarts.count
        }
    }

    // Normalize bar energy to 0..1
    let maxBarEnergy = barEnergy.max() ?? 1.0
    let minBarEnergy = barEnergy.min() ?? 0.0
    let energyRange = maxBarEnergy - minBarEnergy
    var normEnergy = [Float](repeating: 0, count: bars.count)
    if energyRange > 0 {
        for i in 0..<bars.count {
            normEnergy[i] = (barEnergy[i] - minBarEnergy) / energyRange
        }
    } else {
        for i in 0..<bars.count { normEnergy[i] = 0.5 }
    }

    // MARK: - Spectral Centroid per Bar (via vDSP FFT)

    let fftSize = 2048
    let log2n = vDSP_Length(log2(Double(fftSize)))
    guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
        fail("Failed to create FFT setup")
    }

    // Hann window
    var hannWindow = [Float](repeating: 0, count: fftSize)
    vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

    let fftBins = fftSize / 2
    var windowed = [Float](repeating: 0, count: fftSize)
    var real = [Float](repeating: 0, count: fftBins)
    var imaginary = [Float](repeating: 0, count: fftBins)
    var magnitudes = [Float](repeating: 0, count: fftBins)

    func spectralCentroid(startSample: Int, endSample: Int) -> Float {
        // Take an FFT of the middle chunk of this range
        let midpoint = (startSample + endSample) / 2
        let fftStart = max(0, midpoint - fftSize / 2)
        guard fftStart + fftSize <= sampleCount else { return 0 }

        samples.withUnsafeBufferPointer { samples in
            vDSP_vmul(samples.baseAddress! + fftStart, 1, hannWindow, 1, &windowed, 1, vDSP_Length(fftSize))
        }
        real.withUnsafeMutableBufferPointer { real in
            imaginary.withUnsafeMutableBufferPointer { imaginary in
                var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                windowed.withUnsafeBufferPointer { buf in
                    buf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftBins) { cPtr in
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(fftBins))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(fftBins))
            }
        }

        // Spectral centroid: weighted average of frequencies
        var weightedSum: Float = 0
        var totalMag: Float = 0
        for bin in 1..<(fftSize / 2) {
            let freq = Float(bin) * Float(sampleRate) / Float(fftSize)
            weightedSum += freq * magnitudes[bin]
            totalMag += magnitudes[bin]
        }
        return totalMag > 0 ? weightedSum / totalMag : 0
    }

    // Compute spectral centroid per bar
    let barCentroid = barStarts.indices.map { bi in
        let end = bi + 1 < barStarts.count ? min(sampleCount, barStarts[bi + 1]) : sampleCount
        return spectralCentroid(startSample: barStarts[bi], endSample: end)
    }

    // Normalize centroid to 0..1
    let maxCentroid = barCentroid.max() ?? 1.0
    let minCentroid = barCentroid.min() ?? 0.0
    let centroidRange = maxCentroid - minCentroid
    var normCentroid = [Float](repeating: 0, count: bars.count)
    if centroidRange > 0 {
        for i in 0..<bars.count {
            normCentroid[i] = (barCentroid[i] - minCentroid) / centroidRange
        }
    }

    vDSP_destroy_fftsetup(fftSetup)

    // MARK: - Feature Vector per Bar (energy + centroid)

    var barFeatures = (0..<bars.count).map { BarFeatures(energy: normEnergy[$0], centroid: normCentroid[$0]) }

    // MARK: - Boundary Detection (novelty curve)

    // Compute feature distance between consecutive bars
    var novelty = [Float](repeating: 0, count: bars.count)
    for i in 1..<bars.count {
        novelty[i] = barFeatures[i].distance(to: barFeatures[i - 1])
    }

    // Adaptive threshold: mean + 0.8 * std of novelty values
    let noveltySlice = Array(novelty[1...])
    let noveltyMean = noveltySlice.reduce(0, +) / Float(noveltySlice.count)
    let noveltyVariance = noveltySlice.reduce(0.0 as Float) { $0 + ($1 - noveltyMean) * ($1 - noveltyMean) } / Float(noveltySlice.count)
    let noveltyStd = sqrtf(noveltyVariance)
    let boundaryThreshold = noveltyMean + 0.8 * noveltyStd

    // Find boundary bars (where novelty exceeds threshold)
    var boundaries = [0]  // first bar is always a boundary
    let minSectionBars = 4 // minimum section length

    for i in 1..<bars.count {
        if novelty[i] > boundaryThreshold {
            let lastBoundary = boundaries.last!
            if (i - lastBoundary) >= minSectionBars {
                boundaries.append(i)
            }
        }
    }

    // Ensure we have at least 2 sections for interesting structure
    // If only 1 boundary (bar 0), try a lower threshold
    if boundaries.count < 2 {
        let lowerThreshold = noveltyMean + 0.3 * noveltyStd
        boundaries = [0]
        for i in 1..<bars.count {
            if novelty[i] > lowerThreshold {
                let lastBoundary = boundaries.last!
                if (i - lastBoundary) >= minSectionBars {
                    boundaries.append(i)
                }
            }
        }
    }

    // If still only 1 section, split by energy quartiles
    if boundaries.count < 2 && bars.count >= 8 {
        let quarterLen = bars.count / 4
        boundaries = [0]
        for q in 1..<4 {
            boundaries.append(q * quarterLen)
        }
    }

    // MARK: - Build Sections

    var sections = [Section]()
    for si in 0..<boundaries.count {
        let startBar = boundaries[si]
        let endBar = (si + 1 < boundaries.count) ? boundaries[si + 1] : bars.count
        let startTime = bars[startBar]
        let endTime = (endBar < bars.count) ? bars[endBar] : totalDuration

        // Mean features across the section
        var eSum: Float = 0, cSum: Float = 0
        for bi in startBar..<endBar {
            eSum += normEnergy[bi]
            cSum += normCentroid[bi]
        }
        let count = Float(endBar - startBar)
        sections.append(Section(
            startBar: startBar, endBar: endBar,
            startTime: startTime, endTime: endTime,
            meanEnergy: eSum / count, meanCentroid: cSum / count
        ))
    }

    // MARK: - Repetition Detection (group similar sections)

    // Simple greedy clustering: assign each section to first matching group
    let similarityThreshold: Float = 0.95
    var groupCount = 0
    var groupRepresentative = [Int: Section]()

    for i in 0..<sections.count {
        var assigned = false
        for g in 0..<groupCount {
            if let rep = groupRepresentative[g],
               sectionSimilarity(sections[i], rep) >= similarityThreshold {
                sections[i].group = g
                assigned = true
                break
            }
        }
        if !assigned {
            sections[i].group = groupCount
            groupRepresentative[groupCount] = sections[i]
            groupCount += 1
        }
    }

    // MARK: - Label Sections

    // Compute mean energy per group
    var groupEnergies = [Int: [Float]]()
    for s in sections {
        groupEnergies[s.group, default: []].append(s.meanEnergy)
    }
    var groupMeanEnergy = [Int: Float]()
    for (g, energies) in groupEnergies {
        groupMeanEnergy[g] = energies.reduce(0, +) / Float(energies.count)
    }

    // Sort groups by mean energy (highest first)
    let sortedGroups = groupMeanEnergy.sorted { $0.value > $1.value }

    // Determine overall energy threshold for high/low classification
    let overallMeanEnergy = normEnergy.reduce(0, +) / Float(normEnergy.count)

    // Labeling heuristics
    let highEnergyGroups = sortedGroups.filter { $0.value > overallMeanEnergy + 0.1 }
    let lowEnergyGroups = sortedGroups.filter { $0.value <= overallMeanEnergy - 0.1 }

    // Track which groups get labeled as what
    var groupLabels = [Int: String]()

    // Highest energy recurring group → chorus
    if let chorusGroup = highEnergyGroups.first {
        let count = groupEnergies[chorusGroup.key]?.count ?? 0
        if count >= 2 || highEnergyGroups.count == 1 {
            groupLabels[chorusGroup.key] = "chorus"
        }
    }

    // Second-highest (or lower) recurring group → verse
    for g in sortedGroups {
        if groupLabels[g.key] != nil { continue }
        let count = groupEnergies[g.key]?.count ?? 0
        if count >= 2 {
            groupLabels[g.key] = "verse"
            break
        }
    }

    // Now assign labels to each section
    var chorusCount = 0
    var verseCount = 0
    var bridgeCount = 0

    for i in 0..<sections.count {
        let s = sections[i]
        let isFirst = (i == 0)
        let isLast = (i == sections.count - 1)
        let barCount = s.endBar - s.startBar
        let duration = s.endTime - s.startTime

        // Intro: first section, relatively low energy or short
        if isFirst && (s.meanEnergy < overallMeanEnergy || barCount <= 4) {
            sections[i].label = "intro"
            continue
        }

        // Outro: last section, relatively low energy or short
        if isLast && (s.meanEnergy < overallMeanEnergy || barCount <= 4) {
            sections[i].label = "outro"
            continue
        }

        // Use group label if available
        if let gLabel = groupLabels[s.group] {
            if gLabel == "chorus" {
                chorusCount += 1
                sections[i].label = "chorus\(chorusCount)"
            } else if gLabel == "verse" {
                verseCount += 1
                sections[i].label = "verse\(verseCount)"
            }
            continue
        }

        // Ungrouped high-energy section → chorus (or labeled by energy)
        if s.meanEnergy > overallMeanEnergy + 0.15 {
            chorusCount += 1
            sections[i].label = "chorus\(chorusCount)"
            continue
        }

        // Ungrouped medium-energy section → verse or bridge
        // Bridge: appears once and sits between chorus sections
        let appearsOnce = groupEnergies[s.group]?.count == 1
        if appearsOnce && i > 0 && i < sections.count - 1 {
            bridgeCount += 1
            sections[i].label = bridgeCount == 1 ? "bridge" : "bridge\(bridgeCount)"
        } else {
            verseCount += 1
            sections[i].label = "verse\(verseCount)"
        }
    }

    // Fix: if no labels got "chorus" but we have sections, use energy ranking
    if !sections.contains(where: { $0.label.hasPrefix("chorus") }) && sections.count >= 3 {
        // Find the highest energy section(s) and call them chorus
        let energySorted = sections.enumerated().sorted { $0.element.meanEnergy > $1.element.meanEnergy }
        chorusCount = 0
        for (idx, _) in energySorted.prefix(max(1, sections.count / 3)) {
            if !sections[idx].label.hasPrefix("intro") && !sections[idx].label.hasPrefix("outro") {
                chorusCount += 1
                sections[idx].label = "chorus\(chorusCount)"
            }
        }
    }

    // MARK: - Drop Detection

    // A "drop" is where energy jumps significantly from one bar to the next
    var drops = [Double]()
    for i in 1..<bars.count {
        let prev = normEnergy[max(0, i - 2)..<i].reduce(0, +) / Float(min(i, 2))
        let curr = normEnergy[i]
        // Drop: current bar is > 2x the average of previous 2 bars, and previous was below mean
        if curr > prev * 2.0 && prev < overallMeanEnergy * 0.7 && curr > overallMeanEnergy {
            drops.append(bars[i])
        }
    }

    return (sections, normEnergy, maxBarEnergy, drops)
}
