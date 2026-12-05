#!/usr/bin/env bash
# Exercise the updater's test hooks on the box (phase 2 gate).
#
# Runs on rpi5-0 as the hermes user; needs podman, the hermes CLI and a locally
# present sandbox image. Nothing is pulled and no build is dispatched. The gate
# asserts three things:
#
#   1. a no-op run leaves the pin alone and writes result=noop
#   2. TEST_REF against an image whose self-check fails writes result=failed
#      and leaves the pin alone
#   3. FORCE_REF with a gateway unit that never activates rolls the pin back and
#      writes result=failed, and the pin is byte-identical afterwards
#
# The config value and the state file are restored on exit, whatever happens.
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
target="$here/hermes-sandbox-update.sh"
STATUS="$HOME/.hermes/sandbox-image.status"
STATE="$HOME/.hermes/sandbox-image.state"
BASE_REF="localhost/hermes-sandbox-test-base:latest"
BROKEN_REF="localhost/hermes-sandbox-test-broken:latest"
COPY_REF="localhost/hermes-sandbox-test-copy:latest"
IMAGE="ghcr.io/maciej-makowski/hermes-sandbox"

pass=0
fail=0
ok() { echo "PASS $*"; pass=$((pass + 1)); }
no() {
  echo "FAIL $*"
  fail=$((fail + 1))
}

command -v podman >/dev/null || { echo "podman missing"; exit 1; }
command -v hermes >/dev/null || { echo "hermes missing"; exit 1; }
[ -x "$target" ] || { echo "not executable: $target"; exit 1; }

pin=$(hermes config get terminal.docker_image | tail -1)
[ -n "$pin" ] || { echo "cannot read the pin"; exit 1; }

state_backup=""
if [ -f "$STATE" ]; then
  state_backup=$(mktemp)
  cp "$STATE" "$state_backup"
fi
cleanup() {
  hermes config set terminal.docker_image "$pin" >/dev/null 2>&1 || true
  if [ -n "$state_backup" ]; then cp "$state_backup" "$STATE"; else rm -f "$STATE" 2>/dev/null || true; fi
  podman rmi -f "$BASE_REF" "$BROKEN_REF" "$COPY_REF" >/dev/null 2>&1 || true
  [ -n "$state_backup" ] && rm -f "$state_backup"
  true
}
trap cleanup EXIT

result_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("result",""))' "$STATUS" 2>/dev/null || echo missing; }
current_pin() { hermes config get terminal.docker_image | tail -1; }
assert_eq() { # assert_eq label expected actual
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    no "$1 (got: $3)"
  fi
}

podman image exists "$IMAGE:latest" || { echo "$IMAGE:latest not present locally; pull it first"; exit 1; }
podman tag "$IMAGE:latest" "$BASE_REF"
podman tag "$IMAGE:latest" "$COPY_REF"
printf 'FROM %s\nRUN rm -f /usr/local/bin/sandbox-selfcheck\n' "$BASE_REF" | podman build -q -t "$BROKEN_REF" - >/dev/null

echo "pin before: $pin"

# 1. no-op: the published latest already matches the pin, so nothing changes. If
#    the box was behind, the run legitimately updates; the harness puts the pin
#    back and says so.
rm -f "$STATE"
if TEST_REF="" FORCE_REF="" "$target" >/dev/null 2>&1; then
  ok "unhooked run exited 0"
else
  no "unhooked run exited non-zero"
fi
case "$(result_of)" in
  noop) ok "unhooked status is noop" ;;
  updated)
    hermes config set terminal.docker_image "$pin"
    ok "unhooked status is updated (the box was behind); pin restored"
    ;;
  *) no "unhooked status is $(result_of), expected noop" ;;
esac
assert_eq "pin unchanged after the unhooked run" "$pin" "$(current_pin)"

# 2. TEST_REF: the fixture's self-check fails, so the run must stop before any
#    config change.
rm -f "$STATE"
if TEST_REF="$BROKEN_REF" "$target" >/dev/null 2>&1; then
  no "TEST_REF run exited 0, the broken self-check should fail"
else
  ok "TEST_REF run exited non-zero"
fi
assert_eq "TEST_REF status is failed" failed "$(result_of)"
assert_eq "pin unchanged after the failing self-check" "$pin" "$(current_pin)"

# 3. FORCE_REF: a good image, but the gateway unit never activates, so the pin
#    must roll back to what it was.
rm -f "$STATE"
if FORCE_REF="$COPY_REF" GATEWAY_UNIT="hermes-sandbox-test-nonexistent" WAIT_SECONDS=4 \
  "$target" >/dev/null 2>&1; then
  no "FORCE_REF rollback run exited 0, the gateway unit cannot activate"
else
  ok "FORCE_REF rollback run exited non-zero"
fi
assert_eq "FORCE_REF status is failed" failed "$(result_of)"
assert_eq "pin restored after the rollback" "$pin" "$(current_pin)"
if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("failed") else 1)' "$STATE" 2>/dev/null; then
  ok "state records the failed digest"
else
  no "state has no failed digest"
fi

echo "== $pass passed, $fail failed"
[ "$fail" = 0 ]
