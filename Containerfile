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
# packages adb 34, whose pairing handshake faults against Android 15+ with
# "protocol fault (couldn't read status message)". Take the runtime libraries
# from the packaged build and put the 35 client on top; the .deb is pinned by
# sha256 and the architecture must be one with a pinned digest.
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    apt-get update; \
    apt-get install -y --no-install-recommends android-tools-adb curl ca-certificates; \
    curl -fsSL -o /tmp/adb35.deb \
      "https://deb.debian.org/debian/pool/main/a/android-platform-tools/adb_35.0.2-1~exp7_${arch}.deb"; \
    case "$arch" in \
      arm64) sum=676d5943a0d962e3111dc175c589706fb33c3a28f98f30a3e7ce54894dc7bac3 ;; \
      *) echo "no pinned adb checksum for $arch" >&2; exit 1 ;; \
    esac; \
    echo "$sum  /tmp/adb35.deb" | sha256sum -c -; \
    dpkg -x /tmp/adb35.deb /tmp/adb35; \
    install -m 0755 /tmp/adb35/usr/lib/android-sdk/platform-tools/adb /usr/local/bin/adb; \
    rm -rf /tmp/adb35 /tmp/adb35.deb /var/lib/apt/lists/*; \
    adb version

COPY smoke.sh /usr/local/bin/sandbox-selfcheck
RUN chmod 0755 /usr/local/bin/sandbox-selfcheck

# No USER or ENTRYPOINT change: the upstream entrypoint and the pn user (uid 1000)
# stay exactly as the base built them.
