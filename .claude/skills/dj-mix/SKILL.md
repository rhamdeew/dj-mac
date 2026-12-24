---
name: dj-mix
description: Mix music live in the DJ Mac app through its MCP tools. Use when the user asks to DJ, play a set, mix tracks, queue the next track, or keep the music going.
---

# Mixing in DJ Mac

You choose the tracks and plan the transitions. The app performs them on the beat, so plan ahead instead of reacting.

## Playing a set

1. `get_state`. If `control` is `user`, stop and ask the user to press "Let Agent Mix". Never try to work around it.
2. `search_library`, by query or BPM range. Ask about mood only if the request gives nothing to go on.
3. Order the set (see below). Call `get_track` where you want to pick a certain part.
4. `queue_track` for each one, in order. The first starts immediately if nothing is playing.
5. Tell the user the plan in a few lines: track, BPM, transition.
6. For a fixed set, queue everything at once and stop there: the app plays it unattended. For an open-ended one, call
   `wait` in a loop and keep at least two tracks queued.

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
| Only when the user asks for tricks | `loop_roll`, `echo`, `cut` |

- For tracks played 45 seconds or less, use 16 beats.
- Leave `start_at` and `entry_at` out unless you want a certain moment. By default the intro is skipped and the new
  track's drop lands on the handover.
- `get_track` lists `drops` and `breakdowns`. When available, `phrase_start` anchors the estimated eight-bar phrases and `sections_32_beats` in seconds. Use it for phrase timing. The app falls back to `first_beat` when bass changes are ambiguous. `start_at` is a time in the previous track, `entry_at` in the new one.

## While it runs

- `last_problem` explains a track that was skipped. Queue a replacement.
- If `control` turns to `user`, say so once and wait. Your queue is kept for when they hand the mix back.
- Use `mix_now` when asked to move on, and `stop_music` only when asked for silence.
