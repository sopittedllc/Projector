#!/bin/bash
#
# Leaves one Projector on this Mac: the one in /Applications.
#
# Building leaves other copies behind - the export folder, Xcode's DerivedData -
# and Spotlight offers all of them. A month-old debug build was opened that way
# and debugged as if it were the release that had just shipped.
#
# Copies go to the Trash, never deleted outright. Left alone, and listed:
#   - anything outside the home folder, such as backups on other volumes
#   - a copy that is running and will not quit (its unsaved-changes prompt wins)
# The .xcarchive keeps its copy: it belongs to the crash symbols beside it, and
# Spotlight does not look inside.
#
# Usage: ./scripts/trash-old-copies.sh

set -u

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="com.projector.app"
KEEP="/Applications/Projector.app"
QUIT_WAIT_SECONDS=15
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"

# Without a good installed copy, the strays may be all there is.
if ! codesign --verify --strict "${KEEP}" 2>/dev/null; then
    echo "[copies] WARNING: ${KEEP} is missing or damaged. Nothing was trashed."
    exit 1
fi

# Spotlight's answer, Launch Services' answer, and the places builds leave them,
# since neither index is guaranteed to know about a build folder.
candidates() {
    mdfind "kMDItemCFBundleIdentifier == '${BUNDLE_ID}'" 2>/dev/null
    "${LSREGISTER}" -dump 2>/dev/null \
        | sed -n 's/^path: *\(.*\/Projector\.app\) (0x[0-9a-f]*)$/\1/p'
    echo "${PROJECT_DIR}/release-build/export/Projector.app"
    find "${HOME}/Library/Developer/Xcode/DerivedData" -maxdepth 8 \
        -path "*/Projector-*" -name "Projector.app" -prune 2>/dev/null
}

# Asks the copy at $1 to quit, by path: by name could reach, or launch, another.
quit_copy() {
    local pids
    pids="$(pgrep -f "^$1/Contents/MacOS/" || true)"
    [ -z "${pids}" ] && return 0
    echo "[copies] Asking the running copy to quit: $1"
    for pid in ${pids}; do
        osascript -l JavaScript -e "ObjC.import('AppKit'); \
            var a = $.NSRunningApplication.runningApplicationWithProcessIdentifier(${pid}); \
            if (!a.isNil()) a.terminate;" >/dev/null 2>&1 || true
    done
    for _ in $(seq "${QUIT_WAIT_SECONDS}"); do
        pgrep -f "^$1/Contents/MacOS/" >/dev/null || return 0
        sleep 1
    done
    return 1
}

STATUS=0
TRASHED=0
while IFS= read -r copy; do
    case "${copy}" in
        ""|"${KEEP}"|*.xcarchive/*|"${HOME}/.Trash/"*) continue ;;
    esac

    if [ ! -e "${copy}" ] && [ ! -L "${copy}" ]; then
        # A record of something already gone, such as an unmounted disk image.
        "${LSREGISTER}" -u "${copy}" >/dev/null 2>&1 || true
        continue
    fi

    case "${copy}" in
        "${HOME}/"*) ;;
        *) echo "[copies] Left alone (outside your home folder): ${copy}"; continue ;;
    esac

    # Only this app: another project may build something with the same name.
    if [ ! -L "${copy}" ]; then
        id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${copy}/Contents/Info.plist" 2>/dev/null)"
        [ "${id}" = "${BUNDLE_ID}" ] || continue
    fi

    if ! quit_copy "${copy}"; then
        echo "[copies] WARNING: still running, so not trashed: ${copy}"
        STATUS=1
        continue
    fi

    "${LSREGISTER}" -u "${copy}" >/dev/null 2>&1 || true
    if /usr/bin/trash "${copy}"; then
        TRASHED=$((TRASHED + 1))
        echo "[copies] Trashed: ${copy}"
    else
        echo "[copies] WARNING: could not trash: ${copy}"
        STATUS=1
    fi
done < <(candidates | sort -u)

"${LSREGISTER}" -f "${KEEP}" >/dev/null 2>&1 || true
echo "[copies] ${TRASHED} trashed. Kept: ${KEEP}"
exit "${STATUS}"
