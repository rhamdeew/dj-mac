# DJ Mac

A two-deck DJ app for macOS, written in Swift. Mix by hand, with a Numark DJ2GO2 controller, or let an AI agent plan the set while the app performs the transitions on the beat.

## Features

- **Decks:** tempo, key lock, 3-band EQ, filter, scratching, hot cues, and loops from 1/8 to 32 beats
- **Sync:** matches tempo and beats, then glides to the next track's own speed as you fade over
- **Effects:** echo, reverb, flanger, phaser, ping-pong delay, brake echo, stutter and slip reverse
- **Performance pads:** hold to roll 1 to 1/8 beat or repeat one of eight beat slices, then release to resume in time
- **Library:** imports files and folders, and detects BPM, beat grid and musical key
- **Outputs:** main mix and headphones on separate devices, with a cue button per deck
- **Recording:** saves the main mix as a stereo 24-bit, 44.1 kHz WAV
- **Agent mixing:** an MCP server lets an agent search your library and queue tracks

## Quick start

You need macOS 15 or later and Xcode 26 or later.

1. Open `DJMac.xcodeproj` in Xcode.
2. Select the `DJMac` scheme and press Run (⌘R).
3. Import some music and load a track on each deck.

Or build from the terminal:

```sh
xcodebuild -project DJMac.xcodeproj -scheme DJMac -configuration Release -derivedDataPath DerivedData build
open DerivedData/Build/Products/Release/DJMac.app
```

## Keyboard shortcuts

| Action | Deck A | Deck B |
|---|---|---|
| Play or pause | `Q` | `P` |
| Sync | `W` | `O` |
| Loop on or off | `E` | `I` |
| Hot cues 1 to 4 | `1` `2` `3` `4` | `7` `8` `9` `0` |

`⌘F` searches the library.

## Let an agent mix

1. Build the MCP helper once:

   ```sh
   swift build -c release --package-path DJAgent
   ```

2. Open DJ Mac and import some music.
3. Start `claude` in this folder and ask it to play a set, such as "play an hour of deep house".

Claude Code picks up `.mcp.json` and the `dj-mix` skill from this folder.

Touch any deck or mixer control to take over. Press **Let Agent Mix** to hand the mix back.

Transition styles are `auto`, `bass_swap`, `filter`, `loop_roll`, `blend`, `echo` and `cut`.

## Numark DJ2GO2

Plug it in at any time. Jogs, faders, pads and LEDs are mapped, and its main and headphone outputs can be used.

The mapping was built from published codes for the Touch model. Not every control has been confirmed on real hardware yet.

## Good to know

- Music files stay where they are. The library is stored in `~/Library/Application Support/DJMac/library.sqlite`.
- BPM and keys are estimates. Correct the BPM by tapping along. Uncertain keys stay blank.
- Bluetooth headphones lag behind the main output.
- One recording can last about 4 hours 30 minutes, the WAV size limit.

## Development

| Folder | Contents |
|---|---|
| `DJMac/` | SwiftUI app |
| `DJKit/` | Audio engine, library, sync, automix, MIDI and agent server, with tests |
| `DJAgent/` | `djmac-mcp`, the MCP helper that talks to the running app |

Run the tests:

```sh
swift test --package-path DJKit
```

Use a separate library while testing the app:

```sh
DerivedData/Build/Products/Release/DJMac.app/Contents/MacOS/DJMac -libraryPath /tmp/test.sqlite
```

See [PLAN.md](PLAN.md) for the roadmap.
