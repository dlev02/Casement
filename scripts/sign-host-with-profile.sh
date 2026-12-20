#!/bin/zsh
# Re-signs a built Casement Host (a Debug build, usually) with the Developer ID identity and the
# Developer ID provisioning profile, so it carries com.apple.developer.hid.virtual.device and the
# shared Keychain group (VantageHost-VirtualHID.entitlements): it can create virtual HID devices
# on this Mac and keep Apple Account pairing's secret in iCloud Keychain. For local checks of
# those; releases sign through make-mac-release.sh. The app is changed in place: sign a copy.
#
#   scripts/sign-host-with-profile.sh <Casement Host.app> <profile.provisionprofile>
#
# The profile is checked first (scripts/check-host-profile.sh). macOS may ask once to let codesign
# use the Developer ID key: answer it, and never kill a codesign waiting on that dialog.
set -euo pipefail

cd "${0:A:h:h}"
die() { print -u2 "sign-host-with-profile: $*"; exit 1; }

app="${1:-}"
profile="${2:-}"
[[ -d "$app" && -n "$profile" ]] || die "usage: sign-host-with-profile.sh <Casement Host.app> <profile.provisionprofile>"

team=7BVMD7TA97
identity=$(security find-identity -v -p codesigning | awk -v team="($team)" '/Developer ID Application/ && index($0, team) { print $2; exit }')
[[ -n "$identity" ]] || die "no Developer ID Application certificate for team $team in the Keychain"
scripts/check-host-profile.sh profile "$profile" "$identity"

# Inside out: the embedded CoreAudio HAL driver (no entitlements), Sparkle's helpers and
# framework (keeping their own entitlements), the app's code next, and the app itself last with
# the profile embedded and the virtual HID entitlements.
driver="$app/Contents/Resources/CasementMic.driver"
if [[ -d "$driver" ]]; then
  [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$driver/Contents/Info.plist")" == "me.drewlevinson.casement.mic.driver" ]] \
    || die "unexpected bundle identifier in embedded CasementMic.driver"
  codesign --force --sign "$identity" -o runtime --timestamp=none --preserve-metadata=identifier "$driver"
  codesign --verify --strict "$driver" || die "CasementMic.driver signature doesn't verify"
fi
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
nested=()
[[ -d "$sparkle" ]] && nested=("$sparkle/XPCServices/"*.xpc(N) "$sparkle/Autoupdate" "$sparkle/Updater.app" "$app/Contents/Frameworks/Sparkle.framework")
for code in "${nested[@]}" "$app/Contents/MacOS/"*.dylib(N); do
  codesign --force --sign "$identity" -o runtime --timestamp=none --preserve-metadata=identifier,entitlements,flags "$code"
done
cp "$profile" "$app/Contents/embedded.provisionprofile"
# The app identifier and team, as Xcode's export adds them, so the signature names the profile's app.
entitlements=$(mktemp -t casement-entitlements).plist
trap 'rm -f "$entitlements"' EXIT
cp VantageHost/VantageHost-VirtualHID.entitlements "$entitlements"
/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $team.me.drewlevinson.casement.host" \
  -c "Add :com.apple.developer.team-identifier string $team" "$entitlements"
codesign --force --sign "$identity" -o runtime --timestamp=none --entitlements "$entitlements" "$app"
scripts/check-host-profile.sh app "$app" "$profile"
print "Signed $app with the Developer ID identity, the virtual HID entitlement and the shared Keychain group."
