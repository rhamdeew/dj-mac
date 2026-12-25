# Quickstart

Start with **1**. Then add an agent, a phone, or both.

1. [Mac app only](#1-mac-app-only)
2. [Mac app + agent, such as Claude Code](#2-mac-app--agent)
3. [Mac app + Android app](#3-mac-app--android-app)

## 1. Mac app only

You need a Mac with Apple silicon and macOS 15 or later.

### Install

1. Download `DJMac-<version>.dmg` from [Releases](https://github.com/rhamdeew/dj-mac/releases).
2. Open it and drag **DJMac** onto **Applications**.
3. Open DJMac. macOS blocks the first launch, because the app is not notarized by Apple.
4. Open **System Settings > Privacy & Security**, scroll down and click **Open Anyway**. You only do this once per version.

   Or skip steps 3 and 4 and run this in Terminal before opening the app. It removes the mark that macOS puts on downloads, so only use it on a DMG from the Releases page above:

   ```sh
   xattr -dr com.apple.quarantine /Applications/DJMac.app
   ```

No release there yet, or want to build it yourself? See [Build from source](../README.md#build-from-source).

### Play your first mix

1. Drop a music folder onto the library, or choose **Import… > Audio Files or Folders…**. Wait until BPM and key are filled in.
2. Double-click a track. It loads on a free deck. Double-click a second one for the other deck.
3. Move the crossfader all the way to deck A and press `Q` to play it.
4. Press `W` to turn on **Sync**, then `P` to start deck B. It follows the beat of deck A.
5. Slowly move the crossfader to deck B. The tempo glides to deck B's own speed.

**To hear the next track first:** choose your headphones in the **Headphones** menu of the toolbar, then turn on the headphone button above that deck's volume fader.

**To record:** click **REC** and choose where to save the WAV file.

### If something is off

| Problem | Fix |
|---|---|
| The beats don't line up | Right-click the track and choose **Detect BPM and Beats Again**, or click **Tap** on every beat |
| The BPM is twice or half the real one | Right-click the track and choose **Halve BPM** or **Double BPM** |
| No sound | Check the main output and **Vol** in the toolbar, and that the crossfader is on the playing deck |

## 2. Mac app + agent

The agent picks the tracks and the order. DJ Mac plays them and mixes on the beat. These steps use [Claude Code](https://claude.com/claude-code). Other agents that support local MCP servers can run the same helper.

### Set up once

1. Finish part 1, with DJMac in **Applications** and some music imported.
2. Connect Claude Code to DJ Mac:

   ```sh
   claude mcp add --scope user dj-mac -- /Applications/DJMac.app/Contents/Helpers/djmac-mcp
   ```

3. Teach it how to mix. Repeat this after updating DJ Mac:

   ```sh
   mkdir -p ~/.claude/skills
   cp -R /Applications/DJMac.app/Contents/Resources/{dj-mix,dj-live} ~/.claude/skills/
   ```

Working in a clone of this repository instead? Run `swift build -c release --package-path DJAgent` and start `claude` there. It finds the helper and the skills by itself.

### Play a set

1. Open DJ Mac. The agent can't start it for you.
2. Start `claude` and ask for music. Allow the `dj-mac` tools when asked. For example:
   - "Mix 6 tracks, 30 seconds each"
   - "Play an hour of calm music, then build up the energy"
   - "Play something faster next"
3. The banner in DJ Mac shows the next track and the time until the transition.
4. Want the agent to keep working on the set while it plays? Type `/dj-live`, with a wish if you like: `/dj-live start calm`. Say `stop live` to end it. It uses more of your Claude limits.

**To take over,** move any deck or mixer control, or click **Take Over**. The music goes on and the agent stops mixing. Click **Let Agent Mix** to hand it back.

### If something is off

| Problem | Fix |
|---|---|
| The agent has no DJ Mac tools | Run `/mcp` in Claude Code and check that `dj-mac` is connected |
| It says DJ Mac is not running | Open the app, then ask again |
| It says you have control | Click **Let Agent Mix** in DJ Mac |
| A transition loses the beat | Check the BPM of both tracks, as in part 1 |

## 3. Mac app + Android app

[DJ Mac Controller](https://github.com/rhamdeew/dj-mac-controller) turns a phone into a two-deck controller. The sound still comes from the Mac.

You need part 1, Android 12 or later, a phone with a USB MIDI mode, and a USB cable that carries data.

### Set up once

1. On the phone, download the APK from [Releases](https://github.com/rhamdeew/dj-mac-controller/releases) and open it. Allow installs from your browser when Android asks.
2. Connect the phone to the Mac, tap Android's USB notification and choose **MIDI**.
3. On the Mac, open **Audio MIDI Setup** and choose **Window > Show MIDI Studio**.
4. Double-click the phone and rename it to `DJ2GO2 Phone`. DJ Mac only accepts controllers with `DJ2GO2` in their name.

### Connect and play

1. Open DJ Mac.
2. Connect the phone, choose **MIDI** if Android asks, and open the controller app. It shows **● USB MIDI**.
3. Check that the DJ Mac toolbar shows the phone instead of **No controller**.
4. Pick a track with **▲ ▼** and press **LOAD** on a stopped deck, then press **PLAY**. The jog spins while the deck plays.

**A fader seems dead?** Move it past the value shown in DJ Mac. This keeps the sound from jumping.

### If something is off

| Problem | Fix |
|---|---|
| The phone shows **CONNECT** | Tap it and follow the hint, or choose **MIDI** in Android's USB notification |
| DJ Mac shows **No controller** | Check the name in MIDI Studio, then restart DJ Mac |
| Connected, but the jogs and lights don't move | Unplug the cable, wait 5 seconds and plug it back in |

The phone works together with an agent too. Moving a control on the phone takes over the mix, just as in the app.
