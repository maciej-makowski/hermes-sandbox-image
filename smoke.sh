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
  1:35.*) ;;
  *) echo "adb35 package version mismatch: '$pkgver'"; exit 1 ;;
esac
# The dpkg metadata is what CVE tooling and the SBOM read; guard it so a later
# edit cannot silently drop the source name or the library dependencies.
src=$(dpkg-query -W -f='${Source}' adb35 2>/dev/null || true)
case "$src" in
  android-platform-tools*) ;;
  *) echo "adb35 Source field wrong: '$src'"; exit 1 ;;
esac
deps=$(dpkg-query -W -f='${Depends}' adb35 2>/dev/null || true)
for want in android-libbase android-libcutils android-udev-rules; do
  case "$deps" in
    *"$want"*) ;;
    *) echo "adb35 Depends missing $want: '$deps'"; exit 1 ;;
  esac
done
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

python3 -c "import fitz, cairosvg"

# Parquet support. The version floor is a label-level proxy; the round trip
# below is the behaviour that matters: write a zstd-compressed file with
# pyarrow and read it back with duckdb, as a session would.
paver=$(python3 -c 'import pyarrow; print(pyarrow.__version__)')
python3 -c 'import pyarrow, sys; sys.exit(0 if int(pyarrow.__version__.split(".")[0]) >= 27 else 1)' \
  || { echo "pyarrow is below 27.x: $paver"; exit 1; }
duckver=$(python3 -c 'import duckdb; print(duckdb.__version__)')
timeout 60 python3 - <<'PY'
import os, tempfile
import duckdb, pyarrow as pa, pyarrow.parquet as pq

t = pa.table({"a": [1, 2, 3], "s": ["x", "y", "z"]})
d = tempfile.mkdtemp()
p = os.path.join(d, "t.parquet")
pq.write_table(t, p, compression="zstd")
codec = pq.ParquetFile(p).metadata.row_group(0).column(0).compression
assert codec == "ZSTD", f"unexpected codec: {codec}"
assert pq.read_table(p).to_pydict()["a"] == [1, 2, 3]
rows = duckdb.sql(f"select count(*), max(a) from read_parquet('{p}')").fetchall()
assert rows == [(3, 3)], f"duckdb read wrong: {rows}"
print("parquet-zstd ok", pa.__version__, duckdb.__version__)
PY
echo "pyarrow $paver duckdb $duckver"

python3 -c "from PIL import ImageGrab"
cua-driver --version >/dev/null
command -v Xvnc >/dev/null
ls /opt/playwright/chromium-*/chrome-linux*/chrome >/dev/null
id pn >/dev/null
test "$(id -u pn)" = "1000"
echo SANDBOX-SELFCHECK-OK
