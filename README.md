# tesseract-windows-build

Scripts that turn a [Tesseract OCR](https://github.com/tesseract-ocr/tesseract) release
into **one small, self-contained `tesseract.exe` for Windows x64**, plus an installer that
puts it on a developer's laptop.

Each GitHub Release carries one zip that serves two consumers:

1. **Developer laptops**: the zip includes `install.ps1`, which removes an older Tesseract
   and installs this one at `C:\Program Files\Tesseract-OCR`.
2. **The downstream application's build**: it bundles `tesseract.exe` and the language
   data from that install (or from the zip) into its own Windows installer.

> **Status:** the first release is `v5.5.5-1` (Tesseract 5.5.5, Leptonica 1.87.0). The
> design is in [`docs/spec/SPEC.md`](docs/spec/SPEC.md).

## What the build is

- **Static** (`/MT`): no DLLs next to the exe; it depends only on Windows system DLLs.
- **No network capability**: built without libcurl and libarchive, with the ScrollView
  debug viewer (which uses sockets) compiled out. Checked on every build by import and
  string scans of the exe.
- **Single-threaded** (no OpenMP).
- **Runs on any x64 CPU**: no `-march=native`; Tesseract picks its AVX/AVX2/AVX-512 code
  path at run time.
- **Permissive licences only**: Tesseract, Leptonica and image/compression libraries
  (MIT, BSD, Apache-2.0, zlib/libpng-style). Each release ships every linked library's
  licence and SPDX SBOM.
- **Image formats**: PNG, JPEG, TIFF (incl. JPEG-, Deflate- and LZMA-compressed), GIF,
  WebP, JPEG 2000.
- **Output formats supported**: plain text (`txt`) and TSV (`tsv`). Others (hOCR, PDF,
  ALTO, …) may work but aren't shipped or tested.
- **Language data**: `eng` and `osd` from
  [`tesseract-ocr/tessdata_fast`](https://github.com/tesseract-ocr/tessdata_fast), pinned
  by commit and SHA-256.
- **Pinned and reproducible**: every input is pinned in `versions/<version>.json`; the same
  pin file, built with the same MSVC toolset and Windows SDK, gives a bit-identical
  `tesseract.exe`.
- **Unsigned**: the exe isn't code-signed. The downstream signs it when it bundles it.

## Download

From [Releases](../../releases), download both assets of the release you want:

- `tesseract-<version>-<revision>-win-x64.zip`
- `SHA256SUMS`

Release tags are `v<version>-<revision>`, e.g. `v5.5.5-1`. The revision is this repo's
build number for that Tesseract version; it goes up when the same Tesseract is rebuilt
(e.g. a patched dependency).

### Zip layout

```
tesseract.exe                   static, unsigned
tessdata/eng.traineddata
tessdata/osd.traineddata
tessdata/configs/txt            output config for plain text
tessdata/configs/tsv            output config for TSV
install.ps1                     developer installer
test/smoke.png                  image used by the installer's final check
licenses/<port>.txt             licence of each linked library
licenses/tessdata.txt           licence of the language data (Apache-2.0)
sbom/<port>.spdx.json           SPDX SBOM per linked library (for vulnerability scans)
BUILDINFO.txt                   human-readable build record: versions, vcpkg commit, MSVC
                                toolset, Windows SDK, CMake options, this repo's commit,
                                the pin file, build dates
tesseract-windows-build.json    machine-readable version, revision and file hashes
MANIFEST.sha256                 SHA-256 of every other file in the zip
```

## Verify a download

Releases are immutable: once published, neither the assets nor the tag can change, and
GitHub issues a release attestation.

In PowerShell, in the download folder:

```powershell
# 1. The zip's hash matches SHA256SUMS
$zip = 'tesseract-5.5.5-1-win-x64.zip'
$expected = (Select-String -Path SHA256SUMS -Pattern ([regex]::Escape($zip))).Line.Split(' ')[0]
(Get-FileHash $zip -Algorithm SHA256).Hash.ToLower() -eq $expected   # must print True

# 2. The asset is the one GitHub attested for that release (needs the GitHub CLI)
gh release verify-asset v5.5.5-1 $zip --repo sfrankli/tesseract-windows-build
```

`MANIFEST.sha256` inside the zip only detects a damaged or partial unzip; trust comes from
the zip's SHA-256.

## Install on a developer laptop

Needs an **elevated (Run as administrator)** PowerShell window. Windows PowerShell 5.1
and PowerShell 7 both work.

The script is unsigned, and Windows marks files from a browser download as coming from
the internet, so under the common `RemoteSigned` policy it won't run as-is. Unzip, then in
the unzipped folder run:

```powershell
Get-ChildItem -Recurse | Unblock-File
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

```
install.ps1 [-Yes] [-Uninstall]
```

- `-Yes` answers yes to the prompt (for scripted use).
- `-Uninstall` removes this build (see below).

What it does:

1. **Preflight, changing nothing**: checks it's elevated, checks every file in the zip
   against `MANIFEST.sha256`, finds what Tesseract is installed, checks no `tesseract.exe`
   is running from the folders involved, shows what it found and asks
   `Remove it and install <version>? [y/N]`. Files you added to the old `tessdata\` (extra
   languages) are listed, because they'll be deleted.
2. **Removes the old install**:
   - an earlier build from this repo (any version or revision) is replaced in place, so
     the installer **upgrades or downgrades** to exactly the zip's version;
   - the UB Mannheim installer (installed by hand or with winget) is uninstalled with its
     own uninstaller, waiting for it to finish;
   - a UB Mannheim install via Chocolatey is uninstalled the same way, then Chocolatey's
     record of the package is cleared;
   - another `tesseract.exe` elsewhere on PATH is listed but not touched.
3. **Installs** to `C:\Program Files\Tesseract-OCR`, checks every copied file's hash,
   writes `tesseract-windows-build.json` there as the install marker, and adds the folder
   to the **machine** PATH.
4. **Checks** the result with a fresh PATH: `tesseract` resolves to the new install,
   reports the right version, lists `eng` and `osd`, and reads the bundled test image in
   both `txt` and `tsv` output.

If the same version and revision is already installed and intact, it says so, makes sure
the PATH entry is there, runs the check and exits 0.

Open a **new terminal** afterwards: existing ones keep the old PATH.

**`TESSDATA_PREFIX`:** if it's set to another existing folder, Tesseract reads language
data from there instead of from this install. The installer warns about it but doesn't
remove it.

**Not tested:** Chocolatey installs of UB Mannheim, and UB Mannheim installs in a folder
other than `C:\Program Files\Tesseract-OCR`. The installer handles both, but they haven't
been tried on a real machine.

### Uninstall

From an elevated window, run the installed copy:

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Program Files\Tesseract-OCR\install.ps1" -Uninstall
```

It removes only the files listed in the install marker, plus the machine-PATH entry, after
a prompt (`-Yes` skips it). Other files in the folder are left in place and listed. Running
`install.ps1 -Uninstall` from the zip works too.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Installed, upgraded, downgraded, uninstalled, or already installed; final check passed |
| 1 | The script couldn't run at all (e.g. a syntax error or a blocked script). Never set by `install.ps1` itself |
| 2 | Not elevated |
| 3 | User declined the prompt |
| 4 | Zip contents damaged (`MANIFEST.sha256` mismatch) |
| 5 | `tesseract.exe` in the install folder is in use |
| 6 | Removing the previous install failed or left it in place |
| 9 | Any other error (message printed), including an installed file that doesn't match its expected hash |
| 10 | Final check failed |

Exit codes 2–5 always leave the existing install untouched.

## `tesseract-windows-build.json`

One small JSON file describes the zip and, once installed, marks the install. It lives at
the zip's root and is copied unchanged to
`C:\Program Files\Tesseract-OCR\tesseract-windows-build.json` as the last step of a
successful install.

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

| Field | Type | Meaning |
|---|---|---|
| `schema` | integer | Format version of this file. **Readers must refuse a `schema` they don't know.** It is bumped on any change that could break a reader (a field renamed, removed or changing meaning, or a path format change); adding a new optional field doesn't bump it. |
| `version` | string | Tesseract version, e.g. `"5.5.5"` |
| `revision` | integer | This repo's build number for that version |
| `files` | object | Every file `install.ps1` installs, except this file itself: path relative to the install folder, with forward slashes → lower-case hex SHA-256 |

To check what's installed, read the installed copy: compare `version` and `revision` with
what you expect, and optionally hash the files listed in `files`.

## Contract

These are relied on by the downstream and change only with a note in the release notes:
the zip's name and layout, `install.ps1`'s parameters and exit codes, the format and
installed location of `tesseract-windows-build.json`, and the `schema` rule.

A typical downstream setup pins the version it needs (version, revision, zip URL and
SHA-256), downloads the zip, checks its SHA-256 **before running anything from it**, then
runs `powershell -ExecutionPolicy Bypass -File install.ps1 [-Yes]` from the unzipped folder
and passes on its exit code.

## Building it yourself

Requirements: Windows x64, Visual Studio Build Tools with the C++ workload (MSVC) and a
Windows SDK, Git, and PowerShell 5.1 or 7. The build clones and bootstraps its own pinned
vcpkg; your machine's vcpkg isn't used.

```powershell
.\build.ps1 -Version 5.5.5                 # build, package and verify; zip goes to out\
.\verify.ps1 out\<zip>                     # checks 1-6 and 8 (build.ps1 runs this itself)
.\verify.ps1 out\<zip> -Reproduce          # also check 7: rebuild from a second checkout, compare the exe byte for byte
```

`verify.ps1` checks (exit 0 = all passed, 1 = a check failed):

1. `tesseract --version` shows the pinned Tesseract and Leptonica, no libcurl/libarchive.
2. `dumpbin /dependents` lists only Windows system DLLs.
3. No networking DLL imports and no networking DLL/API names in the exe; every `http(s)://`
   string in it is on the reviewed [`url-allowlist.txt`](url-allowlist.txt); no build date
   in `__DATE__`/`__TIMESTAMP__` form.
4. OCR of every image in `tests/fixtures/` (PNG, JPEG, TIFF uncompressed/JPEG/Deflate, GIF,
   WebP, JPEG 2000) and the zip's `test/smoke.png`, in `txt` and `tsv` output.
5. Every linked library has a licence file and SBOM, and each licence text matches the
   reviewed hash in `licenses-allowlist.json`. A new library or changed text fails until a
   person reads it and updates the list.
6. Language data matches the pin; `MANIFEST.sha256` and `tesseract-windows-build.json`
   match the files.
7. With `-Reproduce`: needs a clean git tree at the commit the zip was built from. Rebuilds
   in a temporary `git worktree` and compares the rebuilt `tesseract.exe` with the zip's.
8. Reports the exe and zip sizes.

**Size baseline** (check 8), from the first release `v5.5.5-1`: `tesseract.exe` 5,500,928
bytes (5.2 MB), zip about 8.9 million bytes (8.5 MB). A big jump in a later build means something unexpected
was linked.

`tests\make-tampered-zip.ps1 <zip> <out zip>` makes a copy whose exe differs by one header
byte, with the manifest and JSON hashes updated to match. `verify.ps1 <out zip> -Reproduce`
must fail at check 7: this proves the comparison really uses the shipped exe.

- `build.ps1` maps the repo's `build\` folder to a fixed drive letter (default `T:`,
  change it with `-Drive`) so compiled-in paths are the same on every machine. The letter
  must be free.
- The finished zip is copied to `out\`, and `build.ps1` prints its path, SHA-256 and sizes.
- `BUILDINFO.txt` records the MSVC toolset and Windows SDK versions. To get a bit-identical
  `tesseract.exe` from a release's pin file, build from the release's commit with the same
  MSVC toolset and Windows SDK. (They're recorded, not enforced: other versions still build,
  just not identically.)

## Releasing (maintainer)

Releases are built on the maintainer's Windows laptop, never in CI.

```powershell
.\release.ps1 -Version 5.5.5                     # build, verify -Reproduce, create a DRAFT release
.\release.ps1 -Version 5.5.5 -CheckPublished     # after publishing by hand
```

`release.ps1` needs a clean `main` equal to `origin/main`, and no existing tag or release
`v<version>-<revision>`. It builds, runs `verify.ps1 -Reproduce` on the zip, and checks the
zip's `install.ps1` has the SHA-256 recorded in `tests/installer-check.json`. That file is
the record of the installer test matrix (check 9), which must be run again whenever
`install.ps1` changes. It then writes `SHA256SUMS` and creates a draft release with both
assets. It never publishes.

Before publishing, the maintainer runs a short installer check on the draft's own zip
(upgrade, same-version re-run, uninstall + fresh install) and adds the result to the
draft's notes. If it fails, delete the draft (no tag exists yet) and release the next
revision. Releases are immutable once published.

## Runbook: adding a new Tesseract version

1. Find a recent vcpkg commit whose dependency ports (libpng, libtiff, …) have current
   fixes. Take its full SHA.
2. Run `.\build.ps1 -Version <new> -ComputeSha` to get the SHA-512 of the Tesseract tag
   tarball. Review it (e.g. against vcpkg's own `tesseract` port once it reaches that
   version), then add `versions/<new>.json` with it and the vcpkg SHA.
3. `.\build.ps1 -Version <new>`. If an inherited vcpkg patch no longer applies, the build
   fails: update `templates/ports/tesseract/`. Never skip a failing patch.
4. `.\verify.ps1 <the out\ zip> -Reproduce`, then release.
5. The downstream updates its pin and re-tests.

## Runbook: a vulnerability in a linked library

When a scanner (fed by the zip's `sbom/`) or an advisory flags a library (libpng, libtiff,
libwebp, …) in a released build:

1. Find a vcpkg commit with the fixed port version.
2. In the current version's pin file, update `vcpkg_commit` and bump `revision`.
3. Build, verify (including `-Reproduce`), and release `v<version>-<revision+1>`.
4. The downstream updates its pin.

## Licence

The scripts in this repo are licensed under [Apache-2.0](LICENSE). The binaries in a
release keep their upstream licences; each zip includes them under `licenses/`. All are
permissive (Apache-2.0, BSD, MIT, 0BSD, zlib/libpng/libtiff-style); the reviewed list is
[`licenses-allowlist.json`](licenses-allowlist.json).

`tesseract.exe` statically links libjpeg-turbo, whose IJG licence asks anyone distributing
it to state in their product documentation: **"This software is based in part on the work
of the Independent JPEG Group."**

The test images in `tests/fixtures/` come from Tesseract's test data (Apache-2.0); see
[`tests/fixtures/README.md`](tests/fixtures/README.md).
