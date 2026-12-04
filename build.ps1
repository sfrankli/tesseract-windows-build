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
    7. Packages the zip (SPEC section 6), copies it to out\ and runs verify.ps1 on that copy.
    8. Prints the zip's out\ path ("Zip: <path>"), SHA-256 and sizes.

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

. (Join-Path $PSScriptRoot 'lib\common.ps1')
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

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

# This repo's commit, recorded in BUILDINFO.txt (verify.ps1 -Reproduce rebuilds from it).
$repoCommit = ([string](Get-NativeOutput 'git' @('-C', $RepoRoot, 'rev-parse', 'HEAD'))).Trim()
$repoStatus = Get-NativeOutput 'git' @('-C', $RepoRoot, 'status', '--porcelain')
$repoTree = if ($repoStatus) { 'dirty' } else { 'clean' }
if ($repoTree -eq 'dirty') {
    Write-Warning 'The git tree has uncommitted changes: BUILDINFO.txt will say "Repo tree: dirty", and verify.ps1 -Reproduce will refuse this zip.'
}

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
    $ErrorActionPreference = 'Continue'
    $headOut = & git -C $VcpkgRoot rev-parse --verify --quiet 'HEAD^{commit}' 2>$null
    $ErrorActionPreference = 'Stop'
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
    $buildStart = [DateTimeOffset]::Now   # recorded for the __DATE__/__TIMESTAMP__ scan (SPEC 5.5)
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
    $buildEnd = [DateTimeOffset]::Now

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
    # The language data's licence, from the same commit. Its hash is checked against
    # licenses-allowlist.json by verify.ps1 (check 5).
    $tdLicense = Join-Path $WorkDir 'tessdata-LICENSE.txt'
    Invoke-WebRequest -Uri "https://raw.githubusercontent.com/$tdRepo/$tdCommit/LICENSE" -OutFile $tdLicense -UseBasicParsing

    # -----------------------------------------------------------------------------------
    # 7. Package
    # -----------------------------------------------------------------------------------
    $zipName = "tesseract-$tessVersion-$revision-win-x64.zip"
    Write-Step "Packaging $zipName"
    $stage = Join-Path $WorkDir 'package'
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    function Copy-ToStage([string]$From, [string]$RelPath) {
        if (-not (Test-Path -LiteralPath $From -PathType Leaf)) { throw "Packaging: $From is missing" }
        $dest = Join-Path $stage $RelPath
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
        Copy-Item -LiteralPath $From -Destination $dest
    }

    Copy-ToStage $exe 'tesseract.exe'
    foreach ($name in $tdFiles.Keys) { Copy-ToStage (Join-Path $tessdataDir $name) "tessdata\$name" }
    foreach ($cfg in 'txt', 'tsv') { Copy-ToStage (Join-Path $tripletRoot "share\tessdata\configs\$cfg") "tessdata\configs\$cfg" }
    Copy-ToStage (Join-Path $RepoRoot 'install.ps1') 'install.ps1'
    Copy-ToStage (Join-Path $RepoRoot 'tests\fixtures\phototest.png') 'test\smoke.png'
    Copy-ToStage $tdLicense 'licenses\tessdata.txt'

    $ports = Get-InstalledPorts (Join-Path $installRoot 'vcpkg\status') $Triplet
    foreach ($port in $ports.Keys) {
        if (Test-HelperPort $port) { continue }
        $share = Join-Path $tripletRoot "share\$port"
        $copyright = Join-Path $share 'copyright'
        if (-not (Test-Path -LiteralPath $copyright -PathType Leaf)) { throw "Linked port '$port' has no copyright file ($copyright)" }
        Copy-ToStage $copyright "licenses\$port.txt"
        Copy-ToStage (Join-Path $share 'vcpkg.spdx.json') "sbom\$port.spdx.json"
    }

    # BUILDINFO.txt: for people. verify.ps1 reads the "Key: value" lines of the first section.
    $cmakeCache = Join-Path $VcpkgRoot "buildtrees\tesseract\$Triplet-rel\CMakeCache.txt"
    $cache = @{}
    foreach ($line in [IO.File]::ReadAllLines($cmakeCache)) {
        if ($line -match '^([A-Za-z0-9_]+):[A-Z]+=(.*)$') { $cache[$Matches[1]] = $Matches[2] }
    }
    $clPath = $cache['CMAKE_CXX_COMPILER']
    if ($clPath -notmatch '/VC/Tools/MSVC/([0-9.]+)/') { throw "Can't read the MSVC toolset from $clPath" }
    $msvcToolset = $Matches[1]
    if ($cache['CMAKE_RC_COMPILER'] -notmatch '/Windows Kits/10/bin/([0-9.]+)/') { throw "Can't read the Windows SDK from CMAKE_RC_COMPILER" }
    $windowsSdk = $Matches[1]
    $clBanner = (Invoke-Captured $clPath @()).StdErr -split "`r?`n" | Where-Object { $_ -match 'Compiler Version' } | Select-Object -First 1
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vsInfo = (Get-NativeOutput $vswhere @('-path', $clPath, '-format', 'json', '-utf8')) -join "`n" | ConvertFrom-Json
    $vsInfo = @($vsInfo)[0]
    $ninjaVersion = ([string](Get-NativeOutput $cache['CMAKE_MAKE_PROGRAM'] @('--version'))).Trim()
    $abiInfo = [IO.File]::ReadAllLines((Join-Path $tripletRoot 'share\tesseract\vcpkg_abi_info.txt'))
    $cmakeVersion = (($abiInfo | Where-Object { $_ -like 'cmake *' } | Select-Object -First 1) -replace '^cmake ', '')

    $nl = "`r`n"
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("tesseract-windows-build $tessVersion-$revision$nl")
    [void]$sb.Append("Tesseract: $tessVersion$nl")
    [void]$sb.Append("Revision: $revision$nl")
    [void]$sb.Append("Leptonica: $leptBuilt$nl")
    [void]$sb.Append("Repo commit: $repoCommit$nl")
    [void]$sb.Append("Repo tree: $repoTree$nl")
    [void]$sb.Append("vcpkg commit: $vcpkgCommit$nl")
    [void]$sb.Append("vcpkg tool: $vcpkgToolVersion$nl")
    [void]$sb.Append("Visual Studio: $($vsInfo.displayName) $($vsInfo.installationVersion)$nl")
    [void]$sb.Append("MSVC toolset: $msvcToolset$nl")
    [void]$sb.Append("MSVC compiler: $clBanner$nl")
    [void]$sb.Append("Windows SDK: $windowsSdk$nl")
    [void]$sb.Append("CMake: $cmakeVersion$nl")
    [void]$sb.Append("Ninja: $ninjaVersion$nl")
    [void]$sb.Append("Triplet: $Triplet$nl")
    [void]$sb.Append("Subst drive: ${Drive}:$nl")
    [void]$sb.Append("Build started: $($buildStart.ToString('yyyy-MM-ddTHH:mm:sszzz', [Globalization.CultureInfo]::InvariantCulture))$nl")
    [void]$sb.Append("Build finished: $($buildEnd.ToString('yyyy-MM-ddTHH:mm:sszzz', [Globalization.CultureInfo]::InvariantCulture))$nl")
    [void]$sb.Append("$nl[vcpkg ports installed: version, features]$nl")
    foreach ($port in $ports.Keys) {
        $features = @('core') + @($ports[$port].Features)
        $kind = if (Test-HelperPort $port) { ' (build helper, not linked)' } else { '' }
        [void]$sb.Append("$port $($ports[$port].Version) [$($features -join ',')]$kind$nl")
    }
    [void]$sb.Append("$nl[Tesseract CMake options (from CMakeCache.txt)]$nl")
    foreach ($key in 'CMAKE_BUILD_TYPE', 'BUILD_SHARED_LIBS', 'GRAPHICS_DISABLED', 'OPENMP_BUILD', 'BUILD_TESTS', 'ENABLE_NATIVE',
        'BUILD_TRAINING_TOOLS', 'DISABLE_CURL', 'DISABLE_ARCHIVE', 'DISABLE_TIFF', 'INSTALL_CONFIGS', 'DISABLED_LEGACY_ENGINE',
        'FAST_FLOAT', 'ENABLE_LTO', 'CMAKE_CXX_FLAGS', 'CMAKE_CXX_FLAGS_RELEASE', 'CMAKE_C_FLAGS', 'CMAKE_EXE_LINKER_FLAGS',
        'CMAKE_EXE_LINKER_FLAGS_RELEASE') {
        $value = if ($cache.ContainsKey($key)) { $cache[$key] } else { '(not set)' }
        [void]$sb.Append("$key=$value$nl")
    }
    [void]$sb.Append("$nl[Pin file versions/$Version.json]$nl")
    [void]$sb.Append(($pinText.Trim() -replace "`r?`n", $nl) + $nl)
    [void]$sb.Append("$nl[Triplet triplets/$Triplet.cmake]$nl")
    [void]$sb.Append(([IO.File]::ReadAllText((Join-Path $RepoRoot "triplets\$Triplet.cmake")).Trim() -replace "`r?`n", $nl) + $nl)
    Write-TextFile (Join-Path $stage 'BUILDINFO.txt') $sb.ToString()

    # tesseract-windows-build.json (SPEC 6.1): every installed file except itself.
    [string[]]$allFiles = Get-RelativeFileList $stage
    [string[]]$installed = Select-InstalledFiles $allFiles
    $entries = foreach ($rel in $installed) {
        '    ' + (ConvertTo-JsonStringLiteral $rel) + ': ' + (ConvertTo-JsonStringLiteral (Get-Sha256 (Join-Path $stage $rel)))
    }
    $json = "{`n" +
    "  `"schema`": 1,`n" +
    "  `"version`": $(ConvertTo-JsonStringLiteral $tessVersion),`n" +
    "  `"revision`": $revision,`n" +
    "  `"files`": {`n" + ($entries -join ",`n") + "`n  }`n}`n"
    Write-TextFile (Join-Path $stage 'tesseract-windows-build.json') $json

    # MANIFEST.sha256: every other file in the zip, sha256sum format.
    [string[]]$allFiles = Get-RelativeFileList $stage
    $manifest = foreach ($rel in $allFiles) { "$(Get-Sha256 (Join-Path $stage $rel))  $rel" }
    Write-TextFile (Join-Path $stage 'MANIFEST.sha256') (($manifest -join "`n") + "`n")

    # Zip with forward-slash entry names, files in sorted order.
    $zipPath = Join-Path $WorkDir $zipName
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    [string[]]$allFiles = Get-RelativeFileList $stage
    $zipStream = [IO.File]::Open($zipPath, [IO.FileMode]::CreateNew)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($zipStream, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($rel in $allFiles) {
                [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, (Join-Path $stage $rel), $rel, [System.IO.Compression.CompressionLevel]::Optimal)
            }
        }
        finally { $archive.Dispose() }
    }
    finally { $zipStream.Dispose() }

    # Copy to out\ in this checkout (a real path, not under the subst drive).
    $outDir = Join-Path $RepoRoot 'out'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $outZip = Join-Path ((Resolve-Path -LiteralPath $outDir).ProviderPath) $zipName
    Copy-Item -LiteralPath $zipPath -Destination $outZip -Force

    Write-Step "verify.ps1 $outZip"
    $psExe = (Get-Process -Id $PID).Path
    Invoke-Native $psExe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $RepoRoot 'verify.ps1'), $outZip)

    # -----------------------------------------------------------------------------------
    # 8. Report
    # -----------------------------------------------------------------------------------
    Write-Step 'Done'
    Write-Host "Zip: $outZip"
    Write-Host "Zip SHA-256: $(Get-Sha256 $outZip)"
    Write-Host "Zip size: $((Get-Item -LiteralPath $outZip).Length) bytes"
    Write-Host "tesseract.exe size: $((Get-Item -LiteralPath $exe).Length) bytes"
}
finally {
    if ($mapped) {
        Write-Host ''
        Write-Host "Removing the ${Drive}: mapping"
        $ErrorActionPreference = 'Continue'
        & subst.exe "${Drive}:" /D 2>&1 | ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0) { Write-Warning "Couldn't remove the ${Drive}: mapping; run 'subst ${Drive}: /D' by hand." }
    }
}
