# Scrubber
Designed as a Swift-based replacement utility for rekordbox, this little utility should be designed around replacing the majority of the functionality that Rekordbox currently provides for DJs.

## Remaining Tasks
- [ ] General
  - [ ] Viewing tracks from disk (local catalog)
    - [ ] UI
    - [ ] (code) Loading files from directory
  - [ ] Viewing waveform from songs
    - [x] Displaying waveform (UI)
    - [ ] Building waveform (Load song, frequency charting horizontally)
  - [ ] Setting Hot Cues
  - [ ] Keyboard shortcuts to jump to - and set and delete - hot cues
  - [ ] Connect via Wi-Fi to a device to mix on app remotely
- [ ] Exporting
  - [ ] Write to disk
    - [ ] /Volumes/<name>/Contents/<artist>/<song\_name>
    - [ ] /Volumes/<name>/PIONEER/
      - [ ] PDB, DB, DAT, Settings, artwork
      - [ ] USBANLZ/
  - [ ] Read from disk
    - [ ] /Volumes/<name>/Contents/<artist>/<song\_name>
    - [ ] /Volumes/<name>/PIONEER/...
  - [ ] Automated Sync / Export refreshes, or queuing up export for next USB(s) window
    - [ ] Playlists, checking/unchecking boxes for songs, (time to be creative here)
- [ ] PERFORMANCE
  - [ ] Interface with MIDI devices (DJ Decks, per spec from Rekordbox CSVs)
  - [ ] Tempo / speed adjustment (+/- 6, 10, 16, and unlimited ; this should be modifiable when using the app)
  - [ ] Start and stop tracks on deck settings
  - [ ] PAD FX featureset
  - [ ] Beat Jump
  - [ ] Beat Loop
  - [ ] STEMS (May need AI / ML model for this)
  - [ ] Transition Effects
  - [ ] Starting loops, setting entry points for loops, actively looping, and exiting loops
- [ ] (What does lighting do? How do you set it up? How do you configure it?)
