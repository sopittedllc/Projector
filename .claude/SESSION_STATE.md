# Session State

> **Last Updated**: 2026-12-30
> **Shipped**: 2026.12.30.2 (picture after a locate during playback; false rate mismatch)
> **Branch**: main

What is in progress, for whoever comes next. Keep it under 60 lines: finished work is in git
(`git log -p -- .claude/SESSION_STATE.md` has the older entries), lessons go in `KNOWLEDGE_BASE.md`.

## In progress

- **Test and ship scripts** (`scripts/qa.sh`, `scripts/ship.sh`), replacing `build-release.sh`. No real release has
  been made with them yet; the steps that publish have not run.

## Waiting on something

- Dropbox may still serve 2026.12.30: the Samples drive was not connected. The next release replaces it.

## Known and left open

- Left open after the 2026-12-29 audit: see the top of `docs/audits/2026-12-29-full-qc-audit.md`.
- After switching audio output during playback, sound can sit up to about 150 ms later than before, which is under the
  200 ms correction threshold.
- `lastMixState != nil` as the test for "audio is set up" is fragile (clare, 2026-11-05).
- The `.projector` document icon may not show in Finder until its icon cache is rebuilt.
- What the DAW sent before the false 25 fps readout is unproven. Mislabelled locates, rate changes and floods of other
  MIDI now go to the diagnostic log.
- If timecode itself breaks off for over 50 ms and then catches up in a burst, the new lock can sit about 2 frames out,
  under the drift threshold. Seen only when a test stalled its own sender; not known to happen with a DAW.
- Never tested automatically: a real DAW over CoreMIDI, MIDI hot-plug, unplugging an audio device, full screen.
