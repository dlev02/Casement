#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# CI runners have no signing identity for the team, so builds there go unsigned, into their own
# folder: an unsigned Casement Host in .deriveddata would ask for the Keychain when a test starts it.
sign=()
dd=.deriveddata
[[ -n ${CI:-} ]] && sign=(CODE_SIGNING_ALLOWED=NO) && dd=.deriveddata-unsigned
swift_jobs=()
xcode_jobs=()
if [[ -n ${CHECK_JOBS:-} ]]; then
    [[ $CHECK_JOBS == <1-> ]] || { echo "CHECK_JOBS must be a positive integer" >&2; exit 2; }
    swift_jobs=(-j "$CHECK_JOBS")
    xcode_jobs=(-jobs "$CHECK_JOBS")
fi
# Keep full simulator architecture coverage on main.
simulator_flags=()
if [[ ${GITHUB_REF:-} != refs/heads/main ]]; then
    simulator_flags=(ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES)
fi
# CLI builds never read Xcode's IDE index store, and pinned package versions avoid remote resolution churn.
common_xcode=(
    -project Vantage.xcodeproj
    -derivedDataPath "$dd"
    -onlyUsePackageVersionsFromResolvedFile
    COMPILER_INDEX_STORE_ENABLE=NO
    "${sign[@]}"
    "${xcode_jobs[@]}"
)
if [[ -n ${CASEMENT_SOURCE_PACKAGES:-} ]]; then
    common_xcode+=(-clonedSourcePackagesDirPath "$CASEMENT_SOURCE_PACKAGES")
fi
scripts/lint.sh
# Bound `swift test` when coreutils `gtimeout` is installed so a wedged socket test never stalls a run silently.
run_swift_test() {
    if command -v gtimeout >/dev/null 2>&1; then
        gtimeout 300 xcrun swift test "$@"
    else
        xcrun swift test "$@"
    fi
}
run_swift_test "${swift_jobs[@]}"
# VantageMacUITests builds Casement Host, the macOS client, and the Mac UI tests together in one pass.
xcodebuild build-for-testing "${common_xcode[@]}" -scheme VantageMacUITests -destination 'platform=macOS'
# Generic simulator destinations ignore ONLY_ACTIVE_ARCH and build both arm64 and x86_64 unless ARCHS is set.
xcodebuild build "${common_xcode[@]}" -scheme Vantage -destination 'generic/platform=iOS Simulator' "${simulator_flags[@]}"
# UIKit views also ship on visionOS, where some iPad navigation APIs are unavailable.
if xcrun --sdk xrsimulator --show-sdk-path >/dev/null 2>&1; then
    xcodebuild build "${common_xcode[@]}" -scheme Vantage -destination 'generic/platform=visionOS Simulator' "${simulator_flags[@]}"
else
    echo "Skipping the Vision Pro client because the visionOS Simulator SDK is unavailable."
fi
