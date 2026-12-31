#!/bin/bash
#
# Leaves one Projector on this Mac: the one in /Applications.
#
# Building leaves other copies behind and Spotlight offers all of them. A month-old
# debug build was opened that way and debugged as if it were the release.
#
# Copies go to the Trash, never deleted outright. Left alone, and listed:
#   - anything outside the home folder, such as backups on other volumes
#   - a copy that is running, because it may be in use or under test
# An .xcarchive keeps its copy: Spotlight does not look inside.

set -u
source "$(dirname "$0")/lib/common.sh"

# Without a good installed copy, the strays may be all there is.
if ! codesign --verify --strict "${INSTALLED_APP}" 2>/dev/null; then
    echo "[copies] WARNING: ${INSTALLED_APP} is missing or damaged. Nothing was trashed."
    exit 1
fi

# Spotlight's answer, Launch Services' answer, and where builds leave them, since
# neither index is sure to know about a build folder.
candidates() {
    mdfind "kMDItemCFBundleIdentifier == '${BUNDLE_ID}'" 2>/dev/null
    "${LSREGISTER}" -dump 2>/dev/null | sed -n 's/^path: *\(.*\/Projector\.app\) (0x[0-9a-f]*)$/\1/p'
    find "${HOME}/Library/Developer/Xcode/DerivedData" -maxdepth 8 \
        -path "*/Projector-*" -name "Projector.app" -prune 2>/dev/null
}

STATUS=0; TRASHED=0
# On its own descriptor, so that nothing run inside the loop can swallow the list.
while IFS= read -r copy <&3; do
    case "${copy}" in
        ""|"${INSTALLED_APP}"|*.xcarchive/*|"${HOME}/.Trash/"*|"${STATE}/"*|"${CACHE}/"*) continue ;;
    esac
    if [ ! -e "${copy}" ] && [ ! -L "${copy}" ]; then
        # A record of something already gone, such as an unmounted disk image.
        "${LSREGISTER}" -u "${copy}" >/dev/null 2>&1
        continue
    fi
    case "${copy}" in
        "${HOME}/"*) ;;
        *) echo "[copies] Left alone (outside your home folder): ${copy}"; continue ;;
    esac
    # Only this app: another project may build something with the same name. A link
    # is judged by what it points at; trashing it removes the link alone.
    id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${copy}/Contents/Info.plist" 2>/dev/null)"
    [ "${id}" = "${BUNDLE_ID}" ] || continue
    if [ -n "$(pids_of_app "${copy}")" ]; then
        echo "[copies] Left alone (running): ${copy}"
        continue
    fi
    "${LSREGISTER}" -u "${copy}" >/dev/null 2>&1
    if /usr/bin/trash "${copy}" </dev/null; then
        TRASHED=$((TRASHED + 1)); echo "[copies] Trashed: ${copy}"
    else
        STATUS=1; echo "[copies] WARNING: could not trash: ${copy}"
    fi
done 3< <(candidates | sort -u)

"${LSREGISTER}" -f "${INSTALLED_APP}" >/dev/null 2>&1
echo "[copies] ${TRASHED} trashed. Kept: ${INSTALLED_APP}"
exit "${STATUS}"
