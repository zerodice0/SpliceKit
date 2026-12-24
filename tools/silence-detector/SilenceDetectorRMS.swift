// Reads audio, filters low frequencies, and computes RMS measurements.

import AVFoundation
import Accelerate
import Foundation

// MARK: - High-pass filter
// Removes low-frequency room tone / HVAC rumble that would throw off silence detection.

/// 2nd-order Butterworth high-pass filter coefficients (Q = 0.7071 for flat passband).
func highPassCoefficients(cutoff: Double, sampleRate: Double) -> [Double] {
    let w0 = 2.0 * Double.pi * cutoff / sampleRate
    let alpha = sin(w0) / (2.0 * 0.7071) // Q = 0.7071 for Butterworth
    let cosW0 = cos(w0)
    let a0 = 1.0 + alpha
    // biquad coefficients: b0, b1, b2, a1, a2 (normalized by a0)
    let b0 = ((1.0 + cosW0) / 2.0) / a0
    let b1 = (-(1.0 + cosW0)) / a0
    let b2 = ((1.0 + cosW0) / 2.0) / a0
    let a1 = (-2.0 * cosW0) / a0
    let a2 = (1.0 - alpha) / a0
    return [b0, b1, b2, a1, a2]
}

/// Apply high-pass filter in-place using a manual biquad (Direct Form I).
func applyHighPass(samples: UnsafeMutablePointer<Float>, count: Int, cutoff: Double, sampleRate: Double) {
    let c = highPassCoefficients(cutoff: cutoff, sampleRate: sampleRate)
    var coeffs: [Double] = c
    // Direct Form I: y[n] = b0*x[n] + b1*x[n-1] + b2*x[n-2] - a1*y[n-1] - a2*y[n-2]
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    let b0 = Float(c[0]), b1 = Float(c[1]), b2 = Float(c[2])
    let a1 = Float(c[3]), a2 = Float(c[4])
    for i in 0..<count {
        let x0 = samples[i]
        let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        samples[i] = y0
        x2 = x1; x1 = x0
        y2 = y1; y1 = y0
    }
}

// MARK: - Read audio RMS values

/// Read audio from a file and compute RMS energy for each chunk (~93ms at 4096/44100).
/// Returns an array of (timestamp, RMS) pairs for the analysis pipeline.
func readRMSValues(
    filePath: String,
    startTime: Double?,
    endTime: Double?,
    chunkSize: Int = 4096
) -> (rmsValues: [(time: Double, rms: Float)], totalDuration: Double)? {
    let url = URL(fileURLWithPath: filePath)
    let asset = AVURLAsset(url: url)

    let semaphore = DispatchSemaphore(value: 0)
    var audioTrack: AVAssetTrack?
    asset.loadTracks(withMediaType: .audio) { tracks, error in
        audioTrack = tracks?.first
        semaphore.signal()
    }
    semaphore.wait()

    guard let track = audioTrack else {
        fputs("Error: No audio track found in \(filePath)\n", stderr)
        return nil
    }

    let totalDuration = CMTimeGetSeconds(asset.duration)

    let reader: AVAssetReader
    do {
        reader = try AVAssetReader(asset: asset)
    } catch {
        fputs("Error creating AVAssetReader: \(error)\n", stderr)
        return nil
    }

    // Optionally restrict analysis to a subrange of the file
    if let start = startTime {
        let end = endTime ?? totalDuration
        reader.timeRange = CMTimeRange(
            start: CMTimeMakeWithSeconds(start, preferredTimescale: 44100),
            end: CMTimeMakeWithSeconds(end, preferredTimescale: 44100)
        )
    }

    // Decode to mono 32-bit float PCM at 44.1kHz for consistent analysis
    let outputSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false,
        AVSampleRateKey: 44100,
        AVNumberOfChannelsKey: 1
    ]

    let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
    output.alwaysCopiesSampleData = false
    reader.add(output)

    guard reader.startReading() else {
        fputs("Error starting reader: \(reader.error?.localizedDescription ?? "unknown")\n", stderr)
        return nil
    }

    let sampleRate: Double = 44100.0
    var rmsValues: [(time: Double, rms: Float)] = []
    var totalSamplesProcessed = 0
    let analysisStartTime = startTime ?? 0.0

    // AVAssetReader may return buffers smaller than our chunk size,
    // so we accumulate samples and process in full chunks.
    var accumulator = [Float]()

    while let sampleBuffer = output.copyNextSampleBuffer() {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        let floatCount = length / MemoryLayout<Float>.size
        guard floatCount > 0 else { continue }

        var dataPointer: UnsafeMutablePointer<Int8>?
        var lengthAtOffset: Int = 0
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: nil, dataPointerOut: &dataPointer)
        guard status == kCMBlockBufferNoErr, let rawPtr = dataPointer else { continue }

        rawPtr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
            accumulator.append(contentsOf: UnsafeBufferPointer(start: floatPtr, count: floatCount))
        }

        // Process complete chunks from accumulator
        while accumulator.count >= chunkSize {
            accumulator.withUnsafeBufferPointer { buf in
                var rms: Float = 0
                vDSP_rmsqv(buf.baseAddress!, 1, &rms, vDSP_Length(chunkSize))
                let timeSeconds = analysisStartTime + Double(totalSamplesProcessed) / sampleRate
                rmsValues.append((time: timeSeconds, rms: rms))
            }
            accumulator.removeFirst(chunkSize)
            totalSamplesProcessed += chunkSize
        }
    }

    guard reader.status == .completed else {
        fputs("Error reading audio samples: \(reader.error?.localizedDescription ?? "unknown")\n", stderr)
        return nil
    }

    return (rmsValues, totalDuration)
}
