# Spec: Tesseract for Windows x64 — build scripts, releases, developer installer

Status: approved (2026-12-04). This file is the spec for whoever (person or coding agent)
builds this repo out; the implementation follows it. Read it fully before changing
anything. Section 3 records decisions the owner has made; section 12 lists what is still
open — ask, don't pick. If the implementation needs to depart from this spec, stop and ask
the owner, then update this file in the same change.

## 1. What this repo is

In plain terms: **scripts that turn any Tesseract release into one small, self-contained
`tesseract.exe` for Windows, plus an installer that puts it on a developer's laptop.**
Each GitHub Release carries one zip that serves two consumers:

1. **Developer laptops** — the zip includes an installer that removes any older Tesseract
   and installs this one at `C:\Program Files\Tesseract-OCR`.
2. **The downstream application's build** — it bundles `tesseract.exe` and the language
   data from that same install (or zip) into its own Windows installer.

First release: Tesseract **5.5.5** with Leptonica **1.87.0**. The scripts must build later
Tesseract versions by adding one pin file (section 5).

The repo is public. Its README and scripts describe the downstream only as "the downstream
application"; they don't name it.

## 2. Why

The downstream currently uses the third-party UB Mannheim Windows installer
(`winget install tesseract-ocr.tesseract`). That build:

- is 5.5.3; 5.5.5 (released 2026-11-26) fixes crash/hang advisories for crafted images and
  model files, and the downstream can't move until a 5.5.5 Windows build exists;
- ships ~34 DLLs (≈46 MB, ≈17 MB zipped), including libcurl, libssh2 and libarchive, which
  the application never uses but must still audit and patch;
- carries an expired Authenticode signature on `tesseract.exe` and `libtesseract-5.dll`.

## 3. Decisions made by the owner

| # | Decision |
|---|---|
| D1 | Repo: the pre-created **public, empty** GitHub repo `tesseract-windows-build`. Commits go **straight to `main`** (no PRs). |
| D2 | Script licence: **Apache-2.0** (matches Tesseract). Binaries keep their upstream licences. |
| D3 | **One pin file per Tesseract version** (`versions/<version>.json`); `build.ps1 -Version <v>` builds from it. |
| D4 | **Releases are built on the owner's Windows laptop**, not in CI. No CI attestation; trust rests on the SHA-256 pin, reproducible builds (D5) and GitHub's release attestation (immutable releases). |
| D5 | **Reproducible builds**: the same pin file, built with the **same MSVC toolset and Windows SDK** (both recorded in `BUILDINFO.txt`), gives a bit-identical `tesseract.exe` regardless of the folder it was built in. |
| D6 | **The release exe is unsigned.** The downstream code-signs it when building its own installer. |
| D7 | **Developer install = zip + install script**, into **`C:\Program Files\Tesseract-OCR`** (the same path as today, so the downstream's existing build default keeps working). |
| D8 | **An older Tesseract is uninstalled first.** The installer shows what it found and asks; `-Yes` skips the prompt. |
| D9 | **Language data: `eng` + `osd` from `tesseract-ocr/tessdata_fast`**, pinned to the downstream's existing SHA-256s (section 6). |
| D10 | **The downstream pins the version.** The downstream repo holds a pin file (version, URL, SHA-256) and a ~30-line bootstrap; nothing downloaded runs before its hash is checked (section 8). |
| D11 | **Output formats the downstream uses: plain text (`txt`) and TSV (`tsv`).** The zip ships the config files for those two. hOCR, PDF, ALTO etc. are not supported by the release (they may work, but aren't shipped or tested). (2026-12-04) |
| D12 | **Image formats: keep Leptonica's vcpkg defaults** (GIF, WebP, JPEG 2000, plus the always-on PNG, JPEG, TIFF), matching today's bundle. (2026-12-04) |
| D13 | **Toolset: record only.** `BUILDINFO.txt` records the MSVC toolset and Windows SDK versions; `build.ps1` does not refuse other versions. (2026-12-04) |
| D14 | **No CI** in this plan, not even a PR check. (2026-12-04) |
| D15 | **Immutable releases are enabled** on the repo (done 2026-12-04). |
| D16 | **Installer tests (verify check 9) run on the owner's laptop**, not a VM (Windows 11 Home has no Windows Sandbox or Hyper-V). The owner runs each step in an elevated PowerShell window and pastes the output back. UB Mannheim 5.5.3 stays installed until that test removes it; later re-runs put it back with winget. The release-time check (check 10) is also a manual owner step. (2026-12-04) |
| D17 | **Working drafts stay out of git**: they live in `.scratch/` (gitignored). This spec is the committed record of the design. |
| D18 | **`TESSDATA_PREFIX`: the installer warns but doesn't fail.** The final check runs with it removed, so it tests our `tessdata\`; the warning says the developer's own runs will use the other folder. (2026-12-04) |

## 4. Requirements the build must meet (do not trade these away)

| # | Requirement | How |
|---|---|---|
| R1 | **No network capability.** The downstream makes no network calls. | `tesseract` with `default-features: false` (drops the `curl` and `libarchive` features, which sets `DISABLE_CURL=ON`, `DISABLE_ARCHIVE=ON`), `GRAPHICS_DISABLED=ON` (removes ScrollView, a socket-based debug viewer). Checked with `dumpbin /imports` **and** a string scan of the exe (section 9). |
| R2 | **Single-threaded.** | `OPENMP_BUILD=OFF`. Note: 5.5.5's CMake adds `-openmp:experimental` for MSVC (for `omp simd` only) regardless; the exe must still not depend on `VCOMP140.dll` (verify check 2). |
| R3 | **Permissive licences only** (MIT, BSD, Apache-2.0, zlib/libpng-style, public domain/0BSD). No GPL/LGPL/AGPL. | Only Tesseract, Leptonica and image/compression libraries. The licence list is generated from what vcpkg actually built and checked against a reviewed allowlist (verify check 5). |
| R4 | **Pinned and verifiable.** | Pin file per version (vcpkg commit, Tesseract tag + SHA-512, tessdata commit + SHA-256s). Release publishes `SHA256SUMS`. Immutable releases enabled. Never `@main`, `@latest` or floating versions. |
| R5 | **Runs on any x64 CPU.** | `ENABLE_NATIVE=OFF` (exists in 5.5.5, default OFF; only adds `-march=native` on GCC/Clang). Tesseract compiles AVX/AVX2/AVX-512 code paths into separate files and picks one at run time. |
| R6 | **No DLLs next to the exe.** | vcpkg static triplet (`/MT`); checked with `dumpbin /dependents`. |

## 5. Build design

**vcpkg** (Microsoft, MIT) with a custom triplet `x64-windows-static-release` and
`tesseract` with `"default-features": false` (no curl, no libarchive). Leptonica and libtiff
keep their default features (D12; libtiff defaults give JPEG-, Deflate- and LZMA-compressed
TIFF support). As of 2026-12-04, upstream vcpkg has `tesseract` 5.5.4 (patches:
`fix_static_link_icu.patch`, `fix-link-include-path.patch`, `target-curl.diff`) and
`leptonica` 1.87.0 (port-version 1).

### 5.1 Pin file: `versions/<version>.json`

```json
{
  "tesseract": { "version": "5.5.5", "sha512": "<of the GitHub tag tarball>" },
  "leptonica": { "version": "1.87.0" },
  "vcpkg_commit": "<full SHA of the vcpkg commit providing every other port>",
  "tessdata": {
    "repo": "tesseract-ocr/tessdata_fast",
    "commit": "87416418657359cb625c412a48b6e1d6d41c29bd",
    "files": {
      "eng.traineddata": "7d4322bd2a7749724879683fc3912cb542f19906c83bcc1a52132556427170b2",
      "osd.traineddata": "9cf5d576fcc47564f11265841e5ca839001e7e6f38ff7f7aacf46d15a96b00ff"
    }
  },
  "revision": 1
}
```

- `revision` is this repo's build number for that Tesseract version. Bump it for a rebuild
  of the same Tesseract (a patched dependency, a script fix, a toolset change). The release
  tag is `v<version>-<revision>`, e.g. `v5.5.5-1`.
- tessdata files are downloaded from
  `https://raw.githubusercontent.com/<repo>/<commit>/<file>` and must match the SHA-256s.
  (Verified 2026-12-04: both files are byte-identical to the UB Mannheim 5.5.3 install by
  git blob hash; last changed in `tessdata_fast` in 2017.)
- If a version needs a Leptonica newer than the pinned vcpkg commit provides, add an
  optional `"leptonica": {"version", "sha512"}` override and a Leptonica overlay port
  template. Don't build this until a version needs it.

### 5.2 Overlay port template: `templates/ports/tesseract/`

Copied from vcpkg's `ports/tesseract/` at the first pinned commit, with these changes,
each noted in a header comment:

- `vcpkg.json` and `portfile.cmake` use placeholders (`@TESSERACT_VERSION@`,
  `@TESSERACT_SHA512@`) that `build.ps1` fills from the pin file;
- `OPTIONS` adds `-DGRAPHICS_DISABLED=ON -DOPENMP_BUILD=OFF -DBUILD_TESTS=OFF
  -DENABLE_NATIVE=OFF -DBUILD_TRAINING_TOOLS=OFF`, and **forces** `-DDISABLE_CURL=ON
  -DDISABLE_ARCHIVE=ON` directly (not only through the inverted features), so a future
  upstream port change can't re-enable them;
- `INSTALL_CONFIGS` stays ON (the default), so `share/tessdata/configs/` is available to
  package (section 6);
- the inherited vcpkg patches are kept only while they still apply. When a new Tesseract
  version breaks a patch, the build fails loudly and the maintainer updates the template.
  Never skip a failing patch silently.

### 5.3 Triplet: `triplets/x64-windows-static-release.cmake`

A copy of `x64-windows-static` plus:

- `set(VCPKG_BUILD_TYPE release)`;
- reproducibility flags applied to **every** port (not only Tesseract):
  `VCPKG_C_FLAGS` / `VCPKG_CXX_FLAGS` add `/Brepro`; `VCPKG_LINKER_FLAGS` add `/Brepro`
  and `/PDBALTPATH:%_PDB%` (so only the PDB file name, not its path, is embedded).

### 5.4 `build.ps1 -Version <v>`

Targets Windows PowerShell 5.1 (built in) and PowerShell 7.

1. Read `versions/<v>.json`. Fail if it's missing or a field is empty.
2. Map the repo's `build\` folder to a fixed drive letter with `subst` (default `T:`;
   overridable with `-Drive`; fail if the letter is taken by something else) and do
   everything below under `T:\`. This makes all compiled-in paths (e.g. the source paths
   Tesseract's `ASSERT_HOST` prints) the same on every machine and in every checkout,
   without relying on the undocumented `/d1trimfile:` compiler switch. Remove the mapping
   on exit, including on failure. Because the mapping is gone once `build.ps1` exits (and
   a later build may map the same letter to a different folder), **nothing a caller uses
   after the build may live under `T:\`**: the finished zip goes to `out\` (step 7).
3. Clone vcpkg into `T:\vcpkg` at `vcpkg_commit` (not the machine's own vcpkg) and
   bootstrap it.
4. Generate `T:\<v>\ports\tesseract\` from the template plus the pin file. Generate a
   manifest (`vcpkg.json` with `builtin-baseline` = `vcpkg_commit`, `tesseract` with
   `default-features: false`) and `vcpkg-configuration.json` (overlay ports and triplets).
5. `vcpkg install` in manifest mode with the custom triplet and **binary caching off**
   (`VCPKG_BINARY_SOURCES=clear`), so every build really compiles everything. vcpkg's
   download cache (hash-checked sources) may stay on.
6. Download the tessdata files from the pinned commit and check their SHA-256s.
7. Package (section 6), including `tesseract-windows-build.json` (section 6.1) with the
   version and `revision` from the pin file. Copy the finished zip to `out\` in the
   checkout that `build.ps1` runs from (a real path, not under the `subst` drive;
   gitignored), replacing any zip of the same name there. Then run `verify.ps1` on the
   `out\` copy.
8. Print the zip's full `out\` path, its SHA-256 and sizes. Callers (`release.ps1`,
   `verify.ps1 -Reproduce`) use only that path.

For a Tesseract tag whose SHA-512 isn't known yet, `build.ps1 -Version <v> -ComputeSha`
downloads the tag tarball, prints its SHA-512 and stops. The maintainer pastes it into the
pin file and reviews it (e.g. cross-checks it against vcpkg's own port once upstream bumps
to that version). The build never trusts a hash it computed itself.

### 5.5 Reproducibility (D5)

- `/Brepro` and `/PDBALTPATH` via the triplet (5.3); fixed build path via `subst` (5.4).
  Don't ship a PDB.
- `verify.ps1 <zip> -Reproduce` rebuilds the zip's version once more from a **second
  checkout folder** and compares the new `tesseract.exe` byte for byte with the one **inside
  the zip** (the exe that ships, not a third throwaway build):
  1. Require a clean git tree, and require that the zip's `BUILDINFO.txt` commit equals
     `HEAD` and that it says the zip was built from a clean tree (`build.ps1` records
     `Repo tree: clean|dirty`). Refuse a zip path under the `subst` drive (it must be a
     real path, e.g. the `out\` copy from section 5.4 step 7). The rebuild uses the drive
     letter recorded in `BUILDINFO.txt` (`Subst drive:`).
  2. **Before any rebuild**, extract the zip's `tesseract.exe` to a fresh temp folder
     (outside the repo and outside the `subst` drive) and record its SHA-256. This copy is
     the reference; the zip isn't opened again during the check.
  3. `git worktree add --detach <temp folder> HEAD`. The temp folder is outside the repo
     and has a different path from the first checkout, so a path leak would show.
  4. Run that worktree's `build.ps1 -Version <v>` (same `subst` drive letter, binary caching
     off, its own `build\` and `out\` folders, so nothing is shared with the first build
     except vcpkg's hash-checked download cache). Take the rebuilt exe from the zip in the
     worktree's `out\` (the path that `build.ps1` printed).
  5. Compare the rebuilt exe byte for byte with the reference copy from step 2, and check
     the reference copy still has the SHA-256 recorded in step 2. Then remove the worktree
     (`git worktree remove --force`) and the reference temp folder, on success or failure.
     If the worktree can't be removed (e.g. `mspdbsrv.exe` still holds a file), warn and
     print the command to remove it later; that doesn't fail the check.
  Run it before every release (`release.ps1` does, section 10).
- **Build-date scan** (part of verify check 3): two builds on the same day can't catch
  `__DATE__`/`__TIME__`/`__TIMESTAMP__`, and `/Brepro` doesn't remove them. `build.ps1`
  records the build's start and end dates in `BUILDINFO.txt`; `verify.ps1` scans the exe
  (ASCII and UTF-16) for each of those dates in `__DATE__` format (`Mmm dd yyyy`, day
  padded with a space, e.g. `Dec  4 2026`) and in `__TIMESTAMP__` format (`Fri Dec  4`),
  and fails on any match. Both dates are checked because a build can run past midnight.
- Record in `BUILDINFO.txt`: Visual Studio Build Tools version, MSVC toolset version
  (e.g. 14.44.35207), Windows SDK version (e.g. 10.0.26100.0; the static C runtime
  `libucrt.lib` comes from the SDK), and the vcpkg-tool, CMake and Ninja versions. A
  re-builder has to match the MSVC and SDK versions to get the same bytes (D13: recorded,
  not enforced).
- Scope of the promise: tested as "two folders, one machine". A second-machine rebuild is
  expected to match with the same toolset and SDK but isn't part of the release checks.

### 5.6 Adding a future Tesseract version (README "runbook")

1. Check vcpkg for a newer commit whose dependency ports (libpng, libtiff, …) have current
   fixes. Pick its SHA.
2. `build.ps1 -Version <new> -ComputeSha`, then add `versions/<new>.json`.
3. `build.ps1 -Version <new>`. Fix the template if patches no longer apply.
4. `verify.ps1 <the out\ zip> -Reproduce`, then release (section 10).
5. The downstream updates its pin and re-tests (section 11).

### 5.7 Responding to a dependency vulnerability (README "runbook")

When the downstream's scanner (fed by the zip's `sbom/`) or an advisory flags a linked
library (libpng, libtiff, libwebp, …) in a released build:

1. Find a vcpkg commit with the fixed port version.
2. Update `vcpkg_commit` in the current version's pin file and bump `revision`.
3. Build, verify (including `-Reproduce`), release `v<version>-<revision+1>`.
4. The downstream updates its pin.

## 6. Release asset

One zip per release, `tesseract-<version>-<revision>-win-x64.zip`:

```
tesseract.exe                   static, unsigned
tessdata/eng.traineddata        SHA-256 7d4322bd2a7749724879683fc3912cb542f19906c83bcc1a52132556427170b2
tessdata/osd.traineddata        SHA-256 9cf5d576fcc47564f11265841e5ca839001e7e6f38ff7f7aacf46d15a96b00ff
tessdata/configs/txt            output config for plain text (D11), from Tesseract's source
tessdata/configs/tsv            output config for the TSV word table (D11), from Tesseract's source
install.ps1                     the developer installer (section 7)
test/smoke.png                  small image used by the installer's final check (section 7.3)
licenses/<port>.txt             one per linked vcpkg port (from share/<port>/copyright)
licenses/tessdata.txt           licence of the language data (Apache-2.0)
sbom/<port>.spdx.json           vcpkg's per-port SPDX files (for vulnerability scans)
BUILDINFO.txt                   versions of everything, vcpkg commit, MSVC toolset, Windows SDK,
                                CMake options, the installed vcpkg features per port, this repo's
                                commit, the pin file contents, build start and end dates
                                (for people; scripts read tesseract-windows-build.json)
tesseract-windows-build.json    machine-readable version, revision and installed-file hashes
                                (section 6.1); also becomes the installed marker
MANIFEST.sha256                 SHA-256 of every other file in the zip (the installer checks it)
```

Plus a separate `SHA256SUMS` asset covering the zip.

"Linked port" means every port installed for the target triplet except vcpkg's helper
ports (`vcpkg-cmake`, `vcpkg-cmake-config`, …) and host-only tools.

`MANIFEST.sha256` is an integrity check (a damaged or partial unzip), not a trust anchor;
the zip's SHA-256 (pinned by the downstream, or published in `SHA256SUMS` and the release
attestation) is.

### 6.1 `tesseract-windows-build.json` (part of the README contract)

One small JSON file serves as the zip's machine-readable description **and** as the marker
of an installed copy. `install.ps1` reads the zip's version from it (it never parses
`BUILDINFO.txt`), copies it into the install folder as the marker, and the downstream's
release build reads the installed copy (section 11).

```json
{
  "schema": 1,
  "version": "5.5.5",
  "revision": 1,
  "files": {
    "tesseract.exe": "<sha256>",
    "tessdata/eng.traineddata": "<sha256>",
    "...": "..."
  }
}
```

- `schema`: integer. **Bump it on any change that could break a reader** (a field renamed,
  removed or changing meaning, or a path format change). Adding a new optional field
  doesn't need a bump. Readers must refuse a `schema` they don't know.
- `version`: the Tesseract version, a string (e.g. `"5.5.5"`). `revision`: this repo's
  build number for that version, an integer (section 5.1).
- `files`: every file `install.ps1` installs (section 7.2), **except this file itself**,
  keyed by its path relative to the install folder with forward slashes, mapped to its
  lower-case hex SHA-256. These are the same hashes as the matching `MANIFEST.sha256`
  lines (verify check 6 confirms they agree).
- Name and location once installed: `C:\Program Files\Tesseract-OCR\tesseract-windows-build.json`.

`MANIFEST.sha256` stays: it covers **every** file in the zip, including `test\`, `sbom\`
and this JSON file, which aren't all installed. The JSON covers only what is installed.

## 7. Developer installer: `install.ps1` (ships inside the zip)

Runs from the folder it was unzipped to, under Windows PowerShell 5.1 or PowerShell 7.
**Needs an elevated (admin) PowerShell window.** If it isn't elevated, it stops and says
so; it doesn't raise its own permissions.

```
install.ps1 [-Yes] [-Uninstall]
```

**Running it:** the script is unsigned (D6), and Windows marks files from a
browser-downloaded zip as coming from the internet, so under the common `RemoteSigned`
policy it won't run as-is. The README tells developers to run, in the unzipped folder:

```
Get-ChildItem -Recurse | Unblock-File
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

The downstream bootstrap (section 8) runs it with `-ExecutionPolicy Bypass` after checking
the zip's hash.

**Exit codes** (part of the README contract). Codes the script sets itself avoid 1, which
PowerShell uses on its own:

| Code | Meaning |
|---|---|
| 0 | Installed, upgraded, downgraded, uninstalled, or already installed; final check passed |
| 1 | The script couldn't run at all (e.g. a syntax error or a blocked script). Never set by `install.ps1` itself |
| 2 | Not elevated |
| 3 | User declined the prompt |
| 4 | Zip contents damaged (`MANIFEST.sha256` mismatch) |
| 5 | `tesseract.exe` in the install folder is in use |
| 6 | Removing the previous install failed or left it in place (incl. a folder mismatch, section 7.1) |
| 9 | Any other error (message printed), including an installed file that doesn't match its expected hash after copying (section 7.2) |
| 10 | Final check failed (section 7.3) |

The whole script body runs inside one top-level `try`/`catch` (plus a `trap` as a
fallback) that prints the error and exits 9, so an unexpected error never shows up as 1.
A syntax error can't be caught this way, because the script never starts; that is why 1
is documented as "couldn't run".

**Errors must stop the script.** By default many PowerShell errors (e.g. `Copy-Item` on a
locked file) are *non-terminating*: the script carries on and the `catch` never runs. So:

- The first line of the script body sets `$ErrorActionPreference = 'Stop'`, so every
  cmdlet error ends up in the top-level `catch` (or in a narrower `catch` that maps it to
  a specific exit code, e.g. 6 for a failed removal).
- Native programs (the NSIS uninstaller, `choco`, `where.exe`, `tesseract.exe`) never
  throw. Every call goes through one helper that runs it, checks its exit code
  (`$LASTEXITCODE`, or `Process.ExitCode` for programs started with `Start-Process` /
  `ProcessStartInfo`) and throws on a non-zero code unless the caller says that code is
  expected. No native call is made outside that helper.

### 7.0 Phases

The installer runs in two phases. **Preflight changes nothing on the machine**; only after
it passes does anything get removed or written.

1. **Preflight** (read-only, in this order): elevation (exit 2) → every zip file against
   `MANIFEST.sha256` (exit 4) → detect what's installed (section 7.1) → any `tesseract.exe`
   running from the install folder **or from the folder of the install about to be
   removed** (exit 5; name the process, don't kill it) → print what was found and prompt
   (exit 3 on "no").
2. **Change**: remove the old install (section 7.1, exit 6 on failure), install (section
   7.2), check (section 7.3, exit 10 on failure).

So a damaged zip, a running process or a "no" leaves the existing Tesseract untouched.

### 7.1 Find what's installed

| Found | How it's detected | Action |
|---|---|---|
| Nothing | — | install |
| Same version and revision already installed, files intact | marker (section 6.1; a `schema` it doesn't know counts as "files not intact"): version and revision match the zip's `tesseract-windows-build.json`, and every file the marker lists exists with its recorded SHA-256 | report "already installed", **still** ensure the machine-PATH entry (section 7.2.5) and run the check (section 7.3); exit 0 or 10. If a file is missing or changed, treat it as the next row (reinstall in place) |
| **This repo's build** (any other version or revision) | `C:\Program Files\Tesseract-OCR\tesseract-windows-build.json` marker (section 6.1: version, revision, and each installed file's path relative to the install folder + SHA-256) | replace in place, **upgrading or downgrading** to exactly the zip's version |
| **UB Mannheim via Chocolatey** | only if `choco` is on PATH: `choco list` shows a tesseract package | remove UB Mannheim **through the registry row below** (same `_?=` uninstall, wait and checks), then clear only Chocolatey's record of the package: `choco uninstall <package> -y --skip-autouninstaller --skip-scripts` (no auto-uninstaller **and** no package uninstall script, so Chocolatey never runs the NSIS uninstaller itself), then install. Confirm the package name and both flags on a real Chocolatey install before relying on them. |
| **UB Mannheim installer** (installed by hand or winget) | Uninstall registry key under `HKLM\...\Uninstall` (and `WOW6432Node`); seen on the owner's laptop as key `Tesseract-OCR`, `DisplayName` "Tesseract-OCR - open source OCR engine", `QuietUninstallString` `"C:\Program Files\Tesseract-OCR\tesseract-uninstall.exe" /S` (an NSIS uninstaller); winget lists it as `tesseract-ocr.tesseract` | uninstall it (see below), then install |
| **Another `tesseract.exe` elsewhere on PATH** | `Get-Command tesseract -All` | warn and list it; don't touch it. The final check fails if it comes before ours on PATH. |
| **An unfinished install of ours** (none of the rows above) | `tesseract.exe` in the install folder, no marker, and `BUILDINFO.txt` there starts with `tesseract-windows-build ` (left by a copy that failed partway, section 7.2) | reinstall in place, as for "this repo's build" |
| **An unknown `tesseract.exe` in the install folder** (none of the rows above) | `tesseract.exe` there with no marker, no uninstall registry key, no Chocolatey package and no `BUILDINFO.txt` of ours | stop before changing anything (exit 6): the developer removes it by hand. Don't overwrite what can't be identified. |

Rows are checked top to bottom. Chocolatey comes **before** the registry row because a
Chocolatey install of UB Mannheim also creates the uninstall registry key: removing it
through the registry alone would leave Chocolatey still listing the package, and a later
`choco upgrade all` could put 5.5.3 back into our folder under a marker that says 5.5.5.

Why Chocolatey doesn't do the uninstall itself: its auto-uninstaller runs the NSIS
uninstaller with `/S` but **without `_?=`**, so it returns early and keeps deleting files
(the early-return race described under "Removing UB Mannheim (NSIS)" below), and there's
no reliable way to find and wait for the copy it started. So the files are always removed by the one tested path (the registry row), and
the `choco` step only clears the package record. If the registry key is already gone
(e.g. removed by hand), skip straight to clearing the record.

**Which folder the old install is in:** never assume `C:\Program Files\Tesseract-OCR`.
Take it from the uninstall registry key: `InstallLocation` if set, and the folder of the
uninstaller named in `UninstallString` (quotes and arguments stripped). If both are present
and don't name the same folder (compared as full, normalised paths), stop before changing
anything (exit 6) and print both. Use that folder for the `_?=` switch, the running-process
check, the list of user-added files, and the PATH entries to report. If it isn't
`C:\Program Files\Tesseract-OCR`, say so in the prompt: the old folder's PATH entries
(machine or user) are listed for the developer to review, not edited.

**Removing UB Mannheim (NSIS):** an NSIS uninstaller copies itself to a temp folder and
returns immediately while it keeps deleting files. If we install straight away, it can
delete our new files from the same folder. So: run it as
`<uninstaller> /S _?=<old install folder>` (the `_?=` switch makes NSIS run in place and
wait; the folder comes from the registry as above), then wait for the process to exit,
then confirm the registry key is gone (exit 6 if it isn't). Anything left in the folder after
that (the uninstaller itself, files the user added) is listed; our files are installed
alongside only after the uninstaller has exited. Verify this behaviour on the owner's
laptop during check 9; don't assume it.

**The prompt** (last preflight step): print what was found (version, path, who installed
it, and any files in `tessdata\` that aren't part of that install, e.g. extra languages
the user added, since they'll be deleted) and ask `Remove it and install <version>? [y/N]`.
`-Yes` answers yes.

### 7.2 Install

1. (The zip was already checked against `MANIFEST.sha256` in preflight, section 7.0.)
2. If a marker from our previous build exists, delete it **first**, so an install that
   fails partway leaves no marker claiming a complete install (the next run then sees
   "files not intact" and reinstalls). Copy into `C:\Program Files\Tesseract-OCR\` the
   files listed in the zip's `tesseract-windows-build.json` (exe, `tessdata\` including
   `configs\`, `licenses\`, `BUILDINFO.txt`, and `install.ps1` itself, so `-Uninstall`
   works later without the zip). If the previous marker listed files the new version
   doesn't have, delete them. `MANIFEST.sha256`, `test\` and `sbom\` are not installed.
3. **Check the copy.** Hash every installed file and compare it with its entry in the zip's
   `tesseract-windows-build.json` (the same hashes `MANIFEST.sha256` holds, already checked
   in preflight). If any file is missing or differs, print which, **don't write the
   marker**, and exit 9.
4. Only then write the marker: copy the zip's `tesseract-windows-build.json` into the
   install folder unchanged. The marker's hashes therefore come from the release, never
   from whatever happened to be on disk.
5. Add `C:\Program Files\Tesseract-OCR` to the **machine** PATH if it isn't there. Read and
   write the raw registry value
   (`HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment\Path`) **without
   expanding it** (`RegistryValueOptions.DoNotExpandEnvironmentNames`) and keep its type
   (`REG_EXPAND_SZ`); never round-trip it through `[Environment]::SetEnvironmentVariable`,
   which expands entries like `%SystemRoot%` permanently. Then broadcast
   `WM_SETTINGCHANGE` so new processes see the change. Leave a user-PATH entry for the
   same folder alone (harmless; UB Mannheim puts one there).
6. Leave `TESSDATA_PREFIX` unset. Tesseract finds `tessdata\` next to the exe on Windows
   (confirmed in the 5.5.5 source, `src/ccutil/ccutil.cpp`; re-check in each new version).
   But if `TESSDATA_PREFIX` is set **and names a folder that exists**, Tesseract uses it
   instead (`ccutil.cpp:47-58`). So if a machine- or user-level `TESSDATA_PREFIX` names
   anything other than our `tessdata\`, warn clearly: "Tesseract will read language data
   from <folder>, not from this install, until you remove TESSDATA_PREFIX." Don't fail and
   don't remove it (D18): some developers set it on purpose.

### 7.3 Check (always runs; exit 10 on failure)

The installer's own process (and any child it starts normally) still has the PATH it was
started with; `WM_SETTINGCHANGE` only reaches Explorer and programs started from it later.
So the check builds the environment for its child processes itself:

- PATH = the machine `Path` followed by the user `Path`, read **fresh from the registry**
  (machine: `HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment`; user:
  `HKCU\Environment`), each with `%VAR%` entries expanded, in the order Windows uses for
  new logons;
- `TESSDATA_PREFIX` removed, so the check tests our `tessdata\` (D18);
- every other variable copied from the installer's own environment.

Each check runs `tesseract.exe` / `where.exe` as a child process with that environment
(e.g. `System.Diagnostics.ProcessStartInfo` with its `Environment` set), not by changing
the installer's own `$env:Path`:

- `where.exe tesseract` resolves first to `C:\Program Files\Tesseract-OCR\tesseract.exe`,
  and `tesseract --version` (found the same way) shows the expected version;
- `tesseract --list-langs` includes `eng` and `osd`;
- OCR of `test\smoke.png` (bundled in the zip) returns the expected phrase as plain text,
  and with the `tsv` config produces a TSV whose header and a word row are as expected.

For "already installed" (section 7.1), `test\smoke.png` comes from the zip being run, as
usual.

Remind the developer to open a **new terminal**, since existing ones keep the old PATH.

### 7.4 Uninstall

`install.ps1 -Uninstall` removes only files listed in our marker plus the PATH entry, after
a prompt (`-Yes` skips it). It refuses to touch anything outside
`C:\Program Files\Tesseract-OCR`, and leaves other files in that folder in place (listed).
It runs from the zip or from the installed copy
(`C:\Program Files\Tesseract-OCR\install.ps1`, which removes itself last; PowerShell has
already read the script, so that is safe). It uses the same preflight (elevation, running
process, prompt) and exit codes; it skips the `MANIFEST.sha256` check, which needs the zip.
If the marker's `schema` is one it doesn't know, it lists the marker and stops (exit 9)
rather than guess which files are ours. The README documents running it from the
installed copy.

## 8. Downstream bootstrap (lives in the downstream repo, not here)

So that a checkout of the downstream decides which Tesseract it needs (D10):

- `tesseract.pin.json`: `{ "version": "5.5.5", "revision": 1, "url": "<release zip URL>",
  "sha256": "<zip SHA-256>" }`
- `tools/install-tesseract.ps1` (~30 lines): download the zip to a temp folder, **check
  SHA-256 against the pin before anything runs**, unzip, run
  `powershell -ExecutionPolicy Bypass -File install.ps1` (passing `-Yes` through), pass its
  exit code on, clean up.

This repo's README documents that contract: zip layout, `install.ps1` parameters, exit
codes (section 7), **the `tesseract-windows-build.json` format, its installed location and
the `schema` rule (section 6.1)**, and how to verify a manual download (`SHA256SUMS`, and
`gh release verify-asset <tag> <zip>` using the release attestation). Any change to these
is a contract change: say so in the release notes.

## 9. Verification

Three groups, each with its own "when":

- **Checks 1–8** are `verify.ps1 <zip>` (automated). They run on every build, and
  `release.ps1` runs them (with `-Reproduce`) on the zip it releases (section 10 step 2).
- **Check 9** is the full installer matrix (manual, D16). It is the **T4 gate**, and is
  repeated **whenever `install.ps1` changes** (see "Tying check 9 to the release" below).
  It isn't re-run for a release whose `install.ps1` is unchanged.
- **Check 10** is a short installer check on **the draft release's own zip** (manual,
  D16), run for **every** release before the owner publishes it (section 10 step 5).

1. `tesseract.exe --version` shows the pinned Tesseract and Leptonica, and **no**
   `libcurl` or `libarchive`.
2. `dumpbin /dependents` lists **only Windows system DLLs** (an explicit allowlist, e.g.
   `KERNEL32.dll`, `USER32.dll`, `ADVAPI32.dll`, …). Any other DLL fails, notably
   `VCOMP140.dll` (R2), `VCRUNTIME*.dll` / `MSVCP*.dll` (R6).
3. Network and build-date scan of the exe. Three parts:
   1. **Hard fail, never allowlisted:** `dumpbin /imports` lists any of `WS2_32.dll`,
      `WSOCK32.dll`, `WININET.dll`, `WINHTTP.dll`, `URLMON.dll`; or a string scan of the exe
      (ASCII and UTF-16, case-insensitive) finds any of those DLL names or a network API
      name: `WSAStartup`, `getaddrinfo`, `gethostbyname`, `InternetOpen`,
      `InternetConnect`, `HttpOpenRequest`, `WinHttpOpen`, `WinHttpConnect`,
      `URLDownloadToFile`. (Short generic names such as `connect` or `socket` aren't
      scanned for; the import check covers them.) This catches libraries loaded at run
      time with `LoadLibrary`/`GetProcAddress`. If one appears, find which library pulled it in
      before going further; don't allowlist it.
   2. **Reviewed URL baseline:** every string in the exe that contains `http://` or
      `https://` (ASCII and UTF-16) is extracted and compared with a committed list of exact,
      reviewed strings, `url-allowlist.txt` (one per line, with a comment saying which
      source file it comes from). Fail on any string not on the list, until a human reads
      it and adds it. The first list holds the XML namespace strings that Tesseract's
      always-compiled hOCR, ALTO and PAGE renderers contain (e.g.
      `http://www.w3.org/1999/xhtml` in `src/api/hocrrenderer.cpp`,
      `http://www.loc.gov/standards/alto/ns-v3#` in `src/api/altorenderer.cpp`,
      `http://schema.primaresearch.org/PAGE/gts/pagecontent/...` in
      `src/api/pagerenderer.cpp`) plus whatever the static libraries add, each checked by
      hand. A URL string is data, not a network capability; part 1 is what proves the exe
      can't open a connection.
   3. **Build-date scan** (section 5.5): no build start or end date from `BUILDINFO.txt`
      in `__DATE__` or `__TIMESTAMP__` format.
4. OCR smoke test with **pinned inputs**. `phototest.tif` lives in Tesseract's `test`
   submodule, which GitHub's tag tarball doesn't include. Commit a small copy under
   `tests/fixtures/` with its origin and licence noted, plus one image per format
   Leptonica should read: PNG, JPEG, TIFF (uncompressed **and** JPEG-compressed **and**
   Deflate-compressed, to prove libtiff's codecs are in), GIF, WebP, JPEG 2000. Each
   output must contain the expected phrases, in both **`txt`** and **`tsv`** output (D11).
5. Licences: every linked port (section 6) has an installed `copyright` file copied to
   `licenses/`; **fail on any port without one**. Compare against a committed, reviewed
   allowlist `licenses-allowlist.json` (port → expected licence → SHA-256 of the reviewed
   copyright file). Fail if a port appears that isn't on the list or a copyright file's
   hash changed, until a human reads the new text and updates the list. (A plain search
   for "GPL" gives false alarms, e.g. libjpeg-turbo's notice mentions GNU Autoconf. Don't
   use vcpkg's SPDX `license` field either: Leptonica's is `null`.)
6. All tessdata files match the pinned SHA-256s; `MANIFEST.sha256` matches every file;
   `tesseract-windows-build.json` (section 6.1) has `schema`, `version` and `revision`
   matching the pin file, and its `files` list is exactly the installed set with the same
   hashes as `MANIFEST.sha256`.
7. `-Reproduce` (section 5.5): a rebuild from a second checkout (a `git worktree` of the
   same commit) gives an exe byte-identical to the one in the zip. The zip's exe is
   extracted to a temp folder **before** the rebuild starts and the rebuild is compared
   with that copy, so the check can never compare the rebuild with itself.
8. Report exe and zip sizes. Expected exe ≈8–12 MB (an estimate). Record the first
   release's sizes in the README as the baseline; a big jump in a later build means
   something unexpected was linked.
9. Installer test on the owner's laptop (D16), run in this order so one machine covers
   every case. The first run (T4) starts with UB Mannheim 5.5.3 still installed (D16). A
   later re-run first puts it back with
   `winget install --id tesseract-ocr.tesseract --exact --version 5.5.3` (run
   `-Uninstall` on ours first, so the machine starts from UB Mannheim only):
   1. **Upgrade over UB Mannheim 5.5.3** (winget-owned): found,
      prompted, removed (NSIS waits correctly, section 7.1), ours installed, check passes;
   2. **Same version re-run**: "already installed", exit 0, check still runs. Then remove
      our folder from the machine PATH by hand and re-run: the entry is put back; then
      change one installed file and re-run: it is detected and reinstalled;
   3. **Downgrade from a newer revision**: install a locally built test zip marked
      revision 2 (not released), then the revision-1 zip; ends at revision 1;
   4. **`-Uninstall`**, run from the **installed copy** of `install.ps1`: our files
      (including `install.ps1`) and the machine-PATH entry gone; machine PATH otherwise
      unchanged (compare the raw registry value before and after, including
      `%SystemRoot%` entries);
   5. **Fresh install** on the now-clean machine. Before it, check that no user-PATH entry
      for `C:\Program Files\Tesseract-OCR` is left from UB Mannheim (remove it by hand if
      so), so the check passes only because of the machine-PATH fix in section 7.3, not by
      accident; run it from a window opened **before** the install, so its PATH is stale;
   plus: not elevated → exit 2; prompt answered "n" → exit 3, previous install untouched;
   tampered file in the zip → exit 4 **with the previous install still in place** (run
   this one while UB Mannheim or an older build of ours is installed);
   `tesseract.exe` held open → exit 5, nothing changed; a user-level `TESSDATA_PREFIX`
   pointing at another existing folder → warning printed, check still passes (D18);
   **copy fails partway**: with an older build of ours installed, start the installer,
   and at the prompt (after the preflight in-use check) start `tesseract.exe` from the
   install folder so it holds the exe open (e.g. `tesseract.exe stdin stdout` waiting on
   input), then answer "y" → non-zero exit (9), **no marker** in the install folder, and
   the next run (after closing that process) reinstalls cleanly.
   Chocolatey and a non-default UB Mannheim folder can't be tested on this laptop; the
   README says they are untested.

   **Tying check 9 to the release:** when check 9 passes, commit
   `tests/installer-check.json` with the SHA-256 of the `install.ps1` that was tested, the
   date, and the zip it was tested from. `release.ps1` (section 10 step 2) refuses to
   continue if the `install.ps1` in the zip it built has a different SHA-256: run check 9
   again on the changed installer first.
10. Release-time installer check on the **draft release's zip**, downloaded from the
    draft (not the local build folder) and checked against the draft's `SHA256SUMS`. On
    the owner's laptop (D16):
    1. **Upgrade** from the previous release (for the first release, `v5.5.5-1`: from
       UB Mannheim 5.5.3, reinstalled with winget as in check 9, since T4 removed it);
    2. **Same-version re-run**: "already installed", exit 0, check passes;
    3. **`-Uninstall`** (from the installed copy), then a **fresh install** from the
       same zip: exit 0, check passes.

    Record the outcome (exit codes and the final check's output) in the draft's release
    notes before publishing.

## 10. Release process (on the owner's laptop, D4)

`release.ps1 -Version <v>`:

1. Require a clean git tree on `main`, **with local `main` equal to `origin/main`** (so the
   commit recorded in `BUILDINFO.txt` is public). The tag must not exist yet, locally or on
   GitHub.
2. `build.ps1 -Version <v>`, then `verify.ps1 <zip> -Reproduce` on the zip that step
   produced, at the `out\` path `build.ps1` printed (that zip is the one released, so the
   shipped exe is the one compared). From here on, `release.ps1` uses only that `out\`
   path; it never reads, hashes or uploads anything under the `subst` drive or inside the
   `-Reproduce` worktree. Then
   check that the zip's `install.ps1` has the SHA-256 recorded in
   `tests/installer-check.json` (section 9, check 9); stop if not.
3. Generate `SHA256SUMS` (in `out\`, next to the zip).
4. `gh release create v<v>-<rev> --draft --target <commit SHA>` with **both** assets
   attached and `BUILDINFO.txt` as the notes. Don't push a tag separately: GitHub creates
   the tag when the draft is published, so a rejected draft leaves no tag behind.
5. Stop. The owner runs check 10 (section 9) on the draft's own zip and adds the result
   to the draft notes. Only if it passes, the owner reviews the draft and publishes it by
   hand. If it fails, delete the draft (no tag exists yet), fix, and start again with the
   next revision. With immutable releases on, assets and the tag can't be changed after
   publishing, and GitHub issues a release attestation.
6. After publishing: download the zip fresh, check it against `SHA256SUMS`, and run
   `gh release verify-asset`.

Never create or publish releases without the owner's go-ahead in the session.

## 11. Downstream integration (done in the downstream's own repo, not here)

For the downstream's maintainers. Listed so the release contract fits their needs:

- Add `tesseract.pin.json` and `tools/install-tesseract.ps1` (section 8). Replace the
  downstream's current setup steps (`winget install tesseract-ocr.tesseract` and the manual
  PATH step) with the bootstrap command, run from an admin PowerShell window.
- In the downstream's packaging: replace the list of UB Mannheim DLLs with `tesseract.exe`
  alone; keep the `tessdata/eng.traineddata` copy **and add `tessdata/configs/tsv`** (and
  `txt`), since TSV output fails without it.
- In the downstream's release build: fail if the installed Tesseract doesn't match
  `tesseract.pin.json`. Read `C:\Program Files\Tesseract-OCR\tesseract-windows-build.json`
  (section 6.1): refuse a `schema` other than the one it was written for, compare
  `version` and `revision` with the pin, and (optionally) check the bundled files against
  `files`.
- Code-sign the bundled `tesseract.exe` with the rest of the bundle (D6).
- Treat the 5.5.3 → 5.5.5 move as a detection change and re-test OCR accuracy. Moving the
  compiler from MinGW to MSVC may also shift OCR output slightly.
- Decide when any non-Windows build of Tesseract follows, if the downstream requires the
  same OCR version on every OS.
- Retire accepted findings against the old bundle's libraries (libcurl, libssh2, expat,
  brotli, zlib) once 5.5.5 ships.

## 12. Still open (owner decides)

Nothing at the moment.

## 13. Plan

| Task | Done when |
|---|---|
| T1. Scaffold: README (what, download, verify incl. `gh release verify-asset`, run the installer incl. `Unblock-File`, exit codes, `tesseract-windows-build.json` format (section 6.1), rebuild, both runbooks), Apache-2.0 LICENSE, `.gitignore` (`.scratch/`, `build/`, `out/`), `.gitattributes` (fixed line endings: `*.ps1` CRLF, port files LF, images binary, so every checkout has the same bytes and `install.ps1`'s recorded SHA-256 holds) | committed and pushed to `main` |
| T2. Template port, triplet, `build.ps1` (incl. `-ComputeSha`, `subst`, binary cache off, tessdata download); `versions/5.5.5.json` with the SHA-512 from `-ComputeSha` | local build: `tesseract --version` shows 5.5.5; `dumpbin /dependents` has no `VCOMP140.dll` |
| T3. Packaging (incl. `tesseract-windows-build.json`, section 6.1) + `verify.ps1` checks 1–8, fixtures, licence allowlist, `url-allowlist.txt` (each entry traced to its source), reproducible build via `git worktree` | local zip (from `out\`) passes checks 1–8, including `-Reproduce` against the zip's own exe; **and** `-Reproduce` fails on a tampered copy of that zip (see below) |
| T4. `install.ps1` (section 7) + verify check 9 on the owner's laptop (D16) | all installer scenarios pass; `tests/installer-check.json` committed with the tested `install.ps1`'s SHA-256 |
| T5. `release.ps1`; first release `v5.5.5-1` as a draft; owner runs check 10 on the draft's zip, then publishes | check 10 result in the release notes; release live, immutable; `SHA256SUMS` and `gh release verify-asset` match a fresh download |

T3's tamper test proves `-Reproduce` really compares against the shipped exe. Make a copy
of the good zip in which `tesseract.exe` differs by one byte: change one byte of the PE
header's `TimeDateStamp` field (with `/Brepro` it holds a hash, not a time, and Windows
doesn't check it, so the exe still runs and checks 1–5 still pass). Regenerate that
copy's `MANIFEST.sha256` and the exe's hash in `tesseract-windows-build.json`, so check 6
passes too and only the rebuild comparison can catch the change. Run
`verify.ps1 <tampered zip> -Reproduce`: it must fail, and the failure must come from
check 7 (the byte comparison), not an earlier check.

One commit (or a small series) per task. Don't start a task before the previous one's
"done when" holds.

## 14. Non-goals

CI of any kind (D14); code signing; training tools; OpenCL; 32-bit or ARM64; DLL builds;
language packs beyond `eng` + `osd`; output formats beyond `txt` + `tsv` (D11); any OCR
behaviour change beyond the version bump; Linux/macOS builds; changes to the downstream
repo (section 11 is guidance only).

## 15. Rules for agents working in this repo

- Never commit secrets, tokens or signing material. This repo needs none.
- Never commit `.scratch/`, and don't name the downstream application in committed files.
- Commit with the repo-local git identity (noreply email in `.git/config`); never change
  the global git config.
- Never create or publish releases, or change repo settings, without the owner's explicit
  go-ahead in the session.
- Pin everything (R4).
- If a requirement in section 4 seems to block the build, stop and explain; don't relax it.
- `install.ps1` runs only with the owner present: the agent's shell isn't elevated, so the
  owner runs it in an admin window (D16). It uninstalls software and edits the machine
  PATH.
- Report the checks you ran and their output; never claim a check you didn't run.
