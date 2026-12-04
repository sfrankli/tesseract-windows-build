<#
.SYNOPSIS
    Install this Tesseract build into C:\Program Files\Tesseract-OCR, replacing an older
    Tesseract; or uninstall it.

.DESCRIPTION
    install.ps1 [-Yes] [-Uninstall]

    Run from the unzipped release folder, in an elevated (Run as administrator) PowerShell
    window. Windows PowerShell 5.1 or PowerShell 7. Design: docs/spec/SPEC.md section 7.

    Install: checks the zip against MANIFEST.sha256, finds what is installed (an earlier
    build of this repo, UB Mannheim's installer, UB Mannheim via Chocolatey), shows it and
    asks before changing anything; removes the old install, copies the files, checks their
    hashes, writes the tesseract-windows-build.json marker, adds the folder to the machine
    PATH, then checks the result with a fresh PATH.

    Uninstall: removes only the files listed in the marker, and the machine-PATH entry.
    Works from the zip or from the installed copy:
        C:\Program Files\Tesseract-OCR\install.ps1 -Uninstall

    Exit codes: 0 done; 1 couldn't run (never set by this script); 2 not elevated;
    3 declined; 4 zip damaged; 5 tesseract.exe in use; 6 removing the previous install
    failed; 9 other error; 10 final check failed.

.PARAMETER Yes
    Answer yes to the prompt.

.PARAMETER Uninstall
    Remove this build instead of installing it.
#>
[CmdletBinding()]
param(
    [switch]$Yes,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

# Fallback: any error that escapes the try/catch below still exits 9, never 1.
trap {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 9
}

$InstallDir = 'C:\Program Files\Tesseract-OCR'
$MarkerName = 'tesseract-windows-build.json'
$KnownSchema = 1
$MachineEnvKey = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'

# ---------------------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------------------

# Stops the script with a specific exit code (handled by the top-level catch).
function Stop-Install([int]$Code, [string]$Message) {
    $ex = New-Object System.Exception $Message
    $ex.Data['ExitCode'] = $Code
    throw $ex
}

function Write-Info([string]$Message) { Write-Host $Message }
function Write-Heading([string]$Message) { Write-Host ''; Write-Host $Message -ForegroundColor Cyan }
function Write-Warn([string]$Message) { Write-Host "WARNING: $Message" -ForegroundColor Yellow }

function Quote-Arg([string]$Arg) {
    if ($Arg.Length -gt 0 -and $Arg -notmatch '[\s"]') { return $Arg }
    return '"' + ($Arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

# The one way this script runs a native program. Waits for it to exit, captures its output,
# and throws unless the exit code is in $AllowedExitCodes. $Arguments is the raw command
# line (the NSIS _?= switch must not be quoted). $Environment, if given, replaces the
# child's environment entirely.
function Invoke-Program {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Arguments = '',
        [int[]]$AllowedExitCodes = @(0),
        [System.Collections.IDictionary]$Environment,
        [string]$WorkingDirectory
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    if ($null -ne $Environment) {
        $psi.EnvironmentVariables.Clear()
        foreach ($k in $Environment.Keys) { $psi.EnvironmentVariables[[string]$k] = [string]$Environment[$k] }
    }
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEndAsync()
    $stderr = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $result = @{ ExitCode = $p.ExitCode; StdOut = $stdout.Result; StdErr = $stderr.Result }
    if ($AllowedExitCodes -notcontains $result.ExitCode) {
        $detail = ($result.StdErr + "`n" + $result.StdOut).Trim()
        throw "'$FilePath $Arguments' exited with code $($result.ExitCode)$(if ($detail) { ": $detail" })"
    }
    return $result
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# A full, normalised folder path for comparisons (no trailing backslash).
function Get-NormalPath([string]$Path) {
    return [IO.Path]::GetFullPath($Path.Trim().Trim('"')).TrimEnd('\')
}
function Test-SamePath([string]$A, [string]$B) {
    return [string]::Equals((Get-NormalPath $A), (Get-NormalPath $B), [StringComparison]::OrdinalIgnoreCase)
}
function Test-UnderFolder([string]$Path, [string]$Folder) {
    $p = Get-NormalPath $Path
    $f = (Get-NormalPath $Folder) + '\'
    return $p.StartsWith($f, [StringComparison]::OrdinalIgnoreCase)
}

# A relative path from a marker or manifest: forward slashes, no rooting, no '..'.
function Resolve-RelativePath([string]$Root, [string]$Rel) {
    if ([string]::IsNullOrWhiteSpace($Rel) -or $Rel.Contains('\') -or $Rel.StartsWith('/') -or $Rel.Contains(':') -or
        ($Rel.Split('/') -contains '..') -or ($Rel.Split('/') -contains '.') -or ($Rel.Split('/') -contains '')) {
        throw "Unsafe file path '$Rel'"
    }
    $full = Join-Path $Root ($Rel.Replace('/', '\'))
    if (-not (Test-UnderFolder $full $Root)) { throw "File path '$Rel' is outside $Root" }
    return $full
}

# Reads a tesseract-windows-build.json. Returns $null if it can't be read or parsed.
function Read-Marker([string]$Path) {
    try {
        $obj = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
        if ($null -eq $obj) { return $null }
        return $obj
    }
    catch { return $null }
}
function Get-MarkerSchema($Marker) {
    if ($null -eq $Marker -or $null -eq $Marker.PSObject.Properties['schema']) { return $null }
    return $Marker.schema
}
# Ordered list of [relative path, sha256] from a schema-1 marker.
function Get-MarkerFiles($Marker) {
    $list = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Marker -or $null -eq $Marker.PSObject.Properties['files'] -or $null -eq $Marker.files) { return , $list.ToArray() }
    foreach ($p in $Marker.files.PSObject.Properties) { $list.Add(@($p.Name, [string]$p.Value)) }
    return , $list.ToArray()
}

function Get-RunningTesseract([string[]]$Folders) {
    $found = @()
    foreach ($proc in @(Get-Process -Name tesseract -ErrorAction SilentlyContinue)) {
        $path = $null
        try { $path = $proc.Path } catch { $path = $null }
        if (-not $path) { continue }
        foreach ($f in $Folders) {
            if ($f -and (Test-UnderFolder $path $f)) { $found += "PID $($proc.Id): $path"; break }
        }
    }
    return , $found
}

function Confirm-Change([string]$Question) {
    if ($Yes) { Write-Info "$Question [y/N] y (-Yes)"; return }
    $answer = $null
    try { $answer = Read-Host "$Question [y/N]" }
    catch { Stop-Install 3 "Couldn't ask for confirmation ($($_.Exception.Message)). Run again with -Yes to proceed without a prompt." }
    if ($answer -notmatch '^\s*(y|yes)\s*$') { Stop-Install 3 'Cancelled. Nothing was changed.' }
}

# --- machine PATH (raw registry value, never expanded; SPEC 7.2 step 5) ---------------
function Get-RawPath([Microsoft.Win32.RegistryKey]$Key) {
    $v = $Key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($null -eq $v) { return '' }
    return [string]$v
}
function Test-PathEntryIs([string]$Entry, [string]$Folder) {
    $e = $Entry.Trim().Trim('"')
    if (-not $e) { return $false }
    try { return Test-SamePath ([Environment]::ExpandEnvironmentVariables($e)) $Folder } catch { return $false }
}
function Get-MachinePathKey([bool]$Writable) {
    $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($MachineEnvKey, $Writable)
    if ($null -eq $k) { throw "Can't open HKLM\$MachineEnvKey" }
    return $k
}
function Send-EnvironmentChange {
    if (-not ('TesseractInstaller.NativeMethods' -as [type])) {
        Add-Type -Namespace TesseractInstaller -Name NativeMethods -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public static extern System.IntPtr SendMessageTimeout(System.IntPtr hWnd, uint Msg, System.UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out System.UIntPtr lpdwResult);
'@
    }
    $result = [UIntPtr]::Zero
    # HWND_BROADCAST, WM_SETTINGCHANGE, SMTO_ABORTIFHUNG, 5 s
    [void][TesseractInstaller.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
}
function Add-MachinePathEntry([string]$Folder) {
    $key = Get-MachinePathKey $true
    try {
        $raw = Get-RawPath $key
        $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
        if ($key.GetValueNames() -contains 'Path') { $kind = $key.GetValueKind('Path') }
        foreach ($entry in $raw.Split(';')) {
            if (Test-PathEntryIs $entry $Folder) { Write-Info "Machine PATH already contains $Folder."; return }
        }
        $new = if ($raw -eq '' ) { $Folder } elseif ($raw.EndsWith(';')) { $raw + $Folder } else { $raw + ';' + $Folder }
        $key.SetValue('Path', $new, $kind)
        Write-Info "Added $Folder to the machine PATH."
    }
    finally { $key.Close() }
    Send-EnvironmentChange
}
function Remove-MachinePathEntry([string]$Folder) {
    $key = Get-MachinePathKey $true
    try {
        if (-not ($key.GetValueNames() -contains 'Path')) { return }
        $raw = Get-RawPath $key
        $kind = $key.GetValueKind('Path')
        $entries = $raw.Split(';')
        $kept = @($entries | Where-Object { -not (Test-PathEntryIs $_ $Folder) })
        if ($kept.Count -eq $entries.Count) { Write-Info "Machine PATH has no entry for $Folder."; return }
        $key.SetValue('Path', ($kept -join ';'), $kind)
        Write-Info "Removed $Folder from the machine PATH."
    }
    finally { $key.Close() }
    Send-EnvironmentChange
}

# --- detection ------------------------------------------------------------------------
# Uninstall registry entries that look like UB Mannheim Tesseract (64-bit and 32-bit views).
function Get-UbMannheimEntries {
    $entries = @()
    foreach ($root in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall') {
        foreach ($k in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            # Read values straight from the key: Get-ItemProperty returns nothing for a key without values.
            $get = { param($n) $v = $k.GetValue($n, $null); if ($null -eq $v) { '' } else { [string]$v } }
            $name = & $get 'DisplayName'
            if ($k.PSChildName -eq 'Tesseract-OCR' -or $name -like 'Tesseract-OCR*') {
                $entries += [pscustomobject]@{
                    KeyPath              = $k.PSPath
                    KeyName              = $k.Name
                    DisplayName          = $name
                    DisplayVersion       = (& $get 'DisplayVersion')
                    InstallLocation      = (& $get 'InstallLocation')
                    UninstallString      = (& $get 'UninstallString')
                    QuietUninstallString = (& $get 'QuietUninstallString')
                }
            }
        }
    }
    return , $entries
}

# The program path from an uninstall command line: quoted, or unquoted up to ".exe".
function Get-ProgramFromCommand([string]$Command) {
    $c = $Command.Trim()
    if (-not $c) { return '' }
    if ($c.StartsWith('"')) {
        $end = $c.IndexOf('"', 1)
        if ($end -lt 0) { throw "Unbalanced quotes in '$Command'" }
        return $c.Substring(1, $end - 1)
    }
    $i = $c.IndexOf('.exe', [StringComparison]::OrdinalIgnoreCase)
    if ($i -lt 0) { throw "Can't find the program in '$Command'" }
    return $c.Substring(0, $i + 4)
}

function Get-ChocoTesseract {
    $choco = Get-Command choco -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $choco) { return $null }
    try { $r = Invoke-Program $choco.Source 'list --limit-output' }
    catch { Write-Warn "Couldn't list Chocolatey packages ($($_.Exception.Message)); assuming Tesseract isn't installed through Chocolatey."; return $null }
    foreach ($line in ($r.StdOut -split "`r?`n")) {
        if ($line -match '^(tesseract[^|]*)\|(.+)$') {
            return [pscustomobject]@{ Exe = $choco.Source; Package = $Matches[1]; Version = $Matches[2].Trim() }
        }
    }
    return $null
}

# Files in a UB Mannheim tessdata\ that its installer doesn't ship by default (e.g. extra
# languages): listed at the prompt, because its uninstaller may delete them.
function Get-UbExtraTessdata([string]$Folder) {
    $td = Join-Path $Folder 'tessdata'
    if (-not (Test-Path -LiteralPath $td)) { return , @() }
    $standard = @('eng.traineddata', 'osd.traineddata', 'pdf.ttf', 'ScrollView.jar', 'jaxb-api-2.3.1.jar',
        'piccolo2d-core-3.0.1.jar', 'piccolo2d-extras-3.0.1.jar')
    $extra = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $td -Recurse -File -Force)) {
        $rel = $f.FullName.Substring($td.Length + 1)
        if ($rel -match '^(configs|tessconfigs)\\') { continue }
        if ($standard -contains $rel) { continue }
        $extra += "tessdata\$rel"
    }
    return , $extra
}

# --- TESSDATA_PREFIX (SPEC 7.2 step 6, D18) ------------------------------------------
function Show-TessdataPrefixWarning([string]$OurTessdata) {
    $values = @(
        @('machine', [Environment]::GetEnvironmentVariable('TESSDATA_PREFIX', 'Machine')),
        @('user', [Environment]::GetEnvironmentVariable('TESSDATA_PREFIX', 'User')),
        @('this window''s', $env:TESSDATA_PREFIX)
    )
    foreach ($v in $values) {
        $scope = $v[0]; $value = $v[1]
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        $folder = [Environment]::ExpandEnvironmentVariables($value.Trim().Trim('"'))
        $isOurs = $false
        try { $isOurs = Test-SamePath $folder $OurTessdata } catch { $isOurs = $false }
        if ($isOurs) { continue }
        if (Test-Path -LiteralPath $folder -PathType Container) {
            Write-Warn "The $scope TESSDATA_PREFIX is set to '$value'. Tesseract will read language data from $folder, not from this install, until you remove TESSDATA_PREFIX."
        }
        else {
            Write-Info "Note: the $scope TESSDATA_PREFIX is set to '$value', which doesn't exist, so Tesseract ignores it."
        }
    }
}

# --- final check (SPEC 7.3) -----------------------------------------------------------
function Get-CheckEnvironment {
    $envTable = [ordered]@{}
    foreach ($e in [Environment]::GetEnvironmentVariables('Process').GetEnumerator()) { $envTable[[string]$e.Key] = [string]$e.Value }
    $keys = @($envTable.Keys)
    foreach ($k in $keys) { if ($k -ieq 'TESSDATA_PREFIX' -or $k -ieq 'Path') { $envTable.Remove($k) } }
    $machineKey = Get-MachinePathKey $false
    try { $machine = Get-RawPath $machineKey } finally { $machineKey.Close() }
    $userKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $false)
    $user = ''
    if ($null -ne $userKey) { try { $user = Get-RawPath $userKey } finally { $userKey.Close() } }
    $parts = @()
    foreach ($raw in $machine, $user) {
        foreach ($entry in $raw.Split(';')) {
            if ($entry.Trim()) { $parts += [Environment]::ExpandEnvironmentVariables($entry) }
        }
    }
    $envTable['Path'] = $parts -join ';'
    return $envTable
}

function Invoke-FinalCheck([string]$SmokeImage, [string]$Version) {
    Write-Heading 'Checking the installed Tesseract (with a fresh PATH, without TESSDATA_PREFIX)'
    $failures = @()
    $envTable = Get-CheckEnvironment
    $expectedExe = Join-Path $InstallDir 'tesseract.exe'
    $whereExe = Join-Path $env:SystemRoot 'System32\where.exe'
    $workDir = $env:SystemRoot   # where.exe also searches the current folder; this one has no tesseract.exe

    $r = Invoke-Program $whereExe 'tesseract' -AllowedExitCodes @(0, 1) -Environment $envTable -WorkingDirectory $workDir
    $found = @(($r.StdOut -split "`r?`n") | Where-Object { $_.Trim() })
    if ($r.ExitCode -ne 0 -or $found.Count -eq 0) {
        $failures += 'where.exe tesseract finds nothing on the PATH'
    }
    elseif (-not (Test-SamePath $found[0] $expectedExe)) {
        $failures += "where.exe tesseract finds $($found[0]) first, not $expectedExe"
    }
    Write-Info "where.exe tesseract: $($found -join '; ')"
    $exe = if ($found.Count -gt 0) { $found[0].Trim() } else { $expectedExe }

    $r = Invoke-Program $exe '--version' -AllowedExitCodes @(0, 1) -Environment $envTable -WorkingDirectory $workDir
    $first = (($r.StdOut + "`n" + $r.StdErr).Trim() -split "`r?`n")[0].Trim()
    Write-Info "tesseract --version: $first"
    if ($r.ExitCode -ne 0 -or $first -cne "tesseract $Version") { $failures += "tesseract --version shows '$first', expected 'tesseract $Version'" }

    $r = Invoke-Program $exe '--list-langs' -AllowedExitCodes @(0, 1) -Environment $envTable -WorkingDirectory $workDir
    $langs = @((($r.StdOut + "`n" + $r.StdErr) -split "`r?`n") | ForEach-Object { $_.Trim() })
    Write-Info "tesseract --list-langs: $(($langs | Where-Object { $_ -match '^[a-z_]+$' }) -join ', ')"
    foreach ($l in 'eng', 'osd') { if ($langs -cnotcontains $l) { $failures += "tesseract --list-langs doesn't list $l" } }

    $img = Quote-Arg $SmokeImage
    $r = Invoke-Program $exe "$img stdout -l eng" -AllowedExitCodes @(0, 1) -Environment $envTable -WorkingDirectory $workDir
    $flat = $r.StdOut -replace '\s+', ' '
    $phrases = @('This is a lot of 12 point text to test the', 'The quick brown dog jumped over the', 'lazy fox')
    $missing = @($phrases | Where-Object { -not $flat.Contains($_) })
    if ($r.ExitCode -ne 0 -or $missing.Count -gt 0) { $failures += "OCR (txt) of test\smoke.png: exit $($r.ExitCode), missing: $($missing -join ' | ') $($r.StdErr.Trim())" }
    else { Write-Info 'OCR (txt) of test\smoke.png: OK' }

    $r = Invoke-Program $exe "$img stdout -l eng tsv" -AllowedExitCodes @(0, 1) -Environment $envTable -WorkingDirectory $workDir
    $lines = $r.StdOut -split "`r?`n"
    $header = "level`tpage_num`tblock_num`tpar_num`tline_num`tword_num`tleft`ttop`twidth`theight`tconf`ttext"
    $wordRow = @($lines | Where-Object { $_ -match "^5`t1`t(\d+`t){8}[0-9.]+`tbrown$" })
    if ($r.ExitCode -ne 0 -or $lines[0] -cne $header -or $wordRow.Count -eq 0) {
        $failures += "OCR (tsv) of test\smoke.png: exit $($r.ExitCode), header '$($lines[0])', 'brown' rows $($wordRow.Count) $($r.StdErr.Trim())"
    }
    else { Write-Info 'OCR (tsv) of test\smoke.png: OK' }

    if ($failures.Count -gt 0) {
        foreach ($f in $failures) { Write-Host "  FAIL: $f" -ForegroundColor Red }
        Stop-Install 10 'The final check failed.'
    }
    Write-Host 'Final check passed.' -ForegroundColor Green
}

function Show-OtherTesseracts([string[]]$Exclude) {
    $others = @()
    foreach ($c in @(Get-Command tesseract -All -CommandType Application -ErrorAction SilentlyContinue)) {
        $dir = Split-Path -Parent $c.Source
        $skip = $false
        foreach ($x in $Exclude) { if ($x -and (Test-SamePath $dir $x)) { $skip = $true } }
        if (-not $skip) { $others += $c.Source }
    }
    if ($others.Count -gt 0) {
        Write-Warn "Other tesseract.exe on PATH (not touched): $($others -join '; '). The final check fails if one comes before $InstallDir on the PATH."
    }
}

# ---------------------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------------------
function Invoke-Install {
    $zipDir = $PSScriptRoot
    if (Test-SamePath $zipDir $InstallDir) {
        Stop-Install 9 "This is the installed copy of install.ps1; it can only -Uninstall. To install, run install.ps1 from the unzipped release."
    }

    # Preflight 2: the zip's files against MANIFEST.sha256.
    Write-Heading "Checking the files in $zipDir"
    $manifestPath = Join-Path $zipDir 'MANIFEST.sha256'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { Stop-Install 4 "MANIFEST.sha256 is missing from ${zipDir}: unzip the whole release." }
    $bad = @()
    $count = 0
    foreach ($line in [IO.File]::ReadAllLines($manifestPath)) {
        if ($line -eq '') { continue }
        if ($line -notmatch '^([0-9a-f]{64})  (\S.*)$') { $bad += "bad line '$line'"; continue }
        $hash = $Matches[1]; $rel = $Matches[2]
        try { $full = Resolve-RelativePath $zipDir $rel } catch { $bad += $_.Exception.Message; continue }
        $count++
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { $bad += "$rel is missing" }
        elseif ((Get-Sha256 $full) -ne $hash) { $bad += "$rel doesn't match" }
    }
    if ($count -eq 0) { $bad += 'MANIFEST.sha256 lists no files' }
    if ($bad.Count -gt 0) {
        foreach ($b in $bad) { Write-Host "  $b" -ForegroundColor Red }
        Stop-Install 4 'The unzipped files are damaged or incomplete. Download and unzip the release again.'
    }
    Write-Info "All $count files match MANIFEST.sha256."

    $zipMarkerPath = Join-Path $zipDir $MarkerName
    $zipMarker = Read-Marker $zipMarkerPath
    if ((Get-MarkerSchema $zipMarker) -ne $KnownSchema) { Stop-Install 9 "$MarkerName in the zip has a schema this installer doesn't know." }
    $version = [string]$zipMarker.version
    $revision = [int]$zipMarker.revision
    $label = "$version (revision $revision)"
    $zipFiles = Get-MarkerFiles $zipMarker
    foreach ($f in $zipFiles) { [void](Resolve-RelativePath $zipDir $f[0]); [void](Resolve-RelativePath $InstallDir $f[0]) }
    $smoke = Join-Path $zipDir 'test\smoke.png'

    # Preflight 3: what is installed (SPEC 7.1, rows top to bottom).
    Write-Heading 'Looking for an installed Tesseract'
    $state = 'none'
    $oldMarker = $null
    $oldFolder = $null
    $ubEntry = $null
    $choco = $null
    $notes = @()
    $markerPath = Join-Path $InstallDir $MarkerName
    if (Test-Path -LiteralPath $markerPath -PathType Leaf) {
        $oldMarker = Read-Marker $markerPath
        $schemaOk = (Get-MarkerSchema $oldMarker) -eq $KnownSchema
        $intact = $schemaOk
        if ($schemaOk) {
            foreach ($f in (Get-MarkerFiles $oldMarker)) {
                try { $full = Resolve-RelativePath $InstallDir $f[0] } catch { $intact = $false; break }
                if (-not (Test-Path -LiteralPath $full -PathType Leaf) -or (Get-Sha256 $full) -ne $f[1]) { $intact = $false; break }
            }
        }
        $sameBuild = $schemaOk -and ([string]$oldMarker.version -ceq $version) -and ([int]$oldMarker.revision -eq $revision)
        if ($sameBuild -and $intact) {
            $state = 'same'
        }
        else {
            $state = 'ours'
            $oldFolder = $InstallDir
            if (-not $schemaOk) { $notes += "The installed $MarkerName is unreadable or has an unknown schema: reinstalling in place." }
            elseif ($sameBuild) { $notes += "$label is installed, but some of its files are missing or changed: reinstalling in place." }
        }
    }
    if ($state -eq 'none') {
        $ubEntries = Get-UbMannheimEntries
        $choco = Get-ChocoTesseract
        if ($ubEntries.Count -gt 1) {
            Stop-Install 6 "More than one Tesseract uninstall entry is registered: $(($ubEntries | ForEach-Object { $_.KeyName }) -join '; '). Remove them by hand, then run this again."
        }
        if ($ubEntries.Count -eq 1) { $ubEntry = $ubEntries[0] }
        if ($choco) { $state = 'choco' }
        elseif ($ubEntry) { $state = 'ub' }
        if ($ubEntry) {
            # Which folder: InstallLocation and the uninstaller's folder must agree.
            $uninstallCmd = if ($ubEntry.UninstallString) { $ubEntry.UninstallString } else { $ubEntry.QuietUninstallString }
            $uninstaller = Get-ProgramFromCommand $uninstallCmd
            $fromUninstaller = if ($uninstaller) { Split-Path -Parent $uninstaller } else { '' }
            $fromLocation = $ubEntry.InstallLocation
            if ($fromLocation -and $fromUninstaller -and -not (Test-SamePath $fromLocation $fromUninstaller)) {
                Stop-Install 6 "The registry entry $($ubEntry.KeyName) names two folders: InstallLocation '$fromLocation' and the uninstaller's '$fromUninstaller'. Nothing was changed."
            }
            $oldFolder = if ($fromLocation) { Get-NormalPath $fromLocation } elseif ($fromUninstaller) { Get-NormalPath $fromUninstaller } else { $null }
            if (-not $oldFolder) { Stop-Install 6 "Can't tell which folder $($ubEntry.KeyName) is installed in. Nothing was changed." }
            if (-not $uninstaller -or -not (Test-Path -LiteralPath $uninstaller -PathType Leaf)) { Stop-Install 6 "The uninstaller '$uninstaller' from $($ubEntry.KeyName) doesn't exist. Nothing was changed." }
            $ubEntry | Add-Member -NotePropertyName Uninstaller -NotePropertyValue $uninstaller
        }
        if ($state -eq 'none' -and (Test-Path -LiteralPath (Join-Path $InstallDir 'tesseract.exe'))) {
            # No marker: either an install of ours that failed partway (the marker is deleted
            # first and written last, SPEC 7.2), recognised by our BUILDINFO.txt, or something
            # unknown, which isn't overwritten.
            $bi = Join-Path $InstallDir 'BUILDINFO.txt'
            $firstLine = ''
            if (Test-Path -LiteralPath $bi -PathType Leaf) { $firstLine = [string](Get-Content -LiteralPath $bi -TotalCount 1) }
            if ($firstLine.StartsWith('tesseract-windows-build ')) {
                $state = 'ours'
                $oldFolder = $InstallDir
                $notes += "An earlier install of this build into $InstallDir didn't finish (no $MarkerName): reinstalling in place."
            }
            else {
                Stop-Install 6 "$InstallDir contains a tesseract.exe that wasn't installed by this installer, UB Mannheim's or Chocolatey. Remove it by hand, then run this again. Nothing was changed."
            }
        }
    }

    # Preflight 4: tesseract.exe running from the install folder or the folder being removed.
    $running = Get-RunningTesseract @($InstallDir, $oldFolder)
    if ($running.Count -gt 0) {
        foreach ($r in $running) { Write-Host "  $r" -ForegroundColor Red }
        Stop-Install 5 'tesseract.exe is running from the install folder. Close it, then run this again. Nothing was changed.'
    }

    # Preflight 5: show what was found and ask.
    Write-Heading 'Found'
    $question = $null
    switch ($state) {
        'none' {
            Write-Info 'No Tesseract installed.'
            $question = "Install Tesseract $label into ${InstallDir}?"
        }
        'same' {
            Write-Info "Tesseract $label (this build) is already installed in $InstallDir, and its files are intact."
        }
        'ours' {
            $markerOk = (Get-MarkerSchema $oldMarker) -eq $KnownSchema
            $question = "Reinstall Tesseract $label in place?"
            if ($markerOk) {
                Write-Info "Tesseract $($oldMarker.version) (revision $($oldMarker.revision)), installed by this installer (tesseract-windows-build), in $InstallDir."
                $cmp = ([version]$version).CompareTo([version][string]$oldMarker.version)
                if ($cmp -eq 0) { $cmp = $revision.CompareTo([int]$oldMarker.revision) }
                if ($cmp -gt 0) { $question = "Upgrade to Tesseract $label in place?" }
                elseif ($cmp -lt 0) { $question = "Downgrade to Tesseract $label in place?" }
                # Files the user added to tessdata\ (e.g. languages) are left alone; say so.
                $kept = @()
                $listed = @((Get-MarkerFiles $oldMarker) | ForEach-Object { $_[0] })
                $td = Join-Path $InstallDir 'tessdata'
                if (Test-Path -LiteralPath $td) {
                    foreach ($f in @(Get-ChildItem -LiteralPath $td -Recurse -File -Force)) {
                        $rel = 'tessdata/' + $f.FullName.Substring($td.Length + 1).Replace('\', '/')
                        if ($listed -notcontains $rel) { $kept += $rel }
                    }
                }
                if ($kept.Count -gt 0) { Write-Info "Files in tessdata\ that aren't part of it are kept: $($kept -join ', ')" }
            }
            else {
                Write-Info "Tesseract of an unknown version, installed by this installer (tesseract-windows-build), in $InstallDir. Its $MarkerName is missing or unreadable, so the version isn't known."
            }
        }
        { $_ -in 'ub', 'choco' } {
            if ($state -eq 'choco') {
                Write-Info "Tesseract $($choco.Version), UB Mannheim's build installed with Chocolatey (package '$($choco.Package)')."
            }
            if ($ubEntry) {
                Write-Info "Tesseract $($ubEntry.DisplayVersion) ('$($ubEntry.DisplayName)'), UB Mannheim's installer, in $oldFolder."
                Write-Info "  Registry: $($ubEntry.KeyName)"
                Write-Info "  Uninstaller: $($ubEntry.Uninstaller)"
                $extra = Get-UbExtraTessdata $oldFolder
                if ($extra.Count -gt 0) {
                    Write-Warn "These files in $oldFolder\tessdata (e.g. languages you added) may be deleted by its uninstaller: $($extra -join ', ')"
                }
                if (-not (Test-SamePath $oldFolder $InstallDir)) {
                    Write-Info "  Note: it is in $oldFolder, not $InstallDir. PATH entries for the old folder are listed for you to review; they aren't changed."
                    foreach ($scope in 'Machine', 'User') {
                        $raw = [Environment]::GetEnvironmentVariable('Path', $scope)
                        foreach ($e in @(($raw -split ';') | Where-Object { $_ -and (Test-PathEntryIs $_ $oldFolder) })) { Write-Info "    $scope PATH: $e" }
                    }
                }
            }
            else {
                Write-Info '  Its uninstall registry entry is already gone; only the Chocolatey record will be cleared.'
            }
            $question = "Remove it and install ${label}?"
        }
    }
    foreach ($n in $notes) { Write-Info $n }
    Show-OtherTesseracts @($InstallDir, $oldFolder)
    if ($question) { Confirm-Change $question }

    # ---------------- Change phase ----------------
    if ($state -eq 'same') {
        Write-Heading 'Already installed'
        Add-MachinePathEntry $InstallDir
        Show-TessdataPrefixWarning (Join-Path $InstallDir 'tessdata')
        Invoke-FinalCheck $smoke $version
        Write-Info ''
        Write-Info "Tesseract $label is installed. Open a new terminal to pick up PATH changes."
        return 0
    }

    if ($state -in 'ub', 'choco') {
        Write-Heading 'Removing the previous install'
        try {
            if ($ubEntry) {
                # NSIS: _?= makes it run in place and wait (otherwise it returns at once and keeps
                # deleting files). The folder must be the last argument, unquoted.
                Write-Info "Running $($ubEntry.Uninstaller) /S _?=$oldFolder"
                [void](Invoke-Program $ubEntry.Uninstaller "/S _?=$oldFolder")
                if (Test-Path -LiteralPath $ubEntry.KeyPath) {
                    throw "The uninstaller finished, but its registry entry $($ubEntry.KeyName) is still there."
                }
                Write-Info 'Uninstalled.'
            }
            if ($state -eq 'choco') {
                Write-Info "Clearing Chocolatey's record of '$($choco.Package)' (its own uninstaller and scripts are skipped)"
                [void](Invoke-Program $choco.Exe "uninstall $($choco.Package) -y --skip-autouninstaller --skip-scripts")
            }
        }
        catch {
            Stop-Install 6 "Removing the previous install failed: $($_.Exception.Message)"
        }
        if ($oldFolder -and (Test-Path -LiteralPath $oldFolder)) {
            $left = @(Get-ChildItem -LiteralPath $oldFolder -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($oldFolder.Length + 1) })
            if ($left.Count -gt 0) { Write-Info "Left in $oldFolder after uninstalling (not touched): $($left -join ', ')" }
        }
    }

    Write-Heading "Installing Tesseract $label into $InstallDir"
    # Marker first, so a failed install never leaves a marker claiming a complete one.
    if (Test-Path -LiteralPath $markerPath) { Remove-Item -LiteralPath $markerPath -Force }
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    foreach ($f in $zipFiles) {
        $src = Resolve-RelativePath $zipDir $f[0]
        $dst = Resolve-RelativePath $InstallDir $f[0]
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
        Copy-Item -LiteralPath $src -Destination $dst -Force
    }
    # Files the previous build installed that this one doesn't have.
    if ($state -eq 'ours' -and (Get-MarkerSchema $oldMarker) -eq $KnownSchema) {
        $newSet = @($zipFiles | ForEach-Object { $_[0] })
        foreach ($f in (Get-MarkerFiles $oldMarker)) {
            if ($newSet -ccontains $f[0]) { continue }
            $full = Resolve-RelativePath $InstallDir $f[0]
            if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Force; Write-Info "Removed $($f[0]) (not in $label)" }
        }
    }
    # Check the copy.
    $bad = @()
    foreach ($f in $zipFiles) {
        $dst = Resolve-RelativePath $InstallDir $f[0]
        if (-not (Test-Path -LiteralPath $dst -PathType Leaf)) { $bad += "$($f[0]) is missing" }
        elseif ((Get-Sha256 $dst) -ne $f[1]) { $bad += "$($f[0]) doesn't match" }
    }
    if ($bad.Count -gt 0) {
        foreach ($b in $bad) { Write-Host "  $b" -ForegroundColor Red }
        Stop-Install 9 'The installed files don''t match the release. The marker was not written; run the installer again.'
    }
    Write-Info "Copied and checked $($zipFiles.Count) files."
    Copy-Item -LiteralPath $zipMarkerPath -Destination $markerPath -Force
    Write-Info "Wrote $markerPath."

    Add-MachinePathEntry $InstallDir
    Show-TessdataPrefixWarning (Join-Path $InstallDir 'tessdata')
    Invoke-FinalCheck $smoke $version
    Write-Info ''
    Write-Info "Tesseract $label is installed. Open a new terminal to pick up the PATH change."
    return 0
}

# ---------------------------------------------------------------------------------------
# Uninstall
# ---------------------------------------------------------------------------------------
function Invoke-Uninstall {
    $markerPath = Join-Path $InstallDir $MarkerName
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        Write-Info "No $MarkerName in ${InstallDir}: this build isn't installed. Nothing was changed."
        return 0
    }
    $marker = Read-Marker $markerPath
    if ((Get-MarkerSchema $marker) -ne $KnownSchema) {
        Write-Host ([IO.File]::ReadAllText($markerPath))
        Stop-Install 9 "$markerPath has a schema this installer doesn't know, so it can't tell which files are its own. Use the install.ps1 from that release, or remove the files by hand."
    }
    $files = Get-MarkerFiles $marker
    $targets = @()
    foreach ($f in $files) {
        try { $targets += , @($f[0], (Resolve-RelativePath $InstallDir $f[0])) }
        catch { Stop-Install 9 "The marker lists a file outside $InstallDir ('$($f[0])'). Nothing was changed." }
    }

    $running = Get-RunningTesseract @($InstallDir)
    if ($running.Count -gt 0) {
        foreach ($r in $running) { Write-Host "  $r" -ForegroundColor Red }
        Stop-Install 5 'tesseract.exe is running from the install folder. Close it, then run this again. Nothing was changed.'
    }

    $label = "$($marker.version) (revision $($marker.revision))"
    Write-Heading 'Found'
    Write-Info "Tesseract $label, installed by this installer, in $InstallDir ($($files.Count) files plus $MarkerName)."
    $ours = @($files | ForEach-Object { $_[0] }) + @($MarkerName)
    $others = @(Get-ChildItem -LiteralPath $InstallDir -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($InstallDir.Length + 1).Replace('\', '/') } |
        Where-Object { $ours -cnotcontains $_ })
    if ($others.Count -gt 0) { Write-Info "Other files in the folder are left in place: $($others -join ', ')" }
    Confirm-Change "Remove Tesseract $label and its machine-PATH entry?"

    Write-Heading 'Uninstalling'
    try {
        $self = $null
        foreach ($t in $targets) {
            if ($t[0] -ceq 'install.ps1') { $self = $t[1]; continue }
            if (Test-Path -LiteralPath $t[1]) { Remove-Item -LiteralPath $t[1] -Force }
        }
        Remove-Item -LiteralPath $markerPath -Force
        # install.ps1 last: PowerShell has already read this script, so removing it is safe.
        if ($self -and (Test-Path -LiteralPath $self)) { Remove-Item -LiteralPath $self -Force }
        # Empty folders left behind, deepest first, then the install folder if empty.
        $dirs = @(Get-ChildItem -LiteralPath $InstallDir -Recurse -Directory -Force | Sort-Object { $_.FullName.Length } -Descending)
        foreach ($d in $dirs) { if (-not (Get-ChildItem -LiteralPath $d.FullName -Force)) { Remove-Item -LiteralPath $d.FullName -Force } }
    }
    catch {
        Stop-Install 6 "Removing files failed: $($_.Exception.Message)"
    }
    Write-Info "Removed $($files.Count + 1) files."
    Remove-MachinePathEntry $InstallDir
    if (-not (Get-ChildItem -LiteralPath $InstallDir -Force)) {
        # Leave the folder if a shell is sitting in it; it's empty either way.
        try { Remove-Item -LiteralPath $InstallDir -Force; Write-Info "Removed the empty folder $InstallDir." }
        catch { Write-Info "$InstallDir is empty but couldn't be removed ($($_.Exception.Message))." }
    }
    else {
        Write-Info "Left in $InstallDir (not ours): $((Get-ChildItem -LiteralPath $InstallDir -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($InstallDir.Length + 1) }) -join ', ')"
    }
    Write-Info ''
    Write-Info "Tesseract $label was uninstalled. Open a new terminal to pick up the PATH change."
    return 0
}

# ---------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------
$exitCode = 9
try {
    # Preflight 1: elevation (and a 64-bit PowerShell, so registry and paths aren't redirected).
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Stop-Install 2 'This needs an elevated PowerShell window: right-click PowerShell, choose "Run as administrator", and run it again. Nothing was changed.'
    }
    if (-not [Environment]::Is64BitProcess) {
        Stop-Install 9 'Run this from 64-bit PowerShell (not "Windows PowerShell (x86)"). Nothing was changed.'
    }
    # Only the function's last output is its exit code (guards against stray pipeline output).
    $out = if ($Uninstall) { Invoke-Uninstall } else { Invoke-Install }
    $exitCode = [int](@($out)[-1])
}
catch {
    $code = 9
    if ($_.Exception.Data.Contains('ExitCode')) { $code = [int]$_.Exception.Data['ExitCode'] }
    $color = if ($code -eq 3) { 'Yellow' } else { 'Red' }
    Write-Host ''
    Write-Host $_.Exception.Message -ForegroundColor $color
    if ($code -eq 9 -and -not $_.Exception.Data.Contains('ExitCode')) { Write-Host $_.ScriptStackTrace }
    $exitCode = $code
}
exit $exitCode
