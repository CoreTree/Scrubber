//// 
// Created for Scrubber on 12/11/26
// 

import SwiftUI
import Charts
import Playgrounds
import UniformTypeIdentifiers

/// A collection track to show in the waveform view.
struct WaveformLoadRequest: Equatable {
    /// New for every request, so tapping the same song again reloads it.
    let id = UUID()
    let bookmark: Data
    /// The collection's details, used instead of the file's tags so the loaded track still
    /// matches its collection entry.
    let title: String
    let artist: String
    let album: String
    let genre: String
}

extension EnvironmentValues {
    /// Loads a collection track into the waveform view. Set by `ContentView`.
    @Entry var loadInWaveform: (WaveformLoadRequest) -> Void = { _ in }
}

/// Shows the dominant frequency of a track over time as a bar graph.
struct WaveformView: View {
    /// Details of the track currently shown, for the parent view (e.g. to add it to the library).
    /// `nil` while loading or when nothing could be loaded.
    @Binding var loadedTrack: TrackMetadata?
    /// Set to load a track from the collection.
    var request: WaveformLoadRequest? = nil

    /// For now the track is loaded by name from the app's Documents folder, which appears
    /// in the Files app under On My iPhone › Scrubber.
    static let fileName = "Subtronics-BirdPhone.wav"
    
    /// Name shown for the bundled default waveform (`DefaultWaveform.bin`).
    private static let defaultTrackName = "Subtronics - Bird Phone (Original Mix).wav"
    
    /// Hz range for the log-scaled Y axis (roughly the range of human hearing).
    private static let minHz: Double = 20
    private static let maxHz: Double = 20_000
    
    /// The shortest stretch of time you can zoom in to, in seconds.
    private static let minVisibleSeconds: Double = 2
    
    /// Bars on each side used to smooth each bar's height. Higher is smoother; 0 turns it off.
    private static let smoothingRadius = 2
    
    /// Most bars to draw at once. When more columns than this are visible, neighbouring columns
    /// are grouped into one bar, which keeps the chart fast when showing the whole track.
    private static let maxDisplayBars = 1200
    
    /// Loudness highlighting. Each bar's loudest moment is compared with the track's own loud
    /// parts (`referencePercentile` of all non-silent columns), so quiet masters still show peaks.
    /// Quiet bars fade towards `minBrightness`; bars at or above `peakThreshold` get a white core.
    private static let referencePercentile = 0.98
    private static let minBrightness = 0.35
    private static let peakThreshold: Float = 0.8
    
    /// The whole track, analysed at `SpectrumAnalyzer.columnsPerSecond`.
    @State private var analysis: SpectrumAnalysis?
    /// The level counted as "full loudness" for `analysis`. Worked out once per track.
    @State private var referenceLevel: Float = 1
    /// The band amplitude counted as full height in Bands mode. Worked out once per track.
    @State private var bandReference: Float = 1
    @State private var displayMode: DisplayMode = .bands
    @State private var errorMessage: String?
    @State private var trackName: String = Self.fileName
    @State private var isBrowsing = false
    
    /// The visible time window. `visibleLength == nil` means the whole track is shown.
    @State private var visibleStart: Double = 0
    @State private var visibleLength: Double?
    /// The visible window when the current pinch or drag began.
    @State private var zoomBase: ClosedRange<Double>?
    @State private var panBase: Double?
    
    /// Plays the audio file behind the waveform, when one is available.
    @State private var player = TrackPlayer()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(trackName)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                Picker("Display", selection: $displayMode) {
                    ForEach(DisplayMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                #if os(iOS)
                // Always available, so another track can be picked while the default is showing.
                Button("Browse…", systemImage: "folder") {
                    isBrowsing = true
                }
                .labelStyle(.iconOnly)
                #endif
            }
            
            Group {
                if let analysis {
                    chart(for: analysis)
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Text(errorMessage)
                            .foregroundStyle(.secondary)
                        #if os(iOS)
                        Button("Browse…", systemImage: "folder") {
                            isBrowsing = true
                        }
                        .buttonStyle(.borderedProminent)
                        #endif
                    }
                } else {
                    ProgressView("Analysing…")
                }
            }
            .frame(maxWidth: .infinity)
            
            if analysis != nil {
                TransportBar(player: player)
            }
        }
        .padding()
        .background(Color(white: 0.06))
        .task { await load() }
        .task(id: request?.id) {
            if let request { await load(request) }
        }
        #if os(iOS)
        .fileImporter(isPresented: $isBrowsing, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url):
                Task { await analyze(url) }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        #endif
    }
    
    private func chart(for analysis: SpectrumAnalysis) -> some View {
        let domain = visibleDomain(for: analysis)
        let bars = Self.displayBars(for: analysis.slices, in: domain)
        let heights = Self.smoothed(bars.map(\.position))
        let reference = max(referenceLevel, .leastNonzeroMagnitude)
        
        let bandScale = max(bandReference, .leastNonzeroMagnitude)
        
        return Chart {
            if displayMode == .bands {
                // Three mirrored loudness envelopes, one per band, layered largest at the back so
                // every band stays visible. Each band's height is its loudest moment within the
                // bar, so attacks stay sharp.
                ForEach(bars.indices, id: \.self) { index in
                    let bar = bars[index]
                    let layers = Band.allCases.sorted { bar.amplitude(of: $0) > bar.amplitude(of: $1) }
                    ForEach(layers, id: \.self) { band in
                        let height = Double(min(bar.amplitude(of: band) / bandScale, 1))
                        RectangleMark(
                            xStart: .value("Start", bar.start),
                            xEnd: .value("End", bar.end),
                            yStart: .value("Amplitude", -height),
                            yEnd: .value("Amplitude", height)
                        )
                        .foregroundStyle(band.color)
                    }
                }
            } else {
            ForEach(bars.indices, id: \.self) { index in
                let bar = bars[index]
                // Each bar extends the same distance above and below the centre line.
                let height = heights[index]
                // How loud this bar is compared with the track's loud parts (0...1).
                let loudness = min(bar.level / reference, 1)
                RectangleMark(
                    xStart: .value("Start", bar.start),
                    xEnd: .value("End", bar.end),
                    yStart: .value("Frequency", -height),
                    yEnd: .value("Frequency", height)
                )
                .foregroundStyle(Self.color(forPosition: height, loudness: loudness))
                
                // Peaks: a white core through the middle of the loudest bars.
                if loudness >= Self.peakThreshold {
                    RectangleMark(
                        xStart: .value("Start", bar.start),
                        xEnd: .value("End", bar.end),
                        yStart: .value("Frequency", -height * 0.5),
                        yEnd: .value("Frequency", height * 0.5)
                    )
                    .foregroundStyle(.white.opacity(0.85))
                }
            }
            }
            
            // The time axis, running through the middle of the chart.
            RuleMark(y: .value("Centre", 0))
                .foregroundStyle(.gray.opacity(0.6))
                .lineStyle(StrokeStyle(lineWidth: 1))
        }
        .chartXScale(domain: domain)
        // Hide bars that partly extend past the edges of the zoomed-in window.
        .chartPlotStyle { $0.clipped() }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                let plotFrame = proxy.plotFrame.map { geometry[$0] } ?? geometry.frame(in: .local)
                ZStack {
                    Rectangle()
                        .fill(.clear)
                        .contentShape(Rectangle())
                        .gesture(panGesture(analysis: analysis, plotWidth: plotFrame.width))
                        .simultaneousGesture(zoomGesture(analysis: analysis, plotFrame: plotFrame))
                        .onTapGesture(count: 2) {
                            withAnimation(.easeOut(duration: 0.2)) {
                                visibleStart = 0
                                visibleLength = nil
                            }
                        }
                    
                    // A separate view, so only the playhead redraws as the track plays.
                    PlayheadView(player: player, proxy: proxy, plotFrame: plotFrame)
                        .allowsHitTesting(false)
                }
            }
        }
        // Y values are mirrored about the centre: log frequency positions (0 = 20 Hz, 1 = 20 kHz)
        // in Frequency mode, or band amplitudes (0 = silent, 1 = the track's loud parts) in Bands mode.
        .chartYScale(domain: -1...1)
        .chartXAxis {
            AxisMarks(position: .top) { value in
                AxisGridLine().foregroundStyle(.gray.opacity(0.3))
                AxisValueLabel {
                    if let seconds = value.as(Double.self) {
                        Text(Self.timeString(seconds))
                    }
                }
            }
        }
        .chartYAxis {
            // Hz labels only make sense in Frequency mode; Bands mode shows loudness instead.
            if displayMode == .frequency {
                AxisMarks(values: Self.yAxisTicks) { value in
                    AxisGridLine().foregroundStyle(.gray.opacity(0.3))
                    AxisValueLabel {
                        if let position = value.as(Double.self) {
                            Text(Self.hzLabel(forPosition: position))
                        }
                    }
                }
            }
        }
        .chartXAxisLabel("Time", position: .top)
        .chartYAxisLabel(displayMode == .frequency ? "Hz" : "")
    }
    
    // MARK: - Zooming and panning
    
    /// The time range currently on screen, kept inside the track's bounds.
    private func visibleDomain(for analysis: SpectrumAnalysis) -> ClosedRange<Double> {
        let duration = max(analysis.duration, 1)
        let length = min(visibleLength ?? duration, duration)
        let start = min(max(visibleStart, 0), duration - length)
        return start...(start + length)
    }
    
    /// Pinch to zoom the time axis, keeping the moment under your fingers in place.
    private func zoomGesture(analysis: SpectrumAnalysis, plotFrame: CGRect) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let base = zoomBase ?? visibleDomain(for: analysis)
                if zoomBase == nil { zoomBase = base }
                
                let duration = max(analysis.duration, 1)
                let baseLength = base.upperBound - base.lowerBound
                let newLength = min(max(baseLength / value.magnification, Self.minVisibleSeconds), duration)
                
                // Where the pinch started, as a fraction across the plot (0 = left, 1 = right).
                let fraction = plotFrame.width > 0
                    ? min(max((value.startLocation.x - plotFrame.minX) / plotFrame.width, 0), 1)
                    : 0.5
                let anchorTime = base.lowerBound + fraction * baseLength
                
                visibleLength = newLength >= duration ? nil : newLength
                visibleStart = min(max(anchorTime - fraction * newLength, 0), duration - newLength)
            }
            .onEnded { _ in
                zoomBase = nil
            }
    }
    
    /// Drag with one finger to scroll through time while zoomed in.
    private func panGesture(analysis: SpectrumAnalysis, plotWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 5)
            .onChanged { value in
                // Panning does nothing when the whole track is visible or a pinch is in progress.
                guard visibleLength != nil, zoomBase == nil, plotWidth > 0 else { return }
                let domain = visibleDomain(for: analysis)
                let base = panBase ?? domain.lowerBound
                if panBase == nil { panBase = base }
                
                let length = domain.upperBound - domain.lowerBound
                let secondsPerPoint = length / plotWidth
                let duration = max(analysis.duration, 1)
                visibleStart = min(max(base - value.translation.width * secondsPerPoint, 0), duration - length)
            }
            .onEnded { _ in
                panBase = nil
            }
    }
    
    private func load() async {
        // Show the saved analysis of the default track straight away. It's bundled with the app,
        // so this works even when the audio file isn't on the device.
//        let url = URL.documentsDirectory.appending(path: Self.fileName)
        let url = URL(filePath: "/Users/lynx/Music/Beatport/WAV/Subtronics - Bird Phone (Original Mix).wav")
        
        if let saved = SpectrumAnalysis.bundledDefault() {
            trackName = Self.defaultTrackName
            show(saved)
            var details = TrackMetadata.fromFileName(Self.defaultTrackName, duration: saved.duration)
            details.key = saved.key
            details.bpm = saved.bpm
            loadedTrack = details
            // Playback needs the actual audio, which may not be on this device. Try the track path,
            // then the Documents folder; if neither exists the waveform still shows, just without playback.
            let candidates = [url, URL.documentsDirectory.appending(path: Self.fileName)]
            for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
                if (try? player.load(candidate)) != nil {
                    // With the real file available, prefer its tags over the file name.
                    var tagged = await TrackMetadata.load(from: candidate, duration: saved.duration)
                    tagged.key = saved.key
                    tagged.bpm = saved.bpm
                    tagged.sourceBookmark = try? candidate.bookmarkData()
                    loadedTrack = tagged
                    break
                }
            }
            return
        }
        
        await analyze(url)
    }
    
    /// Loads a track tapped in the collection, keeping the collection's title and artist.
    private func load(_ request: WaveformLoadRequest) async {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: request.bookmark, bookmarkDataIsStale: &isStale) else {
            errorMessage = "Couldn't find the audio file for \(request.title)."
            return
        }
        let name = request.artist.isEmpty ? request.title : "\(request.artist) - \(request.title)"
        await analyze(url, name: name) { details in
            details.title = request.title
            details.artist = request.artist
            details.album = request.album
            details.genre = request.genre
        }
    }

    /// Analyses `url` and resets the zoom. Used for the default track, picked files and
    /// collection tracks. `name` is shown above the waveform (the file name if `nil`), and
    /// `adjust` can change the details before they're published.
    private func analyze(_ url: URL, name: String? = nil, adjust: (inout TrackMetadata) -> Void = { _ in }) async {
        analysis = nil
        loadedTrack = nil
        errorMessage = nil
        visibleStart = 0
        visibleLength = nil
        trackName = name ?? url.lastPathComponent

        // Load for playback too (the player keeps its own access to the file). If that fails
        // the waveform can still be shown.
        try? player.load(url)

        // Files picked from outside the app's sandbox need temporary permission to read.
        // The whole track is analysed up front, so it's only needed while that runs.
        let isSecurityScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isSecurityScoped { url.stopAccessingSecurityScopedResource() }
        }

        do {
            let result = try await SpectrumAnalyzer.analyze(url: url)
            show(result)
            var details = await TrackMetadata.load(from: url, duration: result.duration)
            details.key = result.key
            details.bpm = result.bpm
            // Made while access is held, so the bookmark keeps permission to read the file later.
            details.sourceBookmark = try? url.bookmarkData()
            adjust(&details)
            loadedTrack = details
        } catch {
            errorMessage = error.localizedDescription
        }
    }
    
    /// Where `hz` sits between `minHz` (0) and `maxHz` (1) on a log scale.
    private static func logPosition(for hz: Double) -> Double {
        let position = log(hz / minHz) / log(maxHz / minHz)
        return min(max(position, 0), 1)
    }
    
    /// Hz gridlines, placed at the same distance above and below the centre line.
    private static let yAxisTicks: [Double] = [50, 100, 500, 1_000, 5_000, 10_000].flatMap { hz in
        let position = logPosition(for: hz)
        return [position, -position]
    }
    
    /// Converts a mirrored Y position back into a frequency label such as "500" or "5k".
    private static func hzLabel(forPosition position: Double) -> String {
        let hz = (minHz * pow(maxHz / minHz, abs(position))).rounded()
        return hz >= 1_000 ? "\(Int(hz / 1_000))k" : "\(Int(hz))"
    }
    
    /// Maps a frequency onto a blue (low) → red (high) hue, spaced logarithmically.
    /// Louder bars are brighter, so busy sections of the track stand out.
    private static func color(forPosition position: Double, loudness: Float) -> Color {
        let brightness = minBrightness + (1 - minBrightness) * Double(loudness)
        return Color(hue: 0.66 * (1 - position), saturation: 0.85, brightness: brightness)
    }
    
    /// The level treated as full loudness: the `referencePercentile` of non-silent column levels.
    /// Using a high percentile rather than the single loudest column stops one spike from
    /// making the rest of the track look dim.
    private static func referenceLevel(for analysis: SpectrumAnalysis) -> Float {
        let levels = analysis.slices.lazy.filter { $0.frequency > 0 }.map(\.level).sorted()
        guard !levels.isEmpty else { return 1 }
        let index = min(levels.count - 1, Int(Double(levels.count - 1) * referencePercentile))
        return max(levels[index], .leastNonzeroMagnitude)
    }
    
    /// The band amplitude treated as full height: the `referencePercentile` of each non-silent
    /// column's loudest band, so a single spike doesn't flatten the rest of the track.
    private static func bandReference(for analysis: SpectrumAnalysis) -> Float {
        let peaks = analysis.slices.lazy.filter { $0.frequency > 0 }.map { max($0.low, $0.mid, $0.high) }.sorted()
        guard !peaks.isEmpty else { return 1 }
        let index = min(peaks.count - 1, Int(Double(peaks.count - 1) * referencePercentile))
        return max(peaks[index], .leastNonzeroMagnitude)
    }
    
    /// Shows `newAnalysis` and works out its loudness references.
    private func show(_ newAnalysis: SpectrumAnalysis) {
        referenceLevel = Self.referenceLevel(for: newAnalysis)
        bandReference = Self.bandReference(for: newAnalysis)
        analysis = newAnalysis
    }
    
    /// One drawn bar: a group of neighbouring columns and their combined height.
    private struct DisplayBar {
        let start: Double
        let end: Double
        /// Log position (0...1) of the group's median frequency.
        let position: Double
        /// The loudest column level in the group, so short peaks aren't averaged away.
        let level: Float
        /// The loudest amplitude of each band within the group.
        let low: Float
        let mid: Float
        let high: Float
        
        func amplitude(of band: Band) -> Float {
            switch band {
            case .low: low
            case .mid: mid
            case .high: high
            }
        }
    }
    
    /// How the waveform's height is drawn.
    enum DisplayMode: String, CaseIterable {
        /// Loudness of the low, mid and high bands, layered.
        case bands = "Bands"
        /// The dominant frequency on a log scale.
        case frequency = "Frequency"
    }
    
    /// The frequency bands drawn in Bands mode, in back-to-front order.
    fileprivate enum Band: CaseIterable {
        case low, mid, high
        
        var color: Color {
            switch self {
            case .low: Color(hue: 0.62, saturation: 0.80, brightness: 0.85)   // blue
            case .mid: Color(hue: 0.38, saturation: 0.70, brightness: 0.80)   // green
            case .high: Color(hue: 0.50, saturation: 0.12, brightness: 1.0)   // pale, near white
            }
        }
    }
    
    /// Groups the columns inside `domain` into at most `maxDisplayBars` bars. Each bar uses the
    /// median height of its non-silent columns; fully silent groups are left out.
    private static func displayBars(for columns: [SpectrumSlice], in domain: ClosedRange<Double>) -> [DisplayBar] {
        // Columns are evenly spaced, so the visible ones can be found by index.
        let perSecond = SpectrumAnalyzer.columnsPerSecond
        let first = max(0, Int(domain.lowerBound * perSecond))
        let last = min(columns.count, Int((domain.upperBound * perSecond).rounded(.up)) + 1)
        guard first < last else { return [] }
        
        let groupSize = max(1, Int((Double(last - first) / Double(maxDisplayBars)).rounded(.up)))
        var bars: [DisplayBar] = []
        bars.reserveCapacity(maxDisplayBars)
        
        for groupStart in stride(from: first, to: last, by: groupSize) {
            let groupEnd = min(groupStart + groupSize, last)
            let voiced = columns[groupStart..<groupEnd].filter { $0.frequency > 0 }
            let positions = voiced.map { logPosition(for: $0.frequency) }.sorted()
            guard !positions.isEmpty else { continue }
            bars.append(DisplayBar(
                start: columns[groupStart].startTime,
                end: columns[groupEnd - 1].endTime,
                position: positions[positions.count / 2],
                level: voiced.map(\.level).max() ?? 0,
                low: voiced.map(\.low).max() ?? 0,
                mid: voiced.map(\.mid).max() ?? 0,
                high: voiced.map(\.high).max() ?? 0
            ))
        }
        return bars
    }
    
    /// Smooths bar heights over time. A median filter first removes one-off spikes (e.g. a single
    /// bar jumping from the bass to a harmonic), then a moving average softens what's left.
    /// `raw` must be in time order.
    private static func smoothed(_ raw: [Double]) -> [Double] {
        let radius = smoothingRadius
        guard radius > 0, raw.count > 1 else { return raw }
        
        let medians = raw.indices.map { index -> Double in
            let window = raw[max(0, index - radius)...min(raw.count - 1, index + radius)].sorted()
            return window[window.count / 2]
        }
        return medians.indices.map { index in
            let window = medians[max(0, index - radius)...min(medians.count - 1, index + radius)]
            return window.reduce(0, +) / Double(window.count)
        }
    }
    
    private static func timeString(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Playback

extension WaveformView {
    /// A vertical line at the current playback position. Only this view reads `currentTime`,
    /// so the chart itself doesn't redraw 30 times a second while the track plays.
    fileprivate struct PlayheadView: View {
        let player: TrackPlayer
        let proxy: ChartProxy
        let plotFrame: CGRect
        
        var body: some View {
            // `position(forX:)` is relative to the plot area; hide the line when it's outside
            // the zoomed-in window.
            if player.isLoaded,
               let x = proxy.position(forX: player.currentTime),
               x >= 0, x <= plotFrame.width {
                Rectangle()
                    .fill(.white)
                    .frame(width: 2, height: plotFrame.height)
                    .position(x: plotFrame.minX + x, y: plotFrame.midY)
            }
        }
    }
    
    /// Play/pause, the current and total time, and a slider for scrubbing through the track.
    fileprivate struct TransportBar: View {
        let player: TrackPlayer
        
        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    Button(player.isPlaying ? "Pause" : "Play",
                           systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                        player.togglePlayback()
                    }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    
                    Text(WaveformView.timeString(player.currentTime))
                        .monospacedDigit()
                    
                    Slider(
                        value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }),
                        in: 0...max(player.duration, 0.1)
                    )
                    
                    Text(WaveformView.timeString(player.duration))
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.white)
                .disabled(!player.isLoaded)
                
                if !player.isLoaded {
                    Text("Audio file not found on this device. Use the folder button to pick it and play.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

#Preview {
    WaveformView(loadedTrack: .constant(nil))
}

#Playground {
    print(URL.documentsDirectory.absoluteString)
}
