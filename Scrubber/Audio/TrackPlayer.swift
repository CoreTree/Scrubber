//// 
// Created for Scrubber on 12/16/26
// 

import AVFoundation
import Observation
import OSLog

/// Plays one audio file and publishes its position so views can show a playhead and scrub.
@Observable
final class TrackPlayer {
    private(set) var isPlaying = false
    /// Length of the loaded file, in seconds. `0` when nothing is loaded.
    private(set) var duration: TimeInterval = 0
    /// Playback position, in seconds. Updated about 30 times a second while playing.
    private(set) var currentTime: TimeInterval = 0
    
    private var player: AVAudioPlayer?
    /// A file picked from outside the app's sandbox, kept readable while it's loaded.
    private var securityScopedURL: URL?
    private var progressTask: Task<Void, Never>?
    
    var isLoaded: Bool { player != nil }
    
    /// Loads `url` for playback, replacing anything already loaded.
    func load(_ url: URL) throws {
        unload()
        if url.startAccessingSecurityScopedResource() {
            securityScopedURL = url
        }
        
        #if os(iOS)
        // Play through the speaker even when the ring/silent switch is set to silent.
        try AVAudioSession.sharedInstance().setCategory(.playback)
        let _ = Task {
            do {
                try await AVAudioSession.sharedInstance().activate()
            } catch {
                unload()
                os_log("[ERR] [Scrubber App-level error] \(error.localizedDescription)")
                throw error
            }
        }
        #endif
        
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            self.player = player
            duration = player.duration
            currentTime = 0
        } catch {
            unload()
            throw error
        }
    }
    
    /// Stops playback and releases the file.
    func unload() {
        progressTask?.cancel()
        progressTask = nil
        player?.stop()
        player = nil
        isPlaying = false
        duration = 0
        currentTime = 0
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
    }
    
    func togglePlayback() {
        isPlaying ? pause() : play()
    }
    
    func play() {
        if player == nil {
            return
        }
        if !player!.play() {
            return
        }
        isPlaying = true
        startProgressUpdates()
    }
    
    func pause() {
        player?.pause()
        isPlaying = false
        progressTask?.cancel()
        progressTask = nil
        if let player { currentTime = player.currentTime }
    }
    
    /// Jumps to `time` (in seconds), keeping the current play/pause state.
    func seek(to time: TimeInterval) {
        guard let player else { return }
        let clamped = min(max(time, 0), player.duration)
        player.currentTime = clamped
        currentTime = clamped
    }
    
    /// Polls the player's position while it plays, and notices when the track finishes.
    private func startProgressUpdates() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                if !player.isPlaying {
                    // Reached the end of the track.
                    self.isPlaying = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }
}
