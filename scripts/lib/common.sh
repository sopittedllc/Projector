# Shared by qa.sh, ship.sh, unship.sh and trash-old-copies.sh. Source it; do not run it.
# shellcheck shell=bash disable=SC2034

# xcode-select points at the command line tools on this Mac, which have no xcodebuild.
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPTS="${ROOT}/scripts"
BUNDLE_ID="com.projector.app"
INSTALLED_APP="${PROJECTOR_INSTALLED_APP:-/Applications/Projector.app}"  # overridden only to test the install step
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"

# Kept: test receipts, symbols and DMGs of shipped builds, and unfinished steps.
STATE="${PROJECTOR_STATE_DIR:-${HOME}/Library/Application Support/Projector Release}"
RECEIPTS="${STATE}/receipts"
# Disposable: checkouts, build products, logs.
CACHE="${PROJECTOR_CACHE_DIR:-${HOME}/Library/Caches/ProjectorQA}"

die() { echo "FAILED: $*" >&2; exit 1; }

# Everything that can change what the app does or how it is tested. Two commits
# with the same value need testing once, so a docs or appcast commit costs nothing.
code_fingerprint() {
    git -C "${ROOT}" ls-tree -r "$1" -- \
        Projector ProjectorQuickLook ProjectorTests Projector.xcodeproj \
        scripts/qa.sh scripts/lib | shasum -a 256 | cut -c1-24
}

# One QA or ship run at a time: they share build folders and the test copy's settings.
take_lock() {
    [ -n "${PROJECTOR_LOCK_HELD:-}" ] && return 0
    mkdir -p "${STATE:?}"
    local lock="${STATE:?}/lock" owner
    if ! mkdir "${lock}" 2>/dev/null; then
        owner="$(cat "${lock}/pid" 2>/dev/null || true)"
        # By command as well as number, because numbers are used again.
        if grep -qE 'ship\.sh|qa\.sh' <<< "$(ps -p "${owner:-0}" -o command= 2>/dev/null)" \
            || { [ -z "${owner}" ] && [ -z "$(find "${lock}" -maxdepth 0 -mmin +1)" ]; }; then
            die "another QA or ship run is going (process ${owner:-starting}). Lock: ${lock}"
        fi
        echo "Taking over a lock left by a run that is gone (process ${owner:-unknown})."
    fi
    echo $$ > "${lock}/pid"
    export PROJECTOR_LOCK_HELD=1
    LOCK_IS_MINE=1
}
drop_lock() {
    [ -n "${LOCK_IS_MINE:-}" ] || return 0
    rm -f "${STATE:?}/lock/pid"
    rmdir "${STATE:?}/lock"
}

# Process IDs of the copy whose bundle is exactly $1. Never by name: test copies,
# old builds and the installed app would all match "Projector".
pids_of_app() {
    local pid path
    ps -axo pid=,comm= | while read -r pid path; do
        case "${path}" in "$1/Contents/MacOS/"*) echo "${pid}" ;; esac
    done
}

elapsed() { printf '%dm%02ds' $(( ($(date +%s) - $1) / 60 )) $(( ($(date +%s) - $1) % 60 )); }
