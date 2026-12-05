#!/usr/bin/env bash
# Exercise the updater's test hooks on the box (phase 2 gate).
#
# Runs on rpi5-0 as the hermes user; needs podman and the hermes CLI. No pull, no
# build dispatch, no real gateway restart: every case uses a hook or a fixture.
# The gate asserts:
#
#   1. TEST_REF against an image whose self-check fails writes result=failed and
#      leaves the pin alone
#   2. FORCE_REF with a gateway unit that never activates rolls the pin back,
#      writes result=failed and records the failed digest
#   3. a no-op run against the live registry writes result=noop and leaves the
#      pin alone; skipped unless RUN_LIVE=1, because it does pull and dispatch
#
# The pin and the state file are restored on exit, and the gateway is restarted
# after a restore so a live run cannot leave the gateway on a different image
# than the pin says.
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
target="$here/hermes-sandbox-update.sh"
STATUS="$HOME/.hermes/sandbox-image.status"
STATE="$HOME/.hermes/sandbox-image.state"
BASE_REF="localhost/hermes-sandbox-test-base:latest"
BROKEN_REF="localhost/hermes-sandbox-test-broken:latest"
COPY_REF="localhost/hermes-sandbox-test-copy:latest"
GATEWAY_UNIT="${GATEWAY_UNIT:-hermes-gateway}"

pass=0
fail=0
skip=0
ok() { echo "PASS $*"; pass=$((pass + 1)); }
no() {
  echo "FAIL $*"
  fail=$((fail + 1))
}
skip_case() {
  echo "SKIP $*"
  skip=$((skip + 1))
}
assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (expected: $2, got: $3)"; fi
}

command -v podman >/dev/null || { echo "podman missing"; exit 1; }
command -v hermes >/dev/null || { echo "hermes missing"; exit 1; }
[ -x "$target" ] || { echo "not executable: $target"; exit 1; }

pin=$(hermes config get terminal.docker_image | tail -1)
[ -n "$pin" ] || { echo "cannot read the pin"; exit 1; }
IMAGE="${pin%@*}"
IMAGE="${IMAGE%:latest}"

state_backup=""
if [ -f "$STATE" ]; then
  state_backup=$(mktemp)
  cp "$STATE" "$state_backup"
fi
cleanup() {
  local now
  now=$(hermes config get terminal.docker_image | tail -1)
  if [ "$now" != "$pin" ]; then
    hermes config set terminal.docker_image "$pin" >/dev/null 2>&1 || true
    systemctl --user restart "$GATEWAY_UNIT" >/dev/null 2>&1 || true
  fi
  if [ -n "$state_backup" ]; then cp "$state_backup" "$STATE"; else rm -f "$STATE" 2>/dev/null || true; fi
  podman rmi -f "$BASE_REF" "$BROKEN_REF" "$COPY_REF" >/dev/null 2>&1 || true
  if [ -n "$state_backup" ]; then rm -f "$state_backup"; fi
  true
}
trap cleanup EXIT

result_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("result",""))' "$STATUS" 2>/dev/null || echo missing; }
current_pin() { hermes config get terminal.docker_image | tail -1; }

podman image exists "$IMAGE:latest" || { echo "$IMAGE:latest not present locally; pull it first"; exit 1; }
podman tag "$IMAGE:latest" "$BASE_REF"
podman tag "$IMAGE:latest" "$COPY_REF"
printf 'FROM %s\nRUN rm -f /usr/local/bin/sandbox-selfcheck\n' "$BASE_REF" | podman build -q -t "$BROKEN_REF" - >/dev/null

echo "pin before: $pin"

# 1. TEST_REF on a fixture whose self-check fails: stop before any config change.
rm -f "$STATE"
if TEST_REF="$BROKEN_REF" "$target" >/dev/null 2>&1; then
  no "TEST_REF run exited 0, the broken self-check should fail"
else
  ok "TEST_REF run exited non-zero"
fi
assert_eq "TEST_REF status is failed" failed "$(result_of)"
assert_eq "pin unchanged after the failing self-check" "$pin" "$(current_pin)"

# 2. FORCE_REF on a good image, but a gateway unit that never activates: the pin
#    must roll back and the state must record the failed digest.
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

# 3. The live path, opt-in: pulls, may dispatch a build, and restarts the
#    gateway if the published digest differs from the pin.
if [ "${RUN_LIVE:-0}" = 1 ]; then
  rm -f "$STATE"
  if "$target" >/dev/null 2>&1; then ok "live run exited 0"; else no "live run exited non-zero"; fi
  case "$(result_of)" in
    noop)
      assert_eq "live noop leaves the pin" "$pin" "$(current_pin)"
      ;;
    updated)
      status_active=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["active"])' "$STATUS")
      assert_eq "live update moved the pin to the status active ref" "$status_active" "$(current_pin)"
      hermes config set terminal.docker_image "$pin"
      systemctl --user restart "$GATEWAY_UNIT" || true
      ok "live update restored to the previous pin and restarted the gateway"
      ;;
    *) no "live status is $(result_of), expected noop or updated" ;;
  esac
  assert_eq "pin unchanged after the live run" "$pin" "$(current_pin)"
else
  skip_case "live run (set RUN_LIVE=1 to pull, dispatch and possibly restart the gateway)"
fi

echo "== $pass passed, $fail failed, $skip skipped"
[ "$fail" = 0 ]
