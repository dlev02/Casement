#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# CI runners have no signing identity for the team, so builds there go unsigned, into their own
# folder: an unsigned Casement Host in .deriveddata would ask for the Keychain when a test starts it.
sign=()
[[ -n ${CI:-} ]] && sign=(CODE_SIGNING_ALLOWED=NO)
swift_jobs=()
if [[ -n ${CHECK_JOBS:-} ]]; then
    [[ $CHECK_JOBS == <1-> ]] || { echo "CHECK_JOBS must be a positive integer" >&2; exit 2; }
    swift_jobs=(-j "$CHECK_JOBS")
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
run_xcode_builds() {
    # VantageMacUITests builds Casement Host, the macOS client, and the Mac UI tests together in one pass.
    scripts/xcb build-for-testing -scheme VantageMacUITests -destination 'platform=macOS' "${sign[@]}"
    scripts/xcb build -scheme Vantage -destination 'generic/platform=iOS Simulator' "${sign[@]}"
    # UIKit views also ship on visionOS, where some iPad navigation APIs are unavailable.
    if xcrun --sdk xrsimulator --show-sdk-path >/dev/null 2>&1; then
        scripts/xcb build -scheme Vantage -destination 'generic/platform=visionOS Simulator' "${sign[@]}"
    else
        echo "Skipping the Vision Pro client because the visionOS Simulator SDK is unavailable."
    fi
}
if [[ -n ${CHECK_JOBS:-} ]]; then
    # Respect CHECK_JOBS by keeping SwiftPM and Xcode builds sequential when sharing the Mac.
    run_swift_test "${swift_jobs[@]}"
    run_xcode_builds
else
    # SwiftPM (.build) and Xcode (.deriveddata) use independent build trees, so overlap them.
    swift_log=$(mktemp -t casement-swift-test.XXXXXX)
    trap 'rm -f "$swift_log"' EXIT
    run_swift_test "${swift_jobs[@]}" > "$swift_log" 2>&1 &
    swift_pid=$!
    xcode_rc=0
    run_xcode_builds || xcode_rc=$?
    swift_rc=0
    wait "$swift_pid" || swift_rc=$?
    cat "$swift_log"
    (( swift_rc == 0 )) || exit "$swift_rc"
    (( xcode_rc == 0 )) || exit "$xcode_rc"
fi
