<#
.SYNOPSIS
    Build, verify and create a DRAFT GitHub release for versions/<Version>.json
    (docs/spec/SPEC.md section 10). Never publishes.

.DESCRIPTION
    release.ps1 -Version <v>
        1. Requires a clean tree on main, local main equal to origin/main, and no existing
           tag or release v<v>-<revision>.
        2. build.ps1, then verify.ps1 <out\ zip> -Reproduce on the zip build.ps1 printed,
           then checks the zip's install.ps1 against tests/installer-check.json (check 9).
        3. Writes SHA256SUMS next to the zip in out\.
        4. gh release create v<v>-<revision> --draft --target <commit> with both assets.
           No tag is pushed: GitHub creates it when the draft is published.
        5. Stops. The owner runs check 10 on the draft's zip, adds the result to the draft's
           notes, and publishes by hand.

    release.ps1 -Version <v> -CheckPublished
        6. After publishing: downloads the assets fresh, checks the zip against SHA256SUMS,
           and runs gh release verify-asset (the release attestation).

    Needs the GitHub CLI (gh), signed in with rights to create releases on the repo.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [switch]$CheckPublished
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'lib\common.ps1')
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$RepoRoot = $PSScriptRoot
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Version '$Version' isn't of the form <major>.<minor>.<patch>" }
$pinPath = Join-Path $RepoRoot "versions\$Version.json"
if (-not (Test-Path -LiteralPath $pinPath)) { throw "Pin file not found: $pinPath" }
$pin = [IO.File]::ReadAllText($pinPath) | ConvertFrom-Json
$revision = [int]$pin.revision
$tag = "v$Version-$revision"
$zipName = "tesseract-$Version-$revision-win-x64.zip"

$gh = (Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
if (-not $gh) { throw 'The GitHub CLI (gh) is not on PATH.' }
$gh = $gh.Source
$repo = ([string](Get-NativeOutput $gh @('repo', 'view', '--json', 'nameWithOwner', '--jq', '.nameWithOwner'))).Trim()
if (-not $repo) { throw "Can't tell which GitHub repo this checkout belongs to." }

function Test-ReleaseExists([string]$Tag) {
    $ErrorActionPreference = 'Continue'
    & $gh release view $Tag --repo $repo --json tagName 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# ---------------------------------------------------------------------------------------
# -CheckPublished (step 6)
# ---------------------------------------------------------------------------------------
if ($CheckPublished) {
    Write-Step "Checking the published release $tag of $repo"
    $rel = (Get-NativeOutput $gh @('api', "repos/$repo/releases/tags/$tag")) -join "`n" | ConvertFrom-Json
    if ($rel.draft) { throw "$tag is still a draft: publish it first." }
    $immutable = if ($null -ne $rel.PSObject.Properties['immutable']) { $rel.immutable } else { '(not reported)' }
    Write-Host "Published: $($rel.published_at); immutable: $immutable"
    $dl = Join-Path ([IO.Path]::GetTempPath()) ('tesseract-release-check-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dl | Out-Null
    try {
        Invoke-Native $gh @('release', 'download', $tag, '--repo', $repo, '--dir', $dl)
        $zip = Join-Path $dl $zipName
        $sums = Join-Path $dl 'SHA256SUMS'
        foreach ($f in $zip, $sums) { if (-not (Test-Path -LiteralPath $f)) { throw "The release has no $(Split-Path -Leaf $f)" } }
        $expected = $null
        foreach ($line in [IO.File]::ReadAllLines($sums)) {
            if ($line -match '^([0-9a-f]{64})  (.+)$' -and $Matches[2] -ceq $zipName) { $expected = $Matches[1] }
        }
        if (-not $expected) { throw "SHA256SUMS has no line for $zipName" }
        $actual = Get-Sha256 $zip
        if ($actual -ne $expected) { throw "Downloaded $zipName has SHA-256 $actual, SHA256SUMS says $expected" }
        Write-Host "SHA256SUMS: OK ($actual)"
        $local = Join-Path $RepoRoot "out\$zipName"
        if (Test-Path -LiteralPath $local) {
            if ((Get-Sha256 $local) -eq $actual) { Write-Host "Same as the local out\$zipName." }
            else { Write-Warning "The local out\$zipName differs from the released zip (rebuilt since?)." }
        }
        Invoke-Native $gh @('release', 'verify-asset', $tag, $zip, '--repo', $repo)
        Invoke-Native $gh @('release', 'verify', $tag, '--repo', $repo)
    }
    finally {
        Remove-Item -LiteralPath $dl -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Step "${tag}: published, SHA256SUMS and attestation verified"
    exit 0
}

# ---------------------------------------------------------------------------------------
# 1. Preconditions
# ---------------------------------------------------------------------------------------
Write-Step "Release $tag of ${repo}: checking preconditions"
$branch = ([string](Get-NativeOutput 'git' @('-C', $RepoRoot, 'rev-parse', '--abbrev-ref', 'HEAD'))).Trim()
if ($branch -ne 'main') { throw "Releases are made from main (on '$branch')." }
if (Get-NativeOutput 'git' @('-C', $RepoRoot, 'status', '--porcelain')) { throw 'The git tree has uncommitted changes.' }
Invoke-Native 'git' @('-C', $RepoRoot, 'fetch', '--quiet', 'origin', 'main')
$head = ([string](Get-NativeOutput 'git' @('-C', $RepoRoot, 'rev-parse', 'HEAD'))).Trim()
$remote = ([string](Get-NativeOutput 'git' @('-C', $RepoRoot, 'rev-parse', 'origin/main'))).Trim()
if ($head -ne $remote) { throw "Local main ($head) isn't equal to origin/main ($remote): push or pull first, so the released commit is public." }
if (Get-NativeOutput 'git' @('-C', $RepoRoot, 'tag', '--list', $tag)) { throw "Tag $tag exists locally." }
if (Get-NativeOutput 'git' @('-C', $RepoRoot, 'ls-remote', '--tags', 'origin', "refs/tags/$tag")) { throw "Tag $tag exists on GitHub." }
if (Test-ReleaseExists $tag) { throw "A release (or draft) $tag already exists on GitHub." }
$checkPath = Join-Path $RepoRoot 'tests\installer-check.json'
if (-not (Test-Path -LiteralPath $checkPath)) { throw 'tests\installer-check.json is missing: run check 9 first (SPEC section 9).' }
$installerCheck = [IO.File]::ReadAllText($checkPath) | ConvertFrom-Json
if ($installerCheck.result -ne 'passed') { throw "tests\installer-check.json says '$($installerCheck.result)', not 'passed'." }
Write-Host "Commit $head on main = origin/main; no tag or release $tag yet."

# ---------------------------------------------------------------------------------------
# 2. Build, verify with -Reproduce, installer check
# ---------------------------------------------------------------------------------------
$psExe = (Get-Process -Id $PID).Path
Write-Step "build.ps1 -Version $Version"
$ErrorActionPreference = 'Continue'
$lines = & $psExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $RepoRoot 'build.ps1') -Version $Version 2>&1 |
    ForEach-Object { $s = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }; Write-Host $s; $s }
$buildExit = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
if ($buildExit -ne 0) { throw "build.ps1 failed (exit code $buildExit)" }
$zipLine = @($lines | Where-Object { $_ -match '^Zip: (.+)$' }) | Select-Object -Last 1
if (-not $zipLine) { throw "build.ps1 didn't print its zip path" }
$zip = ($zipLine -replace '^Zip: ', '').Trim()
$outDir = (Resolve-Path -LiteralPath (Join-Path $RepoRoot 'out')).ProviderPath
if (-not [string]::Equals((Split-Path -Parent $zip).TrimEnd(''), $outDir.TrimEnd(''), [StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $zip) -cne $zipName) {
    throw "build.ps1 printed '$zip', expected $outDir\$zipName"
}
# From here on only $zip (the out\ copy) is used.

Write-Step "verify.ps1 $zip -Reproduce"
Invoke-Native $psExe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $RepoRoot 'verify.ps1'), $zip, '-Reproduce')

Write-Step 'Installer check (tests\installer-check.json)'
$za = [IO.Compression.ZipFile]::OpenRead($zip)
try {
    $entry = $za.GetEntry('install.ps1')
    if (-not $entry) { throw 'The zip has no install.ps1' }
    $sha = [Security.Cryptography.SHA256]::Create()
    $s = $entry.Open()
    try { $installerHash = (($sha.ComputeHash($s) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $s.Dispose(); $sha.Dispose() }
}
finally { $za.Dispose() }
if ($installerHash -ne $installerCheck.install_ps1_sha256) {
    throw "The zip's install.ps1 has SHA-256 $installerHash, but check 9 was run on $($installerCheck.install_ps1_sha256). Run check 9 on the changed installer first (SPEC section 9)."
}
Write-Host "install.ps1 $installerHash = the installer tested on $($installerCheck.date)."

# ---------------------------------------------------------------------------------------
# 3. SHA256SUMS
# ---------------------------------------------------------------------------------------
$zipHash = Get-Sha256 $zip
$sumsPath = Join-Path $outDir 'SHA256SUMS'
Write-TextFile $sumsPath "$zipHash  $zipName`n"
Write-Host "SHA256SUMS: $zipHash  $zipName"

# ---------------------------------------------------------------------------------------
# 4. Draft release
# ---------------------------------------------------------------------------------------
Write-Step "Creating the draft release $tag"
$za = [IO.Compression.ZipFile]::OpenRead($zip)
try {
    $r = New-Object IO.StreamReader($za.GetEntry('BUILDINFO.txt').Open())
    try { $buildInfo = $r.ReadToEnd() } finally { $r.Dispose() }
}
finally { $za.Dispose() }
$notesPath = Join-Path $outDir "release-notes-$tag.md"
$notes = @"
Tesseract $Version for Windows x64, revision $revision of this repo's build: one static ``tesseract.exe`` (no DLLs, no network capability), ``eng`` + ``osd`` language data, and the developer installer. See the [README](https://github.com/$repo/blob/$head/README.md) to verify the download and install it.

``$zipName`` SHA-256: ``$zipHash``

## Release check (check 10)

_To be filled in by the owner before publishing: exit codes and final-check output of the upgrade, same-version re-run, and uninstall + fresh install from this draft's zip._

## BUILDINFO.txt

``````
$($buildInfo.TrimEnd())
``````
"@
Write-TextFile $notesPath $notes
Invoke-Native $gh @('release', 'create', $tag, '--repo', $repo, '--draft', '--target', $head,
    '--title', "Tesseract $Version (revision $revision)", '--notes-file', $notesPath, $zip, $sumsPath)

# ---------------------------------------------------------------------------------------
# 5. Stop
# ---------------------------------------------------------------------------------------
Write-Step "Draft $tag created; not published"
Write-Host "Zip:        $zip"
Write-Host "SHA-256:    $zipHash"
Write-Host "Notes:      $notesPath"
Write-Host ''
Write-Host 'Next (owner):'
Write-Host "  1. Run check 10 on the draft's own zip: gh release download $tag --repo $repo --dir <empty folder>,"
Write-Host '     check it against the downloaded SHA256SUMS, then upgrade / same-version re-run / -Uninstall + fresh install.'
Write-Host "  2. Add the result to the draft's notes, review the draft, and publish it by hand on GitHub."
Write-Host "     If check 10 fails: delete the draft (no tag exists yet), fix, and release the next revision."
Write-Host "  3. After publishing: .\release.ps1 -Version $Version -CheckPublished"
