---
allowed-tools: Bash, Read
description: Test Projector hidden, without disturbing the user. Use while working and before saying something works.
argument-hint: [fast [Test ...] | full [commit]]
---

Run `scripts/qa.sh $ARGUMENTS`. With no arguments, choose:

- `fast TestClass ...` for what the change touches. Add the hidden suites that cover it
  (`QA1Chase` timecode, `QA2Editing` keys and fields, `QA3SaveQuit` and `QA6Quit` saving and
  quitting, `QA5Output` audio output, `QA7Race` to `QA10MidRoll` awkward MIDI).
- `full` on a commit, before shipping. It takes about ten minutes: run it in the background.

Then:

1. If the interface changed, look at the PNGs in the run folder it prints. A passing test does
   not see a misaligned control.
2. If no test covers the change, add one to `ProjectorTests/HiddenAppTests.swift`. Give it a real
   pass/fail limit, and never stub the step whose result it claims.
3. Report what passed, what failed, what was stubbed, and what only the user can check: their DAW,
   their hardware, their ears, their taste. Do not hand over a check you could have run.
