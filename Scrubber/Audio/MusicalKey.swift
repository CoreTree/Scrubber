//// 
// Created for Scrubber on 12/16/26
// 

import Foundation

/// One of the 24 major and minor keys, with Camelot (e.g. "7A") and musical ("D minor") names.
nonisolated struct MusicalKey: Hashable, Sendable {
    /// Pitch class of the tonic: 0 = C, 1 = C♯/D♭ … 11 = B.
    let tonic: Int
    let isMinor: Bool
    
    init(tonic: Int, isMinor: Bool) {
        self.tonic = ((tonic % 12) + 12) % 12
        self.isMinor = isMinor
    }
    
    private static let noteNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
    
    /// e.g. "D minor" or "F♯ major".
    var name: String { "\(Self.noteNames[tonic]) \(isMinor ? "minor" : "major")" }
    
    /// e.g. "Dm" or "F♯".
    var shortName: String { Self.noteNames[tonic] + (isMinor ? "m" : "") }
    
    /// Camelot wheel position, e.g. "7A" for D minor or "8B" for C major. Neighbouring numbers and
    /// the same number with the other letter mix harmonically.
    var camelot: String {
        // Minor keys share a number with their relative major, three semitones up.
        let majorTonic = isMinor ? (tonic + 3) % 12 : tonic
        // Each step of a fifth (7 semitones) moves one place round the wheel; C major is 8B.
        let number = ((majorTonic * 7) % 12 + 7) % 12 + 1
        return "\(number)\(isMinor ? "A" : "B")"
    }
    
    /// Parses a Camelot code like "7A" or "8b". Returns `nil` for anything else.
    init?(camelot: String) {
        let code = camelot.trimmingCharacters(in: .whitespaces).uppercased()
        guard let letter = code.last, letter == "A" || letter == "B",
              let number = Int(code.dropLast()), (1...12).contains(number) else {
            return nil
        }
        // Undo the wheel mapping: find the major tonic with this number.
        guard let majorTonic = (0..<12).first(where: { ((($0 * 7) % 12 + 7) % 12 + 1) == number }) else {
            return nil
        }
        let isMinor = letter == "A"
        self.init(tonic: isMinor ? majorTonic - 3 : majorTonic, isMinor: isMinor)
    }
    
    // MARK: - Detection
    
    /// Krumhansl–Kessler key profiles: how strongly each scale degree (from the tonic) is
    /// associated with a major or minor key.
    private static let majorProfile: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minorProfile: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
    
    /// The key whose profile best matches `chroma` (12 values, C to B, of how much each pitch
    /// class was heard). Returns `nil` if the chroma is empty.
    static func detect(from chroma: [Double]) -> MusicalKey? {
        guard chroma.count == 12, chroma.contains(where: { $0 > 0 }) else { return nil }
        
        var best: (key: MusicalKey, score: Double)?
        for tonic in 0..<12 {
            for isMinor in [false, true] {
                let profile = isMinor ? minorProfile : majorProfile
                // Rotate the profile so its first entry lines up with this tonic.
                let rotated = (0..<12).map { profile[($0 - tonic + 12) % 12] }
                let score = correlation(chroma, rotated)
                if score > (best?.score ?? -.infinity) {
                    best = (MusicalKey(tonic: tonic, isMinor: isMinor), score)
                }
            }
        }
        return best?.key
    }
    
    /// Pearson correlation of two equal-length arrays.
    private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let meanA = a.reduce(0, +) / Double(a.count)
        let meanB = b.reduce(0, +) / Double(b.count)
        var numerator = 0.0, sumA = 0.0, sumB = 0.0
        for (x, y) in zip(a, b) {
            numerator += (x - meanA) * (y - meanB)
            sumA += (x - meanA) * (x - meanA)
            sumB += (y - meanB) * (y - meanB)
        }
        let denominator = (sumA * sumB).squareRoot()
        return denominator > 0 ? numerator / denominator : 0
    }
}
