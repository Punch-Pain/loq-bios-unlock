#Requires -Version 5.1
<#
.SYNOPSIS
    Copy the SREP payload to an already FAT32-formatted removable USB drive.
.DESCRIPTION
    Does NOT format the drive. Verifies the volume is removable and FAT32,
    then copies EFI\Boot\BOOTX64.efi, EFI\Boot\BOOTX64_SHELL.efi,
    SREP_Config.cfg and startup.nsh to the drive root. SREP_Config.cfg comes
    from -Config (default: configs\lenovo_loq_15irx11_83sc.cfg).
.EXAMPLE
    .\scripts\make_usb.ps1 -Drive E
.EXAMPLE
    .\scripts\make_usb.ps1 -Drive E -Config configs\kfcn29ww.cfg
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Drive,
    [string]$Config = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Fail {
    param([string]$Message)
    Write-Error -Message $Message -ErrorAction Continue
    exit 1
}

$letter = $Drive.TrimEnd(':').ToUpperInvariant()
if ($letter -notmatch '^[A-Z]$') {
    Fail "Invalid drive letter '$Drive'. Usage: .\scripts\make_usb.ps1 -Drive E"
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$payload  = Join-Path $repoRoot 'payload'
$cfgPath  = if ($Config) { $Config } else { Join-Path $repoRoot 'configs\lenovo_loq_15irx11_83sc.cfg' }

if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) {
    Fail "Config file not found: $cfgPath. Pick one from $(Join-Path $repoRoot 'configs') or generate one with: python3 scripts/gen_config.py --bios <file>"
}

$items = @(
    @{ Src = (Join-Path $payload 'EFI\Boot\BOOTX64.efi');       Dst = 'EFI\Boot\BOOTX64.efi' },
    @{ Src = (Join-Path $payload 'EFI\Boot\BOOTX64_SHELL.efi'); Dst = 'EFI\Boot\BOOTX64_SHELL.efi' },
    @{ Src = $cfgPath;                                          Dst = 'SREP_Config.cfg' },
    @{ Src = (Join-Path $payload 'startup.nsh');                Dst = 'startup.nsh' }
)

foreach ($item in $items) {
    if (-not (Test-Path -LiteralPath $item.Src -PathType Leaf)) {
        Fail "Payload file missing: $($item.Src)"
    }
}

# --- Verify the target volume ------------------------------------------------

$volume = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
if ($null -eq $volume) {
    Fail "No volume found on drive letter ${letter}:"
}
if ($volume.DriveType -ne 'Removable') {
    Fail "Volume ${letter}: is not removable (DriveType: $($volume.DriveType)). Refusing."
}
if ($volume.FileSystem -ne 'FAT32') {
    Fail "Volume ${letter}: is $($volume.FileSystem), not FAT32. Format it as FAT32 first (this script does not format)."
}

$partition = Get-Partition -DriveLetter $letter -ErrorAction SilentlyContinue
if ($null -eq $partition) {
    Fail "No partition found for drive letter ${letter}:"
}
$disk = Get-Disk -Number $partition.DiskNumber
if ($disk.IsBoot -or $disk.IsSystem) {
    Fail "Disk $($partition.DiskNumber) is the boot/system disk. Refusing."
}
if ($disk.BusType -notin @('USB', 'SD', 'MMC')) {
    Fail "Disk $($partition.DiskNumber) has bus type $($disk.BusType), not USB/SD/MMC. Refusing."
}

Write-Host "Target: ${letter}: ($($volume.FileSystemLabel), $([math]::Round($volume.Size / 1GB, 2)) GB, $($disk.FriendlyName))"

# --- Copy payload ------------------------------------------------------------

$root = "${letter}:\"
foreach ($item in $items) {
    $dstPath = Join-Path $root $item.Dst
    $dstDir  = Split-Path -Parent $dstPath
    if (-not (Test-Path -LiteralPath $dstDir)) {
        New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
    }
    Copy-Item -LiteralPath $item.Src -Destination $dstPath -Force
    Write-Host "Copied $($item.Dst)"
}

Write-Host ''
Write-Host "USB stick ${letter}: is ready."
Write-Host 'Next steps:'
Write-Host '  1. Reboot and press F12 (boot menu), select the USB UEFI entry.'
Write-Host '  2. Let the UEFI Shell run startup.nsh (registers the SREP driver on the internal ESP).'
Write-Host '  3. Reboot and enter F2 setup - the Advanced tab should now be visible.'
