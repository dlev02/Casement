<#
.SYNOPSIS
  Copies the signed Casement Virtual Display driver package for one architecture into a host
  folder's VirtualDisplay\ (where Display > Virtual display installs it from), when one is there.

.DESCRIPTION
  The package (CasementVirtualDisplay.inf, .dll, .cat, and CasementVirtualDisplay.cer when it is
  signed with a certificate Windows doesn't already trust) is built and signed on the PC from the
  driver fork, then kept in driver\dist\<arch>\ (not in git): docs/research/windows-virtual-display.md.
  Without it the host still works and fits the monitor's own modes; this prints why and returns.

.EXAMPLE
  scripts\copy-virtual-display.ps1 -Arch x64 -Destination artifacts\publish\x64\Casement Host
#>
param(
    [Parameter(Mandatory)] [ValidateSet("x64", "arm64")] [string]$Arch,
    [Parameter(Mandatory)] [string]$Destination
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$package = Join-Path $root "driver\dist\$Arch"
if (-not (Test-Path (Join-Path $package "CasementVirtualDisplay.inf"))) {
    Write-Host "No signed virtual display package in $package; this build fits the monitor's own modes only."
    return
}
foreach ($file in "CasementVirtualDisplay.inf", "CasementVirtualDisplay.dll", "CasementVirtualDisplay.cat") {
    if (-not (Test-Path (Join-Path $package $file))) { throw "$package has no $file" }
}
$target = Join-Path $Destination "VirtualDisplay"
New-Item -ItemType Directory -Force $target | Out-Null
Copy-Item (Join-Path $package "CasementVirtualDisplay.*") $target -Force
Write-Host "Virtual display package ($Arch) copied to $target"
