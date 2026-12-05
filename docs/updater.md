# The updater on rpi5-0

Contract for `hermes-sandbox-update.sh`, its two user units and the hook harness.
Implements phase 2 of `hermes-designs/ADOPTED/hermes-sandbox-image-pipeline-design-final.md`
(sections 3.7, 3.8, 3.9 and 5).

## Files

| Repo file | Installed to | Mode |
|---|---|---|
| `hermes-sandbox-update.sh` | `~/bin/hermes-sandbox-update.sh` | 0755 |
| `hermes-sandbox-update.service` | `~/.config/systemd/user/` | 0644 |
| `hermes-sandbox-update.timer` | `~/.config/systemd/user/` | 0644 |
| `tests/hooks.sh` | not installed; runs from the checkout | 0755 |

Runtime state, all under `~/.hermes/`:

| Path | Contents |
|---|---|
| `sandbox-image.state` | `{"active","previous","failed","at"}`; full image references, `at` is the write time |
| `sandbox-image.status` | one JSON line per run, `result` plus the fields that apply to it |
| `sandbox-image.lock` | `flock` target; a second run exits 0 without touching anything |
| `logs/sandbox-image-update.log` | append-only, both streams |

## One run

1. Take the lock and redirect output to the log.
2. Read the upstream arm64 digest from Docker Hub.
3. Pull `IMAGE:latest` up to three times, 30 s apart, since the user manager has
   no `network-online.target`.
4. Compare `org.opencontainers.image.base.digest` on the pulled image with the
   upstream digest. On a mismatch, dispatch `build.yml` with
   `SANDBOX_IMAGE_DISPATCH_TOKEN` read from `~/.hermes/.env`, poll the dispatch
   every 30 s for up to 30 minutes, and pull again once the build is green.
5. Compare the pulled image's digest with the digest in the pin. Equal means
   `result: noop`.
6. Skip when the digest is recorded as `failed` in the state file
   (`result: quarantined`) until `latest` points somewhere else.
7. Start the image, run `sandbox-selfcheck` inside it as `pn`. A failure exits
   non-zero with `result: failed` and the pin untouched.
8. Set `terminal.docker_image` to `IMAGE@<digest>`, write the state, restart
   `hermes-gateway`.
9. Poll `systemctl --user is-active`. If the unit is not active within
   `WAIT_SECONDS` (default 120), put the previous pin back, restart again and
   poll once more: `rolled-back` when the second restart comes up, `failed`
   when it does not.
10. Otherwise `result: updated` with `active` and `previous`.

The self-check runs before the config change, so an image that fails it never
reaches the gateway.

## Status values

| `result` | Fields | Meaning |
|---|---|---|
| `noop` | `active` | The pin already is the published image |
| `updated` | `active`, `previous` | Switched and the gateway came back |
| `rolled-back` | `active`, `failed` | Switched, gateway did not come up, previous pin restored |
| `failed` | `active`, `failed`, or just `at` from the ERR trap | No switch, or the rollback also failed |
| `quarantined` | `digest` | This digest failed the gateway check before |
| `self-check-ok` | `digest` | `TEST_REF` hook: the fixture's self-check passed, no config change |

## Test hooks

| Variable | Effect |
|---|---|
| `TEST_REF` | Use this local image instead of pulling; run the self-check and exit before any config change |
| `FORCE_REF` | Use this local image and skip the noop and quarantine gates, so the switch and the rollback can run |
| `GATEWAY_UNIT` | Unit the restart and the poll use; point it at a unit that never activates to exercise the rollback |
| `WAIT_SECONDS` | Length of the two poll loops |

`tests/hooks.sh` builds its fixtures from the locally present image, so it needs
no network and no dispatch token: a tag of the current image as the good
fixture, and a one-line build that removes `/usr/local/bin/sandbox-selfcheck`
as the broken one. It restores the pin and the state file on exit.

`tests/logic.sh` covers the same branches without a container or the box: stub
`hermes`, `podman`, `systemctl` and `curl` on PATH, `HOME` in a temp dir. It runs
in CI (`lint`), which is the only automated check a scripts-only change to this
repo gets.

## Recorded deviations from the design doc

- **Pin basis.** The pin is `IMAGE@<digest>` where the digest is the one podman
  records for the pulled `latest` (the published index digest). The phase-1 pin
  on the box was the arm64 child manifest of an earlier build
  (`sha256:c08aece9…`, child of `date-20261130`), so the first run after install
  sees a different value, switches once and writes the index form. Every run
  after that compares like for like. Pinning the child manifest instead would
  need a registry round trip on every run to derive it.
- **Lock.** Not in the design; a concurrent second run would otherwise race the
  state file and the pin. `flock -n` makes the second run a silent no-op.
- **`hermes` and `podman` on PATH.** The design assumes both; the script says so
  and exits 1 instead of failing inside a pipeline.
- **Dispatch auth.** `curl --oauth2-bearer` instead of an `Authorization`
  header, so no bearer literal appears in the script or its output.
- **Local fixtures have no repo digest**, so `image_digest` falls back to the
  image ID for the hook runs only.

## Limits

The gateway check proves the unit came back, not that a sandbox spawned from the
new image. The sandbox container is created on the first tool call after the
restart, so the first spawn is the last gate, and it is visible to the user. The
self-check is what makes that unlikely.

## Install, verify, roll back

```bash
cd ~/src/hermes-sandbox-image      # anywhere with the checkout
./install.sh                       # writes ~/bin and the units, enables the timer
./install.sh --check               # reports drift, changes nothing
systemctl --user list-timers hermes-sandbox-update.timer --no-pager
systemctl --user start hermes-sandbox-update.service # one attended run
cat ~/.hermes/sandbox-image.status
tests/hooks.sh                     # the three hook checks, restores the pin
```

Manual rollback: read `active` and `previous` from `~/.hermes/sandbox-image.state`
and set `terminal.docker_image` to `previous`, or to `active` when `previous` is
empty, then restart `hermes-gateway`. Clearing the quarantine means deleting
`sandbox-image.state` after noting `active`.
