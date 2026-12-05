#!/usr/bin/env bash
# Install the sandbox image updater for the current user.
#
# Copies the script to ~/bin, the units to ~/.config/systemd/user, reloads the
# user manager and enables the timer. No sudo, no host mounts, no credentials.
#
#   ./install.sh            install or refresh
#   ./install.sh --check    verify what is installed, change nothing
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
bindir="$HOME/bin"
unitdir="$HOME/.config/systemd/user"
targets=(
  "$here/hermes-sandbox-update.sh:$bindir/hermes-sandbox-update.sh:0755"
  "$here/hermes-sandbox-update.service:$unitdir/hermes-sandbox-update.service:0644"
  "$here/hermes-sandbox-update.timer:$unitdir/hermes-sandbox-update.timer:0644"
)

check=0
[ "${1:-}" = "--check" ] && check=1

if [ "$check" = 0 ]; then
  command -v hermes >/dev/null || { echo "hermes CLI not found on PATH"; exit 1; }
  command -v podman >/dev/null || { echo "podman not found on PATH"; exit 1; }
  mkdir -p "$bindir" "$unitdir"
fi

drift=0
for entry in "${targets[@]}"; do
  src=${entry%%:*}
  rest=${entry#*:}
  dst=${rest%%:*}
  mode=${rest##*:}
  want=${mode#0}
  have=""
  [ -f "$dst" ] && have=$(stat -c '%a' "$dst")
  if [ "$have" = "$want" ] && cmp -s "$src" "$dst"; then
    echo "ok    $dst"
    continue
  fi
  drift=1
  if [ "$check" = 1 ]; then
    echo "DRIFT $dst (mode ${have:-missing}, want $want)"
    continue
  fi
  install -m "$mode" "$src" "$dst"
  echo "wrote $dst"
done

if [ "$check" = 1 ]; then
  if systemctl --user is-enabled --quiet hermes-sandbox-update.timer; then
    echo "ok    timer enabled"
  else
    echo "DRIFT timer not enabled"
    drift=1
  fi
  if systemctl --user cat hermes-sandbox-update.service >/dev/null 2>&1; then
    echo "ok    service unit loads"
  else
    echo "DRIFT service unit does not load"
    drift=1
  fi
else
  systemctl --user daemon-reload
  systemctl --user enable --now hermes-sandbox-update.timer
  systemctl --user list-timers hermes-sandbox-update.timer --no-pager
fi

# A user timer only fires while the user manager runs: without lingering it
# stops at logout and 04:40 never happens on a headless box.
current_user=$(id -un)
linger=$(loginctl show-user "$current_user" -p Linger --value 2>/dev/null || echo unknown)
case "$linger" in
  yes) echo "ok    lingering enabled" ;;
  no) echo "WARN lingering is off: run 'loginctl enable-linger $current_user' or the timer stops at logout" ;;
  *) echo "WARN cannot read linger state for $current_user" ;;
esac

[ "$drift" = 0 ]
