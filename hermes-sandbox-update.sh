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

IMAGE="ghcr.io/maciej-makowski/hermes-sandbox"
REPO="maciej-makowski/hermes-sandbox-image"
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

mkdir -p "$(dirname "$LOG")"
exec 9>"$LOCK"
flock -n 9 || exit 0
exec >>"$LOG" 2>&1
echo "=== $(date -u +%FT%TZ) start"

HERMES=$(command -v hermes || true)
if [ -z "$HERMES" ]; then
  echo "hermes CLI not found on PATH"
  exit 1
fi

write_status() { printf '%s\n' "$1" >"$STATUS"; }
write_state() {
  printf '{"active":"%s","previous":"%s","failed":"%s","at":"%s"}\n' \
    "$1" "$2" "$3" "$(date -u +%FT%TZ)" >"$STATE"
}
now() { date -u +%FT%TZ; }
trap 'write_status "{\"result\":\"failed\",\"at\":\"$(now)\"}"' ERR

# The config command may print a helper line before the value; the value is last.
read_pin() {
  local value
  value=$("$HERMES" config get terminal.docker_image 2>/dev/null | tail -1 || true)
  printf '%s' "$value"
}

# Digest of the image as podman recorded it for the ref. A locally built fixture
# (the test hooks) has no repo digest, so fall back to the image ID there.
image_digest() {
  local ref="$1" digest
  digest=$(podman image inspect --format '{{.Digest}}' "$ref")
  if [ -z "$digest" ]; then
    digest=$(podman image inspect --format '{{.Id}}' "$ref")
  fi
  printf '%s' "$digest"
}

pin_ref_for() { printf '%s@%s' "$IMAGE" "$1"; }

if [ -n "$TEST_REF" ] || [ -n "$FORCE_REF" ]; then
  ref="${TEST_REF:-$FORCE_REF}"
else
  upstream=$(curl -fsSL "$UPSTREAM_API" | python3 -c \
    'import json,sys; print(next(i["digest"] for i in json.load(sys.stdin)["images"] if i["architecture"]=="arm64"))')

  pulled=0
  for i in 1 2 3; do
    podman pull --quiet "${IMAGE}:latest" && { pulled=1; break; }
    sleep $((i * 30))
  done
  [ "$pulled" = 1 ]

  published_base=$(podman image inspect --format \
    '{{index .Config.Labels "org.opencontainers.image.base.digest"}}' "${IMAGE}:latest")

  if [ "$published_base" != "$upstream" ]; then
    token=$(sed -n 's/^SANDBOX_IMAGE_DISPATCH_TOKEN=//p' "$HOME/.hermes/.env" 2>/dev/null | head -1 || true)
    [ -n "$token" ] || { echo "no SANDBOX_IMAGE_DISPATCH_TOKEN"; false; }
    dispatched_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    curl -fsS -X POST \
      --oauth2-bearer "$token" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/${REPO}/actions/workflows/${WORKFLOW}/dispatches" \
      -d '{"ref":"main"}' >/dev/null
    ok=0
    for _ in $(seq 1 40); do
      sleep 30
      run=$(curl -fsS --oauth2-bearer "$token" \
        "https://api.github.com/repos/${REPO}/actions/runs?event=workflow_dispatch&branch=main&per_page=5")
      run_state=$(printf '%s' "$run" | python3 -c '
import json,sys
cutoff=sys.argv[1]
runs=[r for r in json.load(sys.stdin)["workflow_runs"] if r["created_at"] >= cutoff]
r=min(runs, key=lambda x: x["created_at"]) if runs else None
print("none:none" if r is None else r["status"]+":"+str(r["conclusion"]))' "$dispatched_at")
      case "$run_state" in
        none:*) ;;
        completed:success) ok=1; break ;;
        completed:*) echo "build failed: $run_state"; false ;;
      esac
    done
    if [ "$ok" != 1 ]; then
      echo "build timed out"
      false
    fi
    podman pull --quiet "${IMAGE}:latest"
  fi
  ref="${IMAGE}:latest"
fi

new=$(image_digest "$ref")
current=$(read_pin)
[ -n "$current" ] || { echo "cannot read terminal.docker_image"; false; }
current_digest="${current##*@}"

failed_ref=$(python3 -c \
  'import json,sys; print(json.load(open(sys.argv[1])).get("failed",""))' "$STATE" 2>/dev/null || true)
failed_digest="${failed_ref##*@}"
if [ -z "$FORCE_REF" ] && [ -n "$failed_digest" ] && [ "$new" = "$failed_digest" ]; then
  write_status "{\"result\":\"quarantined\",\"digest\":\"$new\",\"at\":\"$(now)\"}"
  echo "quarantined: $new"
  exit 0
fi

if [ -z "$FORCE_REF" ] && [ "$new" = "$current_digest" ]; then
  write_status "{\"result\":\"noop\",\"active\":\"$current\",\"at\":\"$(now)\"}"
  echo "no change: $new"
  exit 0
fi

cid=""
cleanup() {
  if [ -n "$cid" ]; then podman rm -f "$cid" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT
cid=$(podman run -d "$ref")
podman exec -u pn "$cid" sandbox-selfcheck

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
"$HERMES" config set terminal.docker_image "$pin_ref"
write_state "$pin_ref" "$current" ""
systemctl --user restart "$GATEWAY_UNIT" || true

ok=0
for _ in $(seq 1 $((WAIT_SECONDS / 2))); do
  systemctl --user is-active --quiet "$GATEWAY_UNIT" && { ok=1; break; }
  sleep 2
done

if [ "$ok" != 1 ]; then
  echo "gateway failed to start; rolling back to $previous"
  "$HERMES" config set terminal.docker_image "$previous"
  systemctl --user restart "$GATEWAY_UNIT" || true
  ok=0
  for _ in $(seq 1 $((WAIT_SECONDS / 2))); do
    systemctl --user is-active --quiet "$GATEWAY_UNIT" && { ok=1; break; }
    sleep 2
  done
  write_state "$previous" "" "$pin_ref"
  if [ "$ok" = 1 ]; then
    write_status "{\"result\":\"rolled-back\",\"active\":\"$previous\",\"failed\":\"$pin_ref\",\"at\":\"$(now)\"}"
  else
    write_status "{\"result\":\"failed\",\"active\":\"$previous\",\"failed\":\"$pin_ref\",\"at\":\"$(now)\"}"
  fi
  exit 1
fi

write_state "$pin_ref" "$current" ""
write_status "{\"result\":\"updated\",\"active\":\"$pin_ref\",\"previous\":\"$current\",\"at\":\"$(now)\"}"
echo "updated to $new"
