#!/usr/bin/env bash
set -euo pipefail

for t in gh ffmpeg pdftotext sqlite3 pandoc shellcheck age zstd cmake adb \
         pytest ruff mypy python3 node jq rg fd tmux rsync sudo; do
  command -v "$t" >/dev/null || { echo "missing: $t"; exit 1; }
done

# adb 34 pairs badly with Android 15+; the image ships the vendored 35 client.
# The version is a label-level proxy: pairing correctness can only be proven
# against a real device, so check the wiring instead: right version, the package
# database agreeing (that is what the SBOM reads), right path, resolvable
# libraries, and a working pair verb. Every device-touching call is bounded.
ver=$(timeout 20 adb version | sed -n 's/^Version //p')
case "$ver" in
  35.*) ;;
  *) echo "adb is not 35.x: $ver"; exit 1 ;;
esac
pkgver=$(dpkg-query -W -f='${Version}' adb35 2>/dev/null || true)
case "$pkgver" in
  35.*) ;;
  *) echo "adb35 package version mismatch: '$pkgver'"; exit 1 ;;
esac
test "$(command -v adb)" = "/usr/local/bin/adb" || { echo "adb resolves to $(command -v adb), not the vendored client"; exit 1; }
lddout=$(ldd /usr/local/bin/adb 2>&1 || true)
case "$lddout" in
  *"not found"*) echo "adb has unresolved shared libraries"; exit 1 ;;
esac
pairout=$(timeout 15 adb pair 2>&1 || true)
case "$pairout" in
  *"usage: adb pair"*) ;;
  *) echo "adb pair unavailable: $pairout"; exit 1 ;;
esac
timeout 15 adb kill-server >/dev/null 2>&1 || true

python3 -c "import fitz, cairosvg"
python3 -c "from PIL import ImageGrab"
cua-driver --version >/dev/null
command -v Xvnc >/dev/null
ls /opt/playwright/chromium-*/chrome-linux*/chrome >/dev/null
id pn >/dev/null
test "$(id -u pn)" = "1000"
echo SANDBOX-SELFCHECK-OK
