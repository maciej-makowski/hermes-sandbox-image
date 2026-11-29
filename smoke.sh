#!/usr/bin/env bash
set -euo pipefail

for t in gh ffmpeg pdftotext sqlite3 pandoc shellcheck age zstd cmake adb \
         pytest ruff mypy python3 node jq rg fd tmux rsync sudo; do
  command -v "$t" >/dev/null || { echo "missing: $t"; exit 1; }
done

# adb 34 pairs badly with Android 15+; the image ships 35. The version is a
# label-level proxy: the pairing fix can only be proven against a real device.
# Check the vendored client is the one on PATH, that it resolves its libraries,
# and that the pair verb exists.
ver=$(adb version | sed -n 's/^Version //p')
case "$ver" in
  35.*) ;;
  *) echo "adb is not 35.x: $ver"; exit 1 ;;
esac
test "$(command -v adb)" = "/usr/local/bin/adb" || { echo "adb resolves to $(command -v adb), not the vendored 35 build"; exit 1; }
if ldd /usr/local/bin/adb | grep -q "not found"; then echo "adb has unresolved shared libraries"; exit 1; fi
pairout=$(adb pair 2>&1 || true)
case "$pairout" in
  *"usage: adb pair"*) ;;
  *) echo "adb pair unavailable: $pairout"; exit 1 ;;
esac

python3 -c "import fitz, cairosvg"
python3 -c "from PIL import ImageGrab"
cua-driver --version >/dev/null
command -v Xvnc >/dev/null
ls /opt/playwright/chromium-*/chrome-linux*/chrome >/dev/null
id pn >/dev/null
test "$(id -u pn)" = "1000"
echo SANDBOX-SELFCHECK-OK
