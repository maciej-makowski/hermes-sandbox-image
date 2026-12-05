#!/usr/bin/env bash
# Drive the updater through every result it can produce, with stub `hermes`,
# `podman`, `systemctl` and `curl` on PATH. No container, no network and no host
# state: HOME points at a throwaway directory. tests/hooks.sh proves the same
# branches on the box against the real tools.
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
target="$here/hermes-sandbox-update.sh"
work=$(mktemp -d)
trap 'if [ -n "${KEEP_WORK:-}" ]; then echo "work=$work"; else rm -rf "$work"; fi' EXIT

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
assert_grep() { # assert_grep label pattern file
  if grep -q "$2" "$3"; then ok "$1"; else no "$1"; fi
}
assert_status_field() { # assert_status_field label field
  if python3 -c "import json,sys;d=json.load(open('$STATUS_FILE'));sys.exit(0 if d.get('$2') else 1)" 2>/dev/null; then
    ok "$1"
  else
    no "$1"
  fi
}

mkdir -p "$work/bin" "$work/home/.hermes/logs"
ENV_FILE="$work/home/.hermes/.env"
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=stub-token\n' >"$ENV_FILE"

# Stub: consumes the bearer config on stdin like curl does.
cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
all=$*
cfg=$(cat 2>/dev/null || true)
printf '%s' "$cfg" | sed -n 's/.*Bearer \(.*\)\"/\1/p' >"$HOME/seen_token"
# The preflight asks for the status code with -w; nothing else does.
case "$all" in
  *"-w"*) echo "${STUB_GHCR_CODE:-200}"; exit 0 ;;
esac
case "$all" in
  *ghcr.io/token*) echo '{"token":"anon"}' ;;
  *hub.docker.com*) cat "$STUB_UPSTREAM_FILE" ;;
  *dispatches*) echo '{}' ;;
  *actions/runs*)
    case "${STUB_RUNS_MODE:-success}" in
      fail) echo '{"workflow_runs":[{"status":"completed","conclusion":"failure","created_at":"2999-01-01T00:00:00Z"}]}' ;;
      running) echo '{"workflow_runs":[{"status":"in_progress","conclusion":null,"created_at":"2999-01-01T00:00:00Z"}]}' ;;
      *) cat "$STUB_RUNS_FILE" ;;
    esac
    ;;
  *) echo "unexpected curl call: $all" >&2; exit 9 ;;
esac
STUB

cat >"$work/bin/podman" <<'STUB'
#!/usr/bin/env bash
seq_next() { # seq_next 'a|b|c' counter-file
  local list=$1 file=$2 n count item
  n=$(cat "$file" 2>/dev/null || echo 0)
  n=$((n + 1))
  echo "$n" >"$file"
  count=$(printf '%s' "$list" | awk -F'|' '{print NF}')
  if [ "$n" -le "$count" ]; then
    item=$(printf '%s' "$list" | cut -d'|' -f"$n")
  else
    item=$(printf '%s' "$list" | awk -F'|' '{print $NF}')
  fi
  printf '%s' "$item"
}
cmd=$1
shift
case "$cmd" in
  pull)
    if [ "${STUB_PULL_FAIL:-0}" = 1 ]; then exit 125; fi
    exit 0
    ;;
  run) echo cid123 ;;
  rm) exit 0 ;;
  exec) exit "${STUB_SELFCHECK:-0}" ;;
  image)
    case "$*" in
      *'{{.Digest}}'*)
        if [ "${STUB_DIGEST_FAIL:-0}" = 1 ]; then exit 125; fi
        if [ "${STUB_DIGEST_EMPTY:-0}" = 1 ]; then exit 0; fi
        seq_next "${STUB_DIGEST_SEQ:-sha256:aaaa}" "$HOME/digest_n"
        ;;
      *base.digest*) seq_next "${STUB_BASE_SEQ:-sha256:upstream}" "$HOME/base_n" ;;
      *'{{.Id}}'*) echo sha256:imageid ;;
      *) echo "unexpected podman image call: $*" >&2; exit 9 ;;
    esac
    ;;
  *) echo "unexpected podman call: $cmd $*" >&2; exit 9 ;;
esac
STUB

cat >"$work/bin/hermes" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "config get terminal.docker_image")
    g=$(cat "$HOME/get_n" 2>/dev/null || echo 0)
    g=$((g + 1))
    echo "$g" >"$HOME/get_n"
    if [ "${STUB_PIN_EMPTY:-0}" = 1 ]; then exit 0; fi
    if [ -n "${STUB_PIN_EMPTY_FROM:-}" ] && [ "$g" -ge "$STUB_PIN_EMPTY_FROM" ]; then exit 0; fi
    echo "  Command helper: applied 8 secrets"
    cat "$HOME/pin"
    ;;
  "config set terminal.docker_image "*)
    n=$(cat "$HOME/set_n" 2>/dev/null || echo 0)
    n=$((n + 1))
    echo "$n" >"$HOME/set_n"
    if [ "${STUB_SET_FAIL_ALL:-0}" = 1 ] ||
      { [ "${STUB_SET_FAIL:-0}" = 1 ] && [ ! -f "$HOME/set_failed" ]; } ||
      { [ -n "${STUB_SET_FAIL_FROM:-}" ] && [ "$n" -ge "$STUB_SET_FAIL_FROM" ]; } ||
      [ "${STUB_SET_FAIL_AT:-0}" = "$n" ]; then
      touch "$HOME/set_failed"
      echo "config set refused" >&2
      exit 1
    fi
    printf '%s\n' "${4}" >"$HOME/pin"
    if [ "${STUB_SET_HANG_AT:-0}" = "$n" ]; then sleep 30; fi
    ;;
  *) echo "unexpected hermes call: $*" >&2; exit 9 ;;
esac
STUB

cat >"$work/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
# systemctl --user is-active --quiet UNIT | systemctl --user restart UNIT
verb=$2
case "$verb" in
  is-active) unit=$4 ;;
  restart) unit=$3 ;;
  *) echo "unexpected systemctl verb: $verb" >&2; exit 9 ;;
esac
[ "$unit" = "hermes-gateway" ] || { echo "unexpected unit: $unit" >&2; exit 9; }
case "$verb" in
  is-active)
    n=$(cat "$HOME/active_n" 2>/dev/null || echo 0)
    n=$((n + 1))
    echo "$n" >"$HOME/active_n"
    seq="${STUB_GATEWAY_SEQ:-ok}"
    count=$(printf '%s' "$seq" | awk -F'|' '{print NF}')
    if [ "$n" -le "$count" ]; then
      item=$(printf '%s' "$seq" | cut -d'|' -f"$n")
    else
      item=$(printf '%s' "$seq" | awk -F'|' '{print $NF}')
    fi
    [ "$item" = ok ] && exit 0 || exit 3
    ;;
  restart) exit 0 ;;
esac
STUB

cat >"$work/bin/stat" <<'STUB'
#!/usr/bin/env bash
if [ "${STUB_STAT_FAIL:-0}" = 1 ]; then exit 1; fi
exec /usr/bin/stat "$@"
STUB

chmod +x "$work/bin/"*

printf '{"images":[{"architecture":"arm64","digest":"sha256:upstream"},{"architecture":"amd64","digest":"sha256:other"}]}\n' \
  >"$work/upstream.json"
printf '{"workflow_runs":[{"status":"completed","conclusion":"success","created_at":"2999-01-01T00:00:00Z"}]}\n' \
  >"$work/runs.json"

STATUS_FILE="$work/home/.hermes/sandbox-image.status"
STATE_FILE="$work/home/.hermes/sandbox-image.state"
status_of() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("result",""))' "$1" 2>/dev/null || echo missing
}
current_pin() { cat "$work/home/pin"; }

run() { # run <pin> [env assignments...]
  local pin=$1
  shift
  printf '%s\n' "$pin" >"$work/home/pin"
  if [ "${KEEP_STATE:-0}" = 0 ]; then rm -f "$STATE_FILE"; fi
  rm -f "$STATUS_FILE" "$work/home/active_n" "$work/home/base_n" "$work/home/digest_n" "$work/home/set_failed" "$work/home/set_n" "$work/home/get_n"
  : >"$work/home/.hermes/logs/sandbox-image-update.log"
  env -i HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" \
    STUB_UPSTREAM_FILE="$work/upstream.json" STUB_RUNS_FILE="$work/runs.json" \
    STUB_DIGEST_SEQ="sha256:aaaa" STUB_BASE_SEQ="sha256:upstream" \
    STUB_SELFCHECK=0 STUB_GATEWAY_SEQ="ok" WAIT_SECONDS=2 PULL_BACKOFF=0 PULL_TIMEOUT=5 \
    DISPATCH_POLL=0 \
    "$@" "$target" >/dev/null 2>&1
  local rc=$?
  echo "$rc" >"$work/last_rc"
  return "$rc"
}
rc() { cat "$work/last_rc"; }

PIN_A="ghcr.io/maciej-makowski/hermes-sandbox@sha256:aaaa"
NEW_PIN="ghcr.io/maciej-makowski/hermes-sandbox@sha256:bbbb"

# 1. the published digest is already the pin: noop, nothing touched
if run "$PIN_A"; then ok "noop run exited 0"; else no "noop run exited $(rc)"; fi
assert_eq "noop status" noop "$(status_of "$STATUS_FILE")"
assert_eq "noop leaves the pin" "$PIN_A" "$(current_pin)"

# 2. a new digest, self-check passes, gateway comes back: updated
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb"; then ok "update run exited 0"; else no "update run exited $(rc)"; fi
assert_eq "updated status" updated "$(status_of "$STATUS_FILE")"
assert_eq "updated pins the new digest" "$NEW_PIN" "$(current_pin)"
assert_state "state keeps the previous pin" 'd["previous"].endswith("sha256:aaaa")'

# 3. the self-check fails: no switch, failed status
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_SELFCHECK=1; then
  no "self-check failure exited 0"
else
  ok "self-check failure exited non-zero"
fi
assert_eq "self-check failure status" failed "$(status_of "$STATUS_FILE")"
assert_eq "self-check failure leaves the pin" "$PIN_A" "$(current_pin)"

# 4. the gateway comes back on the second restart: rolled-back, pin restored
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_GATEWAY_SEQ="fail|ok"; then
  no "rollback run exited 0"
else
  ok "rollback run exited non-zero"
fi
assert_eq "rollback status" rolled-back "$(status_of "$STATUS_FILE")"
assert_eq "rollback restores the pin" "$PIN_A" "$(current_pin)"
assert_state "rollback records the failed digest" 'd.get("failed")'

# 5. the gateway never comes back: failed, pin restored
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_GATEWAY_SEQ="fail"; then
  no "double failure exited 0"
else
  ok "double failure exited non-zero"
fi
assert_eq "double failure status" failed "$(status_of "$STATUS_FILE")"
assert_eq "double failure restores the pin" "$PIN_A" "$(current_pin)"

# 6. the recorded failure is quarantined on the next run
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_GATEWAY_SEQ="fail" || true
KEEP_STATE=1 run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" || true
assert_eq "quarantine status" quarantined "$(status_of "$STATUS_FILE")"
assert_eq "quarantine leaves the pin" "$PIN_A" "$(current_pin)"

# 7. an expired quarantine is retried instead of skipped
python3 - "$STATE_FILE" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["at"] = "2020-01-01T00:00:00Z"
json.dump(d, open(sys.argv[1], "w"))
PY
KEEP_STATE=1 run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" QUARANTINE_DAYS=7 || true
assert_eq "expired quarantine retries" updated "$(status_of "$STATUS_FILE")"

# 8. a state record naming the active pin does not block the next run
python3 - "$STATE_FILE" "$PIN_A" <<'PY'
import json, sys
json.dump({"active": sys.argv[2], "previous": "", "failed": sys.argv[2],
           "at": "2999-01-01T00:00:00Z"}, open(sys.argv[1], "w"))
PY
KEEP_STATE=1 run "$PIN_A" STUB_DIGEST_SEQ="sha256:aaaa" || true
assert_eq "active digest is not quarantined" noop "$(status_of "$STATUS_FILE")"

# 9. TEST_REF stops before the switch even with a healthy gateway
run "$PIN_A" TEST_REF="localhost/broken:latest" STUB_DIGEST_SEQ="sha256:bbbb" || true
assert_eq "TEST_REF status" self-check-ok "$(status_of "$STATUS_FILE")"
assert_eq "TEST_REF leaves the pin" "$PIN_A" "$(current_pin)"

# 10. FORCE_REF skips the noop gate, so the switch and the rollback both run
run "$PIN_A" FORCE_REF="localhost/copy:latest" STUB_DIGEST_SEQ="sha256:aaaa" \
  STUB_GATEWAY_SEQ="fail" || true
assert_eq "FORCE_REF restores the pin" "$PIN_A" "$(current_pin)"
assert_state "FORCE_REF rollback recorded" 'd.get("failed")'

# 11. a digest read that fails is a hard failure, never a pin ending in @
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_DIGEST_FAIL=1; then
  no "digest failure exited 0"
else
  ok "digest failure exited non-zero"
fi
assert_eq "digest failure status" failed "$(status_of "$STATUS_FILE")"
assert_eq "digest failure leaves the pin" "$PIN_A" "$(current_pin)"

# 11b. an empty digest on the production path is a hard failure too
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_DIGEST_EMPTY=1; then
  no "empty digest exited 0"
else
  ok "empty digest exited non-zero"
fi
assert_eq "empty digest status" failed "$(status_of "$STATUS_FILE")"
assert_eq "empty digest leaves the pin" "$PIN_A" "$(current_pin)"

# 11c. a digest that is not a sha256 is rejected
if run "$PIN_A" STUB_DIGEST_SEQ="not-a-digest"; then
  no "bad digest exited 0"
else
  ok "bad digest exited non-zero"
fi
assert_eq "bad digest status" failed "$(status_of "$STATUS_FILE")"
assert_eq "bad digest leaves the pin" "$PIN_A" "$(current_pin)"

# 11d. a missing or private package fails at the preflight, not three pulls later
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_GHCR_CODE=403; then
  no "preflight failure exited 0"
else
  ok "preflight failure exited non-zero"
fi
assert_eq "preflight failure status" failed "$(status_of "$STATUS_FILE")"
assert_grep "preflight says the package is missing or private" \
  'missing or not public' "$work/home/.hermes/logs/sandbox-image-update.log"

# 11e. an unreachable registry is reported differently from a private package
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_GHCR_CODE=000; then
  no "unreachable registry exited 0"
else
  ok "unreachable registry exited non-zero"
fi
assert_grep "unreachable registry says so" 'cannot reach ghcr.io' \
  "$work/home/.hermes/logs/sandbox-image-update.log"

# 12. an empty pin from the CLI is a hard failure
if run "$PIN_A" STUB_PIN_EMPTY=1; then no "empty pin exited 0"; else ok "empty pin exited non-zero"; fi
assert_eq "empty pin status" failed "$(status_of "$STATUS_FILE")"

# 13. a config set that fails after the switch rolls back to the previous pin
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_SET_FAIL=1; then
  no "config set failure exited 0"
else
  ok "config set failure exited non-zero"
fi
assert_eq "config set failure leaves the pin" "$PIN_A" "$(current_pin)"
assert_status_field "config set failure status names the active image" active
if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if not d.get("failed") else 1)' \
  "$STATUS_FILE"; then
  ok "config set failure status names no failed digest"
else
  no "config set failure status claims a failed digest that never went live"
fi
if python3 -c 'import json,os,sys; p=sys.argv[1]; sys.exit(0 if not os.path.exists(p) or not json.load(open(p)).get("failed") else 1)' \
  "$STATE_FILE"; then
  ok "a config set that never landed records no failed digest"
else
  no "a digest that never went live was recorded as failed"
fi
KEEP_STATE=1 run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" || true
assert_eq "the next run is not quarantined" updated "$(status_of "$STATUS_FILE")"

# 13b. the revert itself fails: the state names the pin that is really active
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_GATEWAY_SEQ="fail" STUB_SET_FAIL_FROM=2 \
  STUB_PIN_EMPTY_FROM=2 || true
assert_eq "failed revert leaves the attempted pin active" "$NEW_PIN" "$(current_pin)"
assert_state "failed revert records the active pin" "d['active'] == '$NEW_PIN'"
assert_state "failed revert does not mark the active digest failed" "not d.get('failed')"
assert_state "failed revert keeps the good image in previous" "d['previous'] == '$PIN_A'"
assert_eq "failed revert status names the image the gateway will boot" "$NEW_PIN" \
  "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["active"])' "$STATUS_FILE")"

# 13d. a forward set that is refused, plus an unreadable pin: no digest is
#      marked failed, because nothing went live.
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_SET_FAIL=1 STUB_PIN_EMPTY_FROM=2 || true
assert_eq "refused set with an unreadable pin keeps the pin" "$PIN_A" "$(current_pin)"
if python3 -c 'import json,os,sys; p=sys.argv[1]; sys.exit(0 if not os.path.exists(p) or not json.load(open(p)).get("failed") else 1)' \
  "$STATE_FILE"; then
  ok "refused set with an unreadable pin records no failed digest"
else
  no "a digest that never went live was recorded as failed"
fi
assert_status_field "refused set names the active image in the status" active
KEEP_STATE=1 run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" || true
assert_eq "refused set with an unreadable pin does not quarantine" updated "$(status_of "$STATUS_FILE")"

# 14. a failing pull fails the run after the retry loop
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_PULL_FAIL=1; then
  no "pull failure exited 0"
else
  ok "pull failure exited non-zero"
fi
assert_eq "pull failure status" failed "$(status_of "$STATUS_FILE")"
assert_eq "pull failure leaves the pin" "$PIN_A" "$(current_pin)"

# 15. a stale label dispatches the build, polls, pulls again and pins
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream"; then
  ok "dispatch run exited 0"
else
  no "dispatch run exited $(rc)"
fi
assert_eq "dispatch run pins the new digest" "$NEW_PIN" "$(current_pin)"

# 15b. the dispatched build fails: no pin change
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" \
  STUB_BASE_SEQ="sha256:old|sha256:upstream" STUB_RUNS_MODE=fail \
  DISPATCH_POLL=0 DISPATCH_TRIES=2; then
  no "failed build exited 0"
else
  ok "failed build exited non-zero"
fi
assert_eq "failed build leaves the pin" "$PIN_A" "$(current_pin)"
assert_eq "failed build status" failed "$(status_of "$STATUS_FILE")"
assert_grep "failed build is logged" 'build failed' \
  "$work/home/.hermes/logs/sandbox-image-update.log"

# 15c. the build never finishes inside the window: timeout, no pin change
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" \
  STUB_BASE_SEQ="sha256:old|sha256:upstream" STUB_RUNS_MODE=running \
  DISPATCH_POLL=0 DISPATCH_TRIES=2; then
  no "build timeout exited 0"
else
  ok "build timeout exited non-zero"
fi
assert_eq "build timeout leaves the pin" "$PIN_A" "$(current_pin)"
assert_grep "build timeout logs the in-flight build" 'build still running' \
  "$work/home/.hermes/logs/sandbox-image-update.log"

# 15c2. two dispatched runs in the window: the newest decides, not the oldest
printf '%s\n' '{"workflow_runs":[{"status":"completed","conclusion":"failure","created_at":"2999-01-01T00:00:00Z"},{"status":"completed","conclusion":"success","created_at":"2999-01-02T00:00:00Z"}]}' \
  >"$work/runs_multi.json"
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" \
  STUB_BASE_SEQ="sha256:old|sha256:upstream" DISPATCH_POLL=0 \
  STUB_RUNS_FILE="$work/runs_multi.json"; then
  ok "newest dispatched run is the one polled"
else
  no "newest dispatched run was not polled (rc $(rc))"
fi
assert_eq "newest run pins the new digest" "$NEW_PIN" "$(current_pin)"

# 15d. the build succeeds but latest did not move: failure, not a silent noop
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" \
  STUB_BASE_SEQ="sha256:old|sha256:old" DISPATCH_POLL=0; then
  no "unmoved label exited 0"
else
  ok "unmoved label exited non-zero"
fi
assert_eq "unmoved label leaves the pin" "$PIN_A" "$(current_pin)"

# 16. a missing dispatch token is reported, not silently skipped
printf 'OTHER=1\n' >"$ENV_FILE"
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream"; then
  no "missing token exited 0"
else
  ok "missing token exited non-zero"
fi
assert_eq "missing token status" failed "$(status_of "$STATUS_FILE")"
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=stub-token\n' >"$ENV_FILE"

# 16a. precedence: when several are set, the dedicated PAT wins and the log says so
printf 'GH_TOKEN=gh-token\nGITHUB_TOKEN=gh-token2\nSANDBOX_IMAGE_DISPATCH_TOKEN=pat-token\n' >"$ENV_FILE"
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream"; then
  ok "dispatch with three tokens set"
else
  no "dispatch with three tokens set failed (rc $(rc))"
fi
assert_grep "the dedicated PAT takes precedence" 'dispatch token: SANDBOX_IMAGE_DISPATCH_TOKEN' \
  "$work/home/.hermes/logs/sandbox-image-update.log"
printf 'GH_TOKEN=gh-token\nGITHUB_TOKEN=gh-token2\n' >"$ENV_FILE"
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream"; then
  ok "dispatch with GH_TOKEN and GITHUB_TOKEN set"
else
  no "dispatch with two tokens set failed (rc $(rc))"
fi
assert_grep "GH_TOKEN beats GITHUB_TOKEN" 'dispatch token: GH_TOKEN' \
  "$work/home/.hermes/logs/sandbox-image-update.log"

# 16a2. a quoted blank or padded value is trimmed and skipped, not used as a token
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN="   "\nGH_TOKEN=  gh-token  \n' >"$ENV_FILE"
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream"; then
  ok "a blank first token falls through to the next"
else
  no "a blank first token stopped the fallback (rc $(rc))"
fi
assert_grep "the fallback reached GH_TOKEN past the blank" 'dispatch token: GH_TOKEN' \
  "$work/home/.hermes/logs/sandbox-image-update.log"

# 16a2b. the value is trimmed before the quotes come off: `GH_TOKEN="abc" ` must
#        reach curl as `abc`, not `abc"`.
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN="  pat-token  " \n' >"$ENV_FILE"
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream" || true
assert_eq "quoted and padded value is clean" "pat-token" "$(cat "$work/home/seen_token")"

# 16a2c. an inline comment after the value is not part of the token
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=pat-token # rotated 2026-12\n' >"$ENV_FILE"
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream" || true
assert_eq "an inline comment is stripped" "pat-token" "$(cat "$work/home/seen_token")"

# 16a3. a secrets file that is readable by others is called out in the log
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=pat-token\n' >"$ENV_FILE"
chmod 644 "$ENV_FILE"
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream" || true
assert_grep "a world-readable .env is warned about" 'is mode 644, not 0600' \
  "$work/home/.hermes/logs/sandbox-image-update.log"
chmod 600 "$ENV_FILE"

# 16a3b. an unreadable mode is reported rather than treated as 0600
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=pat-token\n' >"$ENV_FILE"
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream" \
  STUB_STAT_FAIL=1 || true
assert_grep "an unreadable mode is warned about" 'cannot read the mode of' \
  "$work/home/.hermes/logs/sandbox-image-update.log"

# 16a4. at mode 0600 the warning is absent
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=pat-token\n' >"$ENV_FILE"
chmod 600 "$ENV_FILE"
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream" || true
if grep -q 'is mode \|is not mode 0600' "$work/home/.hermes/logs/sandbox-image-update.log"; then
  no "a 0600 secrets file still produced a mode warning"
else
  ok "no mode warning at 0600"
fi

# 16a5. the token value never reaches the log or the status file
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=distinctive-token-value-9f3a\n' >"$ENV_FILE"
run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream" || true
if grep -qF 'distinctive-token-value-9f3a' "$work/home/.hermes/logs/sandbox-image-update.log" \
  "$STATUS_FILE" 2>/dev/null; then
  no "the token value appears in the log or the status file"
else
  ok "the token value never reaches the log or the status file"
fi
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=stub-token\n' >"$ENV_FILE"

# 16b. with no dedicated PAT, the GitHub token the box already carries is used
printf 'GH_TOKEN=gh-token\n' >"$ENV_FILE"
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream"; then
  ok "dispatch works with GH_TOKEN alone"
else
  no "dispatch with GH_TOKEN alone failed (rc $(rc))"
fi
assert_grep "the log names the token source" 'dispatch token: GH_TOKEN' \
  "$work/home/.hermes/logs/sandbox-image-update.log"

# 16c. GITHUB_TOKEN is the next fallback, and no token at all is reported once
printf 'GITHUB_TOKEN=gh-token2\n' >"$ENV_FILE"
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream"; then
  ok "dispatch works with GITHUB_TOKEN alone"
else
  no "dispatch with GITHUB_TOKEN alone failed (rc $(rc))"
fi
printf 'OTHER=1\n' >"$ENV_FILE"
if run "$PIN_A" STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:old|sha256:upstream"; then
  no "no token at all exited 0"
else
  ok "no token at all exits non-zero"
fi
assert_grep "no token message names all three variables" \
  'set SANDBOX_IMAGE_DISPATCH_TOKEN, GH_TOKEN or GITHUB_TOKEN' \
  "$work/home/.hermes/logs/sandbox-image-update.log"
printf 'SANDBOX_IMAGE_DISPATCH_TOKEN=stub-token\n' >"$ENV_FILE"

# 17. SIGTERM mid-poll rolls the pin back and writes a status
printf '%s\n' "$PIN_A" >"$work/home/pin"
rm -f "$STATE_FILE" "$STATUS_FILE" "$work/home/active_n"
: >"$work/home/.hermes/logs/sandbox-image-update.log"
env -i HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" \
  STUB_UPSTREAM_FILE="$work/upstream.json" STUB_RUNS_FILE="$work/runs.json" \
  STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_SEQ="fail" WAIT_SECONDS=1000 PULL_BACKOFF=0 \
  "$target" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 1 200); do
  [ -s "$STATE_FILE" ] && break
  sleep 0.1
done
kill -TERM "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
assert_eq "SIGTERM restores the pin" "$PIN_A" "$(current_pin)"
assert_eq "SIGTERM status" failed "$(status_of "$STATUS_FILE")"
assert_state "SIGTERM state names the reverted pin" "d['active'] == '$PIN_A'"
assert_state "SIGTERM state records the failed digest" "d.get('failed')"
assert_status_field "SIGTERM status carries the failed ref" failed

# 18. SIGTERM inside the switch's config set: the pin is reverted and the state
#     names it, even though the switch never returned.
printf '%s\n' "$PIN_A" >"$work/home/pin"
rm -f "$STATE_FILE" "$STATUS_FILE" "$work/home/active_n" "$work/home/set_n"
: >"$work/home/.hermes/logs/sandbox-image-update.log"
env -i HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" \
  STUB_UPSTREAM_FILE="$work/upstream.json" STUB_RUNS_FILE="$work/runs.json" \
  STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_SEQ="ok" WAIT_SECONDS=2 PULL_BACKOFF=0 \
  STUB_SET_HANG_AT=1 "$target" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 1 200); do
  grep -q bbbb "$work/home/pin" 2>/dev/null && break
  sleep 0.1
done
kill -TERM "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
assert_eq "SIGTERM inside the config set restores the pin" "$PIN_A" "$(current_pin)"
assert_state "SIGTERM inside the config set writes a coherent state" "d['active'] == '$PIN_A'"
assert_status_field "SIGTERM inside the config set carries the failed ref" failed

# 19. SIGTERM inside the ROLLBACK's config set: the state must name the reverted
#     pin and keep the failed digest, so the next run quarantines it.
printf '%s\n' "$PIN_A" >"$work/home/pin"
rm -f "$STATE_FILE" "$STATUS_FILE" "$work/home/active_n" "$work/home/set_n"
: >"$work/home/.hermes/logs/sandbox-image-update.log"
env -i HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" \
  STUB_UPSTREAM_FILE="$work/upstream.json" STUB_RUNS_FILE="$work/runs.json" \
  STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_SEQ="fail" WAIT_SECONDS=2 PULL_BACKOFF=0 \
  STUB_SET_HANG_AT=2 "$target" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 1 200); do
  [ "$(cat "$work/home/pin")" = "$PIN_A" ] && [ -f "$STATE_FILE" ] && break
  sleep 0.1
done
kill -TERM "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
assert_eq "SIGTERM inside the rollback keeps the previous pin" "$PIN_A" "$(current_pin)"
assert_state "SIGTERM inside the rollback names the reverted pin" "d['active'] == '$PIN_A'"
assert_state "SIGTERM inside the rollback keeps the failed digest" "d.get('failed')"

# 20. A SIGTERM while queued on the lock must not touch the last good status.
printf '%s\n' '{"result":"noop","active":"sentinel"}' >"$STATUS_FILE"
lockfile="$work/home/.hermes/sandbox-image.lock"
flock "$lockfile" -c 'sleep 15' &
lockpid=$!
sleep 0.5
printf '%s\n' "$PIN_A" >"$work/home/pin"
env -i HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" \
  STUB_UPSTREAM_FILE="$work/upstream.json" STUB_RUNS_FILE="$work/runs.json" \
  "$target" >/dev/null 2>&1 &
pid=$!
sleep 1
kill -TERM "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
kill -TERM "$lockpid" 2>/dev/null || true
wait "$lockpid" 2>/dev/null || true
assert_eq "queued SIGTERM leaves the last status alone" "noop" "$(status_of "$STATUS_FILE")"

# 21. SIGTERM mid-poll with a pin that stops being readable: the switch is
#     already landed, so the revert must still happen and the status must name
#     the reverted image from the state.
printf '%s\n' "$PIN_A" >"$work/home/pin"
rm -f "$STATE_FILE" "$STATUS_FILE" "$work/home/active_n" "$work/home/get_n"
: >"$work/home/.hermes/logs/sandbox-image-update.log"
env -i HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" \
  STUB_UPSTREAM_FILE="$work/upstream.json" STUB_RUNS_FILE="$work/runs.json" \
  STUB_DIGEST_SEQ="sha256:bbbb" STUB_BASE_SEQ="sha256:upstream" \
  STUB_SELFCHECK=0 STUB_GATEWAY_SEQ="fail" WAIT_SECONDS=1000 PULL_BACKOFF=0 \
  STUB_PIN_EMPTY_FROM=2 "$target" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 1 200); do
  grep -q bbbb "$work/home/pin" 2>/dev/null && break
  sleep 0.1
done
kill -TERM "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
assert_eq "SIGTERM with unreadable pin still reverts" "$PIN_A" "$(current_pin)"
assert_state "SIGTERM with unreadable pin records the revert" "d['active'] == '$PIN_A'"
assert_status_field "SIGTERM with unreadable pin names the active image in the status" active

echo "== $pass passed, $fail failed"
[ "$fail" = 0 ]
