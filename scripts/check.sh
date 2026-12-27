#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

only=all
skip_lint=0
while (( $# > 0 )); do
    case "$1" in
        --only)
            (( $# >= 2 )) || { echo "usage: scripts/check.sh [--skip-lint] [--only all|tests|macos|ios|visionos|simulators]" >&2; exit 2; }
            only="$2"
            shift 2
            ;;
        --skip-lint)
            skip_lint=1
            shift
            ;;
        *)
            echo "usage: scripts/check.sh [--skip-lint] [--only all|tests|macos|ios|visionos|simulators]" >&2
            exit 2
            ;;
    esac
done
case "$only" in
    all|tests|macos|ios|visionos|simulators) ;;
    *) echo "unknown --only phase: $only" >&2; exit 2 ;;
esac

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
if (( !skip_lint )); then
    scripts/lint.sh
fi
# Bound `swift test` when coreutils `gtimeout` is installed so a wedged socket test never stalls a run silently.
run_swift_test() {
    if command -v gtimeout >/dev/null 2>&1; then
        gtimeout 300 xcrun swift test --disable-index-store "$@"
    else
        xcrun swift test --disable-index-store "$@"
    fi
}
cas_flags() {
    local cas_dir="$1"
    [[ -n $cas_dir ]] || return 0
    mkdir -p "$cas_dir"
    local cas_abs="${cas_dir:A}"
    reply=(
        COMPILATION_CACHE_ENABLE_CACHING=YES
        "COMPILATION_CACHE_CAS_PATH=$cas_abs"
        "COMPILATION_CACHE_LIMIT_SIZE=${CASEMENT_CAS_LIMIT:-2G}"
    )
}
run_macos() {
    local reply=()
    cas_flags "${CASEMENT_CAS_MACOS:-}"
    # VantageMacUITests builds Casement Host, the macOS client, and the Mac UI tests together in one pass.
    scripts/xcb build-for-testing "${common_xcode[@]}" "${reply[@]}" -scheme VantageMacUITests -destination 'platform=macOS'
}
run_ios() {
    local reply=()
    cas_flags "${CASEMENT_CAS_IOS:-}"
    # Generic simulator destinations ignore ONLY_ACTIVE_ARCH and build both arm64 and x86_64 unless ARCHS is set.
    scripts/xcb build "${common_xcode[@]}" "${reply[@]}" -scheme Vantage -destination 'generic/platform=iOS Simulator' "${simulator_flags[@]}"
}
run_visionos() {
    local reply=()
    cas_flags "${CASEMENT_CAS_VISIONOS:-}"
    # UIKit views also ship on visionOS, where some iPad navigation APIs are unavailable.
    if xcrun --sdk xrsimulator --show-sdk-path >/dev/null 2>&1; then
        scripts/xcb build "${common_xcode[@]}" "${reply[@]}" -scheme Vantage -destination 'generic/platform=visionOS Simulator' "${simulator_flags[@]}"
    elif [[ -n ${CI:-} ]]; then
        echo "visionOS Simulator SDK is unavailable in CI." >&2
        exit 1
    else
        echo "Skipping the Vision Pro client because the visionOS Simulator SDK is unavailable."
    fi
}

case "$only" in
    all)
        run_swift_test "${swift_jobs[@]}"
        run_macos
        run_ios
        run_visionos
        ;;
    tests)
        run_swift_test "${swift_jobs[@]}"
        ;;
    macos)
        run_macos
        ;;
    ios)
        run_ios
        ;;
    visionos)
        run_visionos
        ;;
    simulators)
        run_ios
        run_visionos
        ;;
esac
