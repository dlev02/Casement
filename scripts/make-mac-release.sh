#!/bin/zsh
# Builds Casement Host for Mac for a GitHub release: a Developer ID signed, notarized and stapled
# DMG and zip, a signed Sparkle appcast.xml pointing at the release's tag, and SHA-256 checksums,
# in build/mac-release/<version>. It uploads nothing.
#
#   scripts/make-mac-release.sh 1.4
#   scripts/make-mac-release.sh --throwaway 0.0.1   a test run: any version, tracked changes allowed
#   scripts/make-mac-release.sh --hid-profile <file> 1.9
#       with the Developer ID provisioning profile that grants the virtual HID entitlement
#       (com.apple.developer.hid.virtual.device) and the shared Keychain group: the app embeds it
#       and claims both, so clicks and keys reach Little Snitch, Raycast and secure fields, and
#       devices on the same Apple Account pair without a code. CASEMENT_HOST_PROFILE works too.
#       Without a profile the release is built exactly as before, with neither entitlement.
#   --stop-before-notarizing   build, sign and check, then stop (no notarization credentials needed)
#
# Set the version in the pbxproj first (its own commit). Needs, on this Mac:
#   - The Developer ID Application certificate for team 7BVMD7TA97, in the login Keychain.
#   - Notarization credentials: an App Store Connect API key, the way earlier releases were done, in
#     ASC_PRIVATE_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID (or NOTARY_KEY_PATH, NOTARY_KEY_ID and
#     NOTARY_ISSUER_ID), or a keychain profile from `xcrun notarytool store-credentials` in NOTARY_PROFILE.
#   - The Sparkle private key, in the login Keychain (Sparkle's generate_keys made it), or in the
#     file named by CASEMENT_ED_KEY_FILE. macOS may ask once to let generate_appcast read it. Choose
#     Always Allow. Lose this key and every installed copy needs a download by hand.
#   - With --hid-profile: the profile file ("Casement Host Developer ID", from the developer portal:
#     docs/guide/releases.md). It is checked before anything is built, and the signed app after:
#     an app claiming that entitlement without a matching profile won't launch anywhere, and the
#     updater would carry it to every installed copy.
set -euo pipefail

cd "${0:A:h:h}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

die() { print -u2 "make-mac-release: $*"; exit 1; }
step() { print "\n== $*"; }

throwaway=0
stop_before_notarizing=0
profile="${CASEMENT_HOST_PROFILE:-}"
while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --throwaway) throwaway=1; shift ;;
    --stop-before-notarizing) stop_before_notarizing=1; shift ;;
    --hid-profile) [[ -n "${2:-}" ]] || die "--hid-profile needs a file"; profile="$2"; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done
version="${1:-}"
[[ "$version" =~ '^[0-9]+(\.[0-9]+)+$' ]] || die "usage: make-mac-release.sh [--throwaway] <version>, for example 1.4"

team=7BVMD7TA97
tag="host-$version"
repo=https://github.com/dlev02/Casement
out="build/mac-release/$version"
derived=.deriveddata
sparkle_bin="${CASEMENT_SOURCE_PACKAGES:-$derived/SourcePackages}/artifacts/sparkle/Sparkle/bin"
dmg="Casement-Host-$version-mac.dmg"
zip="Casement-Host-$version-mac.zip"

# Everything that needs setting up on this Mac fails here, not after a long build.
identity=$(security find-identity -v -p codesigning | awk -v team="($team)" '/Developer ID Application/ && index($0, team) { print $2; exit }')
[[ -n "$identity" ]] || die "no Developer ID Application certificate for team $team in the Keychain"

if [[ -n "$profile" ]]; then
  profile="${profile:A}"
  scripts/check-host-profile.sh profile "$profile" "$identity" || die "that profile can't sign a release"
fi

if (( stop_before_notarizing )); then
  notary=()
elif [[ -n "${NOTARY_PROFILE:-}" ]]; then
  notary=(--keychain-profile "$NOTARY_PROFILE")
else
  key_path="${NOTARY_KEY_PATH:-${ASC_PRIVATE_KEY_PATH:-}}"
  key_id="${NOTARY_KEY_ID:-${ASC_KEY_ID:-}}"
  issuer="${NOTARY_ISSUER_ID:-${ASC_ISSUER_ID:-}}"
  [[ -n "$key_path" && -n "$key_id" && -n "$issuer" ]] \
    || die "no notarization credentials: set ASC_PRIVATE_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID, or NOTARY_PROFILE"
  notary=(--key "$key_path" --key-id "$key_id" --issuer "$issuer")
fi
(( stop_before_notarizing )) || xcrun notarytool history "${notary[@]}" >/dev/null || die "Apple refused those notarization credentials"

pkg_flags=(-onlyUsePackageVersionsFromResolvedFile)
[[ -n ${CASEMENT_SOURCE_PACKAGES:-} ]] && pkg_flags+=(-clonedSourcePackagesDirPath "$CASEMENT_SOURCE_PACKAGES")

overrides=()
if (( throwaway )); then
  overrides=("MARKETING_VERSION=$version")
else
  git diff --quiet HEAD -- || die "tracked files have changes: commit first, so the release is what's in the repository"
  set_version=$(xcodebuild -showBuildSettings -project Vantage.xcodeproj -scheme VantageHost -configuration Release \
    -derivedDataPath "$derived" "${pkg_flags[@]}" 2>/dev/null \
    | awk '$1 == "MARKETING_VERSION" { print $3; exit }')
  [[ "$set_version" == "$version" ]] || die "the project says $set_version, not $version: set MARKETING_VERSION first"
fi

rm -rf "$out"
mkdir -p "$out"

step "Archiving"
xcodebuild archive -project Vantage.xcodeproj -scheme VantageHost -configuration Release \
  -destination generic/platform=macOS -derivedDataPath "$derived" -archivePath "$out/Host.xcarchive" \
  "${pkg_flags[@]}" COMPILER_INDEX_STORE_ENABLE=NO \
  "${overrides[@]}" > "$out/archive.log" 2>&1 || { tail -30 "$out/archive.log"; die "the archive failed; see $out/archive.log"; }

[[ -x "$sparkle_bin/generate_appcast" ]] || die "missing or non-executable Sparkle tool at $sparkle_bin/generate_appcast"

step "Signing with Developer ID"
# The export signs nested code from the inside out, Sparkle's helpers included.
cat > "$out/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key><string>developer-id</string>
	<key>signingStyle</key><string>manual</string>
	<key>signingCertificate</key><string>Developer ID Application</string>
	<key>teamID</key><string>$team</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive -archivePath "$out/Host.xcarchive" -exportPath "$out/export" \
  -exportOptionsPlist "$out/ExportOptions.plist" > "$out/export.log" 2>&1 \
  || { tail -30 "$out/export.log"; die "the export failed; see $out/export.log"; }
app="$out/export/Casement Host.app"
driver="$app/Contents/Resources/CasementMic.driver"
[[ -d "$driver" ]] || die "missing embedded CasementMic.driver at $driver"
[[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$driver/Contents/Info.plist")" == "me.drewlevinson.casement.mic.driver" ]] \
  || die "unexpected bundle identifier in embedded CasementMic.driver"
# Sign the nested CoreAudio HAL driver explicitly (no entitlements, Developer ID + hardened runtime
# + timestamp) before sealing the enclosing app.
codesign --force --sign "$identity" -o runtime --timestamp --preserve-metadata=identifier "$driver" \
  || die "signing CasementMic.driver failed"
codesign --verify --strict "$driver" || die "CasementMic.driver signature doesn't verify"

if [[ -n "$profile" ]]; then
  step "Adding the virtual HID and shared Keychain entitlements and their profile"
  # The export signed everything inside out; only the app itself is signed again, with the
  # profile embedded and the entitlement added to what it already claims.
  cp "$profile" "$app/Contents/embedded.provisionprofile"
  entitlements="$out/entitlements.plist"
  codesign -d --entitlements - --xml "$app" > "$entitlements" 2>/dev/null
  [[ -s "$entitlements" ]] || cp VantageHost/VantageHost.entitlements "$entitlements"
  for key in com.apple.developer.hid.virtual.device; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$entitlements" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :$key bool true" "$entitlements"
  done
  # Apple Account pairing's shared Keychain group, which only a profile can grant (as
  # VantageHost-VirtualHID.entitlements lists it).
  /usr/libexec/PlistBuddy -c "Delete :keychain-access-groups" "$entitlements" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :keychain-access-groups array" \
    -c "Add :keychain-access-groups:0 string $team.me.drewlevinson.casement.shared" "$entitlements"
  /usr/libexec/PlistBuddy -c "Delete :com.apple.application-identifier" -c "Delete :com.apple.developer.team-identifier" "$entitlements" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $team.me.drewlevinson.casement.host" \
    -c "Add :com.apple.developer.team-identifier string $team" "$entitlements"
  codesign --force --sign "$identity" -o runtime --timestamp --entitlements "$entitlements" "$app" \
    || die "signing the app with the profile failed"
  scripts/check-host-profile.sh app "$app" "$profile" || die "the signed app and its profile don't agree"
else
  # Re-seal the enclosing app after explicitly signing CasementMic.driver, keeping its existing
  # entitlements (without Virtual HID or shared Keychain group).
  codesign --force --sign "$identity" -o runtime --timestamp --preserve-metadata=identifier,entitlements,flags "$app" \
    || die "re-signing the app after CasementMic.driver failed"
  scripts/check-host-profile.sh plain "$app" || die "the app claims an entitlement that needs a profile"
fi

codesign --verify --deep --strict "$app" || die "the app's signature doesn't verify"
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
for code in "$driver" "$app" "$sparkle/Autoupdate" "$sparkle/Updater.app"; do
  details=$(codesign -dvv "$code" 2>&1)
  [[ "$details" == *"Authority=Developer ID Application"* && "$details" == *"TeamIdentifier=$team"* ]] \
    || die "$code isn't signed with team $team's Developer ID"
  [[ "$details" == *"runtime"* ]] || codesign -d --verbose=4 "$code" 2>&1 | grep -q runtime || die "$code has no hardened runtime"
done
if codesign -d --entitlements - --xml "$app" 2>/dev/null | grep -q get-task-allow; then
  die "the app still has get-task-allow, which notarization refuses"
fi
[[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "$version" ]] || die "the app isn't version $version"

step "Launching it"
# macOS refuses to run an app whose profile doesn't cover its entitlements; this is that check,
# on the signed bundle itself. --launch-check quits before the host starts anything.
limit=()
command -v gtimeout >/dev/null && limit=(gtimeout 30)
"${limit[@]}" "$app/Contents/MacOS/Casement Host" --launch-check \
  || die "the signed app doesn't launch (exit $?): look for amfid or \"No matching profile\" in the system log"
print "It launches."

if (( stop_before_notarizing )); then
  print "\nStopped before notarizing, as asked. The signed app is in $out/export; nothing was notarized or uploaded."
  exit 0
fi

notarize() {
  local result="$out/notary-${1:t}.json"
  xcrun notarytool submit "$1" "${notary[@]}" --wait --output-format json > "$result" || true
  local verdict; verdict=$(/usr/bin/plutil -extract status raw "$result" 2>/dev/null || print unknown)
  if [[ "$verdict" != "Accepted" ]]; then
    local id; id=$(/usr/bin/plutil -extract id raw "$result" 2>/dev/null || print "")
    [[ -n "$id" ]] && xcrun notarytool log "$id" "${notary[@]}" || true
    die "notarizing ${1:t} came back $verdict"
  fi
}

step "Notarizing the app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$out/notarize-app.zip"
notarize "$out/notarize-app.zip"
rm "$out/notarize-app.zip"
xcrun stapler staple -q "$app"
xcrun stapler validate -q "$app"
spctl --assess --type execute "$app" || die "Gatekeeper refuses the stapled app"

step "Making the zip"
# ditto keeps the framework's symlinks, which a plain zip would break.
ditto -c -k --sequesterRsrc --keepParent "$app" "$out/$zip"

step "Making and notarizing the DMG"
folder="$out/dmg"
mkdir "$folder"
ditto "$app" "$folder/Casement Host.app"
ln -s /Applications "$folder/Applications"
hdiutil create -quiet -volname "Casement Host" -srcfolder "$folder" -ov -format UDZO "$out/$dmg"
rm -rf "$folder"
codesign --sign "$identity" --timestamp "$out/$dmg"
notarize "$out/$dmg"
xcrun stapler staple -q "$out/$dmg"
xcrun stapler validate -q "$out/$dmg"

step "Signing the appcast"
# Only the zip goes in: Sparkle installs from it, and the DMG is for people.
stage="$out/appcast-stage"
mkdir "$stage"
ln "$out/$zip" "$stage/$zip"
key=()
[[ -n "${CASEMENT_ED_KEY_FILE:-}" ]] && key=(--ed-key-file "$CASEMENT_ED_KEY_FILE")
"$sparkle_bin/generate_appcast" "${key[@]}" --maximum-deltas 0 \
  --download-url-prefix "$repo/releases/download/$tag/" --link "$repo/releases/tag/$tag" \
  -o "$out/appcast.xml" "$stage" | tee "$out/appcast.log"
rm -rf "$stage"
xmllint --noout "$out/appcast.xml"
grep -q "url=\"$repo/releases/download/$tag/$zip\"" "$out/appcast.xml" || die "the appcast's enclosure doesn't point at $tag"
grep -q 'sparkle:edSignature=' "$out/appcast.xml" || die "the download isn't signed in the appcast"
grep -q 'sparkle-signatures:' "$out/appcast.xml" || die "the appcast itself isn't signed, and the app requires that"
grep -qi 'warning' "$out/appcast.log" && die "generate_appcast warned; see $out/appcast.log"

step "Checksums"
(cd "$out" && shasum -a 256 "$dmg" "$zip" appcast.xml > "Casement-Host-$version-mac.sha256" && cat "Casement-Host-$version-mac.sha256")

print "\nReady in $out. Nothing has been uploaded. To publish, attach these to the release tagged $tag:"
print "  $dmg  $zip  appcast.xml  Casement-Host-$version-mac.sha256"
print "Installed copies see it once that release is the latest: a draft or prerelease is invisible to them."
