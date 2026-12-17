//// 
// Created for Scrubber on 12/11/26
// 

import SwiftUI
import Charts
import Playgrounds
import UniformTypeIdentifiers

/// Shows the dominant frequency of a track over time as a bar graph.
struct WaveformView: View {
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
    
    /// The whole track, analysed at `SpectrumAnalyzer.columnsPerSecond`.
    @State private var analysis: SpectrumAnalysis?
    @State private var errorMessage: String?
    @State private var trackName: String = Self.fileName
    @State private var isBrowsing = false
    
    /// The visible time window. `visibleLength == nil` means the whole track is shown.
    @State private var visibleStart: Double = 0
    @State private var visibleLength: Double?
    /// The visible window when the current pinch or drag began.
    @State private var zoomBase: ClosedRange<Double>?
    @State private var panBase: Double?
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(trackName)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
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
        }
        .padding()
        .background(Color(white: 0.06))
        .task { await load() }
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
        
        return Chart {
            ForEach(bars.indices, id: \.self) { index in
                let bar = bars[index]
                // Each bar extends the same distance above and below the centre line.
                let height = heights[index]
                RectangleMark(
                    xStart: .value("Start", bar.start),
                    xEnd: .value("End", bar.end),
                    yStart: .value("Frequency", -height),
                    yEnd: .value("Frequency", height)
                )
                .foregroundStyle(Self.color(forPosition: height))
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
            }
        }
        // Y values are log positions (0 = 20 Hz, 1 = 20 kHz), mirrored about the centre.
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
            AxisMarks(values: Self.yAxisTicks) { value in
                AxisGridLine().foregroundStyle(.gray.opacity(0.3))
                AxisValueLabel {
                    if let position = value.as(Double.self) {
                        Text(Self.hzLabel(forPosition: position))
                    }
                }
            }
        }
        .chartXAxisLabel("Time", position: .top)
        .chartYAxisLabel("Hz")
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
        if let saved = SpectrumAnalysis.bundledDefault() {
            trackName = Self.defaultTrackName
            analysis = saved
            return
        }
        
//        let url = URL.documentsDirectory.appending(path: Self.fileName)
        let url = URL(filePath: "/Users/lynx/Music/Beatport/WAV/Subtronics - Bird Phone (Original Mix).wav")
        await analyze(url)
    }
    
    /// Analyses `url` and resets the zoom. Used for both the default track and picked files.
    private func analyze(_ url: URL) async {
        analysis = nil
        errorMessage = nil
        visibleStart = 0
        visibleLength = nil
        trackName = url.lastPathComponent
        
        // Files picked from outside the app's sandbox need temporary permission to read.
        // The whole track is analysed up front, so it's only needed while that runs.
        let isSecurityScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isSecurityScoped { url.stopAccessingSecurityScopedResource() }
        }
        
        do {
            analysis = try await SpectrumAnalyzer.analyze(url: url)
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
    private static func color(forPosition position: Double) -> Color {
        Color(hue: 0.66 * (1 - position), saturation: 0.85, brightness: 1)
    }
    
    /// One drawn bar: a group of neighbouring columns and their combined height.
    private struct DisplayBar {
        let start: Double
        let end: Double
        /// Log position (0...1) of the group's median frequency.
        let position: Double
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
            let positions = columns[groupStart..<groupEnd]
                .filter { $0.frequency > 0 }
                .map { logPosition(for: $0.frequency) }
                .sorted()
            guard !positions.isEmpty else { continue }
            bars.append(DisplayBar(
                start: columns[groupStart].startTime,
                end: columns[groupEnd - 1].endTime,
                position: positions[positions.count / 2]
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

#Preview {
    WaveformView()
}

#Playground {
    print(URL.documentsDirectory.absoluteString)
}
