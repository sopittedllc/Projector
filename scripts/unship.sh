#!/bin/bash
#
# Withdraws a bad release: stops offering it, and points "latest" at the one before.
#
#   scripts/unship.sh VERSION [--dry-run]
#
# Copies that already updated stay on the bad version, because Sparkle never goes
# back. They need a newer, fixed build: ship one. The withdrawn release stays on
# GitHub, marked as a pre-release, so that its links and symbols can be looked into.

set -euo pipefail
source "$(dirname "$0")/lib/common.sh"
REPO="sopittedllc/Projector"
VERSION=""; DRY=""
for argument in "$@"; do
    case "${argument}" in
        --dry-run) DRY=1 ;;
        -*) die "unknown option ${argument}" ;;
        *) [ -z "${VERSION}" ] || die "one version at a time"; VERSION="${argument}" ;;
    esac
done
[ -n "${VERSION}" ] || { sed -n '3,9p' "$0" | cut -c3-; exit 2; }

take_lock; trap drop_lock EXIT
git -C "${ROOT}" fetch -q origin main
TREE="${CACHE:?}/unship-$$"
git -C "${ROOT}" worktree add -q --detach "${TREE}" origin/main
trap 'git -C "${ROOT}" worktree remove --force "${TREE}" 2>/dev/null; drop_lock' EXIT

PREVIOUS="$(python3 "${SCRIPTS}/appcast.py" --appcast "${TREE}/appcast.xml" --remove "${VERSION}")" || die "${VERSION} is not in the update feed"
[ -n "${PREVIOUS}" ] || die "there is no earlier version to fall back to"
echo "Withdrawing ${VERSION}. The newest version offered will be ${PREVIOUS}."
if [ -n "${DRY}" ]; then git -C "${TREE}" diff --stat; echo "Dry run: nothing changed."; exit 0; fi

git -C "${TREE}" commit -q -m "release: withdraw ${VERSION} from the appcast" appcast.xml
git -C "${TREE}" push -q origin HEAD:main || die "the feed was not pushed; ${VERSION} is still offered"
gh release edit "v${PREVIOUS}" -R "${REPO}" --latest >/dev/null || die "the feed is fixed, but 'latest' still points at ${VERSION}"
gh release edit "v${VERSION}" -R "${REPO}" --prerelease >/dev/null || die "the feed is fixed, but ${VERSION} is not marked as a pre-release"
echo "Done. Dropbox still has ${VERSION}: ship a fixed build to replace it. The feed takes about five minutes to change."
