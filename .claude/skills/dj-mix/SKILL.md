---
name: dj-mix
description: Mix music live in the DJ Mac app through its MCP tools. Use when the user asks to DJ, play a set, mix tracks, queue the next track, or keep the music going.
---

# Mixing in DJ Mac

You choose the tracks and plan the transitions. The app performs them on the beat, so plan ahead instead of reacting.

## Playing a set

1. `get_state`. If `control` is `user`, stop and ask the user to press "Let Agent Mix". Never try to work around it.
2. `search_library`, by query or BPM range. Ask about mood only if the request gives nothing to go on.
3. Order the set (see below). Call `get_track` for each track, unless the set is long or the user is in a hurry.
4. `queue_track` for each one, in order. The first starts immediately if nothing is playing.
5. Tell the user the plan in a few lines: track, BPM, transition.
6. For a fixed set, queue everything at once and stop there: the app plays it unattended. For an open-ended one, call
   `wait` in a loop and keep at least two tracks queued. If the user wants you to work on the set while it plays, use the
   `dj-live` skill.

## Choosing the order

- Use estimated energy (1–10) to shape the set. Search with `min_energy` or `max_energy` for a specific mood. Unknown scores are excluded by energy filters.
- Keep neighbours within 6% BPM. Up to 12% can be blended but sounds stretched. 70 and 140 count as equal.
- For long overlaps, call `search_library` with `compatible_with` set to the last planned track ID
  (or the playing track ID if the queue is empty). Combine it with BPM and mood preferences.
  If the reference key is unknown or no suitable matches remain, retry without this filter.
- Among similarly suitable tracks, prefer compatible `camelot` codes for long overlaps. Use the same code,
  the same number with A/B exchanged, or a neighboring number with the same letter (12 wraps to 1).
  Missing keys are uncertain. For distant known keys keep the overlap short: 16 beats.
- Move the tempo in one direction over several tracks rather than back and forth.
- Do not repeat anything in `played_track_ids` unless asked.
- If the user wants no explicit content, pass `exclude_explicit` in every search of the set, and never queue a track with
  `explicit: true`. Only tracks the user marked have it. Do not call the others clean. If you know that an unmarked one has
  explicit lyrics, leave it out and suggest marking it.
- For tempo jumps of 8–25%, use `tempo_ride`. Avoid larger ones: reorder the set or leave a track out. Use `echo` only if there is no other way.

## How long to play each track

Play the best part, not the whole song. The app counts from where a track takes over and leaves on a phrase near that time.

| Mood | `play_seconds` |
|---|---|
| Party, high energy, short set | 45-75 |
| Normal set | Omit for the app preference (initially 90) |
| Warm-up, deep or progressive, background | 150-240 |

Vary it: give a big track longer and a filler less.

## Choosing the transition

Never break the dance flow: the beat and the bass must go on through every transition. `auto` does that, so use it by
default. Choose a style yourself when the moment calls for it:

| Situation | Style |
|---|---|
| Two dance tracks with steady drums | `bass_swap`, 32 beats, or 64 for a deep, slow set |
| Leaving a busy or vocal track | `filter` |
| Calm tracks with little bass | `blend` |
| Tempos 8–25% apart | `tempo_ride`, 32 beats |
| Raising the energy between two busy tracks | `eq_swap`, 32 beats |
| Deep or progressive tracks with matching keys | `long_blend`, 64 beats |
| Short outro, or a clean four-bar groove without vocals | `loop_out` with `start_at` on that groove |
| Two big drops, matching keys, tempos within 6% | `double_drop` with `leave_at` and `land_at` on drops |
| New melody fits the old beat, both have stems | `drum_swap` |
| Old vocals run on, new track is instrumental there, matching keys, both have stems | `vocal_over` |
| Peak moment, once or twice a set | `build_drop`, landing on a drop that follows a build-up |
| Only when the user asks for tricks | `chop`, `loop_roll`, `echo`, `cut` |
| A clear idea that no style covers | `custom`: read [custom-transitions.md](custom-transitions.md) first |

- Do not use the same style more than twice in a row, unless the set is meant to be calm.
- Run `check_transition` for `double_drop`, `drum_swap`, `vocal_over`, `custom` and other important moments. It shows what
  plays in both tracks beat by beat, and warns about clashes.
- `drum_swap` and `vocal_over` need `stems_enabled` in `get_state` and `stems_prepared` for both tracks in `get_track`.
  Without them the app plays `bass_swap`. Offer the user to prepare stems, but do not wait for it.

- For tracks played 45 seconds or less, use 16 beats.

## Playing the best parts

`highlights` in `get_track` lists up to three passages that are likely to excite people, best first. They are estimated from
energy, lift after a quiet part, vocals (with stems) and the user's hot cues, not from how listeners react.

- Pick the first, unless scores are close. Then prefer `hot cue` in `why`, as the user marked it, or `drop`.
- Set `land_at` to its `at`, and leave no earlier than its `until`.
- If two highlights are close together, play through both and leave after the second.
- For short sets, play only the best one, 30-60 seconds. For long or calm sets, start earlier in the track and let it build.
- Do not land every track on its peak. After two or three strong ones, let one track breathe.
- If your own knowledge of a song says its famous part is elsewhere, look for a section there and use that.

## Choosing the moment

By default the app leaves a track on a phrase near its play time and lands the new track's first drop on the handover.
That is fine for most sets. To do better, use the `sections` from `get_track`:

- **Leave** (`leave_at`) where the old track gives way: the start of a `breakdown` or `outro`, or a section with `bass out`.
  Do not leave in the middle of a build-up: a section with little bass and rising mids or highs before `bass in`.
- **Land** (`land_at`) where the new track takes off: a `main` section with `bass in`, or its strongest section.
- Leave enough before `land_at` for the way in: half the transition, or three quarters for `tempo_ride`.
  32 beats at 128 BPM last 15 seconds.
- `vocal_lines` lists when somebody sings, if stems were prepared. Leave between two lines, not inside one.
- Where `vocals` is given, avoid overlapping two sections with high values. Leave after the singing or use 16 beats.
- `new harmony` is a good place to change tracks, and a poor one to cross with a long blend.
- `leave_at` replaces the previous track's `play_seconds`. Make sure it comes after the point where that track landed.
- The estimates can be wrong. If a track has one long section, leave the times out and let the app choose.

After queueing, check `next_transition` in `get_state`: the real style, the tempo change and whether the keys match.
If it has a `note` or shows a problem, use `change_queued`. Say what `latest_transition` reports, not what you asked for.

## Effects

While a track plays alone, you decide about its effects with `effects` in `queue_track`. The app performs them on the beat.

- Each effect leads `into` a moment and ends there. Use times from `drops`, `breakdowns` or `sections`.
- Only times between where the track lands and where the next transition starts will play.
- One or two per track. Leave a calm set or a strong vocal alone: an empty list means no effects.
- Vary them across the set, and never use one twice in a row. Pick by what happens at that moment:

| Moment | Effects |
|---|---|
| Into a drop, or `bass in` | `filter` 8 beats, `stutter` 1-2 beats, `brake` |
| Into a breakdown, or `bass out` | `reverb` 4 beats, `echo` 2 beats |
| Long groove that needs movement | `phaser` or `flanger`, 8-16 beats |
| Sparse melody or percussion | `ping_pong` 8 beats |
| Surprise, once or twice a set | `reverse` 1 beat |

- If you leave `effects` out, the app adds a few by itself in random order. Do that when you did not call `get_track`.
- `play_effect` adds one now, for requests such as "add some echo".
- `effects` in `get_state` shows whether each one was done or skipped. If `effects_enabled` is false, the user turned them off: queue without.
- Inside a transition, effects come from `custom` curves: echo, reverb, flanger, phaser or ping_pong, one per track.

## While it runs

- `last_problem` explains a track that was skipped. Queue a replacement.
- If `control` turns to `user`, say so once and wait. Your queue is kept for when they hand the mix back.
- Use `mix_now` when asked to move on, and `stop_music` only when asked for silence.
