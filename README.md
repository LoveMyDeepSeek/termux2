# Termux2 — a second, independent Termux instance

Termux2 is a rebuilt variant of [Termux](https://github.com/termux/termux-app) that installs
**side by side** with the original app. The package id is `org.termux` instead of
`com.termux`, so both can be installed at the same time, each with its own private rootfs,
its own package database, and its own UID.

This is a **derivative work of Termux** and is distributed under the same licence, GPLv3.
See [Licence and attribution](#licence-and-attribution).

---

## Why this exists

Termux hard-codes its prefix to `/data/data/com.termux/files` in thousands of places: the dex
code, the ELF `DT_RUNPATH` of every shipped binary, script shebangs, absolute symlinks, and
the 29 MB bootstrap archive embedded in `libtermux-bootstrap.so`. Simply renaming the package
does not produce a working install; this project does the rewrite systematically.

## How it works

Four things have to be rewritten, and two of them are not obvious:

| Layer | Problem | Fix |
| --- | --- | --- |
| dex | 333 classes reference `com/termux`, but `libtermux.so` exports `Java_com_termux_terminal_JNI_*` and `libtermux-bootstrap.so` exports `Java_com_termux_app_TermuxInstaller_getZip` | rewrite via `dexlib2`; the two JNI-bound classes keep their names and are widened to `public` so cross-package calls still resolve |
| manifest / resources | package id, `sharedUserId`, authorities, permissions | equal-length byte replacement (`com.termux` → `org.termux`, both 11 chars) so no offsets move |
| bootstrap archive | 3490 entries with `/data/data/com.termux` baked in, inside an ELF whose `blob_size` records the archive length | rewrite entries, then pad the rebuilt zip back to the **exact original size** with zip extra fields + comment, so the host ELF needs no relocation |
| installed packages | official Termux `.deb` files carry the old prefix inside `data.tar`, and binaries carry it in `DT_RUNPATH` | a `dpkg` wrapper rebuilds each archive in flight — see below |

### The dpkg wrapper

Renaming the app means every package from the official repository is built for the wrong
prefix. `org.termux` cannot unpack them; dpkg fails with

```
dpkg: unable to stat './data/data/com.termux/files': Permission denied
```

`dpkg-wrapper.sh` is installed as `$PREFIX/bin/dpkg`, with the real binary moved to
`dpkg.real`. For every `.deb` it rewrites the payload to the new prefix before handing it to
dpkg. It handles the cases that actually occur in practice:

* `dpkg -i a.deb b.deb` — filenames
* `dpkg --unpack --recursive DIR` — **how apt installs a batch**; no `.deb` argument appears,
  so filename matching alone silently does nothing
* `conffiles` listing absolute paths that must match the rebuilt package, or
  `dpkg-deb -b` aborts with *conffile ... does not appear in package*
* maintainer scripts shipped with mode 644, which `dpkg-deb -b` rejects
* `DT_RUNPATH` inside every ELF, rewritten in place (equal length, no offset shift) — without
  this, `jq` dies with `CANNOT LINK EXECUTABLE "jq": library "libjq.so" not found`
* shebangs, `pkgconfig/*.pc`, cmake target files
* absolute symlinks pointing at the old prefix
* SELinux `app_data_file` categories on the files it writes, which the loader otherwise
  reports as a missing library
* **dpkg upgrading itself** — installing the dpkg package overwrites `bin/dpkg` and destroys
  the wrapper. The script embeds a base64 copy of itself and reinstalls it after every run, so
  the rewrite layer survives.

## Requirements

* Original Termux APK to derive from (`base.apk`, version 0.118.3 used here)
* JDK 11+ (`java`, `javac`)
* Android SDK build-tools (`aapt`, zipalign, apksigner) and a d8 jar
* `smali-dexlib2`, `smali-util`, `guava`, `jsr305`, `annotations` jars
* Python 3.9+

The source APK and target ABI are selected with `T2_SRC` and `T2_ABI`, so one checkout builds
any variant:

```bash
T2_SRC=out/base-armeabi-v7a.apk T2_ABI=armeabi-v7a python3 scripts/make.py
```

The archive offsets inside `libtermux-bootstrap.so` are **not** hard-coded: they are read from
the ELF symbol table (`bootstrap_layout.py`), because `blob` and `blob_size` land at different
places in each ABI (1328/996/1004/1384 for the four variants above).

Every path can be overridden by environment variable:

```
T2_ROOT         repo root (default: directory of the script)
T2_JAVA         java executable
T2_D8_JAR       d8 jar
T2_SMALI_LIBS   directory with the dexlib2 jars
T2_BUILD_TOOLS  build-tools directory (aapt / zipalign / apksigner)
```

## Building

```bash
# 1. compile the dex rewriters
javac -cp "$T2_SMALI_LIBS/*" -d tool/out tool/PatchDex.java tool/PatchAm.java

# 2. full pipeline: patch dex -> merge with d8 -> assemble -> rename label -> align -> sign
python3 scripts/make.py --skip-dex    # if dex/ and merged/ are already present
python3 scripts/make.py               # otherwise, from scratch

# signing is opt-in and reads credentials from the environment only:
export T2_KEYSTORE=/path/to/your.p12
export T2_KEY_ALIAS=your_alias
export T2_KEY_PASS='file:/path/to/pass.txt'
```

Without `T2_KEYSTORE` the pipeline stops after an unsigned, aligned APK. **This repository
contains no signing key, no keystore, and no password** — see
[Licence and attribution](#licence-and-attribution) for what the published APK *does* contain.

## Prebuilt APKs

All four ABIs are built by CI from the matching upstream Termux APK and attached to the
release. Names follow `termux2-signed-<abi>.apk`.

| ABI | ABI meaning | upstream asset |
| --- | --- | --- |
| `arm64-v8a` | modern 64-bit ARM phones | `..._github-debug_arm64-v8a.apk` |
| `armeabi-v7a` | 32-bit ARM phones | `..._github-debug_armeabi-v7a.apk` |
| `x86` | 32-bit emulators | `..._github-debug_x86.apk` |
| `x86_64` | 64-bit emulators | `..._github-debug_x86_64.apk` |

Common metadata for every variant:

| | |
| --- | --- |
| package | `org.termux` |
| label | Termux2 |
| versionName | 0.118.3 (versionCode 1002) |
| minSdk / targetSdk | 24 / 28 |
| signing scheme | v2 + v3 (v1/JAR disabled; minSdk is 24, so v2 already covers every supported device) |
| signing cert SHA-256 | `8be5be462a753e2fbfec49f994a16164542cb43df4a71688787ca0b3f0c1df4b` |

Each release carries `SHA256SUMS`; verify a download with
`sha256sum -c SHA256SUMS --ignore-missing`.

The APKs are signed with the maintainer's own key. **Only the public certificate is inside an
APK; the private key is not published and is not in this repository.** Because this signature
differs from the official Termux signature, the two apps cannot share data -- which is exactly
what makes them independent.

> **Upgrading from an older Termux2 build.** Earlier builds were signed with a different
> certificate. Android refuses to update an installed app whose signing certificate changed, so
> uninstall the old Termux2 first (`adb uninstall org.termux`) and then install the new one.
> Uninstalling wipes `$PREFIX`; back up `$HOME` and `$PREFIX` beforehand if you need the data.
> Builds from this release onwards all share the certificate above, so future updates install
> over the top normally.

`debuggable=true` is intentional and comes from the upstream Termux APK; it lets you
`adb run-as org.termux` into the app's private directory.

### How signing works in CI

The key is a repository secret, never a file in the tree:

| secret | content |
| --- | --- |
| `T2_KEYSTORE_B64` | base64 of the PKCS#12 keystore |
| `T2_KEY_ALIAS` | key alias inside it |
| `T2_KEY_PASS` | keystore password |

The workflow decodes the keystore into `$RUNNER_TEMP` right before the build, and an
`if: always()` step removes it afterwards. Without those secrets the build still runs and
produces an unsigned APK, so forks and pull requests work.

## Building with GitHub Actions

`.github/workflows/build.yml` builds all four ABIs in parallel on `ubuntu-22.04`:

1. download the upstream Termux APK for that ABI
2. fetch `smali-dexlib2` / `guava` from Maven Central, compile `PatchDex` / `PatchAm`
3. run `scripts/make.py`: rewrite dex, merge with `d8`, rebuild the bootstrap archive, patch
   manifest and resources, rename the label, align, sign
4. verify with `zipalign -c`, `aapt dump badging`, a re-inspection of the embedded archive
   layout, and `apksigner verify`
5. upload per-ABI artifacts; the `release` job attaches them plus `SHA256SUMS`

Trigger it from the Actions tab (`workflow_dispatch`, with an optional upstream tag) or on any
push to `main` that touches the scripts.

## Installing

```bash
# pick the APK matching the device abi
adb install -r termux2-signed-arm64-v8a.apk
```

Installing over an older Termux2 build with a different signature requires an uninstall
first. Data is not migrated automatically — back up `$PREFIX` before switching.

## Known limitations

* **No `/tmp`.** Android's root filesystem is mounted read-only and `/tmp` does not exist at
  all; this is not specific to Termux2. Use `$PREFIX/tmp` (`TMPDIR`) instead. Note that Termux
  defaults `TMPDIR` to `/data/local/tmp`, which the app's own uid **cannot** write to under
  `run-as`; set `TMPDIR=$PREFIX/tmp` in such contexts.
* **Network operations need a different identity.** Under `adb run-as org.termux` the process
  runs in the `runas_app` SELinux domain, which cannot resolve DNS. Package installs therefore
  need the app uid with groups:
  `su -g 10262 -G 3003 -G 1007 -G 3006 10262 -c '<cmd>'` (adjust the uid).
* Add-on apps (Termux:API, :Widget, :Boot, :Float, :Tasker, :Styling) are **not** rebuilt;
  they still target `com.termux` and will talk to the original app.
* Only the `arm64-v8a` variant is produced here.

## Licence and attribution

This project is a **modified version of Termux**.

* Upstream: <https://github.com/termux/termux-app>, licensed under **GPLv3**.
  A copy of the licence is in [`LICENSE`](LICENSE).
* Modifications in this repository: package id `com.termux` → `org.termux`; the dex, resource,
  bootstrap-archive and dpkg rewrite machinery described above; app label "Termux2".
* This project is distributed under **GPLv3** as required by the upstream licence. The full
  corresponding source of the modifications is this repository. The upstream sources for
  version 0.118.3 are available from the upstream project.
* Original copyright remains with the Termux authors and contributors.

`Termux` is the name of the upstream project; this is an unofficial derivative and is not
endorsed by or affiliated with the Termux maintainers.

## Repository layout

```
scripts/
  make.py            pipeline driver: patch dex -> merge -> assemble -> label -> align -> sign
  build.py           assembles the APK: manifest, resources, bootstrap archive, dpkg wrapper
  patchkit.py        shared byte-level rewrite helpers
  arsc_label.py      rename one string in resources.arsc (rebuilds the string pool)
  embed_payload.py   embeds the wrapper's own source into itself for self-restore
  dpkg-wrapper.sh    the dpkg rewrite layer installed into $PREFIX/bin/dpkg
tool/
  PatchDex.java      com.termux -> org.termux for the app dex (dexlib2)
  PatchAm.java       same, for the bundled am.apk
apk/
  termux2-signed.apk the built artifact
```
