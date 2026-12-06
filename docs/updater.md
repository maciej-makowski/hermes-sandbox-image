# The updater on rpi5-0

Contract for `hermes-sandbox-update.sh`, its two user units and the hook harness.
Implements phase 2 of
`hermes-designs/ADOPTED/hermes-sandbox-image-pipeline-design-final.md` (sections 3.7,
3.8, 3.9, 5 and the rollout table).

## Files

| Repo file | Installed to | Mode |
|---|---|---|
| `hermes-sandbox-update.sh` | `~/bin/hermes-sandbox-update.sh` | 0755 |
| `hermes-sandbox-update.service` | `~/.config/systemd/user/` | 0644 |
| `hermes-sandbox-update.timer` | `~/.config/systemd/user/` | 0644 |
| `tests/hooks.sh`, `tests/logic.sh` | not installed; run from the checkout | 0755 |

Runtime state, all under `~/.hermes/`:

| Path | Contents |
|---|---|
| `sandbox-image.state` | `{"active","previous","failed","at"}`; full image references, `at` is the write time |
| `sandbox-image.status` | one JSON line per run: `result`, `at`, and the fields that apply |
| `sandbox-image.lock` | `flock` target; a run that cannot take it within 300 s logs `busy` and exits 0 |
| `logs/sandbox-image-update.log` | append-only, both streams, every run |

## One run

1. Take the lock (up to 300 s) and redirect output to the log. The traps are
   installed before this, but nothing writes a status until the lock is held and
   the log is open: a run that dies while queued must not overwrite the last good
   status with `failed`.
2. Locate `hermes` and `podman`; a missing binary is a `failed` status, not a
   silent exit.
3. Preflight: ask GHCR for an anonymous pull token for the image. A 401 means the
   package is missing or private; the run says so and exits instead of retrying
   three pulls a day.
4. Read the upstream arm64 digest from Docker Hub.
5. Pull `IMAGE:latest` with up to three attempts and a 5-minute timeout each.
6. Compare `org.opencontainers.image.base.digest` on the pulled image with the
   upstream digest. On a mismatch, dispatch `build.yml` with the first token
   found in `~/.hermes/.env` — `SANDBOX_IMAGE_DISPATCH_TOKEN` if it exists,
   otherwise `GH_TOKEN`, otherwise `GITHUB_TOKEN` (the log names which one and
   never the value) — poll every 30 s for up to 20 minutes for the **newest**
   dispatched run, then pull again with retries and
   re-read the label. A build that finishes but does not move the label is a
   failure, not a silent no-op.
7. Read the digest podman recorded for `latest`; an empty or malformed digest is a
   hard failure, never a pin ending in `@`.
8. Compare with the pin. Equal means `result: noop`.
9. Skip the switch when the digest is the recorded `failed` one and that record
   is younger than `QUARANTINE_DAYS` (default 7): `result: quarantined`. The pull
   and the dispatch have already run by this point, so a quarantined day costs
   one registry call, not a skipped check. An expired record is retried, and a
   digest that equals the active pin is never quarantined.
10. Start the image, run `sandbox-selfcheck` inside it as `pn`. A failure exits
    non-zero with `result: failed` and the pin untouched.
11. Set `terminal.docker_image` to `IMAGE@<digest>`, write the state, restart
    `hermes-gateway`.
12. Poll `systemctl --user is-active`. Not active within `WAIT_SECONDS` (default
    120) puts the previous pin back, restarts again and polls once more:
    `rolled-back` if the second restart comes up, `failed` if it does not.
13. Otherwise `result: updated` with `active` and `previous`.

The self-check runs before the config change, so an image that fails it never
reaches the gateway.

### Interruptions and errors

- `SIGTERM`/`SIGINT` (a `systemctl stop`, a shutdown mid-run) revert to the
  previous pin, restart the gateway, remove the self-check container and write
  `result: failed` with `reason: interrupted`.
- Any error after the switch (an ERR-trap case) reverts the same way and writes
  `result: failed` with the `active` image named.
- The EXIT path removes the self-check container and, if a switch is still
  outstanding, reverts it.

## Status values

| `result` | Fields | Meaning |
|---|---|---|
| `noop` | `active` | The pin already is the published image |
| `updated` | `active`, `previous` | Switched and the gateway came back |
| `rolled-back` | `active`, `failed` | Switched, gateway did not come up, previous pin restored and running |
| `failed` | `active`, plus `failed` when a switch was reverted, `reason` when interrupted | No switch, or a post-switch failure that was reverted |
| `quarantined` | `digest` | This digest failed the gateway check within `QUARANTINE_DAYS` |
| `self-check-ok` | `digest` | `TEST_REF` hook: the fixture's self-check passed, no config change |

A digest is only recorded as failed when the pin actually moved to it and the
revert landed. A config set that never applied, or a revert that was refused,
leaves no failed record: there is nothing to quarantine.

## Test hooks

| Variable | Effect |
|---|---|
| `TEST_REF` | Use this local image instead of pulling; run the self-check and exit before any config change |
| `FORCE_REF` | Use this local image and skip the noop and quarantine gates, so the switch and the rollback can run |
| `GATEWAY_UNIT` | Unit the restart and the poll use; point it at a unit that never activates to exercise the rollback |
| `WAIT_SECONDS` | Length of the two poll loops |
| `PULL_BACKOFF` | Seconds between pull retries (0 in tests) |
| `PULL_TIMEOUT`, `HTTP_TIMEOUT`, `SYSTEMCTL_TIMEOUT`, `HERMES_TIMEOUT` | Per-call limits; every podman, curl, systemctl and hermes call is bounded, so no call can hold the lock |
| `DISPATCH_TRIES`, `DISPATCH_POLL` | Dispatch polling: 40 tries 30 s apart (20 minutes) by default |
| `QUARANTINE_DAYS` | How long a failed digest is skipped |
| `SANDBOX_IMAGE_REF`, `SANDBOX_IMAGE_REPO` | Override the image and the repo |

`tests/logic.sh` drives every result with stub `hermes`, `podman`, `systemctl` and
`curl` on PATH and `HOME` in a temp dir, 103 assertions: noop, updated,
self-check failure, rolled-back, failed, quarantine and its expiry, `TEST_REF`,
`FORCE_REF`, a failing and an empty digest, a digest that is not sha256, the GHCR
preflight (private package, unreachable registry), an empty pin, a config set
that fails at the switch, a failing pull, the dispatch path (success, failed
build, build still running, build that did not move the label, two runs where the
newer success must win), the token precedence and its blank-value fall-through, a
token that never appears in the log or the status file, the 0600 warning and its
absence, a missing token, `SIGTERM` mid-poll, `SIGTERM` inside
the switch's config set, `SIGTERM` inside the rollback's config set, and a
`SIGTERM` while queued on the lock, `SIGTERM` with a pin that stops being
readable, a config set that never lands (which must stop short of quarantining a
digest that never went live) and a revert that fails, with the state and the
status asserted in each. It runs in CI.

`tests/hooks.sh` runs on the box. It builds its fixtures from the locally present
image (a tag of it, and a one-line build that removes
`/usr/local/bin/sandbox-selfcheck`), restores the pin and the state file on exit,
and restarts the gateway after any restore. Its live case (pull, possible
dispatch, possible gateway restart) is skipped unless `RUN_LIVE=1`.

## Deployment notes

- The timer is a **user** unit. It only fires while the user manager runs, so
  `loginctl enable-linger hermes` is required on a headless box; `install.sh`
  reports the current linger state and prints the command when it is off.
- The service sets `Environment=PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin`
  because the user manager's default path can miss a pipx or user install.
- `install.sh --check` compares content **and** mode, checks the timer is
  enabled and the unit loads, and exits non-zero on drift.

## Recorded deviations from the design doc

1. **Pin basis.** The pin is `IMAGE@<digest>` where the digest is the one podman
   records for the pulled `latest`. Settled on the box 2026-12-05: `podman image
   inspect --format '{{.Digest}}'` returns the **arm64 child manifest** digest,
   while `podman images --digests` prints the index digest, so the pin is
   platform-precise and every run compares like for like. The first run moved the
   pin from the old child (`sha256:c08aece9…`, `date-20261130`, slopervisor) to
   the new child (`sha256:ff6ed8ad…`, `date-20261205`), logging `current=…` and
   `new=…`. Both sides of the comparison come from `.Digest`, so while `latest`
   still points at that image the next run sees equal values and reports `noop`
   rather than switching again; a moved `latest` is the normal `updated` path.
   `hermes config get`/`set` accept the digest ref unchanged (design §8 item 2
   answered yes).
2. **Lock.** Not in the design. Without it two runs race the state file and the
   pin. The wait is bounded and contention is logged.
3. **`hermes` and `podman` on PATH.** The design assumes both; the script checks
   both and reports which is missing.
4. **Dispatch auth.** The bearer travels to curl as a config on stdin, so it is
   not in `argv`. The token is the first of `SANDBOX_IMAGE_DISPATCH_TOKEN`,
   `GH_TOKEN`, `GITHUB_TOKEN` that holds a non-blank value after trimming, and
   the log names which one was used. The `.env` parser accepts `export NAME=`,
   quotes and CRLF.
   The fallback exists because the box already carries the agent's GitHub token:
   on 2026-12-05 that credential is account-wide (`repo`, `workflow`, `gist`,
   `write:packages`), with push on every repository the agent can reach and
   `push` on this one. Reusing it therefore widens what a dispatch can touch
   compared with the design's fine-grained PAT scoped to one repository; the
   narrow credential is the first choice when it exists, and setting it removes
   the fallback path. A warning is logged when `~/.hermes/.env` is not mode
   0600, since the file now matters more than it did.
5. **Image-ID fallback** is allowed only for the hook runs. On the production
   path an empty repo digest is a failure, because a config ID is not pullable.
6. **Quarantine expiry.** The design quarantines a failed digest until `latest`
   moves, which parks updates for as long as the upstream is quiet. The record
   expires after `QUARANTINE_DAYS` so a transient gateway failure cannot wedge
   the box for weeks. The state file keeps `active`/`previous` throughout.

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
tests/hooks.sh                     # the hook checks, pin restored on exit
RUN_LIVE=1 tests/hooks.sh          # adds the live case: pull, dispatch, restart
```

Manual rollback: read `active` and `previous` from `~/.hermes/sandbox-image.state`
and set `terminal.docker_image` to `previous`, or to `active` when `previous` is
empty, then restart `hermes-gateway`. When a revert was refused, `active` is the
image the gateway boots with and `previous` is the good one, so `previous` is the
target. Clearing the quarantine means deleting
`sandbox-image.state`, which also drops the rollback record: note `active` first.
