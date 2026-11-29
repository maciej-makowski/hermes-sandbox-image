# Customised Hermes sandbox: the upstream desktop image plus the tools the
# sessions actually needed. No Hermes code, no credentials.
ARG UPSTREAM_REF=docker.io/nousresearch/hermes-sandbox:desktop
FROM ${UPSTREAM_REF}

ARG UPSTREAM_DIGEST=unknown

LABEL org.opencontainers.image.title="hermes-sandbox-image"
LABEL org.opencontainers.image.source="https://github.com/slopervisor/hermes-sandbox-image"
LABEL org.opencontainers.image.base.name="docker.io/nousresearch/hermes-sandbox:desktop"
LABEL org.opencontainers.image.base.digest="${UPSTREAM_DIGEST}"

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      gh ffmpeg poppler-utils sqlite3 shellcheck age zstd cmake pandoc \
 && rm -rf /var/lib/apt/lists/*

RUN python3 -m pip install --no-cache-dir \
      pytest ruff mypy pymupdf cairosvg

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
RUN --mount=type=bind,source=vendor,target=/tmp/vendor \
    set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      arm64) sum=676d5943a0d962e3111dc175c589706fb33c3a28f98f30a3e7ce54894dc7bac3 ;; \
      *) echo "no vendored adb client for $arch" >&2; exit 1 ;; \
    esac; \
    deb="/tmp/vendor/adb_35.0.2-1~exp7_${arch}.deb"; \
    echo "$sum  $deb" | sha256sum -c -; \
    apt-get update; \
    apt-get install -y --no-install-recommends adb; \
    dpkg -x "$deb" /tmp/adb35; \
    install -m 0755 /tmp/adb35/usr/lib/android-sdk/platform-tools/adb /usr/local/bin/adb; \
    dpkg-divert --local --rename --divert /usr/bin/adb.distrib --add /usr/bin/adb; \
    ! ldd /usr/local/bin/adb | grep -q "not found"; \
    rm -rf /tmp/adb35 /var/lib/apt/lists/*; \
    adb version

COPY smoke.sh /usr/local/bin/sandbox-selfcheck
RUN chmod 0755 /usr/local/bin/sandbox-selfcheck

# No USER or ENTRYPOINT change: the upstream entrypoint and the pn user (uid 1000)
# stay exactly as the base built them.
