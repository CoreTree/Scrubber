//// 
// Created for Scrubber on 12/16/26
// 

import Accelerate

/// Estimates a track's tempo from the band amplitudes `SpectrumAnalyzer` already measures, so it
/// needs no extra pass over the audio and also works on saved waveforms.
///
/// 1. Onset strength: how sharply the low, mid and high bands get louder in each column.
/// 2. Autocorrelation: how well that pattern lines up with itself shifted by each delay.
/// 3. Each candidate tempo is scored by the autocorrelation at 1, 2, 3 … beats, so a tempo that
///    keeps lining up bar after bar beats one that matches only once.
nonisolated enum TempoEstimator {
    /// Tempos considered when searching.
    static let searchRange: ClosedRange<Double> = 60...200
    /// The result is doubled or halved into this range. Half-time genres like dubstep often
    /// score best at half speed (70 for a 140 track), but DJs count them at full speed.
    static let preferredRange: Range<Double> = 85..<175
    /// Tracks shorter than this (seconds) don't have enough beats to measure.
    static let minimumDuration: Double = 10

    static func estimate(from slices: [SpectrumSlice]) -> Double? {
        let rate = SpectrumAnalyzer.columnsPerSecond
        guard Double(slices.count) >= minimumDuration * rate else { return nil }

        let envelope = onsetStrength(slices)
        guard envelope.contains(where: { $0 > 0 }) else { return nil }

        // Enough delays to reach 16 beats at the slowest preferred tempo.
        let maxLag = min(envelope.count / 2, Int(rate * 60 / preferredRange.lowerBound * 16) + 2)
        let correlation = autocorrelation(envelope, maxLag: maxLag)

        /// Autocorrelation at a fractional delay, by linear interpolation.
        func value(at lag: Double) -> Float {
            let index = Int(lag)
            guard index + 1 <= maxLag else { return 0 }
            let fraction = Float(lag - Double(index))
            return correlation[index] * (1 - fraction) + correlation[index + 1] * fraction
        }
        /// How well `bpm` fits, using its first `beats` beat positions plus the off-beats between
        /// them. Without the off-beats, a track with a hit every half beat (kick, hat, kick, hat)
        /// fits 2/3 of its tempo just as well, since every 3 half-beats also lands on a hit.
        func score(_ bpm: Double, beats: Int) -> Float {
            let period = rate * 60 / bpm
            var total: Float = 0
            for beat in 1...beats {
                let onBeat = period * Double(beat)
                let offBeat = onBeat - period / 2
                if onBeat < Double(maxLag) { total += value(at: onBeat) }
                if offBeat < Double(maxLag) { total += 0.5 * value(at: offBeat) }
            }
            return total
        }
        func best(in range: ClosedRange<Double>, step: Double, beats: Int) -> Double {
            stride(from: range.lowerBound, through: range.upperBound, by: step)
                .max { score($0, beats: beats) < score($1, beats: beats) } ?? range.lowerBound
        }

        // Coarse search, then move it into the preferred range.
        var bpm = best(in: searchRange, step: 0.05, beats: 4)
        while bpm < preferredRange.lowerBound { bpm *= 2 }
        while bpm >= preferredRange.upperBound { bpm /= 2 }

        // Refine nearby using more beats: small tempo errors add up over 16 beats, which
        // pins down the decimals.
        bpm = best(in: (bpm - 0.5)...(bpm + 0.5), step: 0.01, beats: 16)

        // Most produced tracks sit on a whole BPM, so snap when it's that close.
        let whole = bpm.rounded()
        return abs(bpm - whole) <= 0.15 ? whole : (bpm * 10).rounded() / 10
    }

    /// How sharply the bands get louder in each column, with slow swells removed.
    private static func onsetStrength(_ slices: [SpectrumSlice]) -> [Float] {
        var envelope = [Float](repeating: 0, count: slices.count)
        var previous: (low: Float, mid: Float, high: Float) = (0, 0, 0)
        for (index, slice) in slices.enumerated() {
            // Log scale, so a quiet hi-hat counts as well as a loud kick.
            let current = (low: log1p(100 * slice.low), mid: log1p(100 * slice.mid), high: log1p(100 * slice.high))
            envelope[index] = max(0, current.low - previous.low)
                + max(0, current.mid - previous.mid)
                + max(0, current.high - previous.high)
            previous = current
        }

        // Subtract a moving average (~0.5 s) so only the hits stand out, not overall loudness.
        let radius = Int(SpectrumAnalyzer.columnsPerSecond / 4)
        var prefix = [Float](repeating: 0, count: envelope.count + 1)
        for index in envelope.indices { prefix[index + 1] = prefix[index] + envelope[index] }
        return envelope.indices.map { index in
            let lower = max(0, index - radius)
            let upper = min(envelope.count, index + radius + 1)
            let mean = (prefix[upper] - prefix[lower]) / Float(upper - lower)
            return max(0, envelope[index] - mean)
        }
    }

    /// Mean product of `signal` with itself shifted by 0…`maxLag` columns.
    private static func autocorrelation(_ signal: [Float], maxLag: Int) -> [Float] {
        var result = [Float](repeating: 0, count: maxLag + 1)
        signal.withUnsafeBufferPointer { samples in
            guard let base = samples.baseAddress else { return }
            for lag in 0...maxLag {
                var sum: Float = 0
                let count = signal.count - lag
                vDSP_dotpr(base, 1, base + lag, 1, &sum, vDSP_Length(count))
                result[lag] = sum / Float(count)
            }
        }
        return result
    }
}
