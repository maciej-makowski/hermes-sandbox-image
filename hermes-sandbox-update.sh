#!/usr/bin/env bash
# Update the Hermes sandbox image on rpi5-0.
#
# Reads the upstream arm64 digest from Docker Hub, dispatches the build when the
# published image is behind, pulls `latest`, runs the self-check, pins the new
# digest in `terminal.docker_image`, restarts the gateway and rolls back when the
# gateway does not come back.
#
# Installed at ~/bin/hermes-sandbox-update.sh by install.sh and started by
# hermes-sandbox-update.timer. Contract: docs/updater.md.
set -Eeuo pipefail

IMAGE="${SANDBOX_IMAGE_REF:-ghcr.io/maciej-makowski/hermes-sandbox}"
REPO="${SANDBOX_IMAGE_REPO:-maciej-makowski/hermes-sandbox-image}"
WORKFLOW="build.yml"
UPSTREAM_API="https://hub.docker.com/v2/repositories/nousresearch/hermes-sandbox/tags/desktop"
STATE="$HOME/.hermes/sandbox-image.state"
STATUS="$HOME/.hermes/sandbox-image.status"
LOCK="$HOME/.hermes/sandbox-image.lock"
LOG="$HOME/.hermes/logs/sandbox-image-update.log"
GATEWAY_UNIT="${GATEWAY_UNIT:-hermes-gateway}"
TEST_REF="${TEST_REF:-}"
FORCE_REF="${FORCE_REF:-}"
WAIT_SECONDS="${WAIT_SECONDS:-120}"
PULL_TIMEOUT="${PULL_TIMEOUT:-300}"
PULL_BACKOFF="${PULL_BACKOFF:-30}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-60}"
QUARANTINE_DAYS="${QUARANTINE_DAYS:-7}"
DISPATCH_TRIES="${DISPATCH_TRIES:-40}"
DISPATCH_POLL="${DISPATCH_POLL:-30}"
SYSTEMCTL_TIMEOUT="${SYSTEMCTL_TIMEOUT:-60}"
HERMES_TIMEOUT="${HERMES_TIMEOUT:-30}"

now() { date -u +%FT%TZ; }

write_status() { printf '%s\n' "$1" >"$STATUS" || true; }

write_state() { # write_state active previous failed
  python3 - "$STATE" "$1" "$2" "$3" <<'PY' || true
import json, sys, datetime
path, active, previous, failed = sys.argv[1:5]
json.dump({"active": active, "previous": previous, "failed": failed,
           "at": datetime.datetime.now(datetime.timezone.utc)
                 .strftime("%Y-%m-%dT%H:%M:%SZ")}, open(path, "w"))
PY
}

state_field() { # state_field name
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],""))' \
    "$STATE" "$1" 2>/dev/null || true
}

TOKEN=""
TOKEN_SOURCE=""

# First token that is set wins: the dedicated fine-grained PAT if it exists,
# otherwise the GitHub token the box already carries. TOKEN_SOURCE names it for
# the log; the value itself is never printed.
read_token() {
  local name raw
  TOKEN_SOURCE=""
  for name in SANDBOX_IMAGE_DISPATCH_TOKEN GH_TOKEN GITHUB_TOKEN; do
    raw=$(sed -n -E \
      "s/^[[:space:]]*(export[[:space:]]+)?${name}[[:space:]]*=[[:space:]]*//p" \
      "$HOME/.hermes/.env" 2>/dev/null | tr -d '\r' | tail -1 || true)
    # Trim, strip one pair of surrounding quotes, trim again: `"abc" ` and
    # ` "abc"` both end up as the token.
    raw=$(printf '%s' "$raw" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
      -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//')
    raw=${raw%\"}
    raw=${raw#\"}
    raw=${raw%\'}
    raw=${raw#\'}
    raw=$(printf '%s' "$raw" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ -n "$raw" ]; then
      TOKEN_SOURCE="$name"
      TOKEN="$raw"
      return 0
    fi
  done
  TOKEN=""
  return 1
}

# The config command may print a helper line before the value; keep only a line
# that starts like an image reference and trim it.
read_pin() {
  local value
  value=$(hm config get terminal.docker_image 2>/dev/null | tr -d '\r' |
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' |
    grep -E '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]+)?/[a-z0-9._/-]+(:[A-Za-z0-9._-]+)?(@sha256:[0-9a-f]{1,64})?$' |
    tail -1 || true)
  printf '%s' "$value"
}

# Digest podman recorded for the ref. A locally built fixture (the test hooks)
# has no repo digest, so the image ID stands in there only.
image_digest() {
  local ref="$1" digest
  digest=$(timeout "$PULL_TIMEOUT" podman image inspect --format '{{.Digest}}' "$ref") || return 1
  if [ -z "$digest" ] && { [ -n "$TEST_REF" ] || [ -n "$FORCE_REF" ]; }; then
    digest=$(timeout "$PULL_TIMEOUT" podman image inspect --format '{{.Id}}' "$ref") || return 1
  fi
  [ -n "$digest" ] || return 1
  printf '%s' "$digest"
}

pin_ref_for() {
  [ -n "$1" ] || return 1
  printf '%s@%s' "$IMAGE" "$1"
}

# Uniform curl calls: the bearer goes in a config on stdin, never in argv.
gh_api() { # gh_api METHOD URL [json body]
  local method="$1" url="$2" body="${3:-}"
  if [ -n "$body" ]; then
    printf 'header = "Authorization: Bearer %s"\n' "$token" |
      curl -fsS --max-time "$HTTP_TIMEOUT" -X "$method" --config - \
        -H "Accept: application/vnd.github+json" -d "$body" "$url"
  else
    printf 'header = "Authorization: Bearer %s"\n' "$token" |
      curl -fsS --max-time "$HTTP_TIMEOUT" -X "$method" --config - \
        -H "Accept: application/vnd.github+json" "$url"
  fi
}

HERMES=$(command -v hermes || true)
sc() { timeout "$SYSTEMCTL_TIMEOUT" systemctl "$@"; }
hm() { timeout "$HERMES_TIMEOUT" "$HERMES" "$@"; }

switched=0
pin_changed=0
live=0
attempted_ref=""
failed_ref=""
switch_landed=0
previous=""
cid=""
restore_previous() {
  local current_ref active_now state_active
  if [ "$switched" = 1 ] && [ -n "$previous" ] && [ -n "$HERMES" ]; then
    if [ "$pin_changed" = 1 ]; then
      current_ref=$(read_pin || true)
      if [ -z "$current_ref" ] && [ "$switch_landed" = 0 ]; then
        # The forward set never reported success and the pin cannot be read:
        # record nothing rather than guess a digest that never went live.
        :
      elif [ -n "$current_ref" ] && [ "$current_ref" = "$previous" ]; then
        # The pin never moved, or an earlier pass already reverted it. Correct a
        # state that still claims the attempt; never mark a digest failed that
        # never went live.
        state_active=$(state_field active || true)
        if [ -n "$attempted_ref" ] && [ "$state_active" = "$attempted_ref" ]; then
          failed_ref="$attempted_ref"
          write_state "$previous" "" "$attempted_ref"
        fi
      elif hm config set terminal.docker_image "$previous" >/dev/null 2>&1; then
        # The config command is the proof the revert landed, not a second read.
        failed_ref="$attempted_ref"
        write_state "$previous" "" "$attempted_ref"
        sc --user restart "$GATEWAY_UNIT" >/dev/null 2>&1 || true
      else
        # Revert refused: record the pin that is really active and keep the good
        # image in `previous` so the operator has a rollback target.
        active_now=$(read_pin || true)
        if [ -z "$active_now" ]; then active_now=$(state_field active || true); fi
        if [ -z "$active_now" ]; then active_now="${current_ref:-$attempted_ref}"; fi
        write_state "$active_now" "$previous" ""
      fi
      pin_changed=0
    fi
    switched=0
  fi
}
remove_container() {
  if [ -n "$cid" ]; then timeout 60 podman rm -f "$cid" >/dev/null 2>&1 || true; fi
}
status_now() { # status_now result [reason]
  local active extra=""
  active=$(read_pin || true)
  if [ -z "$active" ]; then active=$(state_field active || true); fi
  if [ -z "$active" ]; then active="$previous"; fi
  if [ "$1" = failed ] && [ -n "$failed_ref" ]; then
    extra=",\"failed\":\"$failed_ref\""
  fi
  if [ -n "${2:-}" ]; then extra="$extra,\"reason\":\"$2\""; fi
  write_status "{\"result\":\"$1\"$extra,\"active\":\"$active\",\"at\":\"$(now)\"}"
}
on_err() {
  local rc=$?
  if [ "$live" = 1 ]; then
    echo "$(now) error rc=$rc"
    restore_previous
    status_now failed ""
  else
    echo "failed before the run started: rc=$rc" >&2
  fi
  exit "$rc"
}
on_signal() {
  if [ "$live" = 1 ]; then
    echo "$(now) interrupted by a signal"
    restore_previous
    remove_container
    status_now failed interrupted
  fi
  exit 1
}
cleanup() {
  restore_previous
  remove_container
}
trap on_err ERR
trap on_signal TERM INT
trap cleanup EXIT

mkdir -p "$(dirname "$LOG")" || true
exec 9>"$LOCK"
if ! flock -w 300 9; then
  echo "$(date -u +%FT%TZ) busy: another run holds the lock" >>"$LOG"
  exit 0
fi
exec >>"$LOG" 2>&1
live=1
echo "=== $(now) start"

if [ -z "$HERMES" ]; then
  echo "hermes CLI not found on PATH"
  false
fi
if ! command -v podman >/dev/null; then
  echo "podman not found on PATH"
  false
fi

if [ -n "$TEST_REF" ] || [ -n "$FORCE_REF" ]; then
  ref="${TEST_REF:-$FORCE_REF}"
else
  # One clear failure beats three retried 401s: the package must answer
  # anonymously before anything else runs, and the message says which failure.
  code=$(curl -sS --max-time "$HTTP_TIMEOUT" -o /dev/null -w '%{http_code}' \
    "https://ghcr.io/token?scope=repository:${IMAGE#ghcr.io/}:pull&service=ghcr.io" || true)
  code=${code:-000}
  case "$code" in
    200) ;;
    401 | 403) echo "GHCR package missing or not public: ${IMAGE}"; false ;;
    000) echo "cannot reach ghcr.io for ${IMAGE}"; false ;;
    *)
      echo "ghcr.io answered HTTP ${code} for ${IMAGE}"
      false
      ;;
  esac

  upstream=$(curl -fsSL --max-time "$HTTP_TIMEOUT" "$UPSTREAM_API" | python3 -c \
    'import json,sys; print(next(i["digest"] for i in json.load(sys.stdin)["images"] if i["architecture"]=="arm64"))')

  pulled=0
  for i in 1 2 3; do
    if timeout "$PULL_TIMEOUT" podman pull --quiet "${IMAGE}:latest"; then
      pulled=1
      break
    fi
    [ "$i" -lt 3 ] && sleep $((i * PULL_BACKOFF))
  done
  [ "$pulled" = 1 ]

  published_base=$(timeout "$PULL_TIMEOUT" podman image inspect --format \
    '{{index .Config.Labels "org.opencontainers.image.base.digest"}}' "${IMAGE}:latest")

  if [ "$published_base" != "$upstream" ]; then
    read_token || true
    token="$TOKEN"
    if [ -z "$token" ]; then
      echo "no dispatch token in ~/.hermes/.env: set SANDBOX_IMAGE_DISPATCH_TOKEN, GH_TOKEN or GITHUB_TOKEN"
      false
    fi
    echo "dispatch token: ${TOKEN_SOURCE}"
    env_mode=$(stat -c '%a' "$HOME/.hermes/.env" 2>/dev/null || true)
    if [ -z "$env_mode" ]; then
      echo "warning: cannot read the mode of $HOME/.hermes/.env"
    elif [ "$env_mode" != 600 ]; then
      echo "warning: $HOME/.hermes/.env is mode $env_mode, not 0600"
    fi
    dispatched_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    gh_api POST \
      "https://api.github.com/repos/${REPO}/actions/workflows/${WORKFLOW}/dispatches" \
      '{"ref":"main"}' >/dev/null
    ok=0
    for _ in $(seq 1 "$DISPATCH_TRIES"); do
      sleep "$DISPATCH_POLL"
      run=$(gh_api GET \
        "https://api.github.com/repos/${REPO}/actions/runs?event=workflow_dispatch&branch=main&per_page=10")
      run_state=$(printf '%s' "$run" | python3 -c '
import json,sys
cutoff=sys.argv[1]
runs=[r for r in json.load(sys.stdin)["workflow_runs"] if r["created_at"] >= cutoff]
r=max(runs, key=lambda x: x["created_at"]) if runs else None
print("none:none" if r is None else r["status"]+":"+str(r["conclusion"]))' "$dispatched_at")
      case "$run_state" in
        none:*) ;;
        completed:success) ok=1; break ;;
        completed:*) echo "build failed: $run_state"; false ;;
      esac
    done
    if [ "$ok" != 1 ]; then
      echo "build still running after 20 minutes; the next run picks it up"
      false
    fi
    pulled=0
    for i in 1 2 3; do
      if timeout "$PULL_TIMEOUT" podman pull --quiet "${IMAGE}:latest"; then
        pulled=1
        break
      fi
      [ "$i" -lt 3 ] && sleep $((i * PULL_BACKOFF))
    done
    [ "$pulled" = 1 ]
    published_base=$(timeout "$PULL_TIMEOUT" podman image inspect --format \
      '{{index .Config.Labels "org.opencontainers.image.base.digest"}}' "${IMAGE}:latest")
    if [ "$published_base" != "$upstream" ]; then
      echo "build finished but latest still carries ${published_base}, expected ${upstream}"
      false
    fi
  fi
  ref="${IMAGE}:latest"
fi

if ! new=$(image_digest "$ref"); then
  echo "cannot read the image digest of $ref"
  false
fi
case "$new" in
  sha256:*) ;;
  *)
    echo "bad digest: $new"
    false
    ;;
esac

current=$(read_pin)
if [ -z "$current" ]; then
  echo "cannot read terminal.docker_image"
  false
fi
current_digest="${current##*@}"
echo "current=$current new=$new"

# A digest that is already the active pin is never quarantined: it is what the
# gateway is running right now, so treating it as failed would block updates.
if [ -z "$FORCE_REF" ] && [ "$new" = "$current_digest" ]; then
  write_status "{\"result\":\"noop\",\"active\":\"$current\",\"at\":\"$(now)\"}"
  echo "no change: $new"
  exit 0
fi

failed_digest=$(state_field failed)
failed_digest="${failed_digest##*@}"
if [ -z "$FORCE_REF" ] && [ -n "$failed_digest" ] && [ "$new" = "$failed_digest" ]; then
  failed_at=$(state_field at)
  fresh=$(python3 - "$failed_at" "$QUARANTINE_DAYS" <<'PY'
import sys, datetime
stamp, days = sys.argv[1], int(sys.argv[2])
try:
    when = datetime.datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ")
except ValueError:
    print("yes")
    sys.exit(0)
age = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) - when
print("yes" if age.days < days else "no")
PY
)
  if [ "$fresh" = yes ]; then
    write_status "{\"result\":\"quarantined\",\"digest\":\"$new\",\"at\":\"$(now)\"}"
    echo "quarantined: $new"
    exit 0
  fi
  echo "quarantine expired, retrying $new"
fi

cid=$(timeout "$PULL_TIMEOUT" podman run -d "$ref")
timeout "$PULL_TIMEOUT" podman exec -u pn "$cid" sandbox-selfcheck

if [ -n "$TEST_REF" ]; then
  write_status "{\"result\":\"self-check-ok\",\"digest\":\"$new\",\"at\":\"$(now)\"}"
  echo "self-check ok: $new"
  exit 0
fi

previous="$current"
if [ -n "$FORCE_REF" ]; then
  pin_ref="$ref"
else
  pin_ref=$(pin_ref_for "$new")
fi
switched=1
pin_changed=1
attempted_ref="$pin_ref"
if hm config set terminal.docker_image "$pin_ref"; then
  switch_landed=1
else
  false
fi
write_state "$pin_ref" "$current" ""
sc --user restart "$GATEWAY_UNIT" || true

ok=0
for _ in $(seq 1 $((WAIT_SECONDS / 2))); do
  sc --user is-active --quiet "$GATEWAY_UNIT" && { ok=1; break; }
  sleep 2
done

if [ "$ok" != 1 ]; then
  echo "gateway failed to start; rolling back to $previous"
  hm config set terminal.docker_image "$previous"
  write_state "$previous" "" "$pin_ref"
  pin_changed=0
  switched=0
  sc --user restart "$GATEWAY_UNIT" || true
  ok=0
  for _ in $(seq 1 $((WAIT_SECONDS / 2))); do
    sc --user is-active --quiet "$GATEWAY_UNIT" && { ok=1; break; }
    sleep 2
  done
  if [ "$ok" = 1 ]; then
    write_status "{\"result\":\"rolled-back\",\"active\":\"$previous\",\"failed\":\"$pin_ref\",\"at\":\"$(now)\"}"
  else
    write_status "{\"result\":\"failed\",\"active\":\"$previous\",\"failed\":\"$pin_ref\",\"at\":\"$(now)\"}"
  fi
  exit 1
fi

switched=0
write_state "$pin_ref" "$current" ""
write_status "{\"result\":\"updated\",\"active\":\"$pin_ref\",\"previous\":\"$current\",\"at\":\"$(now)\"}"
echo "updated to $new"
