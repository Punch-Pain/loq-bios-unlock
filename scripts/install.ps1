#Requires -Version 5.1
<#
.SYNOPSIS
    Install SREP on the internal ESP and build the SREP setup USB stick (Windows).
.DESCRIPTION
    One script for the whole setup. Detects the machine from SMBIOS (CIM),
    picks the config from configs\catalog.json, stages the driver on the
    internal ESP (EFI\SREP\BOOTX64.efi, SREP_Config.cfg) and copies the UEFI
    Shell (EFI\Boot\BOOTX64.efi) plus startup.nsh to a removable USB stick.

    Unlike scripts\install.sh on Linux, this script does NOT format the stick:
    the stick must already be formatted FAT32. The script replaces the two
    setup files on it after an explicit yes/y confirmation.
.EXAMPLE
    .\scripts\install.ps1
.EXAMPLE
    .\scripts\install.ps1 -Check
.EXAMPLE
    .\scripts\install.ps1 -AllowUnverifiedBios
.EXAMPLE
    .\scripts\install.ps1 -EspDrive T -UsbDrive E
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [string]$EspDrive = 'S',
    [string]$UsbDrive = '',
    [switch]$SkipUsb,
    [switch]$AllowUnverifiedBios
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Fail {
    param([string]$Message)
    Write-Error -Message $Message -ErrorAction Continue
    exit 1
}

# Read-Host throws when console input is redirected (pipe/file/service). Turn
# that into a plain-language failure instead of a raw stack trace.
function Read-Answer {
    param([string]$Prompt)
    try {
        return (Read-Host $Prompt)
    }
    catch {
        Fail "Cannot prompt for input ($($_.Exception.Message)). Run this script interactively in a console window, or use the non-interactive parameters (-EspDrive, -UsbDrive, -SkipUsb)."
    }
}

function Get-MachineInfo {
    try {
        $cs   = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $bb   = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction Stop
        $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop
    }
    catch {
        Fail "Could not read SMBIOS/hardware information through Windows CIM ($($_.Exception.Message)). Run this script on the physical PC in a normal Windows PowerShell console."
    }
    if ($null -eq $cs -or $null -eq $bb -or $null -eq $bios) {
        Fail 'SMBIOS data unavailable: Windows CIM returned no computer/BIOS information, so this machine cannot be identified. Run this script on the physical PC (not in a VM or container).'
    }
    $biosVersion = "$($bios.SMBIOSBIOSVersion)".Trim()
    if (-not $biosVersion) {
        Fail 'SMBIOS data unavailable: Windows returned no BIOS version (Win32_BIOS.SMBIOSBIOSVersion is empty), so no config can be chosen. Run this script on the physical PC (not in a VM or container).'
    }
    $candidates = @(
        "$($bb.Product)",
        "$($cs.Model)",
        "$($cs.SystemFamily)"
    ) | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    [pscustomobject]@{
        Vendor     = "$($cs.Manufacturer)".Trim()
        Model      = "$($bb.Product)".Trim()       # MTM / machine type
        Family     = "$($cs.Model)".Trim()         # marketing name
        Bios       = $biosVersion
        Candidates = @($candidates)
    }
}

# --- configs\catalog.json ----------------------------------------------------
# Catalog match rule (coordinated with scripts/install.sh):
#   - entry with mtm or family: BIOS version starts with bios_prefix AND
#     (mtm matches OR family matches)
#   - entry without mtm and without family: the BIOS version must equal an
#     exact entry version (a value in verified_bios, or the legacy
#     bios_version field); if the entry has neither it never matches.
# Verification (after an identity match): the BIOS version is VERIFIED when
# it is in the entry's verified_bios list or equals its bios_version (case-
# insensitive, trimmed); a bare prefix match for an untested version is
# UNVERIFIED.
# The catalog is validated strictly so a broken file is reported as such
# instead of crashing under Set-StrictMode.

function Get-EntryText {
    param([object]$Entry, [string]$Name)
    $prop = $Entry.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return '' }
    return "$($prop.Value)".Trim()
}

# Verified BIOS versions of an entry: verified_bios (a list, but also accept a
# single string) plus the legacy bios_version field, trimmed, uppercased,
# de-duplicated in order.
function Get-EntryVersions {
    param([object]$Entry)
    $versions = New-Object System.Collections.ArrayList
    $rawLists = @()
    $vbProp = $Entry.PSObject.Properties['verified_bios']
    if ($null -ne $vbProp -and $null -ne $vbProp.Value) {
        $rawLists += ,@($vbProp.Value)
    }
    $bvProp = $Entry.PSObject.Properties['bios_version']
    if ($null -ne $bvProp -and $null -ne $bvProp.Value) {
        $rawLists += ,@($bvProp.Value)
    }
    foreach ($rawList in $rawLists) {
        foreach ($item in @($rawList)) {
            if ($null -eq $item) { continue }
            $v = "$item".Trim().ToUpperInvariant()
            if ($v -and ($versions -notcontains $v)) { [void]$versions.Add($v) }
        }
    }
    return $versions.ToArray()
}

function Read-Catalog {
    param([string]$CatalogPath)
    $invalid = 'configs\catalog.json is missing or invalid'
    if (-not (Test-Path -LiteralPath $CatalogPath -PathType Leaf)) {
        Fail "$invalid (file not found: $CatalogPath)"
    }
    $raw = $null
    $catalog = $null
    try {
        $raw = Get-Content -LiteralPath $CatalogPath -Raw -ErrorAction Stop
        if ($null -ne $raw) {
            $catalog = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        }
    }
    catch {
        Fail "$invalid (cannot read or parse the JSON: $($_.Exception.Message))"
    }
    if ($null -eq $raw -or [string]::IsNullOrWhiteSpace($raw)) {
        Fail "$invalid (the file is empty)"
    }
    if ($raw.Trim()[0] -ne '{') {
        # Catches array/scalar roots even where ConvertFrom-Json unrolls a
        # single-element top-level array into an object
        Fail "$invalid (the top level must be a JSON object with a 'devices' array)"
    }
    if ($null -eq $catalog -or $catalog -isnot [System.Management.Automation.PSCustomObject]) {
        Fail "$invalid (the top level must be a JSON object with a 'devices' array)"
    }
    $devicesProp = $catalog.PSObject.Properties['devices']
    if ($null -eq $devicesProp -or $null -eq $devicesProp.Value) {
        Fail "$invalid ('devices' array is missing)"
    }
    $devices = $devicesProp.Value
    if ($devices -is [System.Management.Automation.PSCustomObject]) {
        # Windows PowerShell 5.1 unrolls single-element JSON arrays to a scalar
        $devices = @($devices)
    }
    elseif ($devices -isnot [System.Array]) {
        Fail "$invalid ('devices' must be an array)"
    }
    $devices = @($devices)
    $allowed = @('config', 'device', 'vendor', 'mtm', 'family', 'bios_prefix', 'bios_version')
    $entries = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $devices.Count; $i++) {
        $entry = $devices[$i]
        if ($null -eq $entry -or $entry -isnot [System.Management.Automation.PSCustomObject]) {
            Fail "$invalid (devices[$i] is not a JSON object)"
        }
        foreach ($name in $allowed) {
            $prop = $entry.PSObject.Properties[$name]
            if ($null -eq $prop) { continue }
            if ($prop.Value -isnot [string]) {
                Fail "$invalid (devices[$i].$name must be a string)"
            }
        }
        $vbProp = $entry.PSObject.Properties['verified_bios']
        if ($null -ne $vbProp -and $null -ne $vbProp.Value) {
            $vbValue = $vbProp.Value
            if ($vbValue -is [string]) {
                if (-not $vbValue.Trim()) {
                    Fail "$invalid (devices[$i].verified_bios must be a list of BIOS version strings)"
                }
            }
            elseif ($vbValue -is [System.Array]) {
                foreach ($item in $vbValue) {
                    if ($item -isnot [string]) {
                        Fail "$invalid (devices[$i].verified_bios must be a list of strings)"
                    }
                }
            }
            else {
                Fail "$invalid (devices[$i].verified_bios must be a list of strings)"
            }
        }
        if (-not (Get-EntryText -Entry $entry -Name 'config')) {
            Fail "$invalid (devices[$i] has no 'config' string)"
        }
        [void]$entries.Add($entry)
    }
    return $entries.ToArray()
}

function Get-CatalogMatch {
    param([object]$Machine, [string]$CatalogPath)
    $entries = @(Read-Catalog -CatalogPath $CatalogPath)
    $bios = "$($Machine.Bios)".Trim().ToUpperInvariant()
    if (-not $bios) { return $null }
    $candidates = @()
    foreach ($c in @($Machine.Candidates)) {
        if ($c) { $candidates += "$c".Trim().ToLowerInvariant() }
    }
    foreach ($entry in $entries) {
        $eMtm    = (Get-EntryText -Entry $entry -Name 'mtm').ToLowerInvariant()
        $eFamily = (Get-EntryText -Entry $entry -Name 'family').ToLowerInvariant()
        $versions = @(Get-EntryVersions -Entry $entry)
        if ($eMtm -or $eFamily) {
            $prefix = (Get-EntryText -Entry $entry -Name 'bios_prefix').ToUpperInvariant()
            if (-not $prefix) { continue }
            if (-not $bios.StartsWith($prefix)) { continue }
            $matched = (($eMtm -ne '') -and ($candidates -contains $eMtm)) -or
                       (($eFamily -ne '') -and ($candidates -contains $eFamily))
            if (-not $matched) { continue }
        }
        else {
            if ($versions.Count -eq 0) { continue }
            if ($versions -notcontains $bios) { continue }
        }
        $config = Get-EntryText -Entry $entry -Name 'config'
        if (-not $config) { continue }
        $device = Get-EntryText -Entry $entry -Name 'device'
        if (-not $device) { $device = $config }
        $verifiedList = if ($versions.Count -gt 0) { $versions -join ', ' } else { 'none' }
        return [pscustomobject]@{
            Config       = $config
            Device       = $device
            IsVerified   = ($versions -contains $bios)
            VerifiedList = $verifiedList
        }
    }
    return $null
}

function Show-Unsupported {
    Write-Host 'No config exists for this machine yet. To add support:'
    Write-Host '  1. Download your model''s BIOS update from your vendor''s support site'
    Write-Host '     (Lenovo: https://pcsupport.lenovo.com)'
    Write-Host '  2. py -3 scripts\gen_config.py --bios <downloaded .exe>'
    Write-Host '     (or "python3 scripts/gen_config.py" on Linux/macOS; it discovers the'
    Write-Host '     form-set patterns and writes configs/<device>.cfg plus a catalog entry)'
    Write-Host '  3. Run this script again.'
}

$repoRoot      = Split-Path -Parent $PSScriptRoot
$catalogPath   = Join-Path $repoRoot 'configs\catalog.json'
$payloadDir    = Join-Path $repoRoot 'payload'
$srcSrepEfi    = Join-Path $payloadDir 'EFI\Boot\BOOTX64.efi'
$srcShellEfi   = Join-Path $payloadDir 'EFI\Boot\BOOTX64_SHELL.efi'
$srcStartupNsh = Join-Path $payloadDir 'startup.nsh'

# --- Machine detection + catalog-driven config -------------------------------
$machine = Get-MachineInfo
Write-Host 'Machine detected:'
Write-Host "  Vendor : $($machine.Vendor)"
Write-Host "  Model  : $($machine.Model)  (MTM)"
Write-Host "  Family : $($machine.Family)"
Write-Host "  BIOS   : $($machine.Bios)"

$match = Get-CatalogMatch -Machine $machine -CatalogPath $catalogPath
if ($null -eq $match) {
    Show-Unsupported
    exit 1
}
$cfgPath = Join-Path (Join-Path $repoRoot 'configs') $match.Config
Write-Host "  Config : configs\$($match.Config)  ($($match.Device))"
if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) {
    Fail "configs\catalog.json selects $($match.Config) for this machine, but configs\$($match.Config) is missing. Regenerate it with: py -3 scripts\gen_config.py --bios <BIOS .exe>"

}
$unverifiedGuidance = "BIOS $($machine.Bios) was not verified for this device (verified: $($match.VerifiedList)). The config may not apply — patterns may have changed." +
    [Environment]::NewLine +
    'generate a config for this BIOS with gen_config.py --bios <the new BIOS .exe>, or re-run with -AllowUnverifiedBios to force'
if ($match.IsVerified) {
    Write-Host "  BIOS   : $($machine.Bios) is VERIFIED for configs\$($match.Config) (verified: $($match.VerifiedList))"
}
else {
    Write-Host "  BIOS   : $($machine.Bios) is UNVERIFIED for configs\$($match.Config)"
    Write-Host $unverifiedGuidance
    if ($Check) {
        Write-Host "UNVERIFIED: this machine matches configs\$($match.Config), but BIOS $($machine.Bios) has not been verified against it."
        exit 1
    }
    if ($AllowUnverifiedBios) {
        Write-Host '  -AllowUnverifiedBios given: continuing despite the unverified BIOS.'
    }
    else {
        $inputRedirected = $false
        try { $inputRedirected = [Console]::IsInputRedirected } catch { $inputRedirected = $true }
        if ($inputRedirected) {
            Fail ($unverifiedGuidance + [Environment]::NewLine + "ERROR: aborted - BIOS $($machine.Bios) is not verified for this device.")
        }
        $answer = Read-Answer 'Continue anyway? [y/N]'
        if ($null -eq $answer) { $answer = '' }
        if ($answer.Trim().ToLowerInvariant() -notin @('y', 'yes')) {
            Fail ($unverifiedGuidance + [Environment]::NewLine + "ERROR: aborted - BIOS $($machine.Bios) is not verified for this device.")
        }
        Write-Host 'Continuing despite the unverified BIOS.'
    }
}
if ($Check) {
    Write-Host "SUPPORTED: this machine matches configs\$($match.Config) and BIOS $($machine.Bios) is verified."
    exit 0
}

# --- Prerequisite checks (only needed once something is about to be written)
foreach ($storageCmd in @('Get-Disk', 'Get-Partition', 'Get-Volume')) {
    if (-not (Get-Command -Name $storageCmd -ErrorAction SilentlyContinue)) {
        Fail 'this script needs Windows 8 or newer (the Storage PowerShell module with Get-Disk, Get-Partition and Get-Volume is not available).'
    }
}
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Fail 'The ESP step needs an elevated PowerShell (Run as Administrator). Re-run from an elevated prompt, or use -Check for diagnostics (it writes nothing).'
}

# --- ESP step ----------------------------------------------------------------
if (-not (Test-Path -LiteralPath $srcSrepEfi -PathType Leaf)) {
    Fail "Payload file missing: $srcSrepEfi"
}

function Get-FreeDriveLetters {
    $used = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
              ForEach-Object { "$($_.Name)".ToUpperInvariant() })
    $free = @()
    foreach ($c in @('S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
                     'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
                     'N', 'O', 'P', 'Q', 'R')) {
        if ($used -contains $c) { continue }
        if (Test-Path -LiteralPath "${c}:\") { continue }
        $free += $c
    }
    return $free
}

$letter = $EspDrive.TrimEnd(':').ToUpperInvariant()
if ($letter -notmatch '^[A-Z]$') {
    Fail "Invalid drive letter '$EspDrive'. Use a single letter A-Z."
}
$freeLetterList = @(Get-FreeDriveLetters)
if ($freeLetterList.Count -eq 0) {
    Fail 'No free drive letter is available for mounting the EFI System Partition. Unmap a drive letter (net use /delete, subst /d, ...) and re-run.'
}
if ($freeLetterList -notcontains $letter) {
    if ($PSBoundParameters.ContainsKey('EspDrive')) {
        Fail "Drive letter ${letter}: is already in use. Pass a free one with -EspDrive. Free letters: $($freeLetterList -join ', ')."
    }
    $pick = $freeLetterList[0]
    Write-Host "Drive letter ${letter}: is already in use; using ${pick}: for the ESP instead."
    $letter = $pick
}

$mountPoint  = "${letter}:"
$espState    = 'installed'
$verifyFailures = @()

Write-Host "Mounting EFI System Partition on $mountPoint ..."
& mountvol.exe $mountPoint /s | Out-Null
if ($LASTEXITCODE -ne 0) {
    Fail "Could not mount the EFI System Partition with 'mountvol $mountPoint /s' (exit code $LASTEXITCODE). Make sure this is an elevated PowerShell (Run as Administrator) and that BitLocker/device encryption is not blocking the ESP, then re-run."
}
try {
    $rootDir    = "${letter}:\"
    $srepDir    = Join-Path $rootDir 'EFI\SREP'
    $targetEfi  = Join-Path $srepDir 'BOOTX64.efi'
    $targetCfg1 = Join-Path $rootDir 'SREP_Config.cfg'
    $targetCfg2 = Join-Path $srepDir 'SREP_Config.cfg'

    if (Test-Path -LiteralPath $targetEfi -PathType Leaf) {
        Write-Host "SREP is already installed on ${letter}:\"
        $choice = Read-Answer 'Choose [k]eep, [r]einstall or [d]elete (remove) [default: keep]'
        if ($null -eq $choice) { $choice = '' }
        $action = ''
        switch ($choice.Trim().ToLowerInvariant()) {
            ''          { $action = 'keep' }
            'k'         { $action = 'keep' }
            'keep'      { $action = 'keep' }
            'r'         { $action = 'reinstall' }
            'reinstall' { $action = 'reinstall' }
            'd'         { $action = 'remove' }
            'delete'    { $action = 'remove' }
            'remove'    { $action = 'remove' }
            'rm'        { $action = 'remove' }
            default     { $action = '' }
        }
        if (-not $action) {
            Fail "unknown choice: $choice (expected keep, reinstall or remove)"
        }
        if ($action -eq 'keep') {
            Write-Host "Verifying existing installation on ${letter}:\ against the payload:"
            $checks = @(
                @{ Path = $targetEfi;  Label = 'EFI\SREP\BOOTX64.efi';     Src = $srcSrepEfi }
                @{ Path = $targetCfg1; Label = 'SREP_Config.cfg';          Src = $cfgPath }
                @{ Path = $targetCfg2; Label = 'EFI\SREP\SREP_Config.cfg'; Src = $cfgPath }
            )
            foreach ($check in $checks) {
                $ok = (Test-Path -LiteralPath $check.Path -PathType Leaf) -and
                      ((Get-FileHash -LiteralPath $check.Path -Algorithm SHA256).Hash -eq
                       (Get-FileHash -LiteralPath $check.Src  -Algorithm SHA256).Hash)
                if ($ok) {
                    Write-Host "  $($check.Label) matches payload"
                }
                else {
                    Write-Host "  $($check.Label) DIFFERS from payload"
                    $verifyFailures += $check.Label
                }
            }
            $espState = 'kept'
        }
        elseif ($action -eq 'remove') {
            if (Test-Path -LiteralPath $srepDir) {
                Remove-Item -LiteralPath $srepDir -Recurse -Force
            }
            if (Test-Path -LiteralPath $targetCfg1) {
                Remove-Item -LiteralPath $targetCfg1 -Force
            }
            $espState = 'removed'
        }
        else {
            $espState = 'reinstall'
            Write-Host "Reinstalling SREP on ${letter}:\ ..."
        }
    }

    if ($espState -eq 'installed' -or $espState -eq 'reinstall') {
        if (-not (Test-Path -LiteralPath $srepDir)) {
            New-Item -ItemType Directory -Path $srepDir -Force | Out-Null
        }
        Copy-Item -LiteralPath $srcSrepEfi -Destination $targetEfi -Force
        Copy-Item -LiteralPath $cfgPath -Destination $targetCfg1 -Force
        Copy-Item -LiteralPath $cfgPath -Destination $targetCfg2 -Force
        $espState = 'installed'
        Write-Host 'Installed on ESP:'
        Write-Host '  EFI\SREP\BOOTX64.efi   (from payload\EFI\Boot\BOOTX64.efi)'
        Write-Host "  SREP_Config.cfg        (from configs\$($match.Config))"
        Write-Host '  EFI\SREP\SREP_Config.cfg'
    }
}
finally {
    try {
        & mountvol.exe $mountPoint /d | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "mountvol $mountPoint /d failed (exit code $LASTEXITCODE); ${letter}: may still be mounted. Dismount it manually with: mountvol ${letter}: /d"
        }
    }
    catch {
        Write-Warning "Failed to dismount ${letter}: ($($_.Exception.Message)); the ESP may still be mounted. Dismount it manually with: mountvol ${letter}: /d"
    }
}

if ($espState -eq 'kept') {
    if ($verifyFailures.Count -gt 0) {
        Fail ("existing installation does not match the payload/config (" +
              ($verifyFailures -join ', ') +
              '); re-run and choose reinstall to fix.')
    }
    Write-Host 'Existing installation kept; nothing was changed.'
}
elseif ($espState -eq 'removed') {
    Write-Host "Removed SREP from the ESP on ${letter}:\"
    Write-Host '  EFI\SREP\'
    Write-Host '  SREP_Config.cfg'
    Write-Host ''
    Write-Host 'Remaining manual step - remove the registered driver entry (the OS cannot'
    Write-Host 'modify UEFI boot variables). The setup stick is still needed for this:'
    Write-Host '  1. Boot the setup stick and hold ESC at the "skip startup.nsh" prompt to get'
    Write-Host '     an interactive UEFI Shell.'
    Write-Host '  2. Run:'
    Write-Host '       bcfg driver rm 0'
    Write-Host '       bcfg driver dump'
    Write-Host '     (bcfg driver dump must no longer list SREP-Patch)'
    Write-Host '  3. Type exit, remove the stick and reboot.'
}

# --- USB step ----------------------------------------------------------------
function Get-UsbDiskRows {
    $rows = @()
    $disks = Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsBoot -and -not $_.IsSystem }
    foreach ($disk in @($disks)) {
        $part = Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue |
                Where-Object { $_.DriveLetter } | Select-Object -First 1
        $vol = $null
        if ($null -ne $part) {
            $vol = Get-Volume -DriveLetter $part.DriveLetter -ErrorAction SilentlyContinue
        }
        $rows += [pscustomobject]@{
            DiskNumber  = $disk.Number
            Name        = "$($disk.FriendlyName)"
            SizeGB      = [math]::Round($disk.Size / 1GB, 2)
            Letter      = if ($null -ne $vol) { "$($vol.DriveLetter)" } else { '' }
            FileSystem  = if ($null -ne $vol) { "$($vol.FileSystem)" } else { '' }
            DriveType   = if ($null -ne $vol) { "$($vol.DriveType)" } else { '' }
            Label       = if ($null -ne $vol) { "$($vol.FileSystemLabel)" } else { '' }
        }
    }
    return $rows
}

function Invoke-UsbStep {
    param([string]$RequestedLetter)

    foreach ($payloadFile in @($srcShellEfi, $srcStartupNsh)) {
        if (-not (Test-Path -LiteralPath $payloadFile -PathType Leaf)) {
            Fail "Payload file missing: $payloadFile"
        }
    }

    $usbLetter = ''
    if ($RequestedLetter) {
        $usbLetter = $RequestedLetter.TrimEnd(':').ToUpperInvariant()
        if ($usbLetter -notmatch '^[A-Z]$') {
            Fail "Invalid USB drive letter '$RequestedLetter'. Use a single letter A-Z."
        }
    }
    else {
        $rows = @(Get-UsbDiskRows)
        if ($rows.Count -eq 0) {
            Fail 'no removable USB disk found (BusType USB, not the boot/system disk). Plug one in or pass -UsbDrive E.'
        }
        Write-Host 'Removable USB disks:'
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $row = $rows[$i]
            $letterText = if ($row.Letter) { "$($row.Letter):" } else { '(no drive letter)' }
            $fsText = if ($row.FileSystem) { $row.FileSystem } else { 'no volume' }
            Write-Host "  $($i + 1)) $letterText  $($row.SizeGB) GB  $($row.Name)  [$fsText]"
        }
        $selection = Read-Answer "Select the USB stick [1-$($rows.Count)]"
        $index = 0
        if ($null -eq $selection -or -not [int]::TryParse($selection.Trim(), [ref]$index)) {
            Fail "invalid selection: $selection"
        }
        if ($index -lt 1 -or $index -gt $rows.Count) {
            Fail "selection out of range: $selection (expected 1-$($rows.Count))"
        }
        $chosen = $rows[$index - 1]
        if (-not $chosen.Letter) {
            Fail "disk $($chosen.DiskNumber) ($($chosen.Name)) has no drive letter. Assign one in Disk Management or format the stick as FAT32 first (this script does not format)."
        }
        $usbLetter = $chosen.Letter
    }

    # --- Verify the target volume (never formatted by this script) -----------
    $volume = Get-Volume -DriveLetter $usbLetter -ErrorAction SilentlyContinue
    if ($null -eq $volume) {
        Fail "No volume found on drive letter ${usbLetter}:"
    }
    # USB sticks and USB SSDs can report DriveType 'Fixed', so the disk bus
    # type (checked below) is authoritative, not the volume DriveType.
    if ($volume.FileSystem -ne 'FAT32') {
        Fail "Volume ${usbLetter}: is $($volume.FileSystem), not FAT32. Format it as FAT32 first (this script does not format the stick)."
    }
    $partition = Get-Partition -DriveLetter $usbLetter -ErrorAction SilentlyContinue
    if ($null -eq $partition) {
        Fail "No partition found for drive letter ${usbLetter}:"
    }
    $disk = Get-Disk -Number $partition.DiskNumber
    if ($disk.IsBoot -or $disk.IsSystem) {
        Fail "Disk $($partition.DiskNumber) is the boot/system disk. Refusing."
    }
    if ($disk.BusType -notin @('USB', 'SD', 'MMC')) {
        Fail "Disk $($partition.DiskNumber) has bus type $($disk.BusType), not USB/SD/MMC. Refusing."
    }

    $sizeGb = [math]::Round($volume.Size / 1GB, 2)
    Write-Host "Target drive  : ${usbLetter}:"
    Write-Host "Model         : $($disk.FriendlyName)"
    Write-Host "Size          : $sizeGb GB, $($volume.FileSystem)"
    Write-Host "WARNING: ${usbLetter}: ($($disk.FriendlyName), $sizeGb GB) setup files will be REPLACED."
    Write-Host 'EFI\Boot\BOOTX64.efi and startup.nsh on it are overwritten (the stick is not formatted).'
    Write-Host 'The previous contents of those files are NOT recoverable.'
    $answer = Read-Answer "Replace the files on ${usbLetter}:? type yes/y to continue"
    if ($null -eq $answer) { $answer = '' }
    if ($answer.Trim().ToLowerInvariant() -notin @('yes', 'y')) {
        Fail "aborted - nothing was written to ${usbLetter}:"
    }

    # --- Copy payload ---------------------------------------------------------
    $items = @(
        @{ Src = $srcShellEfi;   Dst = 'EFI\Boot\BOOTX64.efi' }
        @{ Src = $srcStartupNsh; Dst = 'startup.nsh' }
    )
    $usbRoot = "${usbLetter}:\"
    foreach ($item in $items) {
        $dstPath = Join-Path $usbRoot $item.Dst
        $dstDir  = Split-Path -Parent $dstPath
        if (-not (Test-Path -LiteralPath $dstDir)) {
            New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
        }
        Copy-Item -LiteralPath $item.Src -Destination $dstPath -Force
        Write-Host "Copied $($item.Dst)"
    }
    Write-Host "Setup stick ${usbLetter}: is ready."
}

if ($SkipUsb) {
    Write-Host 'Skipping the setup USB stick (-SkipUsb).'
    Write-Host 'Re-run without -SkipUsb when a stick is plugged in.'
}
else {
    Invoke-UsbStep -RequestedLetter $UsbDrive
}

if (-not $SkipUsb -and $espState -ne 'removed') {
    Write-Host ''
    Write-Host 'Next steps:'
    Write-Host '  1. Reboot, press F12 (boot menu) and select the USB stick - the UEFI Shell'
    Write-Host '     setup runs automatically and registers the SREP driver on the internal ESP.'
    Write-Host '  2. Remove the stick when the success screen says so.'
    Write-Host '  3. Press F2 during startup - the Advanced (and Power/Thermal) tab is'
    Write-Host '     available on every boot.'
}
elseif (-not $SkipUsb) {
    Write-Host ''
    Write-Host 'SREP was removed from the ESP. Use the stick as described above to remove'
    Write-Host 'the registered driver entry (bcfg driver rm 0), then reboot.'
}
Write-Host ''
Write-Host 'Note: on Windows this script does not format the stick; it must already be'
Write-Host 'formatted FAT32. scripts/install.sh on Linux formats it after its own'
Write-Host 'yes/y warning.'
