#Requires -Version 5.1
<#
.SYNOPSIS
    Collect SREP diagnostics logs (SREP.log) from a USB stick or the internal ESP.
.DESCRIPTION
    Copies every *.log file from the root of the USB stick (or the internal EFI
    System Partition) into the gitignored logs\ folder of this repository, with
    a timestamp prefix: logs\<YYYYMMDD-HHMMSS>_<name>.
    Logs written by the UEFI Shell are UTF-16LE; collected copies that look
    UTF-16 are converted to UTF-8 in place (the original is kept on failure).
    -Esp requires an elevated PowerShell (mountvol /s).
.EXAMPLE
    .\scripts\collect_logs.ps1 -UsbDrive E
.EXAMPLE
    .\scripts\collect_logs.ps1 -Esp
#>
[CmdletBinding()]
param(
    [string]$UsbDrive = '',
    [switch]$Esp,
    [string]$DriveLetter = 'S'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Fail {
    param([string]$Message)
    Write-Error -Message $Message -ErrorAction Continue
    exit 1
}

if ($Esp -and $UsbDrive) {
    Fail "Use either -UsbDrive or -Esp, not both."
}
if (-not $Esp -and -not $UsbDrive) {
    Fail "Specify -UsbDrive <letter> or -Esp. Example: .\scripts\collect_logs.ps1 -UsbDrive E"
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$logDir   = Join-Path $repoRoot 'logs'
$stamp    = Get-Date -Format 'yyyyMMdd-HHmmss'

# The UEFI Shell writes logs as UTF-16LE (BOM optional, ASCII chars carry NUL
# high bytes). Convert a collected copy to UTF-8 when it looks UTF-16; on any
# failure keep the original untouched.
function Convert-LogToUtf8 {
    param([string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $looksUtf16 = ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE)
    if (-not $looksUtf16) {
        for ($i = 1; $i -lt $bytes.Length; $i += 2) {
            if ($bytes[$i] -eq 0) { $looksUtf16 = $true; break }
        }
    }
    if (-not $looksUtf16) { return }
    # Write the converted text to a temp file first and only replace the
    # collected copy once that succeeded, so a failure never truncates it.
    $tmp = "$Path.utf8.tmp"
    try {
        $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::Unicode)
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($tmp, $text, $utf8)
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }
    catch {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
        Write-Warning "Could not convert $(Split-Path -Leaf $Path) from UTF-16LE to UTF-8; keeping original."
    }
}

$rootPath = $null
$mountedEsp = $false

if ($Esp) {
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) {
        Fail "-Esp needs an elevated PowerShell: mountvol /s can only mount the EFI System Partition from an Administrator prompt. Right-click PowerShell and choose 'Run as Administrator', or use -UsbDrive <letter> for a USB stick."
    }
    $letter = $DriveLetter.TrimEnd(':').ToUpperInvariant()
    if ($letter -notmatch '^[A-Z]$') {
        Fail "Invalid drive letter '$DriveLetter'. Use a single letter A-Z."
    }
    if (Test-Path -LiteralPath "${letter}:\") {
        Fail "Drive letter ${letter}: is already in use. Pass a free one with -DriveLetter."
    }
    Write-Host "Mounting EFI System Partition on ${letter}: ..."
    & mountvol.exe "${letter}:" /s | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Fail "mountvol ${letter}: /s failed (exit code $LASTEXITCODE)."
    }
    $mountedEsp = $true
    $rootPath = "${letter}:\"
}
else {
    $letter = $UsbDrive.TrimEnd(':', '\').ToUpperInvariant()
    if ($letter -notmatch '^[A-Z]$') {
        Fail "Invalid drive letter '$UsbDrive'. Use a single letter A-Z, e.g. -UsbDrive E."
    }
    $rootPath = "${letter}:\"
    if (-not (Test-Path -LiteralPath $rootPath -PathType Container)) {
        Fail "Drive ${letter}: not found. Plug in the USB stick and pass its letter, e.g. -UsbDrive E."
    }
    foreach ($storageCmd in @('Get-Disk', 'Get-Partition', 'Get-Volume')) {
        if (-not (Get-Command -Name $storageCmd -ErrorAction SilentlyContinue)) {
            Fail 'this script needs Windows 8 or newer (the Storage PowerShell module with Get-Disk, Get-Partition and Get-Volume is not available).'
        }
    }
    $vol = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
    if ($null -eq $vol) {
        Fail "No volume found on drive letter ${letter}:. Pass the drive letter of the FAT32 USB stick, e.g. -UsbDrive E."
    }
    $part = Get-Partition -DriveLetter $letter -ErrorAction SilentlyContinue
    if ($null -eq $part) {
        Fail "No partition found for drive letter ${letter}:. Pass the drive letter of the FAT32 USB stick, e.g. -UsbDrive E."
    }
    $disk = Get-Disk -Number $part.DiskNumber -ErrorAction SilentlyContinue
    if ($null -ne $disk) {
        if ($disk.IsBoot -or $disk.IsSystem) {
            Fail "Disk $($part.DiskNumber) is the boot/system disk. Refusing to read logs from ${letter}:."
        }
    }
    # USB sticks and USB SSDs can report DriveType 'Fixed', so accept either a
    # removable volume or a disk on a USB/SD/MMC bus.
    $isRemovable = ("$($vol.DriveType)" -eq 'Removable')
    $isUsbBus = ($null -ne $disk) -and (@('USB', 'SD', 'MMC') -contains "$($disk.BusType)")
    if (-not ($isRemovable -or $isUsbBus)) {
        $busText = if ($null -ne $disk) { "$($disk.BusType)" } else { 'unknown' }
        Fail "Volume ${letter}: is not a removable/USB volume (DriveType: $($vol.DriveType), bus: $busText). Refusing. Pass the USB stick's drive letter, or use -Esp for the internal ESP."
    }
    if ("$($vol.FileSystem)" -ne 'FAT32') {
        Fail "Volume ${letter}: is $($vol.FileSystem), not FAT32. Refusing. Pass the FAT32 USB stick's drive letter, or use -Esp for the internal ESP."
    }
}

$collected = @()
try {
    $logs = @(Get-ChildItem -LiteralPath $rootPath -Filter '*.log' -File -ErrorAction SilentlyContinue)
    if ($logs.Count -gt 0) {
        if (-not (Test-Path -LiteralPath $logDir -PathType Container)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }
        foreach ($log in $logs) {
            $dest = Join-Path $logDir ("{0}_{1}" -f $stamp, $log.Name)
            Copy-Item -LiteralPath $log.FullName -Destination $dest -Force
            Convert-LogToUtf8 -Path $dest
            $collected += $dest
        }
    }
}
finally {
    if ($mountedEsp) {
        try {
            & mountvol.exe "${letter}:" /d | Out-Null
            if ($LASTEXITCODE -ne 0) {
                Write-Warning "mountvol ${letter}: /d failed (exit code $LASTEXITCODE); the ESP may still be mounted on ${letter}:. Dismount it manually with: mountvol ${letter}: /d"
            }
        }
        catch {
            Write-Warning "Failed to dismount ${letter}: ($($_.Exception.Message)); the ESP may still be mounted. Dismount it manually with: mountvol ${letter}: /d"
        }
    }
}

if ($collected.Count -eq 0) {
    Write-Host "No *.log files found at $rootPath (looked for SREP.log at the filesystem root)."
    Write-Host "Nothing collected. Check that this is the device you booted SREP from."
    exit 1
}

Write-Host "Collected $($collected.Count) log file(s) from $rootPath into $logDir`:"
foreach ($f in $collected) {
    Write-Host ("  logs\{0}" -f (Split-Path -Leaf $f))
}
Write-Host ''
Write-Host 'Attach these files to a GitHub issue: https://github.com/Punch-Pain/loq-bios-unlock/issues'
