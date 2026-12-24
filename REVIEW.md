# Code review: `1329c69` to `d4e714f`

Reviewed on 2026-12-24. Covers the 10 commits after `57a1764`: 29 files, +980 / -45 lines.

**Result:** 4 issues, no blockers. All 84 tests pass on a clean copy of `d4e714f`.

Line numbers refer to `d4e714f`. Uncommitted work is not covered.

**Follow-up:** All four findings reproduced in regression tests. All four tests pass after the fixes.

## Fix

### [x] 1. REV stays on after "Let Agent Mix"

- **Where:** `DJKit/Sources/DJCore/AutoMixer.swift:227` (`handBack`) and `:351` (`resetMixer`)
- **From:** `012966e`
- **Problem:** neither function turns reverse off, so a deck with REV latched keeps playing backwards while the agent mixes.
- **Confirmed:** REV was latched on the playing deck, then the mix was handed back. The deck was still reversed 5 seconds later and during the next transition.
- **Fix:** send `.setReverse(deck, false)` for both decks in `handBack()`.

### [x] 2. Re-detecting BPM during analysis brings the old BPM back

- **Where:** `DJKit/Sources/DJLibrary/Library.swift:126` (`redetectBPM`) and `:181` (`analyzeQueue`)
- **From:** older than this range. `194373a` makes it easier to hit, because it re-analyzes the whole library on first launch.
- **Problem:** the running job still uses the old BPM as `knownBPM`, then saves it as "detected". The track is already queued, so it is not analyzed again.
- **Confirmed:** a 124 BPM track wrongly tagged 100 stayed at 100 after re-detect.
- **Fix:** discard the running result and queue the track again.

## Smaller issues

Both were originally found by inspection. Regression tests reproduced both on the current branch.

### [x] 3. A failed analysis clears the key for good

- **Where:** `DJKit/Sources/DJLibrary/Library.swift:187`
- **From:** `194373a`
- **Problem:** if the file can't be read, such as on an unplugged drive, the track is marked analyzed with no key. It is not retried until the user re-detects it.
- **Fix:** keep the old key and leave the track unanalyzed when `result.analysis` is nil. Retry on the next launch, not right away, to avoid a loop.

### [x] 4. The Key column sorts in the wrong order

- **Where:** `DJKit/Sources/DJLibrary/Track.swift:22` (`sortKey`)
- **From:** `194373a`
- **Problem:** the column shows Camelot codes but sorts by pitch, giving 8B, 3B, 10B.
- **Fix:** sort by Camelot number, then letter. Compatible keys then sit close together.

## No bugs found

- WAV recording, including the ring buffer and stop handling
- Loudness matching
- Quarter- and eighth-beat loops
- Bass swap timing
- Effect accents between transitions
- Harmonic search
- Key detection: synthetic chords in all 12 major keys were recognized at 44.1, 48, 96 and 192 kHz

## Not tested

- The app's UI
- Recording from a real audio device
- Key detection on real music
