---
name: dj-live
description: Live DJ mode for the DJ Mac app. Stay with the set while it plays, check every transition and improve what comes next. Use only when the user types /dj-live or asks to "DJ live" or for live mode. For an ordinary set use dj-mix.
---

# Live DJ mode

First read [the dj-mix skill](../dj-mix/SKILL.md). Its rules for tracks, transitions, highlights and effects apply here too.
The difference: you do not stop after queueing. You stay until the user ends live mode. Words after the command describe the
mood, length or tracks.

## Start

1. `get_state`. If music is already playing, join in: keep the playing track and the queue, and continue from there.
2. Queue the first two or three tracks. Not more: later choices should follow how the set goes.
3. Say in one or two lines what you start with, and that "stop live" ends live mode while the music plays on.

## The loop

Call `wait` again and again. Most returns bring nothing new: say nothing and call `wait` again. If `latest_transition` changed,
do one round:

1. **Check** `latest_transition`, `effects` and `last_problem`. Was the style replaced, an effect skipped, a track lost?
   Avoid the cause next time. For example, a skipped effect was too close to a transition.
2. **Improve the next transition.** Call `get_track` for the playing and the next track unless you know them. Set `leave_at`,
   `land_at`, style and effects with `change_queued`. Leave it alone if it is good already.
3. **Look ahead.** Keep two tracks queued. Choose the new one by where the energy should go: build over a few tracks, then
   let one breathe. Do not repeat anything in `played_track_ids`.
4. **Tell** the user in one line what comes next and why. Then `wait`.

Do the round early in a track. `change_queued` refuses the next track shortly before its transition.

## When the user writes

Their messages may arrive between two waits. Act first, then answer in one line and go on with the loop.

| They want | Do |
|---|---|
| Another mood, faster, calmer | `change_queued` for the queued tracks. Go there in steps of tempo and energy |
| Not this next track | `change_queued` with another, or `remove_queued` |
| Move on | `mix_now` |
| An effect now | `play_effect` |
| "stop live" | End the loop. Say what is still queued, as the app plays it without you |
| Silence | `stop_music`, then end the loop |

## Control

- If `control` is `user`, they are mixing. Say so once, change nothing and keep calling `wait` until it returns to `agent` or `idle`.
- After a hand-back, look at the state afresh: the playing track may be another one.
- End live mode by yourself only when an agreed length is reached, DJ Mac is closed, or `control` stays `user` for about 10 minutes.
