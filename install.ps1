<#
.SYNOPSIS
    Developer installer for this Tesseract build (docs/spec/SPEC.md section 7).

.DESCRIPTION
    PLACEHOLDER. The installer is task T4 and isn't written yet; this file exists so the
    zip layout is complete while packaging and verification (T3) are built and tested.
    It changes nothing and exits 9.
#>
[CmdletBinding()]
param(
    [switch]$Yes,
    [switch]$Uninstall
)
Write-Host 'install.ps1 is a placeholder: the developer installer is not written yet (task T4). Nothing was changed.'
exit 9
