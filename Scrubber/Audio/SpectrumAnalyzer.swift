//// 
// Created for Scrubber on 12/16/26
// 

import Accelerate
import AVFoundation

/// One column of the frequency-over-time graph.
nonisolated struct SpectrumSlice: Identifiable, Sendable {
    let id: Int
    /// Start and end of the column, in seconds.
    let startTime: Double
    let endTime: Double
    /// The loudest frequency around this column, in hertz. `0` when it's silent.
    let frequency: Double
    /// RMS level of the analysis window (0...1).
    let level: Float
    /// Amplitude of the low (bass), mid and high bands around this column, from a short window
    /// so drum hits keep their sharp attack. Roughly 0...1; `0` when silent.
    let low: Float
    let mid: Float
    let high: Float
}

nonisolated struct SpectrumAnalysis: Sendable {
    let duration: Double
    /// Evenly spaced columns, `SpectrumAnalyzer.columnsPerSecond` per second, in time order.
    let slices: [SpectrumSlice]
    /// The track's estimated key, or `nil` if it couldn't be detected (e.g. silence).
    var key: MusicalKey? = nil
    /// The track's estimated tempo in beats per minute, or `nil` if it's too short or has no clear beat.
    var bpm: Double? = nil
}

/// Reads an audio file once, from start to finish, and finds the dominant frequency
/// at a fixed rate of `columnsPerSecond`.
nonisolated enum SpectrumAnalyzer {
    /// Columns per second. 150 matches the resolution of Rekordbox's detail waveforms.
    static let columnsPerSecond: Double = 150
    /// Samples per FFT window. At 44.1 kHz this gives ~10.8 Hz per frequency bin.
    static let fftSize = 4096
    /// Windows quieter than this RMS level are treated as silence.
    static let silenceThreshold: Float = 0.005
    /// Ignore the DC offset and sub-audible rumble.
    static let minimumFrequency: Double = 20
    /// Samples per window for the band amplitudes. Much shorter than `fftSize` (~23 ms at 44.1 kHz),
    /// so transients like kicks stay sharp instead of being smeared over ~93 ms.
    static let bandFFTSize = 1024
    /// Upper edges of the low and mid bands, in hertz. Everything above `midBandTop` is "high".
    static let lowBandTop: Double = 250
    static let midBandTop: Double = 4_000
    /// Every Nth column (0.1 s apart) also feeds key detection; the key doesn't change that fast.
    static let keyColumnStride = 15
    /// Frames read from disk at a time.
    private static let readChunkFrames: AVAudioFrameCount = 65_536
    
    enum AnalyzerError: LocalizedError {
        case fileNotFound(String)
        case setupFailed
        
        var errorDescription: String? {
            switch self {
            case .fileNotFound(let name): "Couldn't find \(name) in the app's Documents folder."
            case .setupFailed: "Couldn't set up the audio analysis."
            }
        }
    }
    
    /// Analyses the whole of `url` off the main actor.
    @concurrent
    static func analyze(url: URL) async throws -> SpectrumAnalysis {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw AnalyzerError.fileNotFound(url.lastPathComponent)
        }
        
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = Int(file.length)
        let channelCount = Int(format.channelCount)
        let duration = Double(totalFrames) / sampleRate
        let framesPerColumn = sampleRate / columnsPerSecond
        let columnCount = Int((Double(totalFrames) / framesPerColumn).rounded(.up))
        
        guard totalFrames > 0, columnCount > 0, channelCount > 0 else {
            return SpectrumAnalysis(duration: duration, slices: [])
        }
        guard let readBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: readChunkFrames),
              let dft = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD),
              let bandDFT = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(bandFFTSize), .FORWARD) else {
            throw AnalyzerError.setupFailed
        }
        defer {
            vDSP_DFT_DestroySetup(dft)
            vDSP_DFT_DestroySetup(bandDFT)
        }
        
        // Short-window band analysis: which bins belong to the low, mid and high bands.
        var bandWindow = [Float](repeating: 0, count: bandFFTSize)
        vDSP_hann_window(&bandWindow, vDSP_Length(bandFFTSize), Int32(vDSP_HANN_NORM))
        let bandHalf = bandFFTSize / 2
        let bandBinWidth = sampleRate / Double(bandFFTSize)
        let lowBins = 1..<max(2, Int(lowBandTop / bandBinWidth) + 1)
        let midBins = lowBins.upperBound..<max(lowBins.upperBound + 1, Int(midBandTop / bandBinWidth) + 1)
        let highBins = midBins.upperBound..<bandHalf
        // Converts a band's summed bin power into an amplitude where a full-scale sine is ~1.
        let bandScale = 4 / Float(bandFFTSize)
        var bandWindowed = [Float](repeating: 0, count: bandFFTSize)
        let bandImagIn = [Float](repeating: 0, count: bandFFTSize)
        var bandRealOut = [Float](repeating: 0, count: bandFFTSize)
        var bandImagOut = [Float](repeating: 0, count: bandFFTSize)
        var bandPowers = [Float](repeating: 0, count: bandHalf)
        
        // A Hann window reduces spectral leakage between neighbouring bins.
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        
        let halfSize = fftSize / 2
        let binWidth = sampleRate / Double(fftSize)
        let firstBin = max(1, Int((minimumFrequency / binWidth).rounded(.up)))
        let searchCount = vDSP_Length(halfSize - firstBin)

        // Key detection uses a longer window than the waveform, centred on the same columns.
        guard let chroma = ChromaAccumulator(sampleRate: sampleRate) else { throw AnalyzerError.setupFailed }
        let keyHalf = ChromaAccumulator.windowSize / 2
        // How far either side of a column's centre the samples are still needed.
        let reach = max(halfSize, keyHalf)

        // Reused for every column to avoid allocating 27,000+ arrays.
        var segment = [Float](repeating: 0, count: fftSize)
        var windowed = [Float](repeating: 0, count: fftSize)
        let imagIn = [Float](repeating: 0, count: fftSize)
        var realOut = [Float](repeating: 0, count: fftSize)
        var imagOut = [Float](repeating: 0, count: fftSize)
        var powers = [Float](repeating: 0, count: halfSize)
        
        // Mono samples read from disk but not yet finished with. `pending[0]` is file frame `pendingStart`.
        var pending: [Float] = []
        pending.reserveCapacity(Int(readChunkFrames) * 2 + fftSize)
        var pendingStart = 0
        
        var slices: [SpectrumSlice] = []
        slices.reserveCapacity(columnCount)
        
        for index in 0..<columnCount {
            // Stop early if the caller no longer needs this result.
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            
            // Centre the FFT window on the middle of this column. Near the start of the track the
            // window begins before frame 0, so that part is zero-padded.
            let centre = Int(((Double(index) + 0.5) * framesPerColumn).rounded())
            let windowStart = centre - halfSize
            let leadingZeros = max(0, -windowStart)
            let readFrom = max(windowStart, 0)

            // Forget samples this and later columns no longer need, in large batches.
            let keepFrom = max(centre - reach, 0)
            let finished = keepFrom - pendingStart
            if finished >= Int(readChunkFrames) {
                pending.removeFirst(min(finished, pending.count))
                pendingStart = keepFrom
            }

            // Read more of the file until every window around this column is available, or the file ends.
            while pendingStart + pending.count < centre + reach, file.framePosition < file.length {
                try file.read(into: readBuffer, frameCount: readChunkFrames)
                let frames = Int(readBuffer.frameLength)
                if frames == 0 { break }
                appendMono(from: readBuffer, frames: frames, channelCount: channelCount, to: &pending)
            }
            
            // Copy this column's window out of `pending`, zero-padding anything outside the file.
            let offset = readFrom - pendingStart
            let available = max(0, min(fftSize - leadingZeros, pending.count - offset))
            var level: Float = 0
            pending.withUnsafeBufferPointer { source in
                segment.withUnsafeMutableBufferPointer { destination in
                    guard let target = destination.baseAddress else { return }
                    target.update(repeating: 0, count: fftSize)
                    guard available > 0, let samples = source.baseAddress else { return }
                    (target + leadingZeros).update(from: samples + offset, count: available)
                    vDSP_rmsqv(target + leadingZeros, 1, &level, vDSP_Length(available))
                }
            }
            
            var frequency: Double = 0
            if level >= silenceThreshold {
                vDSP.multiply(segment, window, result: &windowed)
                vDSP_DFT_Execute(dft, windowed, imagIn, &realOut, &imagOut)
                
                // Power of each bin up to Nyquist, then the strongest bin above minimumFrequency.
                realOut.withUnsafeMutableBufferPointer { real in
                    imagOut.withUnsafeMutableBufferPointer { imag in
                        guard let realp = real.baseAddress, let imagp = imag.baseAddress else { return }
                        var complex = DSPSplitComplex(realp: realp, imagp: imagp)
                        vDSP_zvmags(&complex, 1, &powers, 1, vDSP_Length(halfSize))
                    }
                }
                var peakPower: Float = 0
                var peakIndex: vDSP_Length = 0
                powers.withUnsafeBufferPointer { power in
                    guard let base = power.baseAddress else { return }
                    vDSP_maxvi(base + firstBin, 1, &peakPower, &peakIndex, searchCount)
                }
                frequency = Double(firstBin + Int(peakIndex)) * binWidth

                // Feed key detection, skipping the edges of the file where the long window doesn't fit.
                let keyStart = centre - keyHalf - pendingStart
                if index.isMultiple(of: keyColumnStride), centre - keyHalf >= 0,
                   keyStart + ChromaAccumulator.windowSize <= pending.count {
                    pending.withUnsafeBufferPointer { samples in
                        guard let base = samples.baseAddress else { return }
                        chroma.add(base + keyStart)
                    }
                }
            }
            
            // Band amplitudes from the middle `bandFFTSize` samples of the same (centred) window.
            var low: Float = 0, mid: Float = 0, high: Float = 0
            if level >= silenceThreshold {
                segment.withUnsafeBufferPointer { samples in
                    bandWindow.withUnsafeBufferPointer { window in
                        bandWindowed.withUnsafeMutableBufferPointer { output in
                            guard let source = samples.baseAddress, let weights = window.baseAddress,
                                  let target = output.baseAddress else { return }
                            vDSP_vmul(source + (halfSize - bandHalf), 1, weights, 1, target, 1, vDSP_Length(bandFFTSize))
                        }
                    }
                }
                vDSP_DFT_Execute(bandDFT, bandWindowed, bandImagIn, &bandRealOut, &bandImagOut)
                bandRealOut.withUnsafeMutableBufferPointer { real in
                    bandImagOut.withUnsafeMutableBufferPointer { imag in
                        guard let realp = real.baseAddress, let imagp = imag.baseAddress else { return }
                        var complex = DSPSplitComplex(realp: realp, imagp: imagp)
                        vDSP_zvmags(&complex, 1, &bandPowers, 1, vDSP_Length(bandHalf))
                    }
                }
                low = bandScale * sqrt(vDSP.sum(bandPowers[lowBins]))
                mid = bandScale * sqrt(vDSP.sum(bandPowers[midBins]))
                high = bandScale * sqrt(vDSP.sum(bandPowers[highBins]))
            }
            
            slices.append(SpectrumSlice(
                id: index,
                startTime: Double(index) / columnsPerSecond,
                endTime: min(duration, Double(index + 1) / columnsPerSecond),
                frequency: frequency,
                level: level,
                low: low,
                mid: mid,
                high: high
            ))
        }
        
        return SpectrumAnalysis(duration: duration, slices: slices, key: chroma.detectKey(),
                                bpm: TempoEstimator.estimate(from: slices))
    }

    /// Mixes `frames` frames of `buffer` down to mono and appends them to `samples`.
    private static func appendMono(from buffer: AVAudioPCMBuffer,
                                   frames: Int,
                                   channelCount: Int,
                                   to samples: inout [Float]) {
        guard let channels = buffer.floatChannelData else { return }
        let start = samples.count
        samples.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: frames))
        guard channelCount > 1 else { return }
        
        samples.withUnsafeMutableBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return }
            let mono = base + start
            for channel in 1..<channelCount {
                vDSP_vadd(mono, 1, channels[channel], 1, mono, 1, vDSP_Length(frames))
            }
            var scale = 1 / Float(channelCount)
            vDSP_vsmul(mono, 1, &scale, mono, 1, vDSP_Length(frames))
        }
    }
}
