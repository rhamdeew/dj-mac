# Custom transitions

Read this before queueing `style: "custom"`. A built-in style is safer. Write your own when both tracks have a clear moment
that no built-in style uses well, or when the user asks for something special. One or two in a set are enough.

## Steps

1. `get_track` for both tracks. Pick the moments to leave and land from `sections`, `drops` and `vocal_lines`.
2. Start from an example below, or from `get_transition_curves` for a built-in style.
3. `check_transition` with the times. Fix the warnings, or be able to say why each one is intended.
4. `queue_track` with the same arguments. If it still looks risky, use the closest built-in style instead.

## Rules

- `handover` is the beat where `leave_at` and `land_at` meet. Change the bass there.
- One bassline at a time. Bring `new.low` from -1 to 0 within a beat, while `old.low` goes from 0 to -1.
- Knobs are steep: `low`, `mid` and `high` at -0.5 are already 20 dB down. Use -0.2 to -0.6 to make room, -1 to remove.
- Make changes on beats 0, 16, 32 and so on. Jumps fit the first beat of a bar, slow curves fit 8 beats or more.
- At `fader` 0.5 both tracks are equally loud. Do not rest there with two full melodies in clashing keys.
- Keep `echo`, `reverb` and `ping_pong` on the old track, at 0.6 or less, near its end.
- Vary the effect from one custom transition to the next, and pick it for the moment. `flanger` is not the default:
  - `reverb`: vocals, melodies and breakdowns that should fade into space.
  - `echo`: a last word or hit that should repeat in time.
  - `ping_pong`: a sparse melody or percussion, for width.
  - `phaser`: pads, chords and slow grooves, 8 beats or more.
  - `flanger`: drums, noise and build-ups.
- Tracks more than 8% apart in tempo need a `tempo` curve that reaches 1 by the handover.
- Stem controls need `stems_prepared` for that track and `stems_enabled` in `get_state`. Otherwise the app plays `bass_swap`.

## Examples

The ideas come from DJ guides. The numbers are adapted to this app, so change them to fit the tracks.

### Layer a vocal over a groove

Adds energy quickly. Leave where the old track has a long section without vocals. Land on a section with bass, 32 beats after
a vocal starts. The old track loses its bass at the handover and leaves one phrase later.
From Crossfader's [layering technique](https://wearecrossfader.co.uk/blog/3-ways-to-mix-house-music/).

```json
{"style": "custom", "beats": 64, "handover": 32, "moves": [
  {"control": "fader", "points": [[0, 0], [2, 0.4], [31, 0.4], [33, 0.6], [62, 0.6], [64, 1]]},
  {"control": "old.mid", "points": [[0, 0], [2, -0.12], [32, -0.25]]},
  {"control": "new.low", "points": [[0, -1], [31.5, -1], [31.75, -0.075], [32, 0]]},
  {"control": "old.low", "points": [[0, 0], [31.5, 0], [31.75, -0.075], [32, -1]]}
]}
```

### Tighten a loop into the drop

Builds tension. Start at a short vocal or synth phrase in the old track. Land on the drop of the new one, after a build-up.
From [loop cutting and loop tightening](https://wearecrossfader.co.uk/blog/12-high-energy-dj-transitions/).

```json
{"style": "custom", "beats": 32, "handover": 32, "loops": [[0, 8], [16, 4], [24, 2], [28, 1], [30, 0.5]], "moves": [
  {"control": "fader", "points": [[0, 0], [8, 0], [28, 0.4], [31.5, 0.5], [32, 1]]},
  {"control": "tempo", "points": [[0, 0], [28, 1]]},
  {"control": "new.low", "points": [[0, -1], [31.75, -1], [32, 0]]},
  {"control": "old.filter", "points": [[0, 0], [24, 0.05], [32, 0.7]]},
  {"control": "old.reverb", "points": [[24, 0], [32, 0.4]]}
]}
```

### Trade the bass

For two strong basslines in matching keys, as in drum and bass: the new one takes over, the old one answers for 8 beats, then
the new one stays. Leave and land on drops, with 32 beats of full groove after both. From advice on
[double drops](https://dj.studio/blog/mix-drum-and-bass) and trading bass cuts.

```json
{"style": "custom", "beats": 64, "handover": 32, "moves": [
  {"control": "fader", "points": [[0, 0], [16, 0.4], [32, 0.5], [56, 0.5], [64, 1]]},
  {"control": "new.mid", "points": [[0, -0.4], [31, -0.2], [32, 0]]},
  {"control": "new.low", "points": [[0, -1], [31.5, -1], [32, 0], [47.5, 0], [48, -1], [55.5, -1], [56, 0]]},
  {"control": "old.low", "points": [[0, 0], [31.5, 0], [32, -1], [47.5, -1], [48, 0], [55.5, 0], [56, -1]]},
  {"control": "old.high", "points": [[48, 0], [64, -0.6]]}
]}
```

### Switch in the breakdown

For a change of mood. Leave at the start of a breakdown and land on a section with bass. The old melody rings out behind the new
beat. From the [breakdown switch and echo out](https://dj.studio/blog/mix-drum-and-bass).

```json
{"style": "custom", "beats": 24, "handover": 16, "moves": [
  {"control": "fader", "points": [[0, 0], [12, 0.3], [15, 0.35], [17, 0.7], [24, 1]]},
  {"control": "new.low", "points": [[0, -1], [15.5, -1], [15.75, -0.075], [16, 0]]},
  {"control": "old.low", "points": [[0, 0], [15.5, 0], [15.75, -0.075], [16, -1]]},
  {"control": "old.ping_pong", "points": [[14, 0], [16, 0.45], [24, 0.45]]},
  {"control": "old.filter", "points": [[16, 0], [24, 0.6]]}
]}
```

### New drums over the old groove

Needs stems of the new track. Its drums join the old track first, then everything else at the handover. DJ Hype was known for
playing [hip-hop instrumentals over house](https://www.decodedmagazine.com/dj-hype-interview/). This borrows that idea and is
not a copy of his routine.

```json
{"style": "custom", "beats": 48, "handover": 32, "moves": [
  {"control": "fader", "points": [[0, 0], [8, 0.4], [31, 0.4], [33, 0.6], [48, 1]]},
  {"control": "new.vocals", "points": [[0, 0], [31.5, 0], [32, 1]]},
  {"control": "new.other", "points": [[0, 0], [24, 0], [32, 1]]},
  {"control": "new.low", "points": [[0, -1], [31.5, -1], [31.75, -0.075], [32, 0]]},
  {"control": "old.low", "points": [[0, 0], [31.5, 0], [31.75, -0.075], [32, -1]]},
  {"control": "old.mid", "points": [[32, 0], [48, -0.5]]}
]}
```
