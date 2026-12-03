<#
.SYNOPSIS
    Build a static, self-contained tesseract.exe for Windows x64 from versions/<Version>.json.

.DESCRIPTION
    See docs/spec/SPEC.md section 5.4. Runs under Windows PowerShell 5.1 and PowerShell 7.

    1. Reads and checks versions/<Version>.json.
    2. Maps the repo's build\ folder to a fixed drive letter (default T:) with subst, so
       compiled-in paths are the same on every machine and checkout. The mapping is removed
       on exit, including on failure.
    3. Clones vcpkg into <drive>\vcpkg at the pinned commit and bootstraps it.
    4. Generates the overlay port (from templates\ports\tesseract), the manifest and
       vcpkg-configuration.json under <drive>\<Version>\.
    5. Runs vcpkg install with the custom triplet and binary caching off.
    6. Downloads the pinned tessdata files and checks their SHA-256s.
    (7-8. Packaging and verification: not implemented yet, task T3.)

.PARAMETER Version
    Tesseract version; versions/<Version>.json must exist (unless -ComputeSha).

.PARAMETER Drive
    Drive letter for the subst mapping. Default T. Must be free, or already mapped to this
    checkout's build\ folder.

.PARAMETER ComputeSha
    Download the Tesseract tag tarball, print its SHA-512 and stop. Review the hash before
    putting it in the pin file: the build never trusts a hash it computed itself.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Drive = 'T',
    [switch]$ComputeSha
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is very slow with a progress bar in 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$Triplet = 'x64-windows-static-release'

function Write-Step([string]$Message) {
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

# Runs a native program and throws on a non-zero exit code (native programs never throw).
function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int[]]$AllowedExitCodes = @(0)
    )
    Write-Host "> $FilePath $($ArgumentList -join ' ')" -ForegroundColor DarkGray
    & $FilePath @ArgumentList
    $code = $LASTEXITCODE
    if ($AllowedExitCodes -notcontains $code) {
        throw "'$FilePath $($ArgumentList -join ' ')' failed with exit code $code"
    }
}

# Runs a native program and returns its stdout lines; throws on a non-zero exit code.
function Get-NativeOutput {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @()
    )
    $out = & $FilePath @ArgumentList
    if ($LASTEXITCODE -ne 0) {
        throw "'$FilePath $($ArgumentList -join ' ')' failed with exit code $LASTEXITCODE"
    }
    return $out
}

function Get-TarballUrl([string]$Ver) {
    # The same URL vcpkg_from_github downloads for REPO tesseract-ocr/tesseract REF <version>.
    return "https://github.com/tesseract-ocr/tesseract/archive/$Ver.tar.gz"
}

if ($Version -notmatch '^\d+\.\d+\.\d+$') {
    throw "Version '$Version' isn't of the form <major>.<minor>.<patch>"
}

$RepoRoot = $PSScriptRoot

# ---------------------------------------------------------------------------------------
# -ComputeSha: print the tag tarball's SHA-512 and stop.
# ---------------------------------------------------------------------------------------
if ($ComputeSha) {
    $url = Get-TarballUrl $Version
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("tesseract-$Version-" + [guid]::NewGuid().ToString('N') + '.tar.gz')
    try {
        Write-Step "Downloading $url"
        Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
        $sha = (Get-FileHash -Path $tmp -Algorithm SHA512).Hash.ToLowerInvariant()
        $size = (Get-Item $tmp).Length
        Write-Host ''
        Write-Host "URL:     $url"
        Write-Host "Size:    $size bytes"
        Write-Host "SHA-512: $sha"
        Write-Host ''
        Write-Host 'Review this hash (e.g. against vcpkg''s own tesseract port once it reaches this version)'
        Write-Host "before putting it in versions\$Version.json."
    }
    finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    exit 0
}

# ---------------------------------------------------------------------------------------
# 1. Pin file
# ---------------------------------------------------------------------------------------
Write-Step "Reading versions\$Version.json"
$pinPath = Join-Path $RepoRoot "versions\$Version.json"
if (-not (Test-Path -LiteralPath $pinPath -PathType Leaf)) {
    throw "Pin file not found: $pinPath"
}
$pinText = [IO.File]::ReadAllText($pinPath)
$pin = $pinText | ConvertFrom-Json

function Get-PinField([object]$Object, [string]$Path) {
    $value = $Object
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $value -or -not ($value.PSObject.Properties.Name -contains $part)) {
            throw "Pin file field '$Path' is missing"
        }
        $value = $value.$part
    }
    if ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) {
        throw "Pin file field '$Path' is empty"
    }
    return $value
}
function Assert-Match([string]$Name, [string]$Value, [string]$Pattern) {
    if ($Value -cnotmatch $Pattern) { throw "Pin file field '$Name' = '$Value' doesn't match $Pattern" }
}

$tessVersion = [string](Get-PinField $pin 'tesseract.version')
$tessSha512 = [string](Get-PinField $pin 'tesseract.sha512')
$leptVersion = [string](Get-PinField $pin 'leptonica.version')
$vcpkgCommit = [string](Get-PinField $pin 'vcpkg_commit')
$tdRepo = [string](Get-PinField $pin 'tessdata.repo')
$tdCommit = [string](Get-PinField $pin 'tessdata.commit')
$tdFilesObj = Get-PinField $pin 'tessdata.files'
$revision = Get-PinField $pin 'revision'

if ($tessVersion -ne $Version) { throw "Pin file tesseract.version is '$tessVersion', expected '$Version'" }
Assert-Match 'tesseract.sha512' $tessSha512 '^[0-9a-f]{128}$'
Assert-Match 'leptonica.version' $leptVersion '^\d+\.\d+\.\d+$'
Assert-Match 'vcpkg_commit' $vcpkgCommit '^[0-9a-f]{40}$'
Assert-Match 'tessdata.repo' $tdRepo '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
Assert-Match 'tessdata.commit' $tdCommit '^[0-9a-f]{40}$'
if (-not ($revision -is [int] -or $revision -is [long]) -or $revision -lt 1) {
    throw "Pin file field 'revision' must be an integer >= 1 (got '$revision')"
}
$tdFiles = [ordered]@{}
foreach ($p in $tdFilesObj.PSObject.Properties) {
    Assert-Match "tessdata.files.$($p.Name)" ([string]$p.Value) '^[0-9a-f]{64}$'
    if ($p.Name -notmatch '^[A-Za-z0-9_.-]+\.traineddata$') { throw "Unexpected tessdata file name '$($p.Name)'" }
    $tdFiles[$p.Name] = [string]$p.Value
}
if ($tdFiles.Count -eq 0) { throw "Pin file field 'tessdata.files' is empty" }

Write-Host "Tesseract $tessVersion (revision $revision), Leptonica $leptVersion, vcpkg $vcpkgCommit"

# ---------------------------------------------------------------------------------------
# 2. subst drive
# ---------------------------------------------------------------------------------------
$Drive = $Drive.TrimEnd(':', '\').ToUpperInvariant()
if ($Drive -notmatch '^[A-Z]$') { throw "-Drive must be a single letter (got '$Drive')" }
$DriveRoot = "${Drive}:\"
$BuildDir = Join-Path $RepoRoot 'build'
New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null
$BuildDir = (Resolve-Path -LiteralPath $BuildDir).ProviderPath.TrimEnd('\')

function Get-SubstTarget([string]$Letter) {
    # `subst` prints lines like "T:\: => C:\path". Returns the target, or $null if not a subst drive.
    foreach ($line in (Get-NativeOutput 'subst.exe')) {
        if ($line -match '^([A-Za-z]):\\: => (.+)$' -and $Matches[1].ToUpperInvariant() -eq $Letter) {
            return $Matches[2].TrimEnd('\')
        }
    }
    return $null
}

$substTarget = Get-SubstTarget $Drive
$driveInUse = [IO.Directory]::Exists($DriveRoot) -or ([IO.DriveInfo]::GetDrives() | Where-Object { $_.Name -eq $DriveRoot })
if ($substTarget) {
    if ($substTarget -ne $BuildDir) {
        throw "Drive ${Drive}: is already mapped to '$substTarget' (by subst). Choose another letter with -Drive, or remove the mapping with 'subst ${Drive}: /D'."
    }
    Write-Host "${Drive}: is already mapped to $BuildDir (left over from an earlier run); reusing it."
}
elseif ($driveInUse) {
    throw "Drive ${Drive}: is in use. Choose a free letter with -Drive."
}

$mapped = $false
try {
    if (-not $substTarget) {
        Write-Step "Mapping ${Drive}: to $BuildDir"
        Invoke-Native 'subst.exe' @("${Drive}:", $BuildDir)
    }
    $mapped = $true

    $VcpkgRoot = "${Drive}:\vcpkg"
    $WorkDir = "${Drive}:\$Version"
    $VcpkgExe = Join-Path $VcpkgRoot 'vcpkg.exe'

    # Keep the machine's own vcpkg settings out of this build.
    foreach ($name in 'VCPKG_ROOT', 'VCPKG_DEFAULT_TRIPLET', 'VCPKG_DEFAULT_HOST_TRIPLET', 'VCPKG_OVERLAY_PORTS',
        'VCPKG_OVERLAY_TRIPLETS', 'VCPKG_FEATURE_FLAGS', 'VCPKG_KEEP_ENV_VARS', 'VCPKG_DOWNLOADS',
        'VCPKG_INSTALLED_DIR', 'VCPKG_FORCE_SYSTEM_BINARIES', 'X_VCPKG_ASSET_SOURCES') {
        Remove-Item -Path "Env:\$name" -ErrorAction SilentlyContinue
    }
    $env:VCPKG_ROOT = $VcpkgRoot
    $env:VCPKG_BINARY_SOURCES = 'clear'      # binary caching off: every build compiles everything
    $env:VCPKG_DISABLE_METRICS = '1'

    # -----------------------------------------------------------------------------------
    # 3. vcpkg at the pinned commit
    # -----------------------------------------------------------------------------------
    Write-Step "vcpkg at $vcpkgCommit"
    if (-not (Test-Path -LiteralPath (Join-Path $VcpkgRoot '.git'))) {
        if (Test-Path -LiteralPath $VcpkgRoot) { Remove-Item -LiteralPath $VcpkgRoot -Recurse -Force }
        Invoke-Native 'git' @('init', '--quiet', $VcpkgRoot)
        Invoke-Native 'git' @('-C', $VcpkgRoot, 'remote', 'add', 'origin', 'https://github.com/microsoft/vcpkg.git')
    }
    $head = $null
    $headOut = & git -C $VcpkgRoot rev-parse --verify --quiet 'HEAD^{commit}'
    if ($LASTEXITCODE -eq 0) { $head = ([string]$headOut).Trim() }
    if ($head -ne $vcpkgCommit) {
        Invoke-Native 'git' @('-C', $VcpkgRoot, 'fetch', '--quiet', '--depth', '1', 'origin', $vcpkgCommit)
        Invoke-Native 'git' @('-C', $VcpkgRoot, 'checkout', '--quiet', '--force', '--detach', $vcpkgCommit)
    }
    # Undo any local change to tracked files (buildtrees, downloads etc. are gitignored by vcpkg).
    Invoke-Native 'git' @('-C', $VcpkgRoot, 'reset', '--quiet', '--hard', $vcpkgCommit)
    $head = ([string](Get-NativeOutput 'git' @('-C', $VcpkgRoot, 'rev-parse', 'HEAD'))).Trim()
    if ($head -ne $vcpkgCommit) { throw "vcpkg checkout is at $head, expected $vcpkgCommit" }

    # bootstrap-vcpkg downloads the vcpkg tool version (and SHA) that this vcpkg commit pins.
    Invoke-Native 'cmd.exe' @('/d', '/c', (Join-Path $VcpkgRoot 'bootstrap-vcpkg.bat'), '-disableMetrics')
    $vcpkgToolVersion = ((Get-NativeOutput $VcpkgExe @('version')) | Select-Object -First 1)
    Write-Host $vcpkgToolVersion

    # -----------------------------------------------------------------------------------
    # 4. Overlay port, triplet, manifest
    # -----------------------------------------------------------------------------------
    Write-Step "Generating the overlay port and manifest in $WorkDir"
    if (Test-Path -LiteralPath $WorkDir) { Remove-Item -LiteralPath $WorkDir -Recurse -Force }
    $portDir = Join-Path $WorkDir 'ports\tesseract'
    $tripletDir = Join-Path $WorkDir 'triplets'
    New-Item -ItemType Directory -Force -Path $portDir, $tripletDir | Out-Null

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'templates\ports\tesseract') -File) {
        $text = [IO.File]::ReadAllText($file.FullName)
        $text = $text.Replace('@TESSERACT_VERSION@', $tessVersion).Replace('@TESSERACT_SHA512@', $tessSha512)
        if ($text -match '@TESSERACT_[A-Z0-9_]+@') { throw "Unfilled placeholder $($Matches[0]) in template $($file.Name)" }
        [IO.File]::WriteAllText((Join-Path $portDir $file.Name), $text, $utf8NoBom)
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot "triplets\$Triplet.cmake") -Destination $tripletDir

    $manifest = [ordered]@{
        'name'             = 'tesseract-windows-build'
        'version-string'   = "$tessVersion-$revision"
        'builtin-baseline' = $vcpkgCommit
        'dependencies'     = @([ordered]@{ 'name' = 'tesseract'; 'default-features' = $false })
    }
    $config = [ordered]@{
        'overlay-ports'    = @('./ports')
        'overlay-triplets' = @('./triplets')
    }
    [IO.File]::WriteAllText((Join-Path $WorkDir 'vcpkg.json'), ($manifest | ConvertTo-Json -Depth 5), $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $WorkDir 'vcpkg-configuration.json'), ($config | ConvertTo-Json -Depth 5), $utf8NoBom)

    # -----------------------------------------------------------------------------------
    # 5. vcpkg install
    # -----------------------------------------------------------------------------------
    Write-Step 'vcpkg install (binary caching off)'
    $installRoot = Join-Path $WorkDir 'installed'
    Push-Location -LiteralPath $WorkDir
    try {
        Invoke-Native $VcpkgExe @(
            'install',
            "--triplet=$Triplet",
            "--host-triplet=$Triplet",
            "--x-manifest-root=$WorkDir",
            "--x-install-root=$installRoot",
            '--binarysource=clear'
        )
    }
    finally {
        Pop-Location
    }

    $tripletRoot = Join-Path $installRoot $Triplet
    $exe = Join-Path $tripletRoot 'tools\tesseract\tesseract.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Build finished but $exe is missing" }

    # The pinned vcpkg commit must provide the pinned Leptonica.
    $leptJson = Join-Path $tripletRoot 'share\leptonica\vcpkg.spdx.json'
    $leptSpdx = [IO.File]::ReadAllText($leptJson) | ConvertFrom-Json
    $leptBuilt = ($leptSpdx.packages | Where-Object { $_.name -eq 'leptonica' } | Select-Object -First 1).versionInfo
    if ($leptBuilt -notmatch "^$([regex]::Escape($leptVersion))(#\d+)?$") {
        throw "vcpkg built Leptonica '$leptBuilt', but the pin file says $leptVersion"
    }

    # -----------------------------------------------------------------------------------
    # 6. tessdata
    # -----------------------------------------------------------------------------------
    Write-Step "Downloading tessdata from $tdRepo@$tdCommit"
    $tessdataDir = Join-Path $WorkDir 'tessdata'
    New-Item -ItemType Directory -Force -Path $tessdataDir | Out-Null
    foreach ($name in $tdFiles.Keys) {
        $url = "https://raw.githubusercontent.com/$tdRepo/$tdCommit/$name"
        $dest = Join-Path $tessdataDir $name
        Write-Host "> $url"
        Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
        $actual = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $tdFiles[$name]) {
            Remove-Item -LiteralPath $dest -Force
            throw "$name has SHA-256 $actual, the pin file says $($tdFiles[$name])"
        }
        Write-Host "  $name OK ($actual)"
    }

    # -----------------------------------------------------------------------------------
    # 7-8. Packaging and verify.ps1: task T3.
    # -----------------------------------------------------------------------------------
    Write-Step 'Built'
    Invoke-Native $exe @('--version')
    $realExe = $exe.Replace("${Drive}:\", "$BuildDir\")
    $realTessdata = $tessdataDir.Replace("${Drive}:\", "$BuildDir\")
    Write-Host ''
    Write-Host "tesseract.exe: $realExe"
    Write-Host "  SHA-256: $((Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant())"
    Write-Host "  Size:    $((Get-Item -LiteralPath $exe).Length) bytes"
    Write-Host "tessdata:      $realTessdata"
    Write-Host ''
    Write-Host 'Packaging into a zip is not implemented yet (task T3).' -ForegroundColor Yellow
}
finally {
    if ($mapped) {
        Write-Host ''
        Write-Host "Removing the ${Drive}: mapping"
        & subst.exe "${Drive}:" /D
        if ($LASTEXITCODE -ne 0) { Write-Warning "Couldn't remove the ${Drive}: mapping; run 'subst ${Drive}: /D' by hand." }
    }
}
