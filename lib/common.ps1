# Helpers shared by build.ps1 and verify.ps1 (dot-sourced). Windows PowerShell 5.1 and 7.

$script:Triplet = 'x64-windows-static-release'

function Write-Step([string]$Message) {
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

# Runs a native program, output to the console; throws on an exit code not in $AllowedExitCodes.
function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int[]]$AllowedExitCodes = @(0)
    )
    # Windows PowerShell 5.1 turns a native program's stderr into error records when output
    # is redirected; with 'Stop' those would throw. Only the exit code decides (SPEC 7).
    $ErrorActionPreference = 'Continue'
    Write-Host "> $FilePath $($ArgumentList -join ' ')" -ForegroundColor DarkGray
    & $FilePath @ArgumentList 2>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { Write-Host $_.Exception.Message } else { $_ } }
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
    $ErrorActionPreference = 'Continue'   # see Invoke-Native
    $out = & $FilePath @ArgumentList 2>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { Write-Host $_.Exception.Message } else { $_ } }
    if ($LASTEXITCODE -ne 0) {
        throw "'$FilePath $($ArgumentList -join ' ')' failed with exit code $LASTEXITCODE"
    }
    return $out
}

# Quotes one argument by the rules CommandLineToArgvW / the MSVC runtime use.
function ConvertTo-CommandLineArgument([string]$Arg) {
    if ($Arg.Length -gt 0 -and $Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Arg.ToCharArray()) {
        if ($ch -eq '\') { $backslashes++; continue }
        if ($ch -eq '"') {
            [void]$sb.Append('\', 2 * $backslashes + 1)
        }
        elseif ($backslashes -gt 0) {
            [void]$sb.Append('\', $backslashes)
        }
        $backslashes = 0
        [void]$sb.Append($ch)
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\', 2 * $backslashes) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

# Runs a program as a child process with captured stdout/stderr and a controlled
# environment. Returns @{ ExitCode; StdOut; StdErr }. Never throws on a non-zero exit code.
function Invoke-Captured {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string[]]$RemoveEnvironment = @(),
        [string]$WorkingDirectory
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($ArgumentList | ForEach-Object { ConvertTo-CommandLineArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    foreach ($name in $RemoveEnvironment) {
        if ($psi.EnvironmentVariables.ContainsKey($name)) { $psi.EnvironmentVariables.Remove($name) }
    }
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEndAsync()
    $stderr = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    return @{ ExitCode = $p.ExitCode; StdOut = $stdout.Result; StdErr = $stderr.Result }
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Write-TextFile([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

# Path of $Path relative to $Root, with forward slashes.
function Get-RelativePath([string]$Root, [string]$Path) {
    $root = $Root.TrimEnd('\') + '\'
    if (-not $Path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "$Path is not under $Root" }
    return $Path.Substring($root.Length).Replace('\', '/')
}

# All files under $Root as sorted (ordinal) relative paths with forward slashes.
function Get-RelativeFileList([string]$Root) {
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($f in Get-ChildItem -LiteralPath $Root -Recurse -File -Force) {
        $list.Add((Get-RelativePath $Root $f.FullName))
    }
    $arr = $list.ToArray()
    [Array]::Sort($arr, [StringComparer]::Ordinal)
    return , $arr
}

# The files install.ps1 installs (SPEC 6.1 / 7.2): relative paths from the zip's file list.
function Select-InstalledFiles([string[]]$RelativePaths) {
    return , @($RelativePaths | Where-Object {
            $_ -ceq 'tesseract.exe' -or $_ -ceq 'BUILDINFO.txt' -or $_ -ceq 'install.ps1' -or
            $_.StartsWith('tessdata/', [StringComparison]::Ordinal) -or
            $_.StartsWith('licenses/', [StringComparison]::Ordinal)
        })
}

function ConvertTo-JsonStringLiteral([string]$s) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '"' { [void]$sb.Append('\"') }
            '\' { [void]$sb.Append('\\') }
            default {
                if ([int]$ch -lt 0x20) { [void]$sb.AppendFormat('\u{0:x4}', [int]$ch) } else { [void]$sb.Append($ch) }
            }
        }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

# Finds a tool from the newest Visual Studio instance with the C++ x64 tools (dumpbin.exe etc.).
function Find-MsvcTool([string]$Name) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) { throw "vswhere.exe not found; install Visual Studio Build Tools with the C++ workload" }
    $vs = Get-NativeOutput $vswhere @('-latest', '-products', '*', '-requires', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64', '-property', 'installationPath')
    $vs = ([string]($vs | Select-Object -First 1)).Trim()
    if (-not $vs) { throw "No Visual Studio instance with the C++ x64 tools found" }
    $verFile = Join-Path $vs 'VC\Auxiliary\Build\Microsoft.VCToolsVersion.default.txt'
    $ver = ([IO.File]::ReadAllText($verFile)).Trim()
    $tool = Join-Path $vs "VC\Tools\MSVC\$ver\bin\Hostx64\x64\$Name"
    if (-not (Test-Path -LiteralPath $tool)) { throw "$Name not found at $tool" }
    return $tool
}

# Parses vcpkg's installed\vcpkg\status into installed ports for a triplet:
# returns an ordered dictionary port -> @{ Version; Features (list) }, sorted by name.
function Get-InstalledPorts([string]$StatusFile, [string]$ForTriplet) {
    $ports = @{}
    $paragraphs = ([IO.File]::ReadAllText($StatusFile) -replace "`r", '') -split "`n`n"
    foreach ($para in $paragraphs) {
        $fields = @{}
        foreach ($line in $para -split "`n") {
            if ($line -match '^([A-Za-z-]+):\s*(.*)$') { $fields[$Matches[1]] = $Matches[2] }
        }
        if (-not $fields.ContainsKey('Package')) { continue }
        if ($fields['Status'] -ne 'install ok installed') { continue }
        if ($fields['Architecture'] -ne $ForTriplet) { continue }
        $name = $fields['Package']
        if (-not $ports.ContainsKey($name)) { $ports[$name] = @{ Version = $null; Features = New-Object System.Collections.Generic.List[string] } }
        if ($fields.ContainsKey('Feature')) {
            $ports[$name].Features.Add($fields['Feature'])
        }
        else {
            $v = $fields['Version']
            if ($fields.ContainsKey('Port-Version') -and $fields['Port-Version'] -ne '0') { $v = "$v#$($fields['Port-Version'])" }
            $ports[$name].Version = $v
        }
    }
    $sorted = [ordered]@{}
    $names = [string[]]$ports.Keys
    [Array]::Sort($names, [StringComparer]::Ordinal)
    foreach ($n in $names) { $sorted[$n] = $ports[$n] }
    return $sorted
}

# vcpkg's helper ports are build-time only; every other installed port is linked (SPEC 6).
function Test-HelperPort([string]$Name) {
    return $Name.StartsWith('vcpkg-', [StringComparison]::Ordinal)
}
