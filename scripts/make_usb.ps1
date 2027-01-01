#Requires -Version 5.1
<#
.SYNOPSIS
    Build the SREP setup stick on an already FAT32-formatted removable USB drive.
.DESCRIPTION
    Does NOT format the drive. Verifies the volume is removable and FAT32,
    then copies the UEFI Shell to EFI\Boot\BOOTX64.efi (the default boot file,
    so the firmware auto-boots it) and startup.nsh to the drive root. The
    autorun registers the SREP driver that install_esp.ps1 staged on the
    internal ESP; the stick carries no SREP binary and no config.
.EXAMPLE
    .\scripts\make_usb.ps1 -Drive E
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Drive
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

$items = @(
    @{ Src = (Join-Path $payload 'EFI\Boot\BOOTX64_SHELL.efi'); Dst = 'EFI\Boot\BOOTX64.efi' },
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
Write-Host "Setup stick ${letter}: is ready."
Write-Host 'Next steps:'
Write-Host '  1. Make sure .\scripts\install_esp.ps1 has been run first - the stick needs'
Write-Host '     SREP already staged on the internal ESP (it carries no SREP itself).'
Write-Host '  2. Reboot, press F12 (boot menu) and select the USB. The UEFI Shell runs'
Write-Host '     startup.nsh automatically and registers the SREP driver.'
Write-Host '  3. Remove the stick when the success screen says so. F2 now shows the'
Write-Host '     Advanced tab on every boot.'
