#!/bin/zsh
# Sends an uploaded Casement build to external TestFlight testers on every platform.
#
#   scripts/submit-testflight.sh [--dry-run] <version> <build> [what-to-test.txt]
#
# For iOS, macOS and visionOS it finds the build, attaches the What to Test notes (en-US) and the
# external "Testers" group, and submits it for Beta App Review, unless another build of the same
# version and platform is still waiting for or in beta review: App Store Connect refuses a second
# one ("Another build in the same train is already in beta review") and has no withdraw, so that
# platform is skipped and the command to run once the review ends is printed. The Internal group
# takes every build on its own and can't be added by hand. --dry-run reads state and changes nothing.
#
# Needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_PRIVATE_KEY_PATH in the environment (releases.md).
set -euo pipefail

APP_ID=6821765234
GROUP_NAME=Testers
dry_run=0
if [[ ${1:-} == --dry-run ]]; then dry_run=1; shift; fi
if (( $# < 2 )); then
  print -u2 "usage: $0 [--dry-run] <version> <build> [what-to-test.txt]"
  exit 64
fi
version=$1 build=$2 notes_file=${3:-}
: ${ASC_KEY_ID:?set ASC_KEY_ID} ${ASC_ISSUER_ID:?set ASC_ISSUER_ID} ${ASC_PRIVATE_KEY_PATH:?set ASC_PRIVATE_KEY_PATH}
export ASC_BYPASS_KEYCHAIN=1
if [[ -n $notes_file && ! -r $notes_file ]]; then print -u2 "can't read $notes_file"; exit 66; fi

# The ids of a JSON list response, one per line.
ids() { python3 -c 'import sys, json; [print(x["id"]) for x in json.load(sys.stdin).get("data", [])]'; }
external_state() {
  asc builds build-beta-detail view --build-id "$1" --output json |
    python3 -c 'import sys, json; d = json.load(sys.stdin); print(d.get("data", d)["attributes"]["externalBuildState"])'
}
run() {
  if (( dry_run )); then print "  would run: $*"; else "$@" >/dev/null; fi
}

group_id=$(asc testflight groups list --app $APP_ID --output json |
  python3 -c "import sys, json; print(next(g['id'] for g in json.load(sys.stdin)['data'] if g['attributes']['name'] == '$GROUP_NAME'))")

skipped=()
for platform in IOS MAC_OS VISION_OS; do
  print "== $platform $version ($build)"
  build_id=$(asc builds list --app $APP_ID --version "$version" --build-number "$build" --platform $platform \
    --processing-state VALID --output json | ids | head -1)
  if [[ -z $build_id ]]; then
    print "  no processed build yet; skipped"
    skipped+=("$platform: not processed")
    continue
  fi
  print "  build $build_id"

  if [[ -n $notes_file ]]; then
    notes=$(<"$notes_file")
    if (( dry_run )); then
      print "  would set What to Test from $notes_file"
    elif ! asc builds test-notes create --build-id "$build_id" --locale en-US --whats-new "$notes" >/dev/null 2>&1; then
      asc builds test-notes update --build-id "$build_id" --locale en-US --whats-new "$notes" >/dev/null
    fi
  fi
  run asc builds add-groups --build-id "$build_id" --group "$group_id"

  state=$(external_state "$build_id")
  if [[ $state != READY_FOR_BETA_SUBMISSION ]]; then
    print "  external state $state; nothing to submit"
    continue
  fi

  blockers=$(asc builds list --app $APP_ID --version "$version" --platform $platform \
    --beta-review-state WAITING_FOR_REVIEW,IN_REVIEW --exclude-expired --output json | ids | grep -vx "$build_id" || true)
  if [[ -n $blockers ]]; then
    print "  skipped: build ${blockers//$'\n'/, } is still in beta review"
    skipped+=("$platform: once that review ends, asc testflight review submit --build-id $build_id --confirm")
    continue
  fi
  run asc testflight review submit --build-id "$build_id" --confirm
  (( dry_run )) || print "  submitted; external state $(external_state "$build_id")"
done

if (( ${#skipped} )); then
  print "\nNot submitted:"
  printf '  %s\n' "${skipped[@]}"
fi
