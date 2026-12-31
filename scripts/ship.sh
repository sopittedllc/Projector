#!/bin/bash
#
# Releases Projector: the commit that was tested, to every place it is offered.
#
#   scripts/ship.sh --notes FILE [version]   Ship HEAD. FILE holds one "- " line per
#                                            change, in words a user would use.
#   scripts/ship.sh --dry-run [version]      Everything up to publishing; nothing public.
#   scripts/ship.sh --finish                 Do what the last release had to leave: the
#                                            install (app was open) or Dropbox (no drive).
#
#   --skip-qa "reason"   Only when the user says so. The reason is in the report.
#
# Needs a clean, pushed commit and a full QA pass of the same code; runs the QA if
# there is none. If it stops part-way, run it again: finished steps are not repeated.
# Nothing is public until the DMG has been built, notarized, checked and started.

set -euo pipefail
source "$(dirname "$0")/lib/common.sh"

TEAM_ID="G398H44H6X"
IDENTITY="Developer ID Application: Keegan DeWitt (${TEAM_ID})"
NOTARY_PROFILE="notary"
REPO="sopittedllc/Projector"
FEED="https://raw.githubusercontent.com/${REPO}/main/appcast.xml"
STABLE_URL="https://github.com/${REPO}/releases/latest/download/Projector.dmg"
MINIMUM_FREE_GB=5
LINK_WAIT=180       # seconds for a GitHub download to serve the new file
FEED_WAIT=600       # GitHub caches the feed for five minutes
DROPBOX_WAIT=300
SELF_CHECK_LIMIT=60

# A synced folder, not an API. The share link belongs to the file at this path, so
# Projector.dmg must be written over in place, never deleted and made again.
DROPBOX_ROOT="/Volumes/Samples/So Pitted Dropbox"
DROPBOX_DIR="${DROPBOX_ROOT}/So Pitted - Team Folder/_Projector Builds"
DROPBOX_URL="https://www.dropbox.com/scl/fi/xyai0iiwqpumwgvpuxelw/Projector.dmg?rlkey=lc8er7qall0nl1fnd0i56jeui&dl=1"

DRY=""; FINISH=""; SKIP_QA=""; NOTES=""; VERSION=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1 ;;
        --finish) FINISH=1 ;;
        --skip-qa) SKIP_QA="${2:-}"; [ -n "${SKIP_QA}" ] || die "--skip-qa needs the user's reason"; shift ;;
        --notes) NOTES="${2:-}"; [ -s "${NOTES}" ] || die "--notes needs a file with something in it"; shift ;;
        -*) die "unknown option $1" ;;
        *) VERSION="$1" ;;
    esac
    shift
done
[[ -z "${VERSION}" || "${VERSION}" =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "'${VERSION}' is not a version number"

[ -z "${DRY}" ] || [ -z "${FINISH}" ] || die "--finish really installs, so it has no dry run"

STARTED="$(date +%s)"
PENDING="${STATE:?}/pending"
SHIP="${CACHE:?}/ship"
REPORT=(); MISSED=0
mkdir -p "${SHIP}" "${PENDING}"
LOG="${SHIP}/$(date +%Y%m%d-%H%M%S).log"

row() { REPORT+=("$(printf '%-8s %-12s %s' "$1" "$2" "$3")"); echo "$(printf '%-8s %-12s %s' "$1" "$2" "$3")"; }
missed() { row "$@"; MISSED=1; }
finish() {
    local status=$?
    if [ "${status}" -ne 0 ] && [ -z "${REPORTED:-}" ]; then
        echo; echo "STOPPED before the end. Log: ${LOG}"; tail -5 "${LOG}" 2>/dev/null | cut -c1-240
    fi
    [ ! -d "${FEED_TREE:-/nonexistent}" ] || git -C "${ROOT}" worktree remove --force "${FEED_TREE}" || true
    drop_lock
}
hash_of() { shasum -a 256 "$1" | cut -d' ' -f1; }

# Waits for a public URL to serve exactly this file.
serves() { # url, file, seconds
    local want got deadline; want="$(hash_of "$2")"; deadline=$(( $(date +%s) + $3 ))
    while :; do
        got="$(curl -fsSL --max-time 120 "$1" 2>>"${LOG}" | shasum -a 256 | cut -d' ' -f1)" || got=""
        [ "${got}" = "${want}" ] && return 0
        [ "$(date +%s)" -ge "${deadline}" ] && return 1
        sleep 15
    done
}

# ---- Steps that can also run later, with --finish

install_app() { # release folder, version
    local staged old
    staged="$(dirname "${INSTALLED_APP}")/.Projector-incoming.app"
    if [ -n "$(pids_of_app "${INSTALLED_APP}")" ]; then
        printf '%s\n' "$1" "$2" > "${PENDING}/install"
        missed PENDING install "Projector is open, so it was left alone. When it is closed: scripts/ship.sh --finish"
        return 0
    fi
    [ ! -e "${staged}" ] || /usr/bin/trash "${staged}"
    if ditto "$1/Projector.app" "${staged}" && codesign --verify --deep --strict "${staged}" 2>>"${LOG}"; then
        # The old copy goes only once a good one stands beside it.
        old="$(dirname "${INSTALLED_APP}")/.Projector-outgoing.app"
        [ ! -e "${INSTALLED_APP}" ] || mv "${INSTALLED_APP}" "${old}"
        mv "${staged}" "${INSTALLED_APP}"
        [ ! -e "${old}" ] || /usr/bin/trash "${old}" || true
        # Document icons and the .projector association come from this record.
        "${LSREGISTER}" -f "${INSTALLED_APP}" >/dev/null 2>&1 || true
        rm -f "${PENDING}/install"
        row DONE install "$2 is in /Applications"
        if [ -n "${PROJECTOR_INSTALLED_APP:-}" ]; then
            row SKIPPED "old copies" "this is a test of the install step"
        elif "${SCRIPTS}/trash-old-copies.sh" >>"${LOG}" 2>&1; then
            row DONE "old copies" "$(grep '^\[copies\]' "${LOG}" | tail -1 | cut -c10-)"
        else
            missed FAILED "old copies" "see ${LOG}"
        fi
    else
        missed FAILED install "the copy was not valid; the installed app was left as it was"
    fi
}

mirror_to_dropbox() { # DMG, version
    if [ ! -d "${DROPBOX_ROOT}" ]; then
        printf '%s\n' "$1" "$2" > "${PENDING}/dropbox"
        missed PENDING dropbox "the Samples drive is not connected. When it is: scripts/ship.sh --finish"
        return 0
    fi
    pgrep -x Dropbox >/dev/null || { open -gj -a Dropbox 2>>"${LOG}" || true; sleep 10; }
    mkdir -p "${DROPBOX_DIR}"
    if ! { cp "$1" "${DROPBOX_DIR}/Projector-$2.dmg" && cp "$1" "${DROPBOX_DIR}/Projector.dmg"; } 2>>"${LOG}"; then
        printf '%s\n' "$1" "$2" > "${PENDING}/dropbox"
        missed FAILED dropbox "the copy failed; see ${LOG}"
    elif serves "${DROPBOX_URL}" "$1" "${DROPBOX_WAIT}"; then
        rm -f "${PENDING}/dropbox"
        row DONE dropbox "the shared link serves $2"
    else
        printf '%s\n' "$1" "$2" > "${PENDING}/dropbox"
        missed PENDING dropbox "copied on this Mac, but the link does not serve $2 yet. Check with: scripts/ship.sh --finish"
    fi
}

report() {
    REPORTED=1
    echo; echo "======== ${1} ($(elapsed "${STARTED}"))"
    printf '%s\n' "${REPORT[@]}"
    echo "Log: ${LOG}"
    exit "${MISSED}"
}

take_lock
trap finish EXIT
trap 'exit 130' INT TERM

if [ -n "${FINISH}" ]; then
    [ -f "${PENDING}/install" ] || [ -f "${PENDING}/dropbox" ] || { echo "Nothing was left to finish."; REPORTED=1; exit 0; }
    if [ -f "${PENDING}/install" ]; then
        { read -r from; read -r version; } < "${PENDING}/install"
        have="$(defaults read "${INSTALLED_APP}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true)"
        # The app updates itself when it quits, so this is often already done.
        if [ "${have}" = "${version}" ]; then
            rm -f "${PENDING}/install"; row DONE install "${version} had already installed itself"
        elif [ -n "${have}" ] && [ "$(printf '%s\n' "${have}" "${version}" | sort -V | tail -1)" = "${have}" ]; then
            rm -f "${PENDING}/install"; row DONE install "${have} is installed, which is newer than ${version}"
        else
            install_app "${from}" "${version}"
        fi
    fi
    if [ -f "${PENDING}/dropbox" ]; then
        { read -r dmg; read -r version; } < "${PENDING}/dropbox"
        mirror_to_dropbox "${dmg}" "${version}"
    fi
    report "FINISHING THE LAST RELEASE"
fi

# ---- 1. Everything that could stop a release, checked before any slow work

SHA="$(git -C "${ROOT}" rev-parse HEAD)"
git -C "${ROOT}" fetch -q --tags origin main 2>>"${LOG}" || die "cannot reach GitHub"
if [ -z "${DRY}" ]; then
    [ -n "${NOTES}" ] || die "write the release notes first: --notes FILE, one '- ' line per change"
    [ -z "$(git -C "${ROOT}" status --porcelain)" ] || die "there are uncommitted changes. Commit them, or leave them out on purpose, first"
    [ "${SHA}" = "$(git -C "${ROOT}" rev-parse origin/main)" ] || die "HEAD is not what is on GitHub's main. Push or pull first"
fi
for tool in gh create-dmg fileicon python3 curl; do command -v "${tool}" >/dev/null || die "${tool} is not installed"; done
[ -x "${DEVELOPER_DIR}/usr/bin/xcodebuild" ] || die "no Xcode at ${DEVELOPER_DIR}"
gh auth status >>"${LOG}" 2>&1 || die "gh is not logged in"
grep -qF "${IDENTITY}" <<< "$(security find-identity -v -p codesigning)" || die "the signing certificate is not in the keychain"
xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" >/dev/null 2>>"${LOG}" || die "notarization login does not work; run scripts/setup-notarization.sh"
[ "$(df -g "${HOME}" | awk 'NR == 2 { print $4 }')" -ge "${MINIMUM_FREE_GB}" ] || die "less than ${MINIMUM_FREE_GB} GB free"

PACKAGES="${CACHE}/packages"
SPARKLE="${PACKAGES}/artifacts/sparkle/Sparkle/bin"
if [ ! -x "${SPARKLE}/sign_update" ]; then
    xcodebuild -resolvePackageDependencies -project "${ROOT}/Projector.xcodeproj" -scheme Projector \
        -clonedSourcePackagesDirPath "${PACKAGES}" >>"${LOG}" 2>&1 || die "could not fetch packages"
fi
[ "$("${SPARKLE}/generate_keys" -p 2>>"${LOG}")" = "$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "${ROOT}/Projector/Info.plist")" ] \
    || die "the update key in the keychain is not the one the app trusts"

# ---- 2. Which release this is

RELEASES="${STATE}/releases"; [ -z "${DRY}" ] || RELEASES="${SHIP}/dry-run"
mkdir -p "${RELEASES}"
TAKEN="$( { git -C "${ROOT}" ls-remote --tags origin | sed -n 's|.*refs/tags/v||p'; \
    gh release list -R "${REPO}" -L 200 --json tagName --jq '.[].tagName' | sed 's/^v//'; } | sort -u)"

RESUMED=""
for unfinished in "${RELEASES}"/*/; do
    if [ "$(cat "${unfinished}commit" 2>/dev/null)" = "${SHA}" ] && [ ! -f "${unfinished}complete" ]; then
        found="$(basename "${unfinished}")"
        [ -z "${VERSION}" ] || [ "${VERSION}" = "${found}" ] || continue
        VERSION="${found}"; RESUMED=1
    fi
done
if [ -z "${RESUMED}" ]; then
    if [ -n "${VERSION}" ]; then
        ! grep -qxF "${VERSION}" <<< "${TAKEN}" || die "${VERSION} has already been released. A published version is never replaced"
    else
        day="$(date +%Y.%m.%d)"; VERSION="${day}"; n=0
        while grep -qxF "${VERSION}" <<< "${TAKEN}"; do n=$((n + 1)); VERSION="${day}.${n}"; done
        # Asked for by name, the same app can go out again; by accident it cannot.
        latest="$(gh release view -R "${REPO}" --json tagName --jq .tagName 2>>"${LOG}")" || die "could not read the latest release from GitHub"
        # One that never reached the feed was offered to nobody, so this one replaces it.
        if [ -z "${DRY}" ] && grep -qF "<sparkle:shortVersionString>${latest#v}<" <<< "$(git -C "${ROOT}" show origin/main:appcast.xml)" \
            && git -C "${ROOT}" diff --quiet "${latest}" "${SHA}" -- Projector ProjectorQuickLook Projector.xcodeproj 2>>"${LOG}"; then
            die "${latest} is already this app: nothing in it has changed since. To finish that release: scripts/ship.sh --finish. To release it again, name a version"
        fi
    fi
    # Never released, so what is there is an attempt from another commit. Nothing of
    # it may be reused: that would publish code this commit's tests did not cover.
    [ ! -e "${RELEASES}/${VERSION}" ] || /usr/bin/trash "${RELEASES}/${VERSION}"
fi
OUT="${RELEASES}/${VERSION}"; mkdir -p "${OUT}"
echo "${SHA}" > "${OUT}/commit"
[ -f "${OUT}/build" ] || date +%Y%m%d.%H%M > "${OUT}/build"
BUILD="$(cat "${OUT}/build")"
DMG="${OUT}/Projector-${VERSION}.dmg"
did() { [ -f "${OUT}/done.$1" ]; }
mark() { touch "${OUT}/done.$1"; }
echo "Projector ${VERSION} (${BUILD}) from $(git -C "${ROOT}" log -1 --format='%h %s')${DRY:+ - DRY RUN}${RESUMED:+ - continuing}"
row DONE preflight "signing, notarization, GitHub and update key all work"

# ---- 3. Proof that this code was tested

RECEIPT="${RECEIPTS}/$(code_fingerprint "${SHA}").json"
if [ -n "${SKIP_QA}" ]; then
    missed SKIPPED QA "on the user's word: ${SKIP_QA}"
else
    [ -f "${RECEIPT}" ] || "${SCRIPTS}/qa.sh" full "${SHA}" || die "QA did not pass, so nothing was shipped"
    [ -f "${RECEIPT}" ] || die "QA left no receipt for this code"
    row DONE QA "$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("%d tests passed, %s, commit %s" % (r["passed"], r["finished"][:16].replace("T"," "), r["commit"][:7]))' "${RECEIPT}")"
fi

# ---- 4. Build, from a clean copy of the commit and nothing else

if ! did app; then
    SRC="${SHIP}/src"
    [ -d "${SRC}/.git" ] || git init -q "${SRC}"
    git -C "${SRC}" fetch -q --depth 1 "file://$(git -C "${ROOT}" rev-parse --path-format=absolute --git-common-dir)" "${SHA}"
    git -C "${SRC}" checkout -q -f --detach "${SHA}"
    git -C "${SRC}" clean -fdxq
    rm -rf "${SHIP:?}/derived" "${SHIP:?}/Projector.xcarchive" "${SHIP:?}/export" "${OUT:?}/Projector.app"
    taskpolicy -c utility xcodebuild archive -project "${SRC}/Projector.xcodeproj" -scheme Projector -configuration Release \
        -archivePath "${SHIP}/Projector.xcarchive" -derivedDataPath "${SHIP}/derived" -clonedSourcePackagesDirPath "${PACKAGES}" \
        CODE_SIGN_IDENTITY="${IDENTITY}" DEVELOPMENT_TEAM="${TEAM_ID}" CODE_SIGN_STYLE=Manual \
        MARKETING_VERSION="${VERSION}" CURRENT_PROJECT_VERSION="${BUILD}" \
        OTHER_CODE_SIGN_FLAGS="--timestamp --options=runtime" >>"${LOG}" 2>&1 || die "the build failed. Log: ${LOG}"
    xcodebuild -exportArchive -archivePath "${SHIP}/Projector.xcarchive" -exportPath "${SHIP}/export" \
        -exportOptionsPlist "${SRC}/scripts/ExportOptions.plist" >>"${LOG}" 2>&1 || die "the export failed. Log: ${LOG}"

    APP="${SHIP}/export/Projector.app"
    [ -f "${APP}/Contents/MacOS/Projector" ] || die "the export has no app in it"
    if LC_ALL=C grep -qaE 'com\.projector\.qa|qa_runModal|PROJECTOR_QA_RIG' "${APP}/Contents/MacOS/Projector"; then
        die "the release contains test hooks"
    fi
    # Before anything can clean them up: without these, crash reports are unreadable.
    ditto "${SHIP}/Projector.xcarchive/dSYMs" "${OUT}/dSYMs"
    [ -d "${OUT}/dSYMs/Projector.app.dSYM" ] || die "the build has no crash symbols"

    ditto -c -k --keepParent "${APP}" "${SHIP}/notarize.zip"
    xcrun notarytool submit "${SHIP}/notarize.zip" --keychain-profile "${NOTARY_PROFILE}" --wait >>"${LOG}" 2>&1 || die "notarization failed. Log: ${LOG}"
    xcrun stapler staple "${APP}" >>"${LOG}" 2>&1 || die "Apple did not accept the app. Log: ${LOG}"
    spctl --assess --type exec "${APP}" 2>>"${LOG}" || die "Gatekeeper rejects the app"
    ditto "${APP}" "${OUT}/Projector.app"
    mark app
fi
row DONE build "signed and notarized; no test hooks; crash symbols kept"

# ---- 5. Start the very app that will ship

CHECK="$(perl -e 'alarm shift; exec @ARGV' "${SELF_CHECK_LIMIT}" "${OUT}/Projector.app/Contents/MacOS/Projector" --self-check 2>>"${LOG}")" \
    || die "the finished app does not pass its own check: ${CHECK}"
grep -qF "version ${VERSION} build ${BUILD} id ${BUNDLE_ID}" <<< "${CHECK}" || die "the app says it is something else: $(head -1 <<< "${CHECK}")"
row DONE "self-check" "$(grep -c '^PASS' <<< "${CHECK}") checks passed in the notarized app"

# ---- 6. DMG

if ! did dmg; then
    STAGE="${SHIP}/stage"; rm -rf "${STAGE:?}"; mkdir -p "${STAGE}"
    rm -f "${DMG}"
    ditto "${OUT}/Projector.app" "${STAGE}/Projector.app"
    # A Finder alias, because a symlink shows a broken icon. Written directly, and with
    # the window layout from a saved .DS_Store, so that no Finder window opens.
    osascript -l JavaScript - "${STAGE}/Applications" >>"${LOG}" 2>&1 <<'JS'
ObjC.import('Foundation');
function run(argv) {
    const data = $.NSURL.fileURLWithPath('/Applications').bookmarkDataWithOptionsIncludingResourceValuesForKeysRelativeToURLError($.NSURLBookmarkCreationSuitableForBookmarkFile, $(), $(), null);
    if (!$.NSURL.writeBookmarkDataToURLOptionsError(data, $.NSURL.fileURLWithPath(argv[0]), 0, null)) throw new Error('could not write the alias');
}
JS
    [ -s "${STAGE}/Applications" ] || die "could not make the Applications alias"
    fileicon set "${STAGE}/Applications" "${SCRIPTS}/ApplicationsFolderIcon.icns" >>"${LOG}" 2>&1 || die "could not set the Applications icon"
    create-dmg --skip-jenkins --volname Projector \
        --volicon "${STAGE}/Projector.app/Contents/Resources/AppIcon.icns" --background "${SCRIPTS}/dmg-background.png" \
        --add-file .DS_Store "${SCRIPTS}/dmg/DS_Store" 0 0 \
        --codesign "${IDENTITY}" --notarize "${NOTARY_PROFILE}" "${DMG}" "${STAGE}" >>"${LOG}" 2>&1 || die "the DMG failed. Log: ${LOG}"
    "${SCRIPTS}/verify-distribution.sh" "${DMG}" >>"${LOG}" 2>&1 || die "the DMG does not pass. Run scripts/verify-distribution.sh '${DMG}'"
    mark dmg
fi
SIGNATURE="$("${SPARKLE}/sign_update" -p "${DMG}" 2>>"${LOG}")"
[ -n "${SIGNATURE}" ] || die "could not sign the update"
row DONE DMG "$(du -h "${DMG}" | cut -f1 | tr -d ' '), passes Gatekeeper"

if [ -n "${DRY}" ]; then
    "${SPARKLE}/sign_update" --verify "${DMG}" "${SIGNATURE}" >>"${LOG}" 2>&1 || die "the update signature does not verify"
    row "NOT DONE" publishing "dry run: GitHub, update feed, Dropbox and /Applications are untouched"
    touch "${OUT}/complete"
    report "DRY RUN OF ${VERSION}: ${DMG}"
fi

# ---- 7. GitHub: upload unseen, check what arrived, then publish

if ! did github; then
    cp "${NOTES}" "${OUT}/notes.md"
    ln -f "${DMG}" "${OUT}/Projector.dmg"
    gh release view "v${VERSION}" -R "${REPO}" >/dev/null 2>&1 \
        || gh release create "v${VERSION}" -R "${REPO}" --draft --title "Projector ${VERSION}" --target "${SHA}" --notes-file "${OUT}/notes.md" >>"${LOG}" 2>&1 \
        || die "could not create the draft release"
    if [ "$(gh release view "v${VERSION}" -R "${REPO}" --json isDraft --jq .isDraft)" = true ]; then
        # Replacing files is safe only because nobody can see a draft.
        gh release upload "v${VERSION}" -R "${REPO}" --clobber "${DMG}" "${OUT}/Projector.dmg" >>"${LOG}" 2>&1 || die "the upload failed; the draft is not public"
        rm -rf "${SHIP:?}/downloaded"
        gh release download "v${VERSION}" -R "${REPO}" -D "${SHIP}/downloaded" >>"${LOG}" 2>&1 || die "could not download the draft again"
        for file in "Projector-${VERSION}.dmg" Projector.dmg; do
            [ "$(hash_of "${SHIP}/downloaded/${file}")" = "$(hash_of "${DMG}")" ] || die "${file} arrived damaged; the draft is not public"
        done
        "${SPARKLE}/sign_update" --verify "${SHIP}/downloaded/Projector-${VERSION}.dmg" "${SIGNATURE}" >>"${LOG}" 2>&1 || die "the update signature does not verify; the draft is not public"
        gh release edit "v${VERSION}" -R "${REPO}" --draft=false --latest >>"${LOG}" 2>&1 || die "could not publish the draft"
    fi
    mark github
fi
# A draft's own links change when it is published, so this one is built from the tag.
URL="https://github.com/${REPO}/releases/download/v${VERSION}/Projector-${VERSION}.dmg"
serves "${URL}" "${DMG}" "${LINK_WAIT}" || die "${URL} does not serve this build. The update has not been offered to anyone"
git -C "${ROOT}" fetch -q --tags origin 2>>"${LOG}" || true
[ "$(git -C "${ROOT}" rev-parse "v${VERSION}^{commit}" 2>/dev/null)" = "${SHA}" ] || die "the tag v${VERSION} is not on ${SHA}"
row DONE GitHub "${URL}"
if serves "${STABLE_URL}" "${DMG}" "${LINK_WAIT}"; then row DONE "latest link" "${STABLE_URL}"; else missed FAILED "latest link" "does not serve ${VERSION}: ${STABLE_URL}"; fi

# ---- 8. The update feed. This is the step that offers the build to every installed copy.

if ! did appcast; then
    FEED_TREE="${SHIP}/feed-$$"
    git -C "${ROOT}" fetch -q origin main
    git -C "${ROOT}" worktree add -q --detach "${FEED_TREE}" origin/main
    python3 "${SCRIPTS}/appcast.py" --appcast "${FEED_TREE}/appcast.xml" --version "${VERSION}" --build "${BUILD}" \
        --url "${URL}" --length "$(stat -f%z "${DMG}")" --signature "${SIGNATURE}" \
        --min-system "$(defaults read "${OUT}/Projector.app/Contents/Info.plist" LSMinimumSystemVersion)" \
        --link "https://github.com/${REPO}/releases/tag/v${VERSION}" --notes-file "${OUT}/notes.md" >>"${LOG}" 2>&1
    PUSHED=""
    git -C "${FEED_TREE}" commit -q -m "release: add ${VERSION} to the appcast" appcast.xml \
        && git -C "${FEED_TREE}" push -q origin HEAD:main 2>>"${LOG}" && PUSHED=1
    [ -n "${PUSHED}" ] || die "the feed was not pushed, so nobody is offered ${VERSION} yet. Run this again"
    mark appcast
    # From here --finish can do the rest, even if this is interrupted.
    printf '%s\n' "${DMG}" "${VERSION}" > "${PENDING}/dropbox"
    printf '%s\n' "${OUT}" "${VERSION}" > "${PENDING}/install"
fi
[ "$(git -C "${ROOT}" branch --show-current)" != main ] || git -C "${ROOT}" pull -q --ff-only origin main 2>>"${LOG}" || true
DEADLINE=$(( $(date +%s) + FEED_WAIT )); LIVE=""
while [ "$(date +%s)" -lt "${DEADLINE}" ]; do
    if grep -qF "<sparkle:shortVersionString>${VERSION}<" <<< "$(curl -fsS "${FEED}" 2>>"${LOG}")"; then LIVE=1; break; fi
    sleep 15
done
if [ -n "${LIVE}" ]; then row DONE "update feed" "installed copies are offered ${VERSION}"; else missed FAILED "update feed" "pushed, but not live after $((FEED_WAIT / 60)) minutes: ${FEED}"; fi

# ---- 9. This Mac and the mirror. Either can be finished later.

did dropbox || { mirror_to_dropbox "${DMG}" "${VERSION}"; [ -f "${PENDING}/dropbox" ] || mark dropbox; }
did install || { install_app "${OUT}" "${VERSION}"; [ -f "${PENDING}/install" ] || mark install; }
touch "${OUT}/complete"
report "SHIPPED ${VERSION}"
