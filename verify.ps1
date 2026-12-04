<#
.SYNOPSIS
    Verify a release zip: checks 1-8 of docs/spec/SPEC.md section 9.

.DESCRIPTION
    verify.ps1 <zip> [-Reproduce]

    1. tesseract --version: pinned Tesseract and Leptonica, no libcurl/libarchive.
    2. dumpbin /dependents: only allowlisted Windows system DLLs.
    3. Network and build-date scan: banned imports and API/DLL names (never allowlisted);
       every http(s) string is on url-allowlist.txt; no build date in __DATE__/__TIMESTAMP__ form.
    4. OCR of every image in tests\fixtures plus the zip's test\smoke.png, txt and tsv output.
    5. Licences: every linked port has a licence file and an SBOM, each on
       licenses-allowlist.json with the reviewed hash; same for the tessdata licence.
    6. tessdata hashes match the pin file; MANIFEST.sha256 matches every file;
       tesseract-windows-build.json matches the pin file and MANIFEST.sha256.
    7. -Reproduce only: rebuild from a git worktree of the same commit and compare the
       rebuilt tesseract.exe byte for byte with the one in the zip (SPEC 5.5).
    8. Report exe and zip sizes.

    Check 7 runs only if checks 1-6 pass. Exits 0 if every check run passed, 1 otherwise.
    Uses the pin file, fixtures and allowlists of the checkout it runs from.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$Zip,
    [switch]$Reproduce
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'lib\common.ps1')
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$RepoRoot = $PSScriptRoot
$results = [ordered]@{}   # check number -> $true / $false
$failures = New-Object System.Collections.Generic.List[string]

function Add-Failure([int]$Check, [string]$Message) {
    $failures.Add("check ${Check}: $Message")
    Write-Host "  FAIL: $Message" -ForegroundColor Red
}
function Complete-Check([int]$Check, [string]$Name) {
    $failed = @($failures | Where-Object { $_.StartsWith("check ${Check}:") }).Count -gt 0
    $results["$Check"] = -not $failed
    if ($failed) { Write-Host "Check $Check ($Name): FAILED" -ForegroundColor Red }
    else { Write-Host "Check $Check ($Name): passed" -ForegroundColor Green }
}

# Strings for the scans: Latin-1 (one char per byte) and UTF-16LE at both byte alignments.
function Get-ScanTexts([byte[]]$Bytes) {
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $u0 = [Text.Encoding]::Unicode.GetString($Bytes)
    $u1 = [Text.Encoding]::Unicode.GetString($Bytes, 1, $Bytes.Length - 1)
    return @($latin1.GetString($Bytes), $u0, $u1)
}

$Zip = (Resolve-Path -LiteralPath $Zip).ProviderPath
$zipItem = Get-Item -LiteralPath $Zip
Write-Host "Verifying $Zip"

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('tesseract-verify-' + [guid]::NewGuid().ToString('N'))
$extract = Join-Path $tempRoot 'zip'
$exitCode = 1
try {
    New-Item -ItemType Directory -Force -Path $extract | Out-Null
    [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $extract)
    $exe = Join-Path $extract 'tesseract.exe'
    foreach ($required in 'tesseract.exe', 'tesseract-windows-build.json', 'BUILDINFO.txt', 'MANIFEST.sha256') {
        if (-not (Test-Path -LiteralPath (Join-Path $extract $required) -PathType Leaf)) { throw "The zip has no $required" }
    }

    # The zip's own description, and the pin file it claims to be built from.
    $meta = [IO.File]::ReadAllText((Join-Path $extract 'tesseract-windows-build.json')) | ConvertFrom-Json
    $version = [string]$meta.version
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "tesseract-windows-build.json has an invalid version '$version'" }
    $pinPath = Join-Path $RepoRoot "versions\$version.json"
    if (-not (Test-Path -LiteralPath $pinPath)) { throw "No pin file $pinPath for the zip's version $version" }
    $pin = [IO.File]::ReadAllText($pinPath) | ConvertFrom-Json

    $buildInfo = @{}
    foreach ($line in [IO.File]::ReadAllLines((Join-Path $extract 'BUILDINFO.txt'))) {
        if ($line -eq '') { break }   # the Key: value section ends at the first blank line
        if ($line -match '^([A-Za-z][A-Za-z0-9 -]*): (.*)$') { $buildInfo[$Matches[1]] = $Matches[2] }
    }

    $exeBytes = [IO.File]::ReadAllBytes($exe)
    $scanTexts = Get-ScanTexts $exeBytes
    $dumpbin = Find-MsvcTool 'dumpbin.exe'

    # -------------------------------------------------------------------------------
    Write-Step 'Check 1: tesseract --version'
    $r = Invoke-Captured $exe @('--version') -RemoveEnvironment @('TESSDATA_PREFIX')
    $verText = ($r.StdOut + "`n" + $r.StdErr).Trim()
    Write-Host ($verText -replace '(?m)^', '  ')
    if ($r.ExitCode -ne 0) { Add-Failure 1 "exit code $($r.ExitCode)" }
    $firstLine = ($verText -split "`r?`n")[0].Trim()
    if ($firstLine -cne "tesseract $($pin.tesseract.version)") { Add-Failure 1 "first line is '$firstLine', expected 'tesseract $($pin.tesseract.version)'" }
    if ($verText -notmatch "(?m)^\s*leptonica-$([regex]::Escape($pin.leptonica.version))\b") { Add-Failure 1 "doesn't show leptonica-$($pin.leptonica.version)" }
    if ($verText -match 'libcurl|libarchive') { Add-Failure 1 'mentions libcurl or libarchive' }
    Complete-Check 1 'version'

    # -------------------------------------------------------------------------------
    Write-Step 'Check 2: dumpbin /dependents'
    $allowedDlls = @('KERNEL32.dll', 'USER32.dll', 'GDI32.dll', 'ADVAPI32.dll', 'SHELL32.dll', 'OLE32.dll', 'OLEAUT32.dll',
        'SHLWAPI.dll', 'BCRYPT.dll', 'NTDLL.dll')
    $r = Invoke-Captured $dumpbin @('/nologo', '/dependents', $exe)
    if ($r.ExitCode -ne 0) { throw "dumpbin /dependents failed: $($r.StdErr)" }
    $deps = @(($r.StdOut -split "`r?`n") | Where-Object { $_ -match '^\s+(\S+\.dll)\s*$' } | ForEach-Object { $_.Trim() })
    Write-Host "  Dependencies: $($deps -join ', ')"
    if ($deps.Count -eq 0) { Add-Failure 2 'found no dependencies at all (parsing problem?)' }
    foreach ($d in $deps) {
        if (-not ($allowedDlls | Where-Object { $_ -ieq $d })) { Add-Failure 2 "$d is not an allowed Windows system DLL" }
    }
    Complete-Check 2 'dependents'

    # -------------------------------------------------------------------------------
    Write-Step 'Check 3: network and build-date scan'
    # 3.1 Hard fail, never allowlisted.
    $bannedDlls = @('WS2_32.dll', 'WSOCK32.dll', 'WININET.dll', 'WINHTTP.dll', 'URLMON.dll')
    $bannedApis = @('WSAStartup', 'getaddrinfo', 'gethostbyname', 'InternetOpen', 'InternetConnect', 'HttpOpenRequest',
        'WinHttpOpen', 'WinHttpConnect', 'URLDownloadToFile')
    $r = Invoke-Captured $dumpbin @('/nologo', '/imports', $exe)
    if ($r.ExitCode -ne 0) { throw "dumpbin /imports failed: $($r.StdErr)" }
    $importDlls = @(($r.StdOut -split "`r?`n") | Where-Object { $_ -match '^\s{4}(\S+\.dll)\s*$' } | ForEach-Object { $_.Trim() })
    Write-Host "  Imported DLLs: $($importDlls -join ', ')"
    foreach ($d in $importDlls) {
        if ($bannedDlls | Where-Object { $_ -ieq $d }) { Add-Failure 3 "imports $d" }
    }
    foreach ($name in $bannedDlls + $bannedApis) {
        foreach ($t in $scanTexts) {
            if ($t.IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -ge 0) { Add-Failure 3 "the exe contains the string '$name'"; break }
        }
    }
    # 3.2 Reviewed URL baseline.
    $allowedUrls = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($line in [IO.File]::ReadAllLines((Join-Path $RepoRoot 'url-allowlist.txt'))) {
        if ($line -eq '' -or $line.StartsWith('#')) { continue }
        [void]$allowedUrls.Add($line)
    }
    $found = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($t in $scanTexts) {
        foreach ($m in [regex]::Matches($t, '[\x20-\x7E]{4,}')) {
            if ($m.Value -match '(?i)https?://') { [void]$found.Add($m.Value) }
        }
    }
    Write-Host "  http(s) strings found: $($found.Count), on url-allowlist.txt: $(@($found | Where-Object { $allowedUrls.Contains($_) }).Count)"
    foreach ($s in $found) {
        if (-not $allowedUrls.Contains($s)) { Add-Failure 3 "http(s) string not on url-allowlist.txt: $s" }
    }
    # 3.3 Build dates in __DATE__ ("Dec  4 2026") and __TIMESTAMP__ ("Fri Dec  4") form.
    $inv = [Globalization.CultureInfo]::InvariantCulture
    foreach ($key in 'Build started', 'Build finished') {
        if (-not $buildInfo.ContainsKey($key)) { Add-Failure 3 "BUILDINFO.txt has no '$key' line"; continue }
        $d = [DateTimeOffset]::Parse($buildInfo[$key], $inv).DateTime   # local date as recorded
        $day = $d.Day.ToString($inv).PadLeft(2, ' ')
        $patterns = @("$($d.ToString('MMM', $inv)) $day $($d.ToString('yyyy', $inv))",
            "$($d.ToString('ddd', $inv)) $($d.ToString('MMM', $inv)) $day")
        foreach ($p in $patterns) {
            foreach ($t in $scanTexts) {
                if ($t.Contains($p)) { Add-Failure 3 "the exe contains the build date '$p' ($key)"; break }
            }
        }
        Write-Host "  $key ${d}: no '$($patterns -join "' / '")'"
    }
    Complete-Check 3 'network and build-date scan'

    # -------------------------------------------------------------------------------
    Write-Step 'Check 4: OCR (txt and tsv)'
    $images = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'tests\fixtures') -File |
        Where-Object { $_.Extension -in '.tif', '.png', '.jpg', '.gif', '.webp', '.jp2' } | ForEach-Object { $_.FullName })
    $images += (Join-Path $extract 'test\smoke.png')
    $phrases = @('This is a lot of 12 point text to test the', 'The quick brown dog jumped over the', 'lazy fox')
    $tsvHeader = "level`tpage_num`tblock_num`tpar_num`tline_num`tword_num`tleft`ttop`twidth`theight`tconf`ttext"
    if ($images.Count -lt 9) { Add-Failure 4 "expected 8 fixtures plus smoke.png, found $($images.Count) images" }
    foreach ($img in $images) {
        $label = Split-Path -Leaf $img
        if ($img.StartsWith($extract)) { $label = 'zip:test/smoke.png' }
        # No --tessdata-dir and no TESSDATA_PREFIX: the exe must find tessdata\ next to itself.
        $txt = Invoke-Captured $exe @($img, 'stdout', '-l', 'eng') -RemoveEnvironment @('TESSDATA_PREFIX')
        $tsv = Invoke-Captured $exe @($img, 'stdout', '-l', 'eng', 'tsv') -RemoveEnvironment @('TESSDATA_PREFIX')
        $ok = $true
        if ($txt.ExitCode -ne 0 -or $tsv.ExitCode -ne 0) { Add-Failure 4 "$label exit codes $($txt.ExitCode)/$($tsv.ExitCode): $($txt.StdErr) $($tsv.StdErr)"; continue }
        $flat = ($txt.StdOut -replace '\s+', ' ')
        foreach ($p in $phrases) { if (-not $flat.Contains($p)) { Add-Failure 4 "${label} (txt): missing '$p'"; $ok = $false } }
        $tsvLines = $tsv.StdOut -split "`r?`n"
        if ($tsvLines[0] -cne $tsvHeader) { Add-Failure 4 "${label} (tsv): unexpected header '$($tsvLines[0])'"; $ok = $false }
        $wordRows = @($tsvLines | Where-Object { $_ -match "^5`t1`t\d+`t\d+`t\d+`t\d+`t\d+`t\d+`t\d+`t\d+`t[0-9.]+`tbrown$" })
        if ($wordRows.Count -lt 1) { Add-Failure 4 "${label} (tsv): no word row for 'brown'"; $ok = $false }
        if ($ok) { Write-Host "  $label OK" }
    }
    Complete-Check 4 'OCR'

    # -------------------------------------------------------------------------------
    Write-Step 'Check 5: licences'
    $allow = [IO.File]::ReadAllText((Join-Path $RepoRoot 'licenses-allowlist.json')) | ConvertFrom-Json
    $licDir = Join-Path $extract 'licenses'
    $sbomDir = Join-Path $extract 'sbom'
    $licPorts = @(Get-ChildItem -LiteralPath $licDir -File -Filter '*.txt' | Where-Object { $_.Name -ne 'tessdata.txt' } | ForEach-Object { $_.BaseName } | Sort-Object)
    $sbomPorts = @(Get-ChildItem -LiteralPath $sbomDir -File -Filter '*.spdx.json' | ForEach-Object { $_.Name -replace '\.spdx\.json$', '' } | Sort-Object)
    if ($sbomPorts.Count -eq 0) { Add-Failure 5 'no SBOM files' }
    foreach ($p in $sbomPorts) { if ($licPorts -notcontains $p) { Add-Failure 5 "linked port '$p' has an SBOM but no licence file" } }
    foreach ($p in $licPorts) { if ($sbomPorts -notcontains $p) { Add-Failure 5 "licence file for '$p' but no SBOM" } }
    $allowedPorts = @($allow.ports.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($p in $licPorts) {
        $hash = Get-Sha256 (Join-Path $licDir "$p.txt")
        if ($allowedPorts -notcontains $p) { Add-Failure 5 "port '$p' is not on licenses-allowlist.json (licence file SHA-256 $hash): read it and add it" ; continue }
        $entry = $allow.ports.$p
        if ($entry.sha256 -ne $hash) { Add-Failure 5 "port '$p' licence file changed (SHA-256 $hash, reviewed $($entry.sha256)): read it and update the list" }
        else { Write-Host "  $p : $($entry.license)" }
    }
    foreach ($p in $allowedPorts) { if ($licPorts -notcontains $p) { Write-Host "  note: '$p' is on the allowlist but not in this build" } }
    $tdLic = Join-Path $licDir 'tessdata.txt'
    if (-not (Test-Path -LiteralPath $tdLic)) { Add-Failure 5 'licenses/tessdata.txt missing' }
    elseif ((Get-Sha256 $tdLic) -ne $allow.tessdata.sha256) { Add-Failure 5 "licenses/tessdata.txt changed (SHA-256 $(Get-Sha256 $tdLic))" }
    else { Write-Host "  tessdata : $($allow.tessdata.license)" }
    Complete-Check 5 'licences'

    # -------------------------------------------------------------------------------
    Write-Step 'Check 6: tessdata, MANIFEST.sha256, tesseract-windows-build.json'
    [string[]]$files = Get-RelativeFileList $extract
    $actualHash = @{}
    foreach ($rel in $files) { $actualHash[$rel] = Get-Sha256 (Join-Path $extract $rel) }
    # tessdata vs pin
    $pinned = @{}
    foreach ($p in $pin.tessdata.files.PSObject.Properties) { $pinned["tessdata/$($p.Name)"] = [string]$p.Value }
    $expectTessdata = @($pinned.Keys) + @('tessdata/configs/tsv', 'tessdata/configs/txt')
    foreach ($rel in ($files | Where-Object { $_.StartsWith('tessdata/', [StringComparison]::Ordinal) })) {
        if ($expectTessdata -notcontains $rel) { Add-Failure 6 "unexpected file $rel" }
    }
    foreach ($rel in $expectTessdata) { if (-not $actualHash.ContainsKey($rel)) { Add-Failure 6 "$rel missing" } }
    foreach ($rel in $pinned.Keys) {
        if ($actualHash.ContainsKey($rel) -and $actualHash[$rel] -ne $pinned[$rel]) { Add-Failure 6 "$rel SHA-256 $($actualHash[$rel]) doesn't match the pin $($pinned[$rel])" }
    }
    # MANIFEST
    $manifest = @{}
    foreach ($line in [IO.File]::ReadAllLines((Join-Path $extract 'MANIFEST.sha256'))) {
        if ($line -eq '') { continue }
        if ($line -notmatch '^([0-9a-f]{64})  (\S.*)$') { Add-Failure 6 "bad MANIFEST.sha256 line '$line'"; continue }
        $manifest[$Matches[2]] = $Matches[1]
    }
    foreach ($rel in $files) {
        if ($rel -ceq 'MANIFEST.sha256') { continue }
        if (-not $manifest.ContainsKey($rel)) { Add-Failure 6 "$rel is not in MANIFEST.sha256" }
        elseif ($manifest[$rel] -ne $actualHash[$rel]) { Add-Failure 6 "$rel doesn't match MANIFEST.sha256" }
    }
    foreach ($rel in $manifest.Keys) { if (-not $actualHash.ContainsKey($rel)) { Add-Failure 6 "MANIFEST.sha256 lists $rel, which isn't in the zip" } }
    # tesseract-windows-build.json
    if (-not ($meta.schema -is [int] -or $meta.schema -is [long]) -or $meta.schema -ne 1) { Add-Failure 6 "schema is '$($meta.schema)', expected 1" }
    if ($meta.version -cne [string]$pin.tesseract.version) { Add-Failure 6 "version '$($meta.version)' doesn't match the pin" }
    if (-not ($meta.revision -is [int] -or $meta.revision -is [long]) -or $meta.revision -ne $pin.revision) { Add-Failure 6 "revision '$($meta.revision)' doesn't match the pin ($($pin.revision))" }
    [string[]]$expectInstalled = Select-InstalledFiles ($files | Where-Object { $_ -cne 'tesseract-windows-build.json' })
    $listed = @($meta.files.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($rel in $expectInstalled) { if ($listed -cnotcontains $rel) { Add-Failure 6 "tesseract-windows-build.json doesn't list $rel" } }
    foreach ($rel in $listed) {
        if ($expectInstalled -cnotcontains $rel) { Add-Failure 6 "tesseract-windows-build.json lists $rel, which isn't an installed file in the zip"; continue }
        if ($meta.files.$rel -ne $manifest[$rel]) { Add-Failure 6 "tesseract-windows-build.json hash for $rel differs from MANIFEST.sha256" }
    }
    Write-Host "  $($files.Count) files in the zip, $($listed.Count) installed files listed"
    Complete-Check 6 'tessdata, manifest, json'

    # -------------------------------------------------------------------------------
    Write-Step 'Check 8: sizes'
    $exeSize = (Get-Item -LiteralPath $exe).Length
    $inv = [Globalization.CultureInfo]::InvariantCulture
    Write-Host ([string]::Format($inv, '  tesseract.exe: {0:N0} bytes ({1:N1} MB)', $exeSize, ($exeSize / 1MB)))
    Write-Host ([string]::Format($inv, '  zip:           {0:N0} bytes ({1:N1} MB)', $zipItem.Length, ($zipItem.Length / 1MB)))
    $results['8'] = $true

    # -------------------------------------------------------------------------------
    if ($Reproduce) {
        Write-Step 'Check 7: -Reproduce'
        $earlier = @($results.Keys | Where-Object { -not $results[$_] })
        if ($earlier.Count -gt 0) {
            Add-Failure 7 "not run: checks $($earlier -join ', ') failed"
        }
        else {
            $wt = $null
            $refDir = $null
            try {
                # 1. Clean tree, BUILDINFO commit = HEAD, zip not under a subst drive.
                $status = Get-NativeOutput 'git' @('-C', $RepoRoot, 'status', '--porcelain')
                if ($status) { throw "the git tree isn't clean" }
                $head = ([string](Get-NativeOutput 'git' @('-C', $RepoRoot, 'rev-parse', 'HEAD'))).Trim()
                if ($buildInfo['Repo commit'] -ne $head) { throw "the zip was built from commit '$($buildInfo['Repo commit'])', but HEAD is $head" }
                if ($buildInfo['Repo tree'] -ne 'clean') { throw "the zip was built from a dirty tree ('Repo tree: $($buildInfo['Repo tree'])')" }
                $substDrives = @((Get-NativeOutput 'subst.exe') | ForEach-Object { if ($_ -match '^([A-Za-z]):\\:') { $Matches[1].ToUpperInvariant() } })
                if ($substDrives -contains $Zip.Substring(0, 1).ToUpperInvariant()) { throw "the zip is on a subst drive; use the out\ copy" }
                $drive = $buildInfo['Subst drive']
                if ($drive -notmatch '^[A-Z]:$') { throw "BUILDINFO.txt has no valid 'Subst drive' line" }

                # 2. Reference copy of the shipped exe, before any rebuild.
                $refDir = Join-Path ([IO.Path]::GetTempPath()) ('tesseract-reference-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path $refDir | Out-Null
                $refExe = Join-Path $refDir 'tesseract.exe'
                $za = [IO.Compression.ZipFile]::OpenRead($Zip)
                try {
                    $entry = $za.GetEntry('tesseract.exe')
                    if (-not $entry) { throw 'the zip has no tesseract.exe' }
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $refExe)
                }
                finally { $za.Dispose() }
                $refHash = Get-Sha256 $refExe
                Write-Host "  Reference exe (from the zip): $refHash"

                # 3. Second checkout.
                $wt = Join-Path ([IO.Path]::GetTempPath()) ('tesseract-reproduce-' + [guid]::NewGuid().ToString('N'))
                Invoke-Native 'git' @('-C', $RepoRoot, 'worktree', 'add', '--detach', $wt, 'HEAD')

                # 4. Rebuild there.
                $psExe = (Get-Process -Id $PID).Path
                $ErrorActionPreference = 'Continue'   # the child's stderr must not throw; its exit code decides
                $lines = & $psExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $wt 'build.ps1') -Version $version -Drive $drive.TrimEnd(':') 2>&1 |
                    ForEach-Object { $s = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }; Write-Host $s; $s }
                $rebuildExit = $LASTEXITCODE
                $ErrorActionPreference = 'Stop'
                if ($rebuildExit -ne 0) { throw "the rebuild failed (exit code $rebuildExit)" }
                $zipLine = @($lines | Where-Object { $_ -match '^Zip: (.+)$' }) | Select-Object -Last 1
                if (-not $zipLine) { throw "the rebuild didn't print its zip path" }
                $rebuiltZip = ($zipLine -replace '^Zip: ', '').Trim()
                if (-not $rebuiltZip.StartsWith((Join-Path $wt 'out') + '\', [StringComparison]::OrdinalIgnoreCase)) { throw "the rebuilt zip '$rebuiltZip' isn't in the worktree's out\" }
                $za = [IO.Compression.ZipFile]::OpenRead($rebuiltZip)
                try {
                    $rebuiltExe = Join-Path $refDir 'rebuilt.exe'
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($za.GetEntry('tesseract.exe'), $rebuiltExe)
                }
                finally { $za.Dispose() }

                # 5. Compare byte for byte; the reference must be unchanged.
                $a = [IO.File]::ReadAllBytes($refExe)
                $b = [IO.File]::ReadAllBytes($rebuiltExe)
                $diffs = New-Object System.Collections.Generic.List[int]
                $n = [Math]::Min($a.Length, $b.Length)
                for ($i = 0; $i -lt $n; $i++) { if ($a[$i] -ne $b[$i]) { $diffs.Add($i); if ($diffs.Count -ge 10) { break } } }
                if ((Get-Sha256 $refExe) -ne $refHash) { Add-Failure 7 'the reference exe changed during the check' }
                if ($a.Length -ne $b.Length) { Add-Failure 7 "the rebuilt exe is $($b.Length) bytes, the zip's is $($a.Length) bytes" }
                if ($diffs.Count -gt 0) { Add-Failure 7 ("the rebuilt exe differs from the zip's at byte offsets " + (($diffs | ForEach-Object { '0x{0:X}' -f $_ }) -join ', ')) }
                if ($a.Length -eq $b.Length -and $diffs.Count -eq 0) { Write-Host "  Rebuilt exe is byte-identical ($(Get-Sha256 $rebuiltExe))" }
            }
            catch {
                Add-Failure 7 $_.Exception.Message
            }
            finally {
                if ($wt -and (Test-Path -LiteralPath $wt)) {
                    $ErrorActionPreference = 'Continue'
                    & git -C $RepoRoot worktree remove --force $wt 2>&1 | ForEach-Object { Write-Host $_ }
                    if ($LASTEXITCODE -ne 0) {
                        Write-Warning "Couldn't remove the worktree $wt (a process such as mspdbsrv.exe may still hold files in it). Remove it later with: git worktree remove --force `"$wt`""
                    }
                }
                if ($refDir) { Remove-Item -LiteralPath $refDir -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }
        Complete-Check 7 'reproduce'
    }

    $exitCode = if ($failures.Count -eq 0) { 0 } else { 1 }
}
catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace
    $failures.Add("error: $($_.Exception.Message)")
    $exitCode = 1
}
finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($exitCode -eq 0) {
    $ran = ($results.Keys | ForEach-Object { $_ }) -join ', '
    Write-Host "PASSED: checks $ran" -ForegroundColor Green
}
else {
    $failedChecks = @($results.Keys | Where-Object { -not $results[$_] })
    Write-Host "FAILED$(if ($failedChecks.Count) { ': check ' + ($failedChecks -join ', ') })" -ForegroundColor Red
    foreach ($f in $failures) { Write-Host "  $f" -ForegroundColor Red }
}
exit $exitCode
