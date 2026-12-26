#!/bin/zsh
# Turns an iPhone or iPad simulator without touching the app on it:
#   scripts/sim-rotate.sh <udid> <portrait|left|right|upsideDown>
# The simulator tools can't rotate a plain iPhone or iPad simulator; XCUIDevice can. This runs only
# `SimulatorRotation/testRotate` (Tests/VantageUITests) from a copy of the UI tests' .xctestrun whose
# target app is the test runner itself, so a running Casement is never reinstalled or relaunched and
# a session stays up. Builds the UI tests for testing into .deriveddata the first time (or with
# REBUILD=1). Set DERIVED_DATA for another folder. See docs/guide/testing.md.
set -euo pipefail

udid=${1:?usage: scripts/sim-rotate.sh <udid> <portrait|left|right|upsideDown>}
orientation=${2:?usage: scripts/sim-rotate.sh <udid> <portrait|left|right|upsideDown>}
case $orientation in portrait|left|right|upsideDown) ;; *) echo "orientation: portrait, left, right or upsideDown" >&2; exit 2 ;; esac

cd "$(dirname "$0")/.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
derived=${DERIVED_DATA:-.deriveddata}
products="$derived/Build/Products"

find_xctestrun() { ls -t "$products"/VantageUITests_iphonesimulator*.xctestrun 2>/dev/null | head -1; }
xctestrun=$(find_xctestrun || true)
if [[ -z $xctestrun || ${REBUILD:-0} == 1 ]]; then
  pkg_flags=()
  [[ -n ${CASEMENT_SOURCE_PACKAGES:-} ]] && pkg_flags=(-clonedSourcePackagesDirPath "$CASEMENT_SOURCE_PACKAGES")
  xcodebuild build-for-testing -project Vantage.xcodeproj -scheme VantageUITests \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$derived" \
    -onlyUsePackageVersionsFromResolvedFile "${pkg_flags[@]}" \
    COMPILER_INDEX_STORE_ENABLE=NO ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES -quiet
  xctestrun=$(find_xctestrun)
fi

# The copy sits beside the original, since __TESTROOT__ is the .xctestrun's own folder.
copy="$products/SimRotate.xctestrun"
cp "$xctestrun" "$copy"
runner='__TESTROOT__/Debug-iphonesimulator/VantageUITests-Runner.app'
plutil -replace VantageUITests.UITargetAppPath -string "$runner" "$copy"
plutil -replace VantageUITests.DependentProductPaths -json "[\"$runner\", \"$runner/PlugIns/VantageUITests.xctest\"]" "$copy"
plutil -replace VantageUITests.TestingEnvironmentVariables.VANTAGE_ROTATE -string "$orientation" "$copy"

xcodebuild test-without-building -xctestrun "$copy" -destination "id=$udid" \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  -only-testing VantageUITests/SimulatorRotation/testRotate -quiet 2>&1 \
  | grep -vE '^(Testing started|Test Suite|Test Case|\s*$)' || true
echo "rotated $udid to $orientation"
