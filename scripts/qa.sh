#!/bin/bash
#
# Tests Projector without showing it, playing sound, or touching your settings.
#
#   scripts/qa.sh fast [Test ...]   Your current files, uncommitted work included.
#                                   No names: every unit test. Names: a class or
#                                   class/method, e.g. TimelineManagerTests QA2Editing
#   scripts/qa.sh full [commit]     A clean copy of a commit (default HEAD): unit
#                                   tests, a Release build and the whole hidden app.
#                                   A pass writes the receipt ship.sh asks for.
#
# Classes named QA* drive the whole real app, hidden (ProjectorTests/HiddenAppTests.swift).
# Tests that must be seen are in the scheme "Projector Visible Tests"; ask first.

set -uo pipefail
source "$(dirname "$0")/lib/common.sh"

MODE="${1:-}"; [ $# -gt 0 ] && shift
case "${MODE}" in fast|full) ;; *) sed -n '3,14p' "$0" | cut -c3-; exit 2 ;; esac

SRC="${CACHE:?}/src"; DERIVED="${CACHE:?}/derived"; LOGS="${CACHE:?}/logs"; MEDIA="${CACHE:?}/media"
RUN="${CACHE:?}/runs/$(date +%Y%m%d-%H%M%S)"
QA_ID="com.projector.qa"; QA_EXECUTABLE="ProjectorQA"
QA_APP="${DERIVED}/Build/Products/Debug/Projector.app"
MEDIA_SECONDS=60
KEEP_DAYS=7
STARTED="$(date +%s)"
LOG="${LOGS}/$(basename "${RUN}")-${MODE}.log"
FAILED=0; PASSED_TOTAL=0; SKIPPED_TOTAL=0; WATCHER=""

# Each line is one launch of the app. Some suites end with a sheet or alert up, so
# they cannot share a process.
HIDDEN_GROUPS=(
    "QA6Quit/testA_relaunchButton QA6Quit/testB_relaunchThenCancel QA6Quit/testC_quitSaveNewProject QA6Quit/testCa_quitSaveInPlace QA6Quit/testD0_updateWithSheetsOpen"
    "QA6Quit/testE_closeCancelAndDiscard"
    "QA6Quit/testF_closeWindowSave"
    "QA2Editing"
    "QA3SaveQuit"
    "QA4AfterFields"
    "QA5Output"
    "QA1Chase"
    "QA7Race"
    "QA8Flood"
    "QA9Stray25 QA10MidRoll"
)

cleanup() {
    [ -n "${WATCHER}" ] && kill "${WATCHER}" 2>/dev/null
    local pid
    for pid in $(pids_of_app "${QA_APP}"); do kill "${pid}" 2>/dev/null; done
    "${LSREGISTER}" -u "${QA_APP}" >/dev/null 2>&1
    defaults delete "${QA_ID}" >/dev/null 2>&1
    drop_lock
}

take_lock
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir -p "${SRC}" "${RUN}" "${MEDIA}" "${LOGS}" "${CACHE}/bin" "${RECEIPTS}"
ln -s "${MEDIA}" "${RUN}/media"; : > "${RUN}/qa.log"
# Old runs and logs, by age, inside this folder only.
find "${CACHE:?}/runs" -mindepth 1 -maxdepth 1 -type d -mtime "+${KEEP_DAYS}" -exec /usr/bin/trash {} + 2>/dev/null
find "${LOGS:?}" -name '*.log' -mtime "+${KEEP_DAYS}" -delete
find "${MEDIA:?}" -name 't-*.wav' -delete

# ---- The code under test

if [ "${MODE}" = full ]; then
    SHA="$(git -C "${ROOT}" rev-parse --verify "${1:-HEAD}^{commit}")" || die "no such commit: ${1:-HEAD}"
    [ -d "${SRC}/.git" ] || git init -q "${SRC}"
    git -C "${SRC}" fetch -q --depth 1 "file://$(git -C "${ROOT}" rev-parse --path-format=absolute --git-common-dir)" "${SHA}" 2>>"${LOG}" \
        && git -C "${SRC}" checkout -q -f --detach "${SHA}" 2>>"${LOG}" \
        && git -C "${SRC}" clean -fdxq || die "could not check out ${SHA}. See ${LOG}"
    [ -z "$(git -C "${SRC}" status --porcelain)" ] || die "the test checkout is not clean"
    echo "Full QA of $(git -C "${ROOT}" log -1 --format='%h %s' "${SHA}")"
else
    # By content, so that files which did not change are not rebuilt.
    rsync -rlpc --delete --exclude .git --exclude .claude --exclude .qa-criteria \
        --exclude release-build --exclude /build --exclude .swift-cache "${ROOT}/" "${SRC}/" || die "copy failed"
    echo "Fast QA of the files in ${ROOT}"
fi

# ---- Build once

SETTINGS=(PROJECTOR_QA_CONDITION=PROJECTOR_QA "PROJECTOR_BUNDLE_ID=${QA_ID}" "PROJECTOR_EXECUTABLE=${QA_EXECUTABLE}")

build() { # name, xcodebuild arguments...
    local name="$1" start; start="$(date +%s)"; shift
    # Utility priority: a build must not take processor time from a running DAW.
    if ! taskpolicy -c utility xcodebuild -project "${SRC}/Projector.xcodeproj" -scheme Projector \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath "${DERIVED}" "$@" >>"${LOG}" 2>&1; then
        echo "FAIL  ${name}"
        grep -E "error:|BUILD FAILED" "${LOG}" | sort -u | head -12 | cut -c1-240
        die "${name}. Log: ${LOG}"
    fi
    echo "PASS  ${name} ($(elapsed "${start}"))"
}

build "test build" build-for-testing "${SETTINGS[@]}"
XCTESTRUN="$(ls -t "${DERIVED}"/Build/Products/*.xctestrun 2>/dev/null | head -1)"
[ -n "${XCTESTRUN}" ] || die "the build produced nothing to run. Log: ${LOG}"

# ---- Watch for anything a person would notice

if [ ! -x "${CACHE}/bin/watch-windows" ] || [ "${SCRIPTS}/lib/watch-windows.swift" -nt "${CACHE}/bin/watch-windows" ]; then
    xcrun swiftc -O "${SCRIPTS}/lib/watch-windows.swift" -o "${CACHE}/bin/watch-windows" >>"${LOG}" 2>&1 \
        || die "window watcher did not compile. Log: ${LOG}"
fi
"${CACHE}/bin/watch-windows" "${QA_EXECUTABLE}" > "${RUN}/seen.txt" &
WATCHER=$!
USER_COPY="$(pids_of_app "${INSTALLED_APP}")"

# ---- Run

run_tests() { # label, hidden app (0 or 1), xcodebuild arguments...
    local label="$1" rig="$2" start result counts status passed failed skipped
    start="$(date +%s)"; shift 2
    result="${RUN}/$(tr -c 'A-Za-z0-9\n' '-' <<< "${label}").xcresult"
    TEST_RUNNER_PROJECTOR_QA_RIG="${rig}" TEST_RUNNER_PROJECTOR_QA_DIR="${RUN}" \
        xcodebuild test-without-building -xctestrun "${XCTESTRUN}" -destination 'platform=macOS,arch=arm64' \
        -parallel-testing-enabled NO -resultBundlePath "${result}" "$@" >>"${LOG}" 2>&1
    status=$?
    counts="$(xcrun xcresulttool get test-results summary --path "${result}" 2>>"${LOG}" | python3 -c '
import json, sys
try: r = json.load(sys.stdin)
except ValueError: print("0 0 0"); sys.exit()
print(r.get("passedTests", 0), r.get("failedTests", 0), r.get("skippedTests", 0))
for f in r.get("testFailures", [])[:8]:
    print("      %s: %s" % (f.get("testIdentifierString", "?"), f.get("failureText", "").replace("\n", " ")[:200]))')"
    read -r passed failed skipped <<< "$(head -1 <<< "${counts}")"
    PASSED_TOTAL=$((PASSED_TOTAL + passed)); SKIPPED_TOTAL=$((SKIPPED_TOTAL + skipped))
    if [ "${status}" -eq 0 ] && [ "${failed}" -eq 0 ] && [ "${passed}" -gt 0 ]; then
        echo "PASS  ${label}: ${passed} passed, ${skipped} skipped ($(elapsed "${start}"))"
    else
        FAILED=1
        echo "FAIL  ${label}: ${passed} passed, ${failed} failed, ${skipped} skipped (exit ${status}, $(elapsed "${start}"))"
        tail -n +2 <<< "${counts}"
    fi
}

make_media() {
    local pair file
    for pair in m2398:24000/1001 m24:24 m25:25 m2997:30000/1001; do
        file="${MEDIA}/${pair%%:*}"
        [ -f "${file}.mov" ] && continue
        command -v ffmpeg >/dev/null || die "ffmpeg is needed to make the test movies: brew install ffmpeg"
        ffmpeg -nostdin -y -loglevel error -f lavfi -i "testsrc=size=640x360:rate=${pair#*:}:duration=${MEDIA_SECONDS}" \
            -c:v libx264 -g 48 -pix_fmt yuv420p "${file}.part.mov" >>"${LOG}" 2>&1 \
            && mv "${file}.part.mov" "${file}.mov" || die "could not make ${file}.mov. Log: ${LOG}"
    done
}

run_hidden() { # space-separated tests that share one launch
    local test arguments=() label="$1"
    for test in $1; do arguments+=("-only-testing:ProjectorTests/${test}"); done
    case "${label}" in *" "*/*) label="${label%%/*} (${#arguments[@]} tests)" ;; esac
    make_media
    run_tests "hidden app, ${label}" 1 "${arguments[@]}"
}

run_units() {
    local class arguments=()
    for class in $(sed -n 's/^final class \(QA[0-9][A-Za-z0-9]*\): .*/\1/p' "${SRC}/ProjectorTests/HiddenAppTests.swift"); do
        arguments+=("-skip-testing:ProjectorTests/${class}")
    done
    run_tests "unit tests" 0 "${arguments[@]}"
}

if [ "${MODE}" = full ]; then
    run_units
    for group in "${HIDDEN_GROUPS[@]}"; do run_hidden "${group}"; done
    # Its own bundle ID, so that this never looks like a second copy of the app.
    build "Release build" build -configuration Release CODE_SIGNING_ALLOWED=NO "PROJECTOR_BUNDLE_ID=${QA_ID}"
elif [ $# -eq 0 ]; then
    run_units
else
    units=()
    for test in "$@"; do
        case "${test}" in
            PlayerPresentationTests*) die "PlayerPresentationTests fills the screen. Ask the user, then use the scheme 'Projector Visible Tests'." ;;
            QA[0-9]*) run_hidden "${test}" ;;
            *) units+=("-only-testing:ProjectorTests/${test}") ;;
        esac
    done
    [ ${#units[@]} -gt 0 ] && run_tests "unit tests" 0 "${units[@]}"
fi

# ---- Did anyone notice?

kill "${WATCHER}" 2>/dev/null; WATCHER=""
if [ -s "${RUN}/seen.txt" ]; then
    FAILED=1; echo "FAIL  the test copy could be seen:"; head -5 "${RUN}/seen.txt" | sed 's/^/      /'
else
    echo "PASS  nothing visible, never the active app"
fi
if [ -n "${USER_COPY}" ] && [ "${USER_COPY}" != "$(pids_of_app "${INSTALLED_APP}")" ]; then
    echo "NOTE  the installed Projector quit or was reopened during the run"
fi

STUBBED="CoreMIDI, audible output, window visibility, alert answers, the last step of quitting"
UNCOVERED="the release build opening CoreMIDI (tests run a test build without it), a real DAW over MIDI, MIDI hot-plug, unplugging an audio device, full screen"
if [ "${MODE}" = full ]; then
    echo "      Stubbed: ${STUBBED}"
    echo "      Not covered: ${UNCOVERED}"
fi
echo "      Log: ${LOG}"
echo "      Measurements and screenshots: ${RUN}"
if [ "${FAILED}" -ne 0 ]; then echo "QA FAILED after $(elapsed "${STARTED}")"; exit 1; fi

if [ "${MODE}" = full ]; then
    RECEIPT="${RECEIPTS}/$(code_fingerprint "${SHA}").json"
    python3 - "${RECEIPT}" "${SHA}" "${PASSED_TOTAL}" "${SKIPPED_TOTAL}" "$(xcodebuild -version | tr '\n' ' ')" "${STUBBED}" "${UNCOVERED}" <<'PY'
import datetime, json, sys
path, sha, passed, skipped, xcode, stubbed, uncovered = sys.argv[1:]
json.dump({"commit": sha, "finished": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
           "passed": int(passed), "skipped": int(skipped), "xcode": xcode.strip(),
           "stubbed": stubbed, "notCovered": uncovered}, open(path, "w"), indent=2)
PY
    echo "      Receipt: ${RECEIPT}"
fi
echo "QA PASSED: ${PASSED_TOTAL} tests in $(elapsed "${STARTED}")"
