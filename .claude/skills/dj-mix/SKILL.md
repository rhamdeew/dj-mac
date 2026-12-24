---
name: dj-mix
description: Mix music live in the DJ Mac app through its MCP tools. Use when the user asks to DJ, play a set, mix tracks, queue the next track, or keep the music going.
---

# Mixing in DJ Mac

You choose the tracks and plan the transitions. The app performs them on the beat, so plan ahead instead of reacting.

## Playing a set

1. `get_state`. If `control` is `user`, stop and ask the user to press "Let Agent Mix". Never try to work around it.
2. `search_library`, by query or BPM range. Ask about mood only if the request gives nothing to go on.
3. Order the set (see below). Call `get_track` for the tracks you will use, to see intros, breaks and outros.
4. `queue_track` for each one, in order. The first starts immediately if nothing is playing.
5. Tell the user the plan in a few lines: track, BPM, transition.
6. For a fixed set, queue everything at once and stop there: the app plays it unattended. For an open-ended one, call
   `wait` in a loop and keep at least two tracks queued.

## Choosing the order

- Keep neighbours within 6% BPM. Up to 12% can be blended but sounds stretched. 70 and 140 count as equal.
- Move the tempo in one direction over several tracks rather than back and forth.
- Do not repeat anything in `played_track_ids` unless asked.
- To change tempo or genre sharply, use `echo` or `cut`.

## Choosing the transition

| Situation | Style | Beats |
|---|---|---|
| Two dance tracks with steady drums | `bass_swap` | 32, or 64 for long intros |
| One side has little bass | `blend` | 16-32 |
| Leaving a busy or vocal track | `filter` | 16-32 |
| Tempos do not match | `echo` | 8 |
| The new track opens with a strong hit | `cut` | |

- Leave `start_at` and `entry_at` out unless `get_track` gives a reason. The defaults end the old track on a phrase and
  start the new one at its first bar.
- `start_at` is a time in the previous track, `entry_at` in the new one. Good points are where `level` or `bass` changes.
- The bass of both tracks should not play together: enter during an intro, or use `bass_swap`.
- To play only part of each track, set `start_at` earlier, at a section boundary.

## While it runs

- `last_problem` explains a track that was skipped. Queue a replacement.
- If `control` turns to `user`, say so once and wait. Your queue is kept for when they hand the mix back.
- Use `mix_now` when asked to move on, and `stop_music` only when asked for silence.
