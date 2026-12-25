# DJ Mac plan

1. [x] **Two decks**: load, play, seek, tempo, volume, 3-band EQ, crossfader
2. [x] **Library**: import files and folders, search, BPM detection and correction
3. [x] **Performance features**
   - [x] Parallel scrolling waveforms with beat lines
   - [x] On-screen jogs: scratch and nudge
   - [x] Sync: match tempo and beat position to the deck being heard
     - [x] Tempo blend: fading over glides to the next track's original speed (like djay "Blend Tempo", Pioneer "Smart Fader")
   - [x] Key lock: keep pitch when tempo changes
   - [x] Cue points (saved per track) and beat loops
   - [x] Quarter- and eighth-beat loops on both decks and through MIDI loop halving
   - [x] Fader start: moving the crossfader toward a stopped deck starts it (toggle, off by default)
   - [x] Effects: filter, echo, reverb, flanger
   - [x] Two outputs: main mix and headphones on separate devices (e.g. Mac speakers + earphones)
     - Pick a device for each; keep playing if one is unplugged
     - Cue button per deck to preview it in the headphones, plus headphone volume and cue/main blend
     - Keep the two devices in time (each has its own clock); Bluetooth headphones will lag
4. [x] **Numark DJ2GO2**: jogs, faders, pads, LEDs, hot-plug, its built-in main and headphone outputs
   - [x] Test both decks’ pad and transport LEDs offline and release held Cue and jog controls on disconnect.
   - [x] Add an input checklist to the MIDI monitor for both decks and shared controls.
   - [ ] Confirm every control on the real hardware (built from published codes for the Touch model)
5. [x] **MCP server and skill**: an agent picks tracks and plans transitions; the app times them
   - Build the helper once: `swift build -c release --package-path DJAgent`
   - Open DJ Mac, start `claude` in this folder and ask it to mix (`.mcp.json` and the `dj-mix` skill are picked up there)
   - Touching any deck or mixer control takes the mix back; "Let Agent Mix" returns it
   - [x] Mix like a DJ: about 90 seconds per track, leave on a phrase or breakdown, land the next drop on the handover
   - [x] Transitions: bass swap, filter, loop roll, blend, echo out, cut; `auto` varies them
   - [x] Controls glide and glow while the agent moves them, with a transition progress bar
   - [x] Add short flanger, filter and echo accents between transitions, timed to the beat grid
   - [x] Play a one-beat slip reverse in automix. On either deck, tap REV to toggle or hold to reverse until release.

Later: streaming services, more than two decks.

## Phase 2

1. [x] Match loud passages during automix using stereo RMS and the deck volume faders.
2. [x] Detect keys, display them in the library and help the agent plan harmonic mixes.
   - Existing tracks are analyzed in the background on launch. Uncertain keys stay blank.
   - Prefer compatible Camelot codes. For distant keys, auto shortens the overlap to 16 beats. Explicit styles still take priority.
   - [x] Let agents filter MCP library searches by harmonic compatibility with a reference track.
3. [x] Record the main mix.
   - Click REC and choose a WAV file. Click the stop icon beside the timer to finish.
   - Stereo 24-bit, 44.1 kHz, after the limiter and before speaker volume. Headphone cues stay out.
   - Start a new take before the WAV limit of about 4 hours 30 minutes.
4. [x] Add performance effects on both decks. Choose a mode in the second pad row.
   - FX — toggle Phaser or Ping (ping-pong delay), tap Brake for a one-beat brake echo, or hold Stutter.
   - Roll — hold to repeat 1, 1/2, 1/4 or 1/8 beat. Release to return to the moving track.
   - Slice — hold a numbered pad to repeat that beat from the current eight-beat group. Requires a beat grid.
   - Automix also uses Phaser, Ping, Brake and Stutter as short accents. Roll and Slice are manual.
5. [x] Separate stems for independent vocal, drum, bass and other instrument mixing.
   - Stems starts off each launch. Enable it beside REC, then prepare the loaded track locally with Demucs on either deck.
   - Click to mute, drag vertically to adjust level, or right-click to solo or restore all parts.
   - [x] Cache completed stems across sessions, stop workers on quit and clean up interrupted jobs.

## Phase 3

1. [x] Reuse cached stems during automix when Stems is enabled. Never run separation automatically.
2. [x] Reduce overlapping vocals during beat-matched transitions.
3. [x] Infer eight-bar phrase boundaries from recurring bass changes, with a grid fallback.

## Phase 4

1. [x] Repair misdecoded Cyrillic titles in the library and on decks.
2. [x] Estimate energy and expose it to the agent.
3. [x] Smart playlists by tempo, key, genre and energy.
4. [x] Batch stem preparation with progress and cache management.
5. [x] Save and replay agent sets.
6. [x] Settings for audio, automix, effects and storage.

## Phase 5

1. [x] Preview and import local tracks from Serato crates, database V2 and djay Media Library into named DJ Mac lists. Preserve crate order and reuse existing tracks.
2. [x] Optionally import Serato Markers2 hot cues from MP3 tracks into empty slots 1–4.
3. [x] Import numbered djay hot cues for matching local tracks from supported TSAF v3 records.
4. [x] Import djay playlist CSV exports in order with a preview of skipped entries.

## Phase 6

1. [x] Eight more transition styles: EQ swap, long blend, double drop, loop out, build drop, chop, vocal over and drum swap.
2. [x] Custom transitions: agents send curves for the fader, EQ, filter, tempo, stems, effects and loops. The app performs them.
3. [x] Show agents bar length, vocal lines, drums and stem state, and let them check a transition before queueing it.
4. [x] Use all effects as accents between transitions, each once in random order before any repeats.
5. [x] Let agents plan effects for each track and add one to the playing track. The app fills in when they do not.
6. [x] Find the most exciting passages of each track and show them to agents.
7. [x] Mark tracks in the library that were played since the app was opened.
8. [x] Live DJ mode with `/dj-live`: the agent stays with the set, checks each transition and changes queued tracks.
9. [x] Mark tracks as explicit by hand, and let agents leave them out.
