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
}

nonisolated struct SpectrumAnalysis: Sendable {
    let duration: Double
    /// Evenly spaced columns, `SpectrumAnalyzer.columnsPerSecond` per second, in time order.
    let slices: [SpectrumSlice]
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
              let dft = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD) else {
            throw AnalyzerError.setupFailed
        }
        defer { vDSP_DFT_DestroySetup(dft) }
        
        // A Hann window reduces spectral leakage between neighbouring bins.
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        
        let halfSize = fftSize / 2
        let binWidth = sampleRate / Double(fftSize)
        let firstBin = max(1, Int((minimumFrequency / binWidth).rounded(.up)))
        let searchCount = vDSP_Length(halfSize - firstBin)
        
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
            let windowEnd = windowStart + fftSize
            
            // Forget samples this and later columns no longer need, in large batches.
            let finished = readFrom - pendingStart
            if finished >= Int(readChunkFrames) {
                pending.removeFirst(min(finished, pending.count))
                pendingStart = readFrom
            }
            
            // Read more of the file until this whole window is available, or the file ends.
            while pendingStart + pending.count < windowEnd, file.framePosition < file.length {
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
            }
            
            slices.append(SpectrumSlice(
                id: index,
                startTime: Double(index) / columnsPerSecond,
                endTime: min(duration, Double(index + 1) / columnsPerSecond),
                frequency: frequency,
                level: level
            ))
        }
        
        return SpectrumAnalysis(duration: duration, slices: slices)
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
