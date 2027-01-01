#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Install the SREP driver files onto the internal EFI System Partition (persistent).
.DESCRIPTION
    Mounts the ESP with mountvol, copies BOOTX64.efi to EFI\SREP\ and
    SREP_Config.cfg to both the ESP root and EFI\SREP\, then dismounts it.
    SREP_Config.cfg comes from -Config (default: configs\lenovo_loq_15irx11_83sc.cfg).
.EXAMPLE
    .\scripts\install_esp.ps1
.EXAMPLE
    .\scripts\install_esp.ps1 -DriveLetter T
.EXAMPLE
    .\scripts\install_esp.ps1 -Config configs\kfcn29ww.cfg
#>
[CmdletBinding()]
param(
    [string]$DriveLetter = 'S',
    [string]$Config = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Fail {
    param([string]$Message)
    Write-Error -Message $Message -ErrorAction Continue
    exit 1
}

$letter = $DriveLetter.TrimEnd(':').ToUpperInvariant()
if ($letter -notmatch '^[A-Z]$') {
    Fail "Invalid drive letter '$DriveLetter'. Use a single letter A-Z."
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$payload  = Join-Path $repoRoot 'payload'

$srcEfi = Join-Path $payload 'EFI\Boot\BOOTX64.efi'
$srcCfg = if ($Config) { $Config } else { Join-Path $repoRoot 'configs\lenovo_loq_15irx11_83sc.cfg' }
if (-not (Test-Path -LiteralPath $srcEfi -PathType Leaf)) {
    Fail "Payload file missing: $srcEfi"
}
if (-not (Test-Path -LiteralPath $srcCfg -PathType Leaf)) {
    Fail "Config file not found: $srcCfg. Pick one from $(Join-Path $repoRoot 'configs') or generate one with: python3 scripts/gen_config.py --bios <file>"
}

if (Test-Path -LiteralPath "${letter}:\") {
    Fail "Drive letter ${letter}: is already in use. Pass a free one with -DriveLetter."
}

# --- Mount ESP, copy, dismount ----------------------------------------------

$mountPoint = "${letter}:"
Write-Host "Mounting EFI System Partition on $mountPoint ..."
& mountvol.exe $mountPoint /s | Out-Null
if ($LASTEXITCODE -ne 0) {
    Fail "mountvol $mountPoint /s failed (exit code $LASTEXITCODE)."
}

try {
    $rootDir    = "${letter}:\"
    $srepDir    = Join-Path $rootDir 'EFI\SREP'
    $targetEfi  = Join-Path $srepDir 'BOOTX64.efi'
    $targetCfg1 = Join-Path $rootDir 'SREP_Config.cfg'
    $targetCfg2 = Join-Path $srepDir 'SREP_Config.cfg'

    if (-not (Test-Path -LiteralPath $srepDir)) {
        New-Item -ItemType Directory -Path $srepDir -Force | Out-Null
    }

    Copy-Item -LiteralPath $srcEfi -Destination $targetEfi -Force
    Copy-Item -LiteralPath $srcCfg -Destination $targetCfg1 -Force
    Copy-Item -LiteralPath $srcCfg -Destination $targetCfg2 -Force

    Write-Host 'Installed on ESP:'
    Write-Host '  EFI\SREP\BOOTX64.efi'
    Write-Host '  SREP_Config.cfg'
    Write-Host '  EFI\SREP\SREP_Config.cfg'
}
finally {
    & mountvol.exe $mountPoint /d | Out-Null
}

Write-Host ''
Write-Host 'Remaining manual step - register the driver in the UEFI boot variables:'
Write-Host '  1. Boot the USB with the UEFI Shell (F12). startup.nsh on the USB registers'
Write-Host '     the driver automatically.'
Write-Host '  2. Or run it manually from the UEFI Shell:'
Write-Host '       bcfg driver add 0 fsX:\EFI\SREP\BOOTX64.efi "SREP-Patch"'
Write-Host '       bcfg driver dump'
Write-Host '     (replace fsX with the internal ESP, e.g. fs0)'
Write-Host '  3. Reboot and press F2 - the Advanced tab should now be visible.'
