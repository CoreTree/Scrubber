//// 
// Created for Scrubber on 12/11/26
// 

import SwiftUI
import Charts

struct WaveformView: View {
    @StateObject private var monitor = AudioWaveformMonitor.shared
    private let chartGradient = LinearGradient(gradient: Gradient(colors: [.blue, .purple, .red]),
                                               startPoint: .leading,
                                               endPoint: .trailing)
    var body: some View {
        VStack(spacing: 20) {
            Text("Live Audio Waveform")
                .font(.title2.bold())
                .padding(.top, 20)
            Spacer()
            Button(action: {
                if monitor.isMonitoring {
                    monitor.stopMonitoring()
                } else {
                    Task {
                        await monitor.startMonitoring()
                    }
                }
            }) {
                Label(monitor.isMonitoring ? "Stop": "Start", systemImage: monitor.isMonitoring ? "stop.fill" : "waveform")
                    .font(.title2.bold())
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(monitor.isMonitoring ? Color.red : Color.blue)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
            }
            
            Chart(monitor.downsampledMagnitudes.indices, id: \.self) { index in
                LineMark(
                    x: .value("Frequency", index * Constants.downsampleFactor),
                    y: .value("Magnitude", monitor.downsampledMagnitudes[index])
                )
                .interpolationMethod(.catmullRom)
                .lineStyle(StrokeStyle(lineWidth: 3))
                .foregroundStyle(chartGradient)
            }
            .chartYScale(domain: 0...max(monitor.fftMagnitudes.max() ?? 0, Constants.magnitudeLimit))
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 300)
            .padding()
            .animation(.easeOut, value: monitor.downsampledMagnitudes)
        }
        .padding(.bottom, 20)
        .padding()
    }
}

#Preview {
    WaveformView()
}
