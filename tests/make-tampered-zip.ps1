<#
.SYNOPSIS
    Make a tampered copy of a release zip for T3's tamper test (docs/spec/SPEC.md section 13).

.DESCRIPTION
    tests\make-tampered-zip.ps1 <good zip> <tampered zip>

    Copies the zip, changes one byte of tesseract.exe's PE header TimeDateStamp field (with
    /Brepro it holds a hash, not a time, and Windows doesn't check it, so the exe still
    runs), then regenerates the exe's hash in tesseract-windows-build.json and its line in
    MANIFEST.sha256 so verify.ps1 checks 1-6 still pass. Only the -Reproduce byte comparison
    (check 7) can then catch the change:

        .\verify.ps1 <tampered zip> -Reproduce     # must fail, at check 7

    Keep the tampered zip outside the repo or in out\ (gitignored).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$GoodZip,
    [Parameter(Mandatory = $true, Position = 1)][string]$TamperedZip
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot '..\lib\common.ps1')
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$GoodZip = (Resolve-Path -LiteralPath $GoodZip).ProviderPath
$TamperedZip = [IO.Path]::GetFullPath($TamperedZip)
if (Test-Path -LiteralPath $TamperedZip) { Remove-Item -LiteralPath $TamperedZip -Force }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('tesseract-tamper-' + [guid]::NewGuid().ToString('N'))
try {
    [IO.Compression.ZipFile]::ExtractToDirectory($GoodZip, $tmp)
    $exe = Join-Path $tmp 'tesseract.exe'
    $bytes = [IO.File]::ReadAllBytes($exe)
    $oldHash = Get-Sha256 $exe

    # PE: e_lfanew at 0x3C -> "PE\0\0" signature, then the COFF header; TimeDateStamp is at +4.
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($bytes[$peOffset] -ne 0x50 -or $bytes[$peOffset + 1] -ne 0x45 -or $bytes[$peOffset + 2] -ne 0 -or $bytes[$peOffset + 3] -ne 0) { throw 'No PE signature' }
    $tsOffset = $peOffset + 8
    $before = $bytes[$tsOffset]
    $bytes[$tsOffset] = $before -bxor 0x01
    [IO.File]::WriteAllBytes($exe, $bytes)
    $newHash = Get-Sha256 $exe
    Write-Host ("Changed byte at offset 0x{0:X} (TimeDateStamp) from 0x{1:X2} to 0x{2:X2}" -f $tsOffset, $before, $bytes[$tsOffset])
    Write-Host "tesseract.exe SHA-256 $oldHash -> $newHash"

    # Same hash update in the JSON (text replace keeps the file otherwise byte-identical).
    $jsonPath = Join-Path $tmp 'tesseract-windows-build.json'
    $json = [IO.File]::ReadAllText($jsonPath)
    if (-not $json.Contains("`"tesseract.exe`": `"$oldHash`"")) { throw 'tesseract-windows-build.json has no entry with the old exe hash' }
    Write-TextFile $jsonPath $json.Replace("`"tesseract.exe`": `"$oldHash`"", "`"tesseract.exe`": `"$newHash`"")

    # Regenerate MANIFEST.sha256 for every other file.
    [string[]]$files = Get-RelativeFileList $tmp
    $lines = foreach ($rel in $files) { if ($rel -cne 'MANIFEST.sha256') { "$(Get-Sha256 (Join-Path $tmp $rel))  $rel" } }
    Write-TextFile (Join-Path $tmp 'MANIFEST.sha256') (($lines -join "`n") + "`n")

    # Re-zip.
    [string[]]$files = Get-RelativeFileList $tmp
    $stream = [IO.File]::Open($TamperedZip, [IO.FileMode]::CreateNew)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($rel in $files) {
                [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, (Join-Path $tmp $rel), $rel, [System.IO.Compression.CompressionLevel]::Optimal)
            }
        }
        finally { $archive.Dispose() }
    }
    finally { $stream.Dispose() }
    Write-Host "Tampered zip: $TamperedZip"
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
