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
ids() {
  python3 -c '
import json, sys
response = json.load(sys.stdin)
if not isinstance(response, dict) or not isinstance(response.get("data"), list):
    sys.exit("Invalid asc builds list response: expected a data array")
for build in response["data"]:
    if not isinstance(build, dict) or not isinstance(build.get("id"), str) or not build["id"].strip():
        sys.exit("Invalid asc builds list response: expected a nonempty string id for each build")
for build in response["data"]:
    print(build["id"])
'
}
external_state() {
  asc builds build-beta-detail view --build-id "$1" --output json |
    python3 -c 'import sys, json; d = json.load(sys.stdin); print(d.get("data", d)["attributes"]["externalBuildState"])'
}
run() {
  if (( dry_run )); then print "  would run: $*"; else "$@" >/dev/null; fi
}

group_id=$(asc testflight groups list --app $APP_ID --output json |
  python3 -c "import sys, json; print(next(g['id'] for g in json.load(sys.stdin)['data'] if g['attributes']['name'] == '$GROUP_NAME'))")

work=$(mktemp -d -t casement-tf.XXXXXX)
trap 'rm -rf "$work"' EXIT

submit_platform() {
  local platform=$1
  local skip_file="$work/$platform.skip"
  print "== $platform $version ($build)"
  local build_id
  build_id=$(asc builds list --app $APP_ID --version "$version" --build-number "$build" --platform "$platform" \
    --processing-state VALID --output json | ids | head -1)
  if [[ -z $build_id ]]; then
    print "  no processed build yet; skipped"
    print "$platform: not processed" > "$skip_file"
    return 0
  fi
  print "  build $build_id"

  if [[ -n $notes_file ]]; then
    local notes
    notes=$(<"$notes_file")
    if (( dry_run )); then
      print "  would set What to Test from $notes_file"
    elif ! asc builds test-notes create --build-id "$build_id" --locale en-US --whats-new "$notes" >/dev/null 2>&1; then
      asc builds test-notes update --build-id "$build_id" --locale en-US --whats-new "$notes" >/dev/null
    fi
  fi
  run asc builds add-groups --build-id "$build_id" --group "$group_id"

  local state
  state=$(external_state "$build_id")
  if [[ $state != READY_FOR_BETA_SUBMISSION ]]; then
    print "  external state $state; nothing to submit"
    return 0
  fi

  local blockers
  blockers=$(asc builds list --app $APP_ID --version "$version" --platform "$platform" \
    --beta-review-state WAITING_FOR_REVIEW,IN_REVIEW --exclude-expired --output json | ids | awk -v id="$build_id" '$0 != id')
  if [[ -n $blockers ]]; then
    print "  skipped: build ${blockers//$'\n'/, } is still in beta review"
    print "$platform: once that review ends, asc testflight review submit --build-id $build_id --confirm" > "$skip_file"
    return 0
  fi
  run asc testflight review submit --build-id "$build_id" --confirm
  if (( ! dry_run )); then
    local final_state
    final_state=$(external_state "$build_id") || {
      print -u2 "  submitted build $build_id but couldn't verify its external state"
      return 1
    }
    print "  submitted; external state $final_state"
  fi
}

# Run the three independent platform pipelines concurrently and print in deterministic order.
platforms=(IOS MAC_OS VISION_OS)
pids=()
for platform in "${platforms[@]}"; do
  submit_platform "$platform" > "$work/$platform.out" 2>&1 &
  pids+=("$!")
done

failed=0
skipped=()
for (( i = 1; i <= ${#platforms}; i++ )); do
  platform="${platforms[$i]}"
  if ! wait "${pids[$i]}"; then
    failed=1
  fi
  cat "$work/$platform.out"
  if [[ -f "$work/$platform.skip" ]]; then
    skipped+=("$(<"$work/$platform.skip")")
  fi
done

if (( ${#skipped} )); then
  print "\nNot submitted:"
  printf '  %s\n' "${skipped[@]}"
fi
(( failed == 0 ))
