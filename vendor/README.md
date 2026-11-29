# vendor/

Third-party artifacts the image needs but cannot fetch reliably at build time.

## adb_35.0.2-1~exp7_arm64.deb

- What: the Android Debug Bridge client from Debian's experimental suite.
- Why: Debian 13 (trixie) ships adb 34, whose wireless-debugging pairing handshake
  faults against Android 15 and newer with
  `protocol fault (couldn't read status message)`. Pairing an Android 17 device
  fails on 34 and succeeds on 35.
- Source: `https://deb.debian.org/debian/pool/main/a/android-platform-tools/adb_35.0.2-1~exp7_arm64.deb`
- Retrieved: 2026-11-29
- sha256: `676d5943a0d962e3111dc175c589706fb33c3a28f98f30a3e7ce54894dc7bac3`
- Vendored rather than fetched: Debian's pool garbage-collects superseded
  experimental builds, which would break the build at a random future date. The
  Containerfile verifies this exact digest, so a swapped file fails the build.
- Licence: Apache-2.0. The Debian packaging copyright is in `adb.copyright`.
- CVE coverage, precisely: the package records
  `Source: android-platform-tools (35.0.2-1~exp7)` and `Provides: adb,
  android-tools-adb`, and its `Depends` are generated at build time from the
  packaged `adb`, so the library names track the suite instead of being frozen
  here. Two limits remain. The SBOM component the scanner emits is keyed on
  `adb35`, a name that appears in no Debian advisory, so only Source-aware
  tooling matches it. And the packaged `adb 1:34.0.5-12` is still installed for
  its libraries and will be reported by any scanner, correctly.
- The 35 client links against trixie's 34-era android libraries. Startup, version,
  library resolution and the `pair` CLI surface are verified in CI; anything past
  that (file sync, auth) is unverified here because it needs a real device.

## What the Containerfile does with it

Extracts `usr/lib/android-sdk/platform-tools/adb`, repackages it as `adb35`
installing `/usr/local/bin/adb`, and diverts the packaged `/usr/bin/adb` to
`/usr/bin/adb.distrib` so the vendored client is the one that resolves.

This is an arm64-only build input: the base image and CI target are arm64, and the
Containerfile fails the build on any other architecture before doing work. The
`.deb` is kept in plain git rather than Git LFS because it is a single 346 KB file
and the build must be self-contained; substitution is prevented by the sha256
assert in the Containerfile, not by the transport.
