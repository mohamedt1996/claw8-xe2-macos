#Requires -Version 5.1
<#
.SYNOPSIS
  Saves the MSI Claw's ACPI tables and a hardware inventory for wujie-lnl (the Wujie 14 based macOS EFI).

.DESCRIPTION
  Run on the Claw, in Windows. Writes to -Out (default %USERPROFILE%\ClawMac\acpi):
    APIC.aml, DSDT.aml, FACP.aml, ... one file per ACPI table Windows exposes (GetSystemFirmwareTable). Windows
                        returns only the first SSDT; the adapter needs the MADT and the DSDT.
    inventory.json      model, BIOS, PCI and USB IDs, the audio codec(s), I2C HID devices, panel EDID
    inventory.txt       the same, readable
  wujie-lnl/adapt_wujie_efi.py builds the Claw's MADT and processor renames from these files.
  Make-ClawMacUSB.ps1 -Variant wujie runs this script itself when it runs on the Claw.
  Nothing is sent anywhere.

.PARAMETER Out  Output folder.
#>
[CmdletBinding()]
param([string]$Out = (Join-Path $env:USERPROFILE 'ClawMac\acpi'))
$ErrorActionPreference = 'Stop'

if (-not ('ClawFw' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ClawFw {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint EnumSystemFirmwareTables(uint provider, byte[] buffer, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint GetSystemFirmwareTable(uint provider, uint id, byte[] buffer, uint size);
    public const uint ACPI = 0x41435049;   // 'ACPI'
    public static uint[] Ids() {
        uint n = EnumSystemFirmwareTables(ACPI, null, 0);
        byte[] b = new byte[n];
        EnumSystemFirmwareTables(ACPI, b, n);
        uint[] ids = new uint[n / 4];
        for (int i = 0; i < ids.Length; i++) ids[i] = BitConverter.ToUInt32(b, i * 4);
        return ids;
    }
    public static byte[] Get(uint id) {
        uint n = GetSystemFirmwareTable(ACPI, id, null, 0);
        if (n == 0) return null;
        byte[] b = new byte[n];
        if (GetSystemFirmwareTable(ACPI, id, b, n) != n) return null;
        return b;
    }
}
'@
}

New-Item -ItemType Directory -Force -Path $Out | Out-Null
Write-Host "==> ACPI tables -> $Out" -ForegroundColor Cyan
$seen = @{}
$dsdtId = [BitConverter]::ToUInt32([Text.Encoding]::ASCII.GetBytes('DSDT'), 0)
foreach ($id in (@([ClawFw]::Ids()) + $dsdtId)) {      # the DSDT hangs off the FADT: Windows may not list it
    $sig = [Text.Encoding]::ASCII.GetString([BitConverter]::GetBytes($id))
    if ($seen[$sig]) { continue }      # Windows hands out the first table of each signature only
    $seen[$sig] = $true
    if ($sig -eq 'MSDM') { Remove-Item (Join-Path $Out 'MSDM.aml') -ErrorAction SilentlyContinue; Write-Host '    MSDM   skipped (holds the Windows product key)'; continue }
    $b = [ClawFw]::Get($id)
    if (-not $b) { Write-Host "    [!]  $sig not readable" -ForegroundColor Yellow; continue }
    $f = Join-Path $Out "$sig.aml"
    [IO.File]::WriteAllBytes($f, $b)
    $oem = [Text.Encoding]::ASCII.GetString($b, 16, 8).TrimEnd()
    Write-Host ("    {0}  {1,6} bytes  {2}" -f $sig, $b.Length, $oem)
}
if (-not $seen['DSDT'] -or -not (Test-Path (Join-Path $Out 'DSDT.aml'))) {   # Windows' own copy in the registry
    $k = Get-ChildItem 'HKLM:\HARDWARE\ACPI\DSDT' -Recurse -ErrorAction SilentlyContinue |
         Where-Object { $_.GetValueNames() -contains '00000000' } | Select-Object -First 1
    if ($k) {
        $b = [byte[]]$k.GetValue('00000000')
        [IO.File]::WriteAllBytes((Join-Path $Out 'DSDT.aml'), $b); $seen['DSDT'] = $true
        Write-Host ("    DSDT  {0,6} bytes  (registry)" -f $b.Length)
    } else { $seen.Remove('DSDT') }
}
foreach ($need in 'APIC', 'DSDT') {
    if (-not $seen[$need]) { throw "$need table not found: the adapter needs it" }
}

Write-Host '==> Hardware inventory' -ForegroundColor Cyan
$cs   = Get-CimInstance Win32_ComputerSystem
$bios = Get-CimInstance Win32_BIOS
$cpu  = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
$devs = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue)

function Ids([string]$pattern) {
    $devs | Where-Object { $_.InstanceId -match $pattern } |
        ForEach-Object { "{0}  {1}" -f $_.InstanceId, $_.FriendlyName } | Sort-Object -Unique
}
$pci = $devs | Where-Object { $_.InstanceId -match '^PCI\\VEN_([0-9A-F]{4})&DEV_([0-9A-F]{4})' } | ForEach-Object {
    $null = $_.InstanceId -match '^PCI\\VEN_([0-9A-F]{4})&DEV_([0-9A-F]{4})&SUBSYS_([0-9A-F]{8})'
    "{0}:{1} subsys {2}  {3}" -f $Matches[1].ToLower(), $Matches[2].ToLower(), $Matches[3].ToLower(), $_.FriendlyName
} | Sort-Object -Unique
$usb = $devs | Where-Object { $_.InstanceId -match '^USB\\VID_([0-9A-F]{4})&PID_([0-9A-F]{4})\\' } | ForEach-Object {
    $null = $_.InstanceId -match '^USB\\VID_([0-9A-F]{4})&PID_([0-9A-F]{4})'
    "{0}:{1}  {2}" -f $Matches[1].ToLower(), $Matches[2].ToLower(), $_.FriendlyName
} | Sort-Object -Unique
$audioIds = @(Ids '^(HDAUDIO|INTELAUDIO|SWD|SDW)\\')
$codecs = @($audioIds | ForEach-Object {
    if ($_ -match 'FUNC_01&VEN_([0-9A-F]{4})&DEV_([0-9A-F]{4})') { "$($Matches[1])$($Matches[2])" }
} | Sort-Object -Unique)
$soundwire = [bool]($audioIds | Where-Object { $_ -match 'SOUNDWIRE|^SDW\\' })   # SWD\ is Windows' software-device bus, not SoundWire
$i2cHid = @($devs | Where-Object { $_.Class -eq 'HIDClass' -and $_.InstanceId -match '^ACPI\\' } |
    ForEach-Object { "{0}  {1}" -f $_.InstanceId, $_.FriendlyName } | Sort-Object -Unique)

function Prop([string]$id, [string]$key) { (Get-PnpDeviceProperty -InstanceId $id -KeyName $key -ErrorAction SilentlyContinue).Data }
$touch = @($devs | Where-Object { $_.FriendlyName -match 'touch ?screen|touch ?panel|digitizer' } | ForEach-Object {
    $id = $_.InstanceId                 # HID collection -> its I2C HID (ACPI\...) or USB device
    for ($i = 0; $i -lt 6 -and $id -and $id -notmatch '^(ACPI|USB)\\'; $i++) { $id = Prop $id 'DEVPKEY_Device_Parent' }
    $bus = if ($id -match '^ACPI\\') { 'i2c' } elseif ($id -match '^USB\\') { 'usb' } else { 'unknown' }
    $acpi = $null; $ctl = $null
    if ($id) {
        $acpi = @(Prop $id 'DEVPKEY_Device_LocationPaths') | Where-Object { $_ -match '^ACPI' } | Select-Object -First 1
        $ctl  = Prop $id 'DEVPKEY_Device_Parent'
    }
    [ordered]@{ name = $_.FriendlyName; bus = $bus; device = $id; acpi_path = $acpi; controller = $ctl }
} | Sort-Object { $_.device } -Unique)

$edids = @()
Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Enum\DISPLAY' -ErrorAction SilentlyContinue | ForEach-Object {
    Get-ChildItem $_.PSPath -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Join-Path $_.PSPath 'Device Parameters'
        $e = (Get-ItemProperty -Path $p -Name EDID -ErrorAction SilentlyContinue).EDID
        if ($e -and $e.Length -ge 128) {
            $m = (([int]$e[8] -shl 8) -bor $e[9])
            $vendor = -join ([char](64 + (($m -shr 10) -band 31)), [char](64 + (($m -shr 5) -band 31)), [char](64 + ($m -band 31)))
            $w = $e[56] -bor (($e[58] -band 0xF0) -shl 4); $h = $e[59] -bor (($e[61] -band 0xF0) -shl 4)
            $edids += [ordered]@{ id = (Split-Path $_.PSParentPath -Leaf); vendor = $vendor
                product = ('{0:x2}{1:x2}' -f $e[11], $e[10]); preferred = "${w}x${h}"
                hex = (($e[0..127] | ForEach-Object { $_.ToString('x2') }) -join '') }
        }
    }
}

$inv = [ordered]@{
    model = "$($cs.Manufacturer) $($cs.Model)"; bios = "$($bios.Manufacturer) $($bios.SMBIOSBIOSVersion)"; cpu = $cpu
    acpi_tables = @($seen.Keys | Sort-Object); hda_codecs = $codecs; soundwire = $soundwire; audio = $audioIds
    i2c_hid = $i2cHid; touch = $touch; pci = @($pci); usb = @($usb); edid = $edids
}
$inv | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $Out 'inventory.json')
$txt = @("model  $($inv.model)", "bios   $($inv.bios)", "cpu    $cpu", "audio codecs: $($codecs -join ', ') (SoundWire: $soundwire)", '',
         'PCI:') + @($pci | ForEach-Object { "  $_" }) + @('', 'USB:') + @($usb | ForEach-Object { "  $_" }) +
       @('', 'I2C HID:') + @($i2cHid | ForEach-Object { "  $_" }) +
       @('', 'touchscreen:') + @($touch | ForEach-Object { "  $($_.bus)  $($_.device)  $($_.acpi_path)  on $($_.controller)" }) + @('', 'audio devices:') + @($audioIds | ForEach-Object { "  $_" }) +
       @('', 'panels:') + @($edids | ForEach-Object { "  $($_.vendor) $($_.product) $($_.preferred)" })
$txt | Set-Content -Encoding UTF8 (Join-Path $Out 'inventory.txt')
Write-Host "    $($inv.model), $cpu"
Write-Host "    audio codecs: $(if ($codecs) { $codecs -join ', ' } else { 'none found' }) (SoundWire: $soundwire)"
Write-Host "    touchscreen: $(if ($touch) { ($touch | ForEach-Object { "$($_.bus) $($_.acpi_path)" }) -join ', ' } else { 'none found' })"
Write-Host "    [OK] $Out\inventory.txt" -ForegroundColor Green
if ($cs.Model -notmatch 'Claw') { Write-Host "    [!]  this is not a Claw ($($cs.Model)): the EFI needs the Claw's own tables" -ForegroundColor Yellow }

# reports macOS saved on the drive (CLAWMAC\reports at every start, and the ones opened by hand), next to this one
$cm = Get-Volume -FileSystemLabel 'CLAWMAC' -ErrorAction SilentlyContinue | Where-Object DriveLetter | Select-Object -First 1
if ($cm) {
    $mo = Join-Path $Out 'macos'; New-Item -ItemType Directory -Force -Path $mo | Out-Null
    $src = @(Get-ChildItem "$($cm.DriveLetter):\reports" -File -ErrorAction SilentlyContinue) +
           @(Get-ChildItem "$($cm.DriveLetter):\" -File -Filter '*-report.txt' -ErrorAction SilentlyContinue) +
           @(Get-Item "$($cm.DriveLetter):\smbios-old.txt", "$($cm.DriveLetter):\EFI\OC\ClawModes.txt" -ErrorAction SilentlyContinue)
    $src += @(Get-Item "$($cm.DriveLetter):\claw-build.txt" -ErrorAction SilentlyContinue)
    foreach ($f in $src) { Copy-Item $f.FullName (Join-Path $mo $f.Name) -Force }
    $crash = Join-Path $mo 'crash'                 # whole WindowServer crash reports the macOS report job copied
    if (Test-Path "$($cm.DriveLetter):\reports\crash") { New-Item -ItemType Directory -Force -Path $crash | Out-Null
        Get-ChildItem "$($cm.DriveLetter):\reports\crash" -File -Filter '*.ips' -ErrorAction SilentlyContinue | Copy-Item -Destination $crash -Force }
    # names, sizes and dates of the drive's own files (which build's scripts are on it); no file contents
    Get-ChildItem "$($cm.DriveLetter):\", "$($cm.DriveLetter):\claw-gfx" -File -ErrorAction SilentlyContinue |
        ForEach-Object { '{0,-44} {1,12} {2:yyyy-MM-dd HH:mm}' -f $_.FullName.Substring(3), $_.Length, $_.LastWriteTime } |
        Set-Content (Join-Path $mo 'clawmac-files.txt') -Encoding UTF8
    Write-Host "    [OK] macOS reports from $($cm.DriveLetter): ($($src.Count) files) -> $mo" -ForegroundColor Green
} else { Write-Host '    (no CLAWMAC drive attached: no macOS reports added)' }
$zip = Join-Path ([Environment]::GetFolderPath('Desktop')) 'ClawMac-report.zip'
Remove-Item $zip -ErrorAction SilentlyContinue
Remove-Item (Join-Path $Out 'MSDM.aml') -ErrorAction SilentlyContinue      # never in the zip (Windows product key)
Compress-Archive -Path (Join-Path $Out '*') -DestinationPath $zip -ErrorAction SilentlyContinue
if (Test-Path $zip) { Write-Host "    [OK] $zip (attach this file)" -ForegroundColor Green }
