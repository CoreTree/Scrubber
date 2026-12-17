//// 
// Created for Scrubber on 12/16/26
// 

import Foundation

/// Saves and loads a `SpectrumAnalysis` in a compact binary form, so a track's waveform can be
/// shown without the audio file (and without analysing it again).
///
/// Layout (all little-endian):
/// - `UInt32` magic "SCWF", `UInt32` format version
/// - `Float64` columns per second, `Float64` duration in seconds, `UInt32` column count
/// - per column: `Float32` dominant frequency (Hz, 0 = silent), `Float32` RMS level,
///   then `Float32` low, mid and high band amplitudes
nonisolated extension SpectrumAnalysis {
    private static let magic: UInt32 = 0x5343_5746 // "SCWF"
    /// Version 2 added the three band amplitudes. Version 1 files are rejected.
    private static let formatVersion: UInt32 = 2
    private static let bytesPerColumn = 5 * MemoryLayout<Float32>.size
    
    /// The bundled analysis shown when the app opens.
    static let defaultResourceName = "DefaultWaveform"
    static let defaultResourceExtension = "bin"
    
    enum StorageError: LocalizedError {
        case invalidData
        case columnRateMismatch(Double)
        
        var errorDescription: String? {
            switch self {
            case .invalidData: "The saved waveform is damaged or in an unknown format."
            case .columnRateMismatch(let rate): "The saved waveform uses \(rate) columns per second, not \(SpectrumAnalyzer.columnsPerSecond)."
            }
        }
    }
    
    /// The analysis in the binary format described above.
    func encoded() -> Data {
        var data = Data()
        data.reserveCapacity(28 + slices.count * Self.bytesPerColumn)
        
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        
        append(Self.magic)
        append(Self.formatVersion)
        append(SpectrumAnalyzer.columnsPerSecond.bitPattern)
        append(duration.bitPattern)
        append(UInt32(slices.count))
        for slice in slices {
            append(Float(slice.frequency).bitPattern)
            append(slice.level.bitPattern)
            append(slice.low.bitPattern)
            append(slice.mid.bitPattern)
            append(slice.high.bitPattern)
        }
        return data
    }
    
    /// Reads an analysis saved with `encoded()`.
    init(data: Data) throws {
        var offset = data.startIndex
        
        func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.endIndex else { throw StorageError.invalidData }
            var value: T = 0
            withUnsafeMutableBytes(of: &value) { data.copyBytes(to: $0, from: offset..<(offset + size)) }
            offset += size
            return T(littleEndian: value)
        }
        
        guard try read(UInt32.self) == Self.magic,
              try read(UInt32.self) == Self.formatVersion else {
            throw StorageError.invalidData
        }
        let columnsPerSecond = Double(bitPattern: try read(UInt64.self))
        let duration = Double(bitPattern: try read(UInt64.self))
        let count = Int(try read(UInt32.self))
        
        // The waveform view finds columns by index, so the rate must match the analyser's.
        guard columnsPerSecond == SpectrumAnalyzer.columnsPerSecond else {
            throw StorageError.columnRateMismatch(columnsPerSecond)
        }
        guard duration >= 0, data.endIndex - offset == count * Self.bytesPerColumn else {
            throw StorageError.invalidData
        }
        
        var slices: [SpectrumSlice] = []
        slices.reserveCapacity(count)
        for index in 0..<count {
            let frequency = Float(bitPattern: try read(UInt32.self))
            let level = Float(bitPattern: try read(UInt32.self))
            let low = Float(bitPattern: try read(UInt32.self))
            let mid = Float(bitPattern: try read(UInt32.self))
            let high = Float(bitPattern: try read(UInt32.self))
            slices.append(SpectrumSlice(
                id: index,
                startTime: Double(index) / columnsPerSecond,
                endTime: min(duration, Double(index + 1) / columnsPerSecond),
                frequency: Double(frequency),
                level: level,
                low: low,
                mid: mid,
                high: high
            ))
        }
        self.init(duration: duration, slices: slices)
    }
    
    /// The analysis bundled with the app, or `nil` if it's missing or unreadable.
    static func bundledDefault() -> SpectrumAnalysis? {
        guard let url = Bundle.main.url(forResource: defaultResourceName, withExtension: defaultResourceExtension),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? SpectrumAnalysis(data: data)
    }
}
