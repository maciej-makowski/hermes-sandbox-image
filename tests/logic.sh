#!/usr/bin/env bash
# Drive every branch of the updater with stub `hermes`, `podman` and `systemctl`
# on PATH. No container, no network, no host state is touched: HOME points at a
# throwaway directory. This is what CI can prove; tests/hooks.sh proves the same
# branches on the box against the real tools.
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
target="$here/hermes-sandbox-update.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

pass=0
fail=0
ok() { echo "PASS $*"; pass=$((pass + 1)); }
no() {
  echo "FAIL $*"
  fail=$((fail + 1))
}
assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (expected: $2, got: $3)"; fi
}
assert_state() { # assert_state label 'python expression over d'
  if python3 -c "import json,sys;d=json.load(open('$work/home/.hermes/sandbox-image.state'));sys.exit(0 if ($2) else 1)" 2>/dev/null; then
    ok "$1"
  else
    no "$1"
  fi
}

mkdir -p "$work/bin" "$work/home/.hermes"
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=stub\n' >"$work/home/.hermes/.env"

cat >"$work/bin/hermes" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "config get terminal.docker_image")
    echo "  Command helper: applied 8 secrets"
    cat "$HOME/pin"
    ;;
  "config set terminal.docker_image "*)
    val=${4}
    printf '%s\n' "$val" >"$HOME/pin"
    ;;
  *) echo "unexpected hermes call: $*" >&2; exit 9 ;;
esac
STUB

cat >"$work/bin/podman" <<'STUB'
#!/usr/bin/env bash
cmd=$1
shift
case "$cmd" in
  pull) exit 0 ;;
  run) echo cid123 ;;
  rm) exit 0 ;;
  exec) exit "${STUB_SELFCHECK:-0}" ;;
  image)
    case "$*" in
      *base.digest*) echo "${STUB_BASE_DIGEST}" ;;
      *'{{.Digest}}'*) echo "${STUB_DIGEST}" ;;
      *'{{.Id}}'*) echo "${STUB_ID}" ;;
      *) echo "unexpected podman image call: $*" >&2; exit 9 ;;
    esac
    ;;
  *) echo "unexpected podman call: $cmd $*" >&2; exit 9 ;;
esac
STUB

cat >"$work/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
# usage: systemctl --user is-active --quiet UNIT | systemctl --user restart UNIT
case "$2" in
  is-active)
    [ "${STUB_GATEWAY_ACTIVE:-1}" = 1 ] && exit 0 || exit 3
    ;;
  restart) exit 0 ;;
  *) echo "unexpected systemctl call: $*" >&2; exit 9 ;;
esac
STUB

cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
all=$*
case "$all" in
  *hub.docker.com*)
    cat "$STUB_UPSTREAM_FILE"
    ;;
  *dispatches*)
    echo '{}'
    ;;
  *actions/runs*)
    cat "$STUB_RUNS_FILE"
    ;;
  *)
    echo "unexpected curl call: $all" >&2
    exit 9
    ;;
esac
STUB

chmod +x "$work/bin/"*

printf '{"images":[{"architecture":"arm64","digest":"sha256:upstream"},{"architecture":"amd64","digest":"sha256:other"}]}\n' \
  >"$work/upstream.json"
printf '{"workflow_runs":[{"status":"completed","conclusion":"success","created_at":"2999-01-01T00:00:00Z"}]}\n' \
  >"$work/runs.json"

status_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("result",""))' "$1" 2>/dev/null || echo missing; }

run() { # run <pin> [env assignments...]
  local pin=$1
  shift
  printf '%s\n' "$pin" >"$work/home/pin"
  if [ "${KEEP_STATE:-0}" = 0 ]; then
    rm -f "$work/home/.hermes/sandbox-image.state"
  fi
  rm -f "$work/home/.hermes/sandbox-image.status"
  env -i HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" \
    STUB_UPSTREAM_FILE="$work/upstream.json" STUB_RUNS_FILE="$work/runs.json" \
    STUB_DIGEST="sha256:aaaa" STUB_ID="sha256:id" STUB_BASE_DIGEST="sha256:upstream" \
    STUB_SELFCHECK=0 STUB_GATEWAY_ACTIVE=1 WAIT_SECONDS=2 \
    "$@" "$target" >/dev/null 2>&1
  echo $? >"$work/last_rc"
}
rc() { cat "$work/last_rc"; }

PIN_A="ghcr.io/maciej-makowski/hermes-sandbox@sha256:aaaa"

# 1. latest already pinned: noop, pin untouched
if run "$PIN_A" STUB_DIGEST="sha256:aaaa" STUB_BASE_DIGEST="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_ACTIVE=1; then
  ok "noop run exited 0"
else
  no "noop run exited $(rc)"
fi
assert_eq "noop status" noop "$(status_of "$work/home/.hermes/sandbox-image.status")"
assert_eq "noop leaves the pin" "$PIN_A" "$(cat "$work/home/pin")"

# 2. new digest, self-check passes, gateway comes back: updated
run "$PIN_A" STUB_DIGEST="sha256:bbbb" STUB_BASE_DIGEST="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_ACTIVE=1 || true
assert_eq "updated status" updated "$(status_of "$work/home/.hermes/sandbox-image.status")"
assert_eq "updated pins the new digest" \
  "ghcr.io/maciej-makowski/hermes-sandbox@sha256:bbbb" "$(cat "$work/home/pin")"
assert_state "state keeps the previous pin" 'd["previous"].endswith("sha256:aaaa")'

# 3. self-check fails: no switch, failed status
run "$PIN_A" STUB_DIGEST="sha256:bbbb" STUB_BASE_DIGEST="sha256:upstream" \
  STUB_SELFCHECK=1 STUB_GATEWAY_ACTIVE=1 || true
assert_eq "self-check failure status" failed "$(status_of "$work/home/.hermes/sandbox-image.status")"
assert_eq "self-check failure leaves the pin" "$PIN_A" "$(cat "$work/home/pin")"

# 4. gateway does not come back: rollback to the previous pin, failed status
run "$PIN_A" STUB_DIGEST="sha256:bbbb" STUB_BASE_DIGEST="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_ACTIVE=0 || true
assert_eq "rollback status" failed "$(status_of "$work/home/.hermes/sandbox-image.status")"
assert_eq "rollback restores the pin" "$PIN_A" "$(cat "$work/home/pin")"
assert_state "rollback records the failed digest" 'd.get("failed")'

# 5. the recorded failure is quarantined on the next run
run "$PIN_A" STUB_DIGEST="sha256:bbbb" STUB_BASE_DIGEST="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_ACTIVE=0 || true
KEEP_STATE=1 run "$PIN_A" STUB_DIGEST="sha256:bbbb" STUB_BASE_DIGEST="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_ACTIVE=1 || true
assert_eq "quarantine status" quarantined "$(status_of "$work/home/.hermes/sandbox-image.status")"
assert_eq "quarantine leaves the pin" "$PIN_A" "$(cat "$work/home/pin")"

# 6. TEST_REF stops before the switch even when everything else is healthy
run "$PIN_A" TEST_REF="localhost/broken:latest" STUB_DIGEST="sha256:bbbb" \
  STUB_SELFCHECK=0 STUB_GATEWAY_ACTIVE=1 || true
assert_eq "TEST_REF status" self-check-ok "$(status_of "$work/home/.hermes/sandbox-image.status")"
assert_eq "TEST_REF leaves the pin" "$PIN_A" "$(cat "$work/home/pin")"

# 7. FORCE_REF skips the noop gate, so the switch and rollback both run
run "$PIN_A" FORCE_REF="localhost/copy:latest" STUB_DIGEST="sha256:aaaa" \
  STUB_SELFCHECK=0 STUB_GATEWAY_ACTIVE=0 || true
assert_eq "FORCE_REF still switches" "$PIN_A" "$(cat "$work/home/pin")"
assert_state "FORCE_REF rollback recorded" 'd.get("failed")'

echo "== $pass passed, $fail failed"
[ "$fail" = 0 ]
