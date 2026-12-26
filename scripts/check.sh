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
scripts/lint.sh
# Bound `swift test` when coreutils `gtimeout` is installed so a wedged socket test never stalls a run silently.
run_swift_test() {
    if command -v gtimeout >/dev/null 2>&1; then
        gtimeout 180 xcrun swift test "$@"
    else
        xcrun swift test "$@"
    fi
}
run_swift_test "${swift_jobs[@]}"
xcodebuild build -project Vantage.xcodeproj -scheme Vantage -destination 'generic/platform=iOS Simulator' -derivedDataPath "$dd" "${sign[@]}" "${xcode_jobs[@]}"
# UIKit views also ship on visionOS, where some iPad navigation APIs are unavailable.
if xcrun --sdk xrsimulator --show-sdk-path >/dev/null 2>&1; then
    xcodebuild build -project Vantage.xcodeproj -scheme Vantage -destination 'generic/platform=visionOS Simulator' -derivedDataPath "$dd" "${sign[@]}" "${xcode_jobs[@]}"
else
    echo "Skipping the Vision Pro client because the visionOS Simulator SDK is unavailable."
fi
# The Mac UI test scheme builds both apps and compiles the tests; running them needs Automation Mode (see docs/guide/mac-client.md).
xcodebuild build-for-testing -project Vantage.xcodeproj -scheme VantageMacUITests -destination 'platform=macOS' -derivedDataPath "$dd" "${sign[@]}" "${xcode_jobs[@]}"
