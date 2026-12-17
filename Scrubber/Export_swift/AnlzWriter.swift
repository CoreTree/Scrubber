////
// Created for Scrubber on 12/17/26
//
// Swift port of the writer half of Export_py/anlztool.py: creates the per-track analysis
// files under PIONEER/USBANLZ (ANLZ0000.DAT / .EXT / .2EX) with a constant-tempo beat grid
// and waveforms. All values are big-endian.
//
// File layout
//     'PMAI' u32 len_header(28) u32 len_file  + 16 header bytes
//     then tagged sections:  fourcc  u32 len_header  u32 len_tag  <header extra>  <body>
//
// Sections written (same order as `new_analysis`)
//     .DAT  PPTH path  PVBR vbr index  PQTZ beat grid  PWAV / PWV2 previews  PCOB hot, memory
//     .EXT  PPTH  PWV3 detail  PCOB hot, memory  PCO2 hot, memory  PWV5 colour detail  PWV4 colour preview
//     .2EX  PPTH  PWV7 3-band detail  PWV6 3-band preview  PWVC
//
// Not ported: reading/editing existing files and cue points (exports carry no cues yet).

import Foundation

/// Normalised (0...1) per-column analysis at `rate` columns per second (`anlztool.Waveform`).
nonisolated struct AnlzWaveform: Sendable {
    var peak: [Double]
    var low: [Double]
    var mid: [Double]
    var high: [Double]
    var rate = 150

    /// Max-pools every band to exactly `n` columns.
    func resampled(to n: Int) -> AnlzWaveform {
        func pool(_ v: [Double]) -> [Double] {
            let m = v.count
            guard m > 0 else { return [Double](repeating: 0, count: n) }
            return (0..<n).map { i in
                let a = i * m / n
                let b = max((i + 1) * m / n, a + 1)
                let slice = v[min(a, m)..<min(b, m)]
                return slice.max() ?? v[min(a, m - 1)]
            }
        }
        return AnlzWaveform(peak: pool(peak), low: pool(low), mid: pool(mid), high: pool(high), rate: rate)
    }

    /// A placeholder used when there's no audio analysis (`flat_waveform`).
    static func flat(duration: Double, level: Double = 0.5, rate: Int = 150) -> AnlzWaveform {
        let n = max(1, Int((duration * Double(rate)).rounded(.up)))
        return AnlzWaveform(peak: .init(repeating: level, count: n), low: .init(repeating: level * 0.8, count: n),
                            mid: .init(repeating: level * 0.5, count: n), high: .init(repeating: level * 0.3, count: n),
                            rate: rate)
    }
}

nonisolated enum AnlzWriter {
    /// The 16 header bytes after PMAI's lengths.
    private static let headerTail: [UInt8] = [0, 0, 0, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]

    /// The three analysis files for one track, keyed "DAT", "EXT" and "2EX".
    /// `trackPath` is the track's path on the drive, e.g. /Contents/Artist/Album/Track.wav.
    /// A BPM of 0 gives an empty beat grid.
    static func newAnalysis(trackPath: String, bpm: Double, duration: Double,
                            firstBeatMs: Double = 0, waveform: AnlzWaveform? = nil,
                            pwvc: (Int, Int, Int) = (81, 228, 130)) -> [String: Data] {
        let wf = waveform ?? .flat(duration: duration)
        let wave = waveformSections(wf, duration: duration)
        let beats = bpm > 0 ? constantBeatGrid(bpm: bpm, durationMs: duration * 1000, firstBeatMs: firstBeatMs) : []
        let path = pathSection(trackPath)

        let dat = file([path, vbrSection(), beatGridSection(beats), wave.pwav, wave.pwv2,
                        cueListSection(listType: 1), cueListSection(listType: 0)])
        let ext = file([path, wave.pwv3, cueListSection(listType: 1), cueListSection(listType: 0),
                        extCueListSection(listType: 1), extCueListSection(listType: 0), wave.pwv5, wave.pwv4])
        let ex2 = file([path, wave.pwv7, wave.pwv6, pwvcSection(pwvc)])
        return ["DAT": Data(dat), "EXT": Data(ext), "2EX": Data(ex2)]
    }

    // MARK: - Beat grid

    struct Beat {
        let beat: Int        // position in the bar, 1...4
        let tempo: Int       // BPM × 100
        let timeMs: Int
    }

    static func constantBeatGrid(bpm: Double, durationMs: Double, firstBeatMs: Double = 0) -> [Beat] {
        let period = 60_000 / bpm
        var beats: [Beat] = []
        var i = 0
        while true {
            let t = firstBeatMs + Double(i) * period
            if t > durationMs + 0.5 { break }
            beats.append(Beat(beat: i % 4 + 1, tempo: roundHalfEven(bpm * 100), timeMs: roundHalfEven(t)))
            i += 1
        }
        return beats
    }

    // MARK: - Waveforms

    struct WaveformSections {
        let pwav, pwv2, pwv3, pwv4, pwv5, pwv6, pwv7: [UInt8]
    }

    static func waveformSections(_ wf: AnlzWaveform, duration: Double) -> WaveformSections {
        let detail = wf.resampled(to: max(1, Int((duration * 150).rounded(.up))))
        let preview = wf.resampled(to: 400)
        let tiny = wf.resampled(to: 100)
        let colour = wf.resampled(to: 1200)

        func h5(_ p: Double) -> Int { roundHalfEven(p * 31) }
        func r(_ x: Double) -> Int { roundHalfEven(x) }

        let pwav = preview.peak.map { UInt8(packBlue(height: min(31, h5($0)), whiteness: r($0 * 5))) }
        let pwv2 = tiny.peak.map { UInt8(clamping: max(1, r($0 * 15))) }
        let pwv3 = detail.peak.map { UInt8(packBlue(height: h5($0), whiteness: r($0 * 7))) }
        var pwv5: [UInt8] = []
        var pwv7: [UInt8] = []
        for i in detail.peak.indices {
            let (p, l, m, h) = (detail.peak[i], detail.low[i], detail.mid[i], detail.high[i])
            pwv5 += be16(packColor5(low: r(l * 7), mid: r(m * 7), high: r(h * 7), height: h5(p)))
            pwv7 += [r(l * 63), r(m * 63), r(h * 63)].map { UInt8(clamping: $0) }
        }
        var pwv6: [UInt8] = []
        var pwv4: [UInt8] = []
        for i in colour.low.indices {
            let (l, m, h) = (colour.low[i], colour.mid[i], colour.high[i])
            pwv6 += [r(l * 63), r(m * 63), r(h * 63)].map { UInt8(clamping: $0) }
            let (a, b, c) = (r(l * 76), r(m * 28), r(h * 28))
            pwv4 += [0, 224, UInt8(clamping: max(a, b, c)), UInt8(clamping: a), UInt8(clamping: b), UInt8(clamping: c)]
        }
        return WaveformSections(
            pwav: previewSection("PWAV", pwav),
            pwv2: previewSection("PWV2", pwv2),
            pwv3: waveSection("PWV3", entryBytes: 1, entries: pwv3, unknown: 0x0096_0000),
            pwv4: waveSection("PWV4", entryBytes: 6, entries: pwv4, unknown: 0),
            pwv5: waveSection("PWV5", entryBytes: 2, entries: pwv5, unknown: 0x0096_0305),
            pwv6: waveSection("PWV6", entryBytes: 3, entries: pwv6, unknown: nil),
            pwv7: waveSection("PWV7", entryBytes: 3, entries: pwv7, unknown: 0x0096_0000)
        )
    }

    /// PWAV/PWV3 byte: whiteness (0-7) in the top 3 bits, height (0-31) below.
    static func packBlue(height: Int, whiteness: Int) -> Int {
        (min(7, max(0, whiteness)) << 5) | min(31, max(0, height))
    }

    /// PWV5 entry: 3-bit low (red), mid (green), high (blue), 5-bit height.
    static func packColor5(low: Int, mid: Int, high: Int, height: Int) -> Int {
        (min(7, low) << 13) | (min(7, mid) << 10) | (min(7, high) << 7) | (min(31, height) << 2)
    }

    // MARK: - Sections

    private static func section(_ fourcc: String, header: [UInt8], body: [UInt8]) -> [UInt8] {
        let headerLength = 12 + header.count
        return Array(fourcc.utf8) + be32(headerLength) + be32(headerLength + body.count) + header + body
    }

    private static func file(_ sections: [[UInt8]]) -> [UInt8] {
        let body = sections.flatMap { $0 }
        let headerLength = 12 + headerTail.count
        return Array("PMAI".utf8) + be32(headerLength) + be32(headerLength + body.count) + headerTail + body
    }

    private static func pathSection(_ path: String) -> [UInt8] {
        var raw: [UInt8] = []
        for unit in (path + "\0").utf16 { raw += be16(Int(unit)) }
        return section("PPTH", header: be32(raw.count), body: raw)
    }

    /// A CBR seek index: 400 zero entries plus a zero trailer.
    private static func vbrSection() -> [UInt8] {
        section("PVBR", header: be32(0), body: [UInt8](repeating: 0, count: 1604))
    }

    private static func beatGridSection(_ beats: [Beat]) -> [UInt8] {
        let header = be32(0) + be32(0x80000) + be32(beats.count)
        let body = beats.flatMap { be16($0.beat) + be16($0.tempo) + be32($0.timeMs) }
        return section("PQTZ", header: header, body: body)
    }

    private static func previewSection(_ fourcc: String, _ data: [UInt8]) -> [UInt8] {
        section(fourcc, header: be32(data.count) + be32(0x10000), body: data)
    }

    private static func waveSection(_ fourcc: String, entryBytes: Int, entries: [UInt8], unknown: Int?) -> [UInt8] {
        var header = be32(entryBytes) + be32(entries.count / entryBytes)
        if let unknown { header += be32(unknown) }
        return section(fourcc, header: header, body: entries)
    }

    /// An empty PCOB cue list (list type 0 = memory cues, 1 = hot cues).
    private static func cueListSection(listType: Int) -> [UInt8] {
        section("PCOB", header: be32(listType) + [0, 0] + be16(0) + be32(0xFFFF_FFFF), body: [])
    }

    /// An empty PCO2 extended cue list.
    private static func extCueListSection(listType: Int) -> [UInt8] {
        section("PCO2", header: be32(listType) + be16(0) + be16(0), body: [])
    }

    private static func pwvcSection(_ values: (Int, Int, Int)) -> [UInt8] {
        section("PWVC", header: be16(0), body: be16(values.0) + be16(values.1) + be16(values.2))
    }

    // MARK: - Helpers

    /// Python's `round()`: halves go to the even neighbour.
    static func roundHalfEven(_ x: Double) -> Int {
        Int(x.rounded(.toNearestOrEven))
    }

    static func be16(_ v: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)]
    }

    static func be32(_ v: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: v >> 24), UInt8(truncatingIfNeeded: v >> 16),
         UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)]
    }
}
