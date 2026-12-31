---
allowed-tools: Bash, Read, Write
description: Release Projector to every user. Only when the user says ship.
argument-hint: [version]
---

The user has said ship, so do not ask between steps.

1. Commit everything outstanding with a real message, and push. If another agent has uncommitted
   work in the tree, that is the one thing to stop and ask about.
2. If the code changed since clare last read it, have clare review `<last tag>..HEAD`. Fix blockers.
3. Write the release notes to a scratch file: one `- ` line per change since the last tag, in words
   a composer or editor would use. No file names, no internals, no client names.
4. Run `scripts/ship.sh --notes <file> $ARGUMENTS` in the background. It runs full QA if this code
   has not had it, and publishes nothing until every check has passed.
5. Report its table as it stands. Anything SKIPPED, PENDING or FAILED goes first, with what
   happens next. If it stopped, fix the cause and run it again: it carries on where it was.

`--skip-qa "reason"` is only for when the user says to skip. `scripts/ship.sh --finish` completes an
install or Dropbox copy that had to wait. `scripts/unship.sh VERSION` withdraws a bad release.
