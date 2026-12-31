# Projector

A macOS video player for composers and editors that follows a DAW over MIDI timecode. SwiftUI and AppKit,
macOS 12 and later. The user's workflow is the measure of everything: **import → optimize → place → sync**.

## How to work

- **Serve the workflow, not the request's wording.** If what was asked will not solve the need behind it, say so
  first. Find the root cause; no patch just to show progress. If you find something else wrong, report it
  rather than widening the change.
- **Do it yourself.** Never hand the user a check, cleanup or command you can run. Ask only for what needs their
  DAW, hardware, ears, taste or password, or cannot be undone.
- **Never disturb them.** They work on this Mac, often with a DAW open. Nothing of ours may appear on screen, take
  focus, make a sound, or quit an app they are using.
- **Never guess an API.** Check Apple's documentation, or the library's source in the package checkout. If you
  could not check, say so.

## Test and ship

| | |
|---|---|
| `/qa`, `scripts/qa.sh fast [Test ...]` | While working. Hidden, silent, own settings. Tests uncommitted files. |
| `scripts/qa.sh full` | Before shipping. Tests a clean copy of a commit and leaves a receipt. |
| `/ship`, `scripts/ship.sh` | When the user says **ship**. All of it, without asking between steps. |

A hook refuses the raw commands (`xcodebuild test`, `gh release create`, `open Projector`), because each has gone
wrong before. It catches slips; it is not a lock, so do not look for a way round it. The usage notes are at the top of each script.

**"Ship" is the whole sequence**: commit, push, test, build, notarize, GitHub, update feed, Dropbox, install in
`/Applications`, clear out old copies. Read the table it prints and report anything it skipped. Committing alone is
not shipping. A version already released is never replaced: a second release in a day becomes `.1`.

### How much checking

| Change | Needs |
|---|---|
| Docs, comments | Nothing |
| Code | `qa.sh fast` on what it touches, then one **clare** review of the real diff |
| Interface | The same, and look at the hidden app's screenshots |
| Release | The above, and `qa.sh full`, which `ship.sh` insists on |

Say what was tested, what was stubbed and what was not covered. A build that compiles is not a feature that works.
Commit or push only when asked; "ship" is asking.

### Agents

Do small work yourself. **thomas** researches an unfamiliar API or library. **joseph** implements an approved plan
without widening it. **clare** reviews a commit range. **cecilia** judges hidden-app screenshots blind.
**isidore** tidies the repository.

Several agents may share this Mac: use a git worktree for anything large, never commit another agent's files, and
do not edit Swift files while another agent is testing them. `qa.sh` and `ship.sh` take a lock.

## This repository is public

**Nothing in it may identify a client**: no titles, studios, real delivery filenames or watermarked frames, in
code, tests, comments, docs or commit messages. Test fixtures once named an unreleased title. Use neutral names with
the same shape (`_Dx` not `_DX`, spaces, eight-digit dates, reel numbers). Real media stays in the conversation.
No private paths or secrets either.

Only **cecilia** and the user may read `.qa-criteria/`. The criteria are worthless once the builder has seen them.

## Architecture

```
Views (SwiftUI)  →  ViewModels (@MainActor)  →  protocols in Contracts/  ←  Managers (actors)  ←  CoreMIDI, CoreAudio
```

- **Define the protocol first** for anything that crosses between interface and logic: protocols, AsyncStreams and
  Sendable types.
- **MIDI and transport state lives in Swift actors.** Never process MIDI on `@MainActor`.
- Managers do not import SwiftUI. Views do not import CoreMIDI or CoreAudio; AVFoundation only for `AVPlayerLayer`.
- Public API has DocC comments, including which thread it may be called from.
- Values have names: `SyncConstants.maxDriftFrames`, not `3`.

The rules for each layer load from `.claude/rules/` when you touch its files.

## Where things are

| | |
|---|---|
| `FEATURES.md` | Every feature, its files and where it hooks in. Add or update the entry with the change. When removing a feature, use its entry as the checklist, then move it to "Removed Features". |
| `KNOWLEDGE_BASE.md` | Patterns and lessons that were paid for. Long: search it. |
| `.claude/SESSION_STATE.md` | What is in progress, for whoever comes next. Under 60 lines; update it when you start, hand over or stop. Finished work belongs in git, lessons in the knowledge base. |
| `docs/software-update.md` | How updates reach installed copies |
| `docs/incidents/`, `docs/audits/` | What went wrong before, and what was checked |

`xcodebuild` needs `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`; the scripts set it themselves.
