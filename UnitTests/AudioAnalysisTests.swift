////
// Created for Scrubber on 12/17/26
//
// Key and tempo detection, the spectrum analyser, saved waveforms and file-name parsing.

import Foundation
import Testing
@testable import Scrubber

@Suite("Musical key")
struct MusicalKeyTests {
    @Test(arguments: [
        (0, false, "8B", "C major"), (9, true, "8A", "A minor"), (2, true, "7A", "D minor"),
        (6, false, "2B", "F♯ major"), (3, true, "2A", "E♭ minor"), (7, false, "9B", "G major"),
    ])
    func camelotAndName(tonic: Int, isMinor: Bool, camelot: String, name: String) {
        let key = MusicalKey(tonic: tonic, isMinor: isMinor)
        #expect(key.camelot == camelot)
        #expect(key.name == name)
    }

    @Test func camelotRoundTripsForAll24Keys() {
        for tonic in 0..<12 {
            for isMinor in [false, true] {
                let key = MusicalKey(tonic: tonic, isMinor: isMinor)
                #expect(MusicalKey(camelot: key.camelot) == key)
            }
        }
        #expect(Set((0..<12).flatMap { [MusicalKey(tonic: $0, isMinor: false).camelot,
                                         MusicalKey(tonic: $0, isMinor: true).camelot] }).count == 24)
    }

    @Test(arguments: ["", "13A", "0B", "7C", "A", "7", "x7A"])
    func invalidCamelotCodes(code: String) {
        #expect(MusicalKey(camelot: code) == nil)
    }

    @Test func camelotParsingIsLenient() {
        #expect(MusicalKey(camelot: " 8b ") == MusicalKey(tonic: 0, isMinor: false))
    }

    @Test func tonicWrapsAround() {
        #expect(MusicalKey(tonic: 14, isMinor: false) == MusicalKey(tonic: 2, isMinor: false))
        #expect(MusicalKey(tonic: -1, isMinor: true) == MusicalKey(tonic: 11, isMinor: true))
    }

    @Test func detectsKeyFromTriadChroma() {
        // C, E and G loudest: C major. A, C and E loudest: A minor.
        var cMajor = [Double](repeating: 0.1, count: 12)
        cMajor[0] = 1; cMajor[4] = 0.8; cMajor[7] = 0.9
        #expect(MusicalKey.detect(from: cMajor) == MusicalKey(tonic: 0, isMinor: false))

        var aMinor = [Double](repeating: 0.1, count: 12)
        aMinor[9] = 1; aMinor[0] = 0.8; aMinor[4] = 0.9
        #expect(MusicalKey.detect(from: aMinor) == MusicalKey(tonic: 9, isMinor: true))

        #expect(MusicalKey.detect(from: [Double](repeating: 0, count: 12)) == nil)
        #expect(MusicalKey.detect(from: [1, 2, 3]) == nil)
    }
}

@Suite("Tempo estimator")
struct TempoEstimatorTests {
    /// Columns with a kick on every beat and a hi-hat on every off-beat.
    static func slices(bpm: Double, seconds: Double = 30) -> [SpectrumSlice] {
        let rate = SpectrumAnalyzer.columnsPerSecond
        let period = rate * 60 / bpm
        return (0..<Int(seconds * rate)).map { i in
            let phase = Double(i).truncatingRemainder(dividingBy: period)
            let kick: Float = phase < 3 ? 1 : 0.01
            let hat: Float = abs(phase - period / 2) < 1.5 ? 0.5 : 0.01
            return SpectrumSlice(id: i, startTime: Double(i) / rate, endTime: Double(i + 1) / rate,
                                 frequency: 60, level: 0.5, low: kick, mid: 0.01, high: hat)
        }
    }

    @Test(arguments: [100.0, 120.0, 128.0, 140.0])
    func findsTempo(bpm: Double) throws {
        let estimate = try #require(TempoEstimator.estimate(from: Self.slices(bpm: bpm)))
        #expect(abs(estimate - bpm) <= 0.5, "estimated \(estimate)")
    }

    /// Drum & bass tempos come out at half speed: 87 scores best (its "off-beats" land on the
    /// kicks) and is inside `preferredRange`, so it's never doubled back to 174.
    @Test func findsDrumAndBassTempo() throws {
        let estimate = try #require(TempoEstimator.estimate(from: Self.slices(bpm: 174)))
        withKnownIssue("TempoEstimator reports 174 BPM as 87") {
            #expect(abs(estimate - 174) <= 0.5, "estimated \(estimate)")
        }
    }

    @Test func halfTimeIsDoubledIntoPreferredRange() throws {
        let estimate = try #require(TempoEstimator.estimate(from: Self.slices(bpm: 70)))
        #expect(abs(estimate - 140) <= 0.5)
    }

    @Test func tooShortOrSilentGivesNil() {
        #expect(TempoEstimator.estimate(from: Self.slices(bpm: 120, seconds: 5)) == nil)
        let silent = (0..<3000).map { SpectrumSlice(id: $0, startTime: 0, endTime: 0, frequency: 0, level: 0, low: 0, mid: 0, high: 0) }
        #expect(TempoEstimator.estimate(from: silent) == nil)
    }
}

@Suite("Spectrum analyser")
struct SpectrumAnalyzerTests {
    @Test func analysesClickTrack() async throws {
        let folder = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(folder) }
        let url = folder.appending(path: "clicks.wav")
        try TestSupport.writeClickTrack(to: url, seconds: 12, bpm: 120)

        let analysis = try await SpectrumAnalyzer.analyze(url: url)
        #expect(abs(analysis.duration - 12) < 0.01)
        #expect(analysis.slices.count == 1800)
        #expect(analysis.slices.map(\.id) == Array(0..<1800))
        // Between clicks only the 440 Hz tone plays (bins are ~10.8 Hz wide).
        let between = analysis.slices[40]
        #expect(abs(between.frequency - 440) < 11)
        #expect(between.mid > between.low)
        #expect(analysis.bpm.map { abs($0 - 120) <= 0.5 } == true, "bpm \(String(describing: analysis.bpm))")
    }

    @Test func missingFileThrows() async {
        await #expect(throws: SpectrumAnalyzer.AnalyzerError.self) {
            try await SpectrumAnalyzer.analyze(url: URL(filePath: "/nonexistent/file.wav"))
        }
    }
}

@Suite("Saved waveforms")
struct SpectrumStorageTests {
    @Test func roundTrips() throws {
        let slices = (0..<300).map { i in
            SpectrumSlice(id: i, startTime: Double(i) / 150, endTime: Double(i + 1) / 150, frequency: Double(i) * 10,
                          level: Float(i) / 300, low: 0.1, mid: 0.2, high: 0.3)
        }
        let original = SpectrumAnalysis(duration: 2, slices: slices, key: MusicalKey(tonic: 2, isMinor: true))
        let loaded = try SpectrumAnalysis(data: original.encoded())
        #expect(loaded.duration == 2)
        #expect(loaded.key == original.key)
        #expect(loaded.slices.count == 300)
        #expect(loaded.slices.map(\.frequency) == slices.map(\.frequency))
        #expect(loaded.slices.map(\.level) == slices.map(\.level))
        #expect(loaded.slices.last?.endTime == 2)
    }

    @Test func unknownKeyRoundTrips() throws {
        let loaded = try SpectrumAnalysis(data: SpectrumAnalysis(duration: 0, slices: []).encoded())
        #expect(loaded.key == nil)
        #expect(loaded.slices.isEmpty)
    }

    @Test func rejectsDamagedData() {
        let good = SpectrumAnalysis(duration: 1, slices: []).encoded()
        #expect(throws: (any Error).self) { try SpectrumAnalysis(data: Data()) }
        #expect(throws: (any Error).self) { try SpectrumAnalysis(data: Data("NOPE".utf8) + good.dropFirst(4)) }
        #expect(throws: (any Error).self) { try SpectrumAnalysis(data: good + Data([1, 2, 3])) }
    }

    @Test func bundledDefaultLoads() throws {
        let analysis = try #require(SpectrumAnalysis.bundledDefault())
        #expect(analysis.duration > 60)
        #expect(!analysis.slices.isEmpty)
    }
}

@Suite("Track metadata")
struct TrackMetadataTests {
    @Test(arguments: [
        ("Subtronics - Bird Phone (Original Mix).wav", "Subtronics", "Bird Phone (Original Mix)"),
        ("A, B - Title - Part 2.mp3", "A, B", "Title - Part 2"),
        ("Just A Title.flac", "", "Just A Title"),
        ("  Spaced  -  Out  .wav", "Spaced", "Out"),
    ])
    func parsesFileNames(fileName: String, artist: String, title: String) {
        let metadata = TrackMetadata.fromFileName(fileName, duration: 100)
        #expect(metadata.artist == artist)
        #expect(metadata.title == title)
        #expect(metadata.duration == 100)
        #expect(metadata.sourceBookmark == nil)
    }
}
