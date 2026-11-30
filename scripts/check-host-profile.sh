#!/bin/zsh
# Guards Casement Host's provisioning profile, the one thing that can stop every installed host
# from launching: a restricted entitlement (com.apple.developer.hid.virtual.device, or
# keychain-access-groups for Apple Account pairing) signed without a matching profile makes macOS
# kill the app at launch, and through the updater that build would reach every copy with no way
# for a later update to follow.
#
#   scripts/check-host-profile.sh profile <profile> [identity SHA-1]
#       Before signing: the file is a provisioning profile for team 7BVMD7TA97's
#       me.drewlevinson.casement.host, a Developer ID one (every Mac, no device list), carrying
#       the virtual HID entitlement and a Keychain group covering the shared one, for the
#       certificate that signs (when given), and not expiring within a year.
#   scripts/check-host-profile.sh app <Casement Host.app> <profile>
#       After signing: the app embeds exactly that profile, its signature claims the virtual HID
#       entitlement and the shared Keychain group, and every entitlement it claims that a profile
#       must grant, the profile grants.
#   scripts/check-host-profile.sh plain <Casement Host.app>
#       A host signed without a profile claims no entitlement that needs one and embeds none.
set -euo pipefail

die() { print -u2 "check-host-profile: $*"; exit 1; }

team=7BVMD7TA97
bundle=me.drewlevinson.casement.host
hid=com.apple.developer.hid.virtual.device
# Apple Account pairing's group, shared with the Casement app.
shared_group=$team.me.drewlevinson.casement.shared
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

# A profile is a signed CMS message around a plist; anything else is refused here.
decode() {
  [[ -f "$1" ]] || die "no profile at $1"
  security cms -D -i "$1" > "$scratch/profile.plist" 2>/dev/null || die "$1 isn't a provisioning profile"
}

# Signed entitlements of an app, as a plist (empty when it claims none).
entitlements() {
  codesign -d --entitlements - --xml "$1" > "$scratch/entitlements.plist" 2>/dev/null || die "can't read the signature of $1"
}

mode="${1:-}"
case "$mode" in
  profile)
    profile="${2:-}"
    [[ -n "$profile" ]] || die "usage: check-host-profile.sh profile <profile> [identity SHA-1]"
    decode "$profile"
    python3 -I - "$scratch/profile.plist" "$team" "$bundle" "$hid" "${3:-}" "$profile" "$shared_group" <<'PY' || exit 1
import datetime, hashlib, plistlib, sys
path, team, bundle, hid, identity, name, shared_group = sys.argv[1:8]
def fail(message):
    print(f"check-host-profile: {name}: {message}", file=sys.stderr)
    sys.exit(1)
p = plistlib.load(open(path, "rb"))
now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
expires = p.get("ExpirationDate")
if not isinstance(expires, datetime.datetime):
    fail("has no expiration date")
if expires <= now:
    fail(f"expired on {expires:%Y-%m-%d}; make a new Developer ID profile")
if team not in p.get("TeamIdentifier", []):
    fail(f"is for team {', '.join(p.get('TeamIdentifier', [])) or 'none'}, not {team}")
ents = p.get("Entitlements", {})
app_id = ents.get("com.apple.application-identifier") or ents.get("application-identifier")
if app_id != f"{team}.{bundle}":
    fail(f"is for {app_id or 'no app'}, not {team}.{bundle}")
if "OSX" not in p.get("Platform", []):
    fail("isn't a macOS profile")
if p.get("ProvisionedDevices") or not p.get("ProvisionsAllDevices"):
    fail("is a development profile (it lists devices); a release needs a Developer ID profile")
if ents.get(hid) is not True:
    fail(f"doesn't grant {hid}: tick HID Virtual Device on the App ID, then make the profile again")
groups = ents.get("keychain-access-groups") or []
if not any(g == shared_group or (g.endswith("*") and shared_group.startswith(g[:-1])) for g in groups if isinstance(g, str)):
    fail(f"doesn't grant the Keychain group {shared_group} (it grants {', '.join(groups) or 'none'})")
if identity:
    certs = {hashlib.sha1(der).hexdigest().upper() for der in p.get("DeveloperCertificates", [])}
    if identity.upper() not in certs:
        fail(f"wasn't made for the certificate that signs ({identity}); make it again with that Developer ID certificate")
if expires - now < datetime.timedelta(days=365):
    fail(f"expires on {expires:%Y-%m-%d}, within a year: installed hosts stop launching when it does, so make a new one first")
print(f"check-host-profile: {name}: {p.get('Name')} ({p.get('UUID')}), {team}.{bundle}, Developer ID, grants {hid} and {shared_group}, expires {expires:%Y-%m-%d}")
PY
    ;;
  app)
    app="${2:-}" profile="${3:-}"
    [[ -d "$app" && -n "$profile" ]] || die "usage: check-host-profile.sh app <Casement Host.app> <profile>"
    embedded="$app/Contents/embedded.provisionprofile"
    [[ -f "$embedded" ]] || die "$app embeds no provisioning profile"
    cmp -s "$embedded" "$profile" || die "$app embeds a different profile than $profile"
    decode "$embedded"
    entitlements "$app"
    python3 -I - "$scratch/profile.plist" "$scratch/entitlements.plist" "$hid" "$app" "$shared_group" <<'PY' || exit 1
import plistlib, sys
profile_path, ents_path, hid, app, shared_group = sys.argv[1:6]
def fail(message):
    print(f"check-host-profile: {app}: {message}", file=sys.stderr)
    sys.exit(1)
granted = plistlib.load(open(profile_path, "rb")).get("Entitlements", {})
data = open(ents_path, "rb").read()
claimed = plistlib.loads(data) if data.strip() else {}
if claimed.get(hid) is not True:
    fail(f"its signature doesn't claim {hid}")
if shared_group not in (claimed.get("keychain-access-groups") or []):
    fail(f"its signature doesn't claim the Keychain group {shared_group}")
# What a profile has to grant: everything outside the unrestricted com.apple.security.* keys.
for key, value in claimed.items():
    if key.startswith("com.apple.security."):
        continue
    if key not in granted:
        fail(f"claims {key}, which the profile doesn't grant: macOS would refuse to launch it")
    allowed = granted[key]
    if isinstance(allowed, str) and allowed.endswith("*"):
        if not (isinstance(value, str) and value.startswith(allowed[:-1])):
            fail(f"claims {key} = {value}, outside the profile's {allowed}")
    elif isinstance(allowed, list):
        prefixes = [a[:-1] for a in allowed if isinstance(a, str) and a.endswith("*")]
        for v in (value if isinstance(value, list) else [value]):
            if v not in allowed and not any(isinstance(v, str) and v.startswith(x) for x in prefixes):
                fail(f"claims {key} = {v}, which the profile doesn't grant")
    elif allowed != value:
        fail(f"claims {key} = {value}, the profile grants {allowed}")
print(f"check-host-profile: {app}: the signature and the embedded profile agree, {hid} and {shared_group} included")
PY
    ;;
  plain)
    app="${2:-}"
    [[ -d "$app" ]] || die "usage: check-host-profile.sh plain <Casement Host.app>"
    [[ ! -e "$app/Contents/embedded.provisionprofile" ]] || die "$app embeds a provisioning profile, but none was given"
    entitlements "$app"
    python3 -I - "$scratch/entitlements.plist" "$app" <<'PY' || exit 1
import plistlib, sys
ents_path, app = sys.argv[1:3]
data = open(ents_path, "rb").read()
claimed = plistlib.loads(data) if data.strip() else {}
restricted = sorted(k for k in claimed if not k.startswith("com.apple.security."))
if restricted:
    print(f"check-host-profile: {app}: claims {', '.join(restricted)} without a profile: macOS would refuse to launch it", file=sys.stderr)
    sys.exit(1)
print(f"check-host-profile: {app}: no profile and no entitlement that needs one")
PY
    ;;
  *)
    die "usage: check-host-profile.sh profile|app|plain …"
    ;;
esac
