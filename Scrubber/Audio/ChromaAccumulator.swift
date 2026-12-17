//// 
// Created for Scrubber on 12/16/26
// 

import Accelerate

/// Builds up a track's pitch-class profile (how much C, C♯ … B was heard) from long windows of
/// audio, then estimates the key from it.
///
/// Only spectral peaks are counted, at interpolated frequencies, so distortion and noise spread
/// across many bins don't swamp the actual notes. A long window lets the sub-bass, which usually
/// sits on the tonic in electronic music, be split into separate semitones.
nonisolated final class ChromaAccumulator {
    /// Samples per window: ~0.37 s at 44.1 kHz, ~2.7 Hz per bin.
    static let windowSize = 16_384
    /// Frequency range counted. The low end keeps the bass line; above ~2 kHz is mostly harmonics and noise.
    static let frequencyRange: ClosedRange<Double> = 40...2_000
    /// Peaks quieter than this fraction of the window's loudest peak are ignored.
    private static let peakThreshold: Float = 0.1

    private let setup: vDSP_DFT_Setup
    private let window: [Float]
    private let binWidth: Double
    private let bins: ClosedRange<Int>
    private var windowed: [Float]
    private let imagIn: [Float]
    private var realOut: [Float]
    private var imagOut: [Float]
    private var magnitudes: [Float]
    /// Every peak found so far: its pitch in semitones above C (fractional), and its weight.
    private var peaks: [(pitch: Double, weight: Double)] = []

    init?(sampleRate: Double) {
        let size = Self.windowSize
        guard let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD) else { return nil }
        self.setup = setup
        var window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_NORM))
        self.window = window
        binWidth = sampleRate / Double(size)
        // Peaks need a neighbour on each side, hence the clamping.
        let lowest = max(1, Int(Self.frequencyRange.lowerBound / binWidth))
        let highest = min(size / 2 - 2, Int(Self.frequencyRange.upperBound / binWidth))
        bins = lowest...max(lowest, highest)
        windowed = [Float](repeating: 0, count: size)
        imagIn = [Float](repeating: 0, count: size)
        realOut = [Float](repeating: 0, count: size)
        imagOut = [Float](repeating: 0, count: size)
        magnitudes = [Float](repeating: 0, count: size / 2)
    }

    deinit {
        vDSP_DFT_DestroySetup(setup)
    }

    /// Adds the peaks in `samples`, which must hold `windowSize` mono samples.
    func add(_ samples: UnsafePointer<Float>) {
        let size = Self.windowSize
        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(size))
        vDSP_DFT_Execute(setup, windowed, imagIn, &realOut, &imagOut)
        realOut.withUnsafeMutableBufferPointer { real in
            imagOut.withUnsafeMutableBufferPointer { imag in
                guard let realp = real.baseAddress, let imagp = imag.baseAddress else { return }
                var complex = DSPSplitComplex(realp: realp, imagp: imagp)
                vDSP_zvmags(&complex, 1, &magnitudes, 1, vDSP_Length(size / 2))
            }
        }
        vForce.sqrt(magnitudes, result: &magnitudes)

        let loudest = magnitudes[bins].max() ?? 0
        guard loudest > 0 else { return }
        let threshold = loudest * Self.peakThreshold

        var framePeaks: [(pitch: Double, weight: Double)] = []
        for bin in bins {
            let m = magnitudes[bin]
            guard m > threshold, m > magnitudes[bin - 1], m >= magnitudes[bin + 1] else { continue }
            // Fit a parabola through the log magnitudes to find the peak between bins.
            let left = log(Double(magnitudes[bin - 1]) + 1e-12)
            let centre = log(Double(m) + 1e-12)
            let right = log(Double(magnitudes[bin + 1]) + 1e-12)
            let curvature = left - 2 * centre + right
            let shift = curvature < 0 ? 0.5 * (left - right) / curvature : 0
            let frequency = (Double(bin) + shift) * binWidth
            // Semitones from A4 (440 Hz), shifted so whole numbers land on C, C♯ …
            framePeaks.append((12 * log2(frequency / 440) + 9, Double(m)))
        }
        // Normalise per window so loud sections don't outweigh quiet ones.
        let total = framePeaks.reduce(0) { $0 + $1.weight }
        guard total > 0 else { return }
        peaks += framePeaks.map { ($0.pitch, $0.weight / total) }
    }

    /// The estimated key from everything added so far.
    func detectKey() -> MusicalKey? {
        guard !peaks.isEmpty else { return nil }
        // Tracks aren't always tuned to exactly A = 440 Hz. Find the average offset from the
        // nearest semitone (as an angle, so +0.49 and -0.49 average to ±0.5, not 0).
        var x = 0.0, y = 0.0
        for peak in peaks {
            let offset = peak.pitch - peak.pitch.rounded()
            x += peak.weight * cos(2 * .pi * offset)
            y += peak.weight * sin(2 * .pi * offset)
        }
        let tuning = atan2(y, x) / (2 * .pi)

        var chroma = [Double](repeating: 0, count: 12)
        for peak in peaks {
            let semitone = Int((peak.pitch - tuning).rounded())
            chroma[((semitone % 12) + 12) % 12] += peak.weight
        }
        return MusicalKey.detect(from: chroma)
    }
}
