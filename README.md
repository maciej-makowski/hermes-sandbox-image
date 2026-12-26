# hermes-sandbox-image

Customised sandbox image for the Hermes agent on rpi5-0.

The image adds the tools the agent reaches for from a shell to the upstream
`nousresearch/hermes-sandbox:desktop` image, pinned by its arm64 digest.

The repo and package live under `maciej-makowski`. The package is created by the
first workflow run after the transfer; until it exists and is public the Pi
cannot pull it, and the updater says so and exits.

## What it adds

- Debian packages: gh, ffmpeg, poppler-utils, sqlite3, shellcheck, age, zstd, cmake, pandoc.
- adb 35 client vendored in `vendor/` and checked against a pinned sha256, repackaged
  as the dpkg package `adb35` and installed at `/usr/local/bin/adb`. The packaged
  adb 34 is installed only for its runtime libraries and udev rules; its
  `/usr/bin/adb` is diverted to `/usr/bin/adb.distrib`. See `vendor/README.md`.
- Python packages: pytest, ruff, mypy, pymupdf, cairosvg, pyarrow (>= 27), duckdb.
  pyarrow and duckdb are the Parquet path: a session reads zstd-compressed `.parquet`
  files directly instead of pip-installing them into a container that is thrown away
  at the next recreate. The self-check writes a zstd file and reads it back through both.
- A self-check at `/usr/local/bin/sandbox-selfcheck`.

The upstream entrypoint, the `pn` user (uid 1000), and the display stack are unchanged.
No credentials live in the image. `gh` reads its auth from `~/.config/gh` on the mounted home.

## Build locally

```bash
podman build --platform linux/arm64 \
  --build-arg UPSTREAM_REF=docker.io/nousresearch/hermes-sandbox@<arm64 digest> \
  --build-arg UPSTREAM_DIGEST=<arm64 digest> \
  -t localhost/hermes-sandbox:test .
podman run -d --name sbx localhost/hermes-sandbox:test
podman exec -u pn sbx sandbox-selfcheck
podman rm -f sbx
```

The digest is the arm64 child of the Docker Hub `desktop` tag, not the manifest-list digest.

## Publish

The workflow builds on `ubuntu-24.04-arm`, reads the Docker Hub arm64 digest, builds only
when it moves, runs the self-check, and moves `latest` only after the check passes.
Tags: `latest`, `sha-<12>`, `date-YYYYMMDD`, `upstream-<digest12>`.

The GHCR package must be public once, or the Pi cannot pull it anonymously.

## Use on rpi5-0

Install the updater once, as the `hermes` user, from a checkout:

```bash
./install.sh
systemctl --user start hermes-sandbox-update.service   # one attended run
cat ~/.hermes/sandbox-image.status
tests/hooks.sh                                         # phase-2 gate checks
```

`hermes-sandbox-update.timer` then runs at 04:40 UTC: it pulls `latest`, runs the
self-check, pins the digest in `terminal.docker_image`, restarts the gateway, and
rolls back if the gateway does not come up. It dispatches `build.yml` itself when
the published image is behind the upstream digest.

Full contract, status values, hooks and the recorded deviations from the design
doc: `docs/updater.md`.

The updater and the workflow both name `ghcr.io/maciej-makowski/hermes-sandbox` and
`maciej-makowski/hermes-sandbox-image`. `SANDBOX_IMAGE_REF` and
`SANDBOX_IMAGE_REPO` override the image and the repo for a trial run; the hooks
read the image name off the current pin, so they follow whatever the pin uses.

## Roll back

Read `~/.hermes/sandbox-image.state`. Set `terminal.docker_image` to `previous`, or to
`active` when `previous` is empty, then restart the gateway.

## Licence

MIT. See `LICENSE`.
