import Foundation
import Accelerate
import AVFoundation

/// On-device speaker differentiation for v1.
///
/// IMPORTANT, honest scope: iOS has no public on-device diarization API.
/// Apple's Speech framework returns words and timestamps, not speakers.
/// This diarizer is the strongest fully-on-device fallback: for every
/// transcript segment it extracts a small voice-feature vector from the
/// recorded audio (pitch, pitch spread, spectral centroid/bandwidth,
/// band-energy ratios, zero-crossing rate, energy), z-normalizes the
/// vectors within the session, and clusters them with a greedy
/// leader-follower cosine-distance clusterer. Similar voices get the
/// same "Speaker N" label.
///
/// What that means in practice: it separates clearly different voices
/// (e.g. a deep voice vs a higher voice) well. It can merge two similar
/// voices or split one voice that changes a lot (shouting vs mumbling).
/// Blake can rename speakers and merge a wrongly-split speaker in the
/// UI, which rewrites the labels here.
enum Diarizer {

    struct SegmentSpan {
        var start: Double
        var end: Double
    }

    private static let fftSize = 1024

    /// Assigns a speaker cluster index to every span. Returns one index
    /// per span (same order). Segments shorter than ~0.35s inherit the
    /// previous segment's speaker because their features are unreliable.
    /// Audio is read from disk one segment at a time, so memory stays
    /// flat even for multi-hour sessions.
    static func assignSpeakers(fileURL: URL, spans: [SegmentSpan]) -> [Int] {
        guard !spans.isEmpty else { return [] }
        guard let file = try? AVAudioFile(forReading: fileURL) else {
            return [Int](repeating: 0, count: spans.count)
        }
        let sampleRate = file.processingFormat.sampleRate

        var features: [[Double]?] = []
        features.reserveCapacity(spans.count)
        for span in spans {
            features.append(featureVector(file: file, sampleRate: sampleRate,
                                          start: span.start, end: span.end))
        }

        // Z-normalize each dimension across the segments that have features.
        let valid = features.compactMap { $0 }
        guard valid.count >= 2 else {
            return [Int](repeating: 0, count: spans.count)
        }
        let dims = valid[0].count
        var means = [Double](repeating: 0, count: dims)
        var stds = [Double](repeating: 0, count: dims)
        for v in valid { for i in 0..<dims { means[i] += v[i] } }
        for i in 0..<dims { means[i] /= Double(valid.count) }
        for v in valid { for i in 0..<dims { stds[i] += (v[i] - means[i]) * (v[i] - means[i]) } }
        for i in 0..<dims {
            stds[i] = sqrt(stds[i] / Double(valid.count))
            if stds[i] < 1e-6 { stds[i] = 1 }
        }
        let normalized: [[Double]?] = features.map { f in
            guard let f = f else { return nil }
            return (0..<dims).map { (f[$0] - means[$0]) / stds[$0] }
        }

        // Greedy leader clustering on cosine distance.
        // Threshold tuned conservatively: better to split a speaker into
        // two labels (Blake can merge) than to merge two people into one.
        let threshold = 0.30
        let maxSpeakers = 6
        var centroids: [[Double]] = []
        var result = [Int](repeating: -1, count: spans.count)
        var lastSpeaker = 0

        for (idx, f) in normalized.enumerated() {
            let duration = spans[idx].end - spans[idx].start
            guard let f = f, duration >= 0.35 else {
                result[idx] = lastSpeaker
                continue
            }
            var best = -1
            var bestDist = Double.greatestFiniteMagnitude
            for (c, centroid) in centroids.enumerated() {
                let d = cosineDistance(f, centroid)
                if d < bestDist { bestDist = d; best = c }
            }
            if best >= 0 && bestDist < threshold {
                result[idx] = best
                // Slowly adapt the centroid toward this segment.
                for i in 0..<dims {
                    centroids[best][i] = centroids[best][i] * 0.85 + f[i] * 0.15
                }
            } else if centroids.count < maxSpeakers {
                centroids.append(f)
                result[idx] = centroids.count - 1
            } else {
                result[idx] = best >= 0 ? best : 0
            }
            lastSpeaker = result[idx]
        }
        return result
    }

    // MARK: - Feature extraction

    /// Feature vector for one segment, or nil if the segment has too
    /// little usable (voiced) audio. Reads at most ~2 minutes of audio
    /// for the segment (real segments are a few seconds).
    private static func featureVector(file: AVAudioFile, sampleRate: Double,
                                      start: Double, end: Double) -> [Double]? {
        guard let slice = readSamples(file: file, start: start, end: end),
              slice.count > Int(0.25 * sampleRate) else { return nil }

        // Frame the segment into 32ms windows, keep the loudest 60% of
        // frames (drops pauses inside the segment).
        let frameLen = 512
        let hop = 256
        var frameEnergies: [(offset: Int, rms: Float)] = []
        var i = 0
        while i + frameLen <= slice.count {
            var sum: Float = 0
            for j in 0..<frameLen { sum += slice[i + j] * slice[i + j] }
            frameEnergies.append((i, sqrt(sum / Float(frameLen))))
            i += hop
        }
        guard frameEnergies.count >= 4 else { return nil }
        let sorted = frameEnergies.sorted { $0.rms > $1.rms }
        let kept = Array(sorted.prefix(max(4, Int(Double(sorted.count) * 0.6))))

        var pitches: [Double] = []
        var centroids: [Double] = []
        var bandwidths: [Double] = []
        var zcrs: [Double] = []
        var bandRatios: [[Double]] = []
        var totalRMS: Double = 0

        for frame in kept {
            let frameSamples = Array(slice[frame.offset..<(frame.offset + frameLen)])
            totalRMS += Double(frame.rms)
            if let p = estimatePitch(frameSamples, sampleRate: sampleRate) {
                pitches.append(p)
            }
            let spec = magnitudeSpectrum(frameSamples)
            let (centroid, bandwidth, bands) = spectralFeatures(spec, sampleRate: sampleRate)
            centroids.append(centroid)
            bandwidths.append(bandwidth)
            bandRatios.append(bands)
            var crossings = 0
            for j in 1..<frameSamples.count {
                if (frameSamples[j] >= 0) != (frameSamples[j - 1] >= 0) { crossings += 1 }
            }
            zcrs.append(Double(crossings) / Double(frameSamples.count))
        }

        guard pitches.count >= 2 else { return nil }
        let pitchMedian = median(pitches)
        let pitchIQR = percentile(pitches, 0.75) - percentile(pitches, 0.25)
        let bandCount = bandRatios.first?.count ?? 0
        var bandMeans: [Double] = []
        for b in 0..<bandCount {
            bandMeans.append(bandRatios.map { $0[b] }.reduce(0, +) / Double(bandRatios.count))
        }

        var vector: [Double] = [
            log(pitchMedian),                       // pitch height: the strongest separator
            pitchIQR / max(pitchMedian, 1),         // pitch variability
            log(max(mean(centroids), 1)),           // brightness of the voice
            log(max(mean(bandwidths), 1)),          // spectral spread
            mean(zcrs),                             // noisiness
            min(totalRMS / Double(kept.count), 1.0) // loudness (mic distance proxy)
        ]
        vector.append(contentsOf: bandMeans)        // 4 band-energy ratios (formant-ish shape)
        return vector
    }

    /// Autocorrelation pitch estimate for one frame. Returns nil when the
    /// frame looks unvoiced (peak too weak relative to zero lag).
    private static func estimatePitch(_ frame: [Float], sampleRate: Double) -> Double? {
        let n = frame.count
        let minLag = Int(sampleRate / 400.0)   // 400 Hz ceiling
        let maxLag = Int(sampleRate / 60.0)    // 60 Hz floor
        guard maxLag < n else { return nil }
        var autocorr = [Double](repeating: 0, count: maxLag + 1)
        for lag in 0...maxLag {
            var sum: Double = 0
            for j in 0..<(n - lag) { sum += Double(frame[j]) * Double(frame[j + lag]) }
            autocorr[lag] = sum
        }
        guard autocorr[0] > 1e-6 else { return nil }
        var bestLag = -1
        var bestVal = 0.0
        for lag in minLag...maxLag {
            let v = autocorr[lag] / autocorr[0]
            if v > bestVal { bestVal = v; bestLag = lag }
        }
        guard bestLag > 0, bestVal > 0.35 else { return nil }
        return sampleRate / Double(bestLag)
    }

    /// Magnitude spectrum via vDSP FFT (radix-2, zero-padded to 1024).
    private static func magnitudeSpectrum(_ frame: [Float]) -> [Float] {
        let size = fftSize
        var windowed = [Float](repeating: 0, count: size)
        let n = min(frame.count, size)
        // Hann window.
        for i in 0..<n {
            let w = 0.5 * (1 - cos(2 * Double.pi * Double(i) / Double(max(n - 1, 1))))
            windowed[i] = frame[i] * Float(w)
        }
        guard let setup = vDSP_create_fftsetup(vDSP_Length(log2(Float(size))), FFTRadix(kFFTRadix2)) else {
            return [Float](repeating: 0, count: size / 2)
        }
        defer { vDSP_destroy_fftsetup(setup) }
        var real = [Float](repeating: 0, count: size / 2)
        var imag = [Float](repeating: 0, count: size / 2)
        var magnitudes = [Float](repeating: 0, count: size / 2)
        windowed.withUnsafeBufferPointer { buf in
            real.withUnsafeMutableBufferPointer { realPtr in
                imag.withUnsafeMutableBufferPointer { imagPtr in
                    var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                    buf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(size / 2))
                    }
                    vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2(Float(size))), FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(size / 2))
                }
            }
        }
        return magnitudes.map { sqrt($0) }
    }

    /// Spectral centroid, bandwidth and 4 band-energy ratios from a
    /// magnitude spectrum.
    private static func spectralFeatures(_ mags: [Float], sampleRate: Double)
        -> (centroid: Double, bandwidth: Double, bands: [Double]) {
        let binHz = sampleRate / Double(fftSize)
        var total = 0.0
        var weighted = 0.0
        for (i, m) in mags.enumerated() {
            let f = Double(i) * binHz
            total += Double(m)
            weighted += f * Double(m)
        }
        guard total > 1e-9 else { return (0, 0, [0, 0, 0, 0]) }
        let centroid = weighted / total
        var spread = 0.0
        for (i, m) in mags.enumerated() {
            let f = Double(i) * binHz
            spread += (f - centroid) * (f - centroid) * Double(m)
        }
        let bandwidth = sqrt(spread / total)
        let edges = [0.0, 500.0, 1500.0, 3000.0, 8000.0]
        var bands = [Double](repeating: 0, count: 4)
        for (i, m) in mags.enumerated() {
            let f = Double(i) * binHz
            for b in 0..<4 where f >= edges[b] && f < edges[b + 1] {
                bands[b] += Double(m)
            }
        }
        return (centroid, bandwidth, bands.map { $0 / total })
    }

    // MARK: - Audio loading

    /// Reads one segment's worth of audio from the file (mono; the
    /// recorder writes 44.1kHz mono, and AVAudioFile's processingFormat
    /// matches what was written).
    private static func readSamples(file: AVAudioFile, start: Double, end: Double) -> [Float]? {
        let sampleRate = file.processingFormat.sampleRate
        let startFrame = AVAudioFramePosition(start * sampleRate)
        guard startFrame >= 0, startFrame < file.length else { return nil }
        let wanted = AVAudioFramePosition(min(end - start, 120.0) * sampleRate)
        let frameCount = AVAudioFrameCount(min(wanted, file.length - startFrame))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: frameCount) else { return nil }
        file.framePosition = startFrame
        do { try file.read(into: buffer, frameCount: frameCount) } catch { return nil }
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    // MARK: - Small math helpers

    private static func cosineDistance(_ a: [Double], _ b: [Double]) -> Double {
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in 0..<min(a.count, b.count) {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = sqrt(na) * sqrt(nb)
        guard denom > 1e-9 else { return 1 }
        return 1 - dot / denom
    }

    private static func mean(_ v: [Double]) -> Double {
        v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count)
    }

    private static func median(_ v: [Double]) -> Double { percentile(v, 0.5) }

    private static func percentile(_ v: [Double], _ p: Double) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        let idx = min(s.count - 1, max(0, Int(Double(s.count) * p)))
        return s[idx]
    }
}
