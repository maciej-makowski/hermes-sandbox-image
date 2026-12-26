# Customised Hermes sandbox: the upstream desktop image plus the tools the
# sessions actually needed. No Hermes code, no credentials.
ARG UPSTREAM_REF=docker.io/nousresearch/hermes-sandbox:desktop
FROM ${UPSTREAM_REF}

ARG UPSTREAM_DIGEST=unknown

LABEL org.opencontainers.image.title="hermes-sandbox-image"
LABEL org.opencontainers.image.source="https://github.com/maciej-makowski/hermes-sandbox-image"
LABEL org.opencontainers.image.base.name="docker.io/nousresearch/hermes-sandbox:desktop"
LABEL org.opencontainers.image.base.digest="${UPSTREAM_DIGEST}"

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      gh ffmpeg poppler-utils sqlite3 shellcheck age zstd cmake pandoc \
 && rm -rf /var/lib/apt/lists/*

# pyarrow and duckdb read Parquet (zstd-compressed included) straight from a
# shell session. Without them every session that touches a .parquet file has to
# pip install from inside the container, and those installs die at the next
# recreate. pyarrow >= 27 is the floor the host's writers use; duckdb is the SQL
# reader. The self-check exercises the round trip, not only the version string.
RUN python3 -m pip install --no-cache-dir \
      pytest ruff mypy pymupdf cairosvg "pyarrow>=27" duckdb

# adb (Android Debug Bridge) for phones and TVs over wireless ADB. Debian 13
# ships adb 34, whose pairing handshake faults against Android 15+ with
# "protocol fault (couldn't read status message)"; 35 pairs cleanly. The 35
# client is vendored under vendor/ (Debian can drop the ~exp file at any point)
# and checked against a pinned sha256.
#
# The packaged 34 is installed only for its runtime libraries and udev rules; its
# /usr/bin/adb is diverted so the vendored client is the only reachable one. The
# 34 package is deliberately NOT version-pinned: Debian stable updates replace the
# exact version, which would break the unattended build. Drift is caught
# functionally instead, by the ldd check below and by the self-check.
#
# The vendored client is repackaged as `adb35` so the dpkg database, and the SBOM
# the workflow generates from it, report 35.0.2 rather than the 34 build whose
# libraries it links against.
RUN --mount=type=bind,source=vendor,target=/tmp/vendor \
    set -eux; set -o pipefail; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      arm64) sum=676d5943a0d962e3111dc175c589706fb33c3a28f98f30a3e7ce54894dc7bac3 ;; \
      *) echo "no vendored adb client for $arch" >&2; exit 1 ;; \
    esac; \
    deb="/tmp/vendor/adb_35.0.2-1~exp7_${arch}.deb"; \
    echo "$sum  $deb" | sha256sum -c -; \
    apt-get update; \
    apt-get install -y --no-install-recommends adb; \
    deps="$(dpkg -s adb | sed -n 's/^Depends: //p' | sed -E 's/ *\([^)]*\)//g')"; \
    test -n "$deps"; \
    dpkg -x "$deb" /tmp/adb35; \
    dpkg-divert --local --rename --divert /usr/bin/adb.distrib --add /usr/bin/adb; \
    mkdir -p /tmp/pkg/DEBIAN /tmp/pkg/usr/local/bin; \
    printf '%s\n' \
      "Package: adb35" \
      "Source: android-platform-tools (35.0.2-1~exp7)" \
      "Version: 1:35.0.2-1~exp7" \
      "Architecture: $arch" \
      "Maintainer: hermes-sandbox-image <root@localhost>" \
      "Section: devel" \
      "Priority: optional" \
      "Provides: adb, android-tools-adb" \
      "Depends: $deps" \
      "Description: Android Debug Bridge client 35" \
      " Vendored from the Debian experimental build and repackaged so the" \
      " package database and the generated SBOM report the client that runs." \
      > /tmp/pkg/DEBIAN/control; \
    install -m 0755 /tmp/adb35/usr/lib/android-sdk/platform-tools/adb /tmp/pkg/usr/local/bin/adb; \
    dpkg-deb --build /tmp/pkg /tmp/adb35.deb; \
    dpkg -i /tmp/adb35.deb; \
    ldd /usr/local/bin/adb > /tmp/ldd.txt 2>&1 || { cat /tmp/ldd.txt; exit 1; }; \
    ! grep -q "not found" /tmp/ldd.txt; \
    rm -rf /tmp/pkg /tmp/adb35 /tmp/adb35.deb /tmp/ldd.txt /var/lib/apt/lists/*; \
    adb version

COPY smoke.sh /usr/local/bin/sandbox-selfcheck
RUN chmod 0755 /usr/local/bin/sandbox-selfcheck

# No USER or ENTRYPOINT change: the upstream entrypoint and the pn user (uid 1000)
# stay exactly as the base built them.
