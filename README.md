# DJ Mac

A two-deck DJ app for macOS, written in Swift. Mix by hand, with a Numark DJ2GO2 controller, or let an AI agent plan the set while the app performs the transitions on the beat.

![DJ Mac with two tracks playing, the mixer between the decks and the library below](docs/screenshot.png)

## Features

- **Decks:** tempo, key lock, 3-band EQ, filter, scratching, hot cues, and loops from 1/8 to 32 beats
- **Sync:** matches tempo and beats, then glides to the next track's own speed as you fade over
- **Effects:** echo, reverb, flanger, phaser, ping-pong delay, brake echo, stutter and slip reverse
- **Performance pads:** hold to roll 1 to 1/8 beat or repeat one of eight beat slices, then release to resume in time
- **Stems:** separate vocals, drums, bass and other instruments locally with optional Demucs support
- **Library:** imports files and folders, and detects BPM, beat grid and musical key
- **Outputs:** main mix and headphones on separate devices, with a cue button per deck
- **Recording:** saves the main mix as a stereo 24-bit, 44.1 kHz WAV
- **Agent mixing:** an MCP server lets an agent search your library and queue tracks
- **Controllers:** Numark DJ2GO2 and an [Android app](https://github.com/rhamdeew/dj-mac-controller) over USB

## Quickstart

1. Download the DMG from [Releases](https://github.com/rhamdeew/dj-mac/releases) and drag **DJMac** onto **Applications**. You need a Mac with Apple silicon and macOS 15 or later.
2. Open the app. The first time, allow it under **System Settings > Privacy & Security > Open Anyway**, because it is not notarized by Apple. Or allow it from the terminal, once per version:

   ```sh
   xattr -dr com.apple.quarantine /Applications/DJMac.app
   ```

3. Drop a music folder onto the library and double-click two tracks.

The [quickstart manual](docs/QUICKSTART.md) has the steps for each setup:

| Setup | What you get |
|---|---|
| [Mac app only](docs/QUICKSTART.md#1-mac-app-only) | Mix by hand with the mouse and keyboard |
| [Mac app + agent](docs/QUICKSTART.md#2-mac-app--agent) | Claude Code or another MCP agent picks the tracks, the app mixes them |
| [Mac app + Android app](docs/QUICKSTART.md#3-mac-app--android-app) | Your phone becomes a controller over USB |

## Reading the controls

- Click a control with a switch or a short underline to toggle it. The underline lights up in the deck color when active.
- Violet pads marked **Hold** or with a hand icon work while held. Release Stutter, Roll or Slice to return to the moving track.
- Mint **Tap** pads trigger a single action. Hot cues show **Set** for an empty slot and **Go** for a saved point.
- **REV** supports both a click to toggle and a hold to reverse until release. **Cue** can also be held to preview from the cue point.
- Stem pads show the current level. Drag up or down to adjust it.

## Keyboard shortcuts

| Action | Deck A | Deck B |
|---|---|---|
| Play or pause | `Q` | `P` |
| Sync | `W` | `O` |
| Loop on or off | `E` | `I` |
| Hot cues 1 to 4 | `1` `2` `3` `4` | `7` `8` `9` `0` |

`⌘F` searches the library.

## Separate a track

1. Click **Stems** beside **REC** in the toolbar. This is off at every launch. Load a track and click **Prepare stems** on the desired deck.
2. Keep mixing while the local worker runs. Click **Cancel** to stop preparation. Loading another track cancels it too.
3. Click a part to mute or restore it, drag vertically to adjust its level, or right-click to solo it or restore all parts.

With **Stems** enabled, automix looks for cached parts in the background as it prepares a transition. A cache miss keeps the original mix playing. Only **Prepare stems** starts separation.

When both tracks have stems, automix compares the vocal levels during beat-matched transitions. If both voices are prominent, it lowers the incoming voice before the handover and the outgoing voice afterwards by up to 20 dB. It leaves instrumental passages and manually adjusted vocal levels alone. Separation bleed can affect detection.

Preparing stems leaves automix running. Changing a stem level takes over the mix. Switching **Stems** off cancels preparation on both decks, restores the original mix and releases the parts from memory. Loading a new track also releases that deck's parts. The original file stays untouched.

**Prepare stems** checks the decoded audio against completed results in `~/Library/Caches/DJMac/Stems`. The same audio can be reused on either deck and after relaunch. The cache defaults to 4 GiB, about 64 MB per minute at 44.1 kHz. Older, less recently used results are evicted first. macOS may also clear cached files. Quitting cancels unfinished work and removes scratch files. The next launch cleans up abandoned jobs after a crash.

### One-time setup for a new checkout

From the repository root, use `uv` to install the optional Python worker and cache the HTDemucs model. The first setup needs internet access unless these dependencies are already cached.

```sh
uv venv --python 3.12 .build/stems
uv pip install --python .build/stems/bin/python demucs==4.1.0 numpy
.build/stems/bin/python -c 'from demucs.api import Separator; Separator(model="htdemucs", shifts=0)'
```

The app runs the worker offline. To use a different environment, set `DJMAC_STEMS_PYTHON` to the absolute path of its Python executable before launching DJ Mac. To include the local model in the tests, run `DJMAC_TEST_STEMS=1 swift test --package-path DJKit`.

## Let an agent mix

The agent picks the tracks and the app performs the transitions. The [quickstart](docs/QUICKSTART.md#2-mac-app--agent) shows how to connect Claude Code to the installed app.

To use a clone of this repository instead:

1. Build the MCP helper with `swift build -c release --package-path DJAgent`.
2. Open DJ Mac and import some music.
3. Start `claude` in this folder and ask it to play a set, such as "play an hour of deep house". It picks up `.mcp.json` and the `dj-mix` skill from here.

Touch any deck or mixer control to take over. Press **Let Agent Mix** to hand the mix back.

| Transition style | What you hear |
|---|---|
| `auto` | The default. Keeps the beat going with one of the next three, and uses `echo` if tempos are over 25% apart or unknown |
| `bass_swap` | The new track slips in without bass, then takes the bass over |
| `filter` | The tracks trade the bass, then the old one thins out |
| `tempo_ride` | The old track glides to the new tempo first, for tempos 8–25% apart |
| `eq_swap` | Highs, bass and mids change hands in quick steps |
| `long_blend` | A long blend that trades highs, mids, then bass |
| `double_drop` | Both tracks drop together with one bassline |
| `loop_out` | The old track loops under the new intro, then the loop shortens |
| `drum_swap`, `vocal_over` | New music over the old drums, or old vocals over the new track. Both need **Stems** and prepared tracks |
| `build_drop`, `chop` | The old track thins out in reverb before the drop, or cuts between the tracks |
| `blend`, `loop_roll`, `echo`, `cut` | A slow fade, a shrinking loop, an echo out and an instant switch, when you ask for them |
| `custom` | Curves the agent writes itself for the fader, EQ, filter, tempo, stems, effects and loops |

The app checks that a custom transition can be performed and warns the agent about likely clashes. The agent decides whether to use it. [Examples](.claude/skills/dj-mix/custom-transitions.md) come with the skill.

For each track, the agent can see its sections: where the intro, breakdowns and outro are, and where bass, mids, highs or harmony change. It can choose the exact moments to leave one track and land in the next. If you prepared stems, it also sees where the vocals and drums are. `check_transition` shows both tracks side by side before anything is queued.

The agent also sees up to three highlights per track: passages with full energy, a drop, vocals (with prepared stems) or one of your hot cues. It uses them to play the best parts. They are estimates from the sound, so set a hot cue on a part you want it to prefer.

The agent can also place effects in a track, such as a filter into a drop, or add one while it plays. Tracks without planned effects get a few from the app. **Settings** can turn all of them off.

The agent's tools are `get_state`, `search_library`, `get_track`, `check_transition`, `get_transition_curves`, `queue_track`, `change_queued`, `remove_queued`, `play_effect`, `mix_now`, `clear_queue`, `stop_music` and `wait`. They reach the running app through a local socket, `~/Library/Application Support/DJMac/agent.sock`.

### DJ Mix or DJ Live

Both modes use the same tools, transitions and effects, and the app performs every transition on the beat. The difference is what the agent does after the music starts: **DJ Mix** plans ahead, **DJ Live** stays and adjusts the set as it plays.

| | DJ Mix | DJ Live |
|---|---|---|
| Start it | Ask for a set: "play an hour of deep house" | Type `/dj-live`, with a wish if you like: `/dj-live one hour, start calm` |
| Queue | A fixed set is queued all at once. For an open-ended one, the agent keeps at least two tracks queued | Two or three tracks at first, then the agent keeps two queued |
| While it plays | A fixed set needs no agent | The agent checks each transition, improves the next one and chooses tracks by where the energy should go |
| Requests | Ask at any time, and the agent changes the queue | The agent acts on them between its checks and tells you what comes next |
| End | When the queue runs out | Say `stop live`, or agree on a length. Queued tracks play on |
| Claude usage | Low for a fixed set | Higher, because the agent works for the whole set |

Choose DJ Mix for background music or a set you want to start and leave alone. Choose DJ Live for a party, or when you want to steer the mood as you listen.

DJ Live can also join a set that is already playing. It keeps the current track and the queue. In both modes, touching a deck or mixer control takes over the mix, and **Let Agent Mix** hands it back.

## Library and set planning

- **All tracks** opens smart playlists by 10 BPM range, Camelot code, genre tag or energy score. Search narrows the current group.
- **Energy** is a 1–10 estimate based on rhythmic attacks, sustained level and tempo. Use `min_energy` and `max_energy` in MCP library searches. Tracks without scores are skipped when either filter is set.
- A **green check** marks tracks the audience has heard for about 10 seconds since DJ Mac was opened, or that the agent mixed in. Agents avoid repeating them. Right-click and choose **Mark as Not Played** to clear it. Quitting clears all marks.
- Mark songs as **explicit** yourself: select one or more, right-click and choose **Mark as Explicit**. They get an **E** badge. Ask the agent for a set without explicit content and it leaves them out. It can't detect explicit lyrics in unmarked tracks.
- Existing libraries are analyzed in the background on first launch after upgrading. Legacy Cyrillic titles are corrected when the filename confirms the decoded text. Music files stay unchanged.
- Enable **Stems**, select tracks and right-click **Prepare Stems**. The batch works through the selection one track at a time. Cancel stops unfinished work. Hover over the failure count for details.
- The **clock** opens the last 30 agent sets in this library. Replay uses saved track order, styles and timing with the current beat grids and settings. It requires idle decks and every source file. To hear an exact performance again, use REC while mixing.
- Open **Settings** with Command-comma or the library gear. Choose outputs, adjust the default play time and automatic effects, keep the screen on while a deck plays (on by default), or manage the stem cache. The default is 90 seconds per track. An explicit agent duration takes priority.

## Import from Serato or djay

1. Open the **Import** menu in the library and choose **Serato or djay…**.
2. Select a Serato `.crate` from `~/Music/_Serato_/Subcrates`, the Serato `database V2` file, the `.djayMediaLibrary` package under `~/Music/djay`, or a playlist CSV. Close the source app first for a consistent snapshot.
3. Review the counts and file list, then click **Import List**. Reopen it from **All tracks → Imported**. Choose **Restore Import Order** after sorting, or **Remove List Only** to keep the tracks without the list.

DJ Mac reads local audio references, keeps the first occurrence of each path and skips unsupported or unavailable entries. Reimporting the same source replaces its list. Existing DJ Mac cues and BPM edits are preserved. The source library and music files stay unchanged.

To preserve the order of a djay playlist, use [Export as CSV](https://help.algoriddim.com/user-manual/djay-pro-mac/preparing-your-music/your-collection/playlists) in djay and select the exported file. DJ Mac uses absolute local paths or file URLs in the URL or Path column. Rows without a link need a unique Title and Artist match in DJ Mac. Review **Skipped playlist entries** to see missing, repeated and ambiguous entries. Each CSV becomes one list. Import the library separately for cue points.

Format support is based on the local libraries tested. Serato crates keep their track order. The djay reader extracts explicit file URLs from local location records in a temporary database copy. It skips bookmark-only records. Streaming tracks, source beat grids and djay playlist folders are outside this import.

For Serato imports, enable **Import Serato hot cues into empty slots 1–4** in the preview to scan MP3 files for [Markers2](https://github.com/Holzhaus/serato-tags/blob/main/docs/serato_markers2.md) tags. The scan is off by default. DJ Mac keeps the stored positions in seconds, skips slots that already have a cue and ignores cues past the end. Legacy markers, loops, colors and labels are not transferred.

For djay imports, **Import djay hot cues into empty slots 1–4** appears when supported cues are found. DJ Mac matches local file records to user data by djay ID and preserves the numbered slots even if the times are out of order. Import is off by default. Existing cues, start markers, loops and unrecognized records are left alone. This reader supports the TSAF v3 layout tested here. Other versions may import tracks without cues.

## Numark DJ2GO2

Plug it in at any time. Jogs, faders, pads and LEDs are mapped, and its main and headphone outputs can be used.

The mapping was built from published codes for the Touch model. Not every control has been confirmed on real hardware yet.

### Hardware check

Click the controller name in the toolbar to see the last 12 MIDI messages and their actions. Choose **Input check** to track mapped controls on both decks. A checkmark means the app received the expected input. Turn jogs and Browse both ways, press and release Cue and Touch, and move each fader or knob. Touch applies to touch-sensitive jogs. Reset, closing the monitor or disconnecting clears the results. Verify LEDs and audio separately.

The controls remain live. Use two test tracks with disposable cue points and start with output levels low.

| Controls | What to check on the device and in DJ Mac |
|---|---|
| Browse and Load | Turn both ways, press for a free deck, then try each Load button. A playing deck should keep its track. |
| Play, Cue, Sync, headphone cue | Check each deck and its lights. Hold Cue at the cue point and release to return. Check Sync with two beat grids. |
| Jogs | Turn the rim both ways to nudge. On Touch, hold the top to scratch and release to resume. |
| Faders and knobs | Sweep both tempo and channel controls, center the crossfader, then check main and headphone levels separately. |
| Hot cues | Set and recall all four pads on each deck. Hold Pad Mode and press each pad to clear. Check the lights. |
| Auto and manual loops | Try 1, 2, 4 and 8 beats, then In, Out, toggle and halve. Check loop lights. |
| Sampler mode | Check Echo, Reverb, Flanger and Key Lock in order, including their lights. |
| Disconnect | With outputs low, unplug during a Cue preview, then during a scratch. Check release and reconnection each time. |

## Android controller

[DJ Mac Controller](https://github.com/rhamdeew/dj-mac-controller) sends the same MIDI messages as a DJ2GO2 over a USB cable, plus an effect amount slider. Rename the phone to `DJ2GO2 Phone` in Audio MIDI Setup so that DJ Mac accepts it. See the [quickstart](docs/QUICKSTART.md#3-mac-app--android-app). DJ Mac uses one controller at a time.

## Good to know

- Music files stay where they are. The library is stored in `~/Library/Application Support/DJMac/library.sqlite`.
- Automix uses recurring bass changes to align eight-bar phrases for exits, drops and effects. If the pattern is unclear, it counts from the first beat. The MCP `get_track` response reports this anchor as `phrase_start` in seconds.
- BPM and keys are estimates. Correct the BPM by tapping along. Uncertain keys stay blank.
- Bluetooth headphones lag behind the main output.
- One recording can last about 4 hours 30 minutes, the WAV size limit.

## Build from source

You need Xcode 26 or later. Open `DJMac.xcodeproj` and press Run (⌘R), or use the terminal:

```sh
xcodebuild -project DJMac.xcodeproj -scheme DJMac -configuration Release -derivedDataPath DerivedData build
open DerivedData/Build/Products/Release/DJMac.app
```

To make a DMG with the agent helper and skill inside, run `scripts/make-dmg.sh`. It writes to `dist/`.

### Releases

GitHub Actions runs only for version tags. Pushing one creates a release right away and adds the DMG once the tests pass:

```sh
git tag v0.1
git push origin v0.1
```

The DMG is not signed with an Apple Developer ID.

## Development

| Folder | Contents |
|---|---|
| `DJMac/` | SwiftUI app |
| `DJKit/` | Audio engine, library, sync, automix, MIDI and agent server, with tests |
| `DJAgent/` | `djmac-mcp`, the MCP helper that talks to the running app |
| `docs/` | Quickstart manual |
| `scripts/` | DMG packaging and the app icon |

Run the tests:

```sh
swift test --package-path DJKit
```

Use a separate library while testing the app:

```sh
DerivedData/Build/Products/Release/DJMac.app/Contents/MacOS/DJMac -libraryPath /tmp/test.sqlite
```

See [PLAN.md](PLAN.md) for the roadmap.

## License

[MIT](LICENSE)
