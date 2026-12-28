#Requires -Version 5.1
<#
.SYNOPSIS
  Creates a macOS installer USB for the MSI Claw 8 AI+ (OpenCore + the IntelXe Metal driver + macOS Tahoe recovery),
  or switches an existing stick's EFI between "safe" and "accel" mode (-SetMode).

.DESCRIPTION
  1. Downloads ClawMac-EFI.zip (OpenCore EFI built by this repo's CI, release "efi-latest").
  2. Generates unique SMBIOS data with OpenCore's macserial and writes it into config.plist.
  3. Downloads macOS recovery from Apple with OpenCore's macrecovery.py (needs Python 3).
  4. Erases the chosen USB stick (GPT, FAT32) and copies EFI + com.apple.recovery.boot, and (IntelXe variant) the
     macOS driver package IntelXe-LNL-macOS.zip for after the install.

  The IntelXe variant (default) starts in "safe" mode: GOP display for the installer, no acceleration. After macOS is
  installed, run claw-intelxe.sh install on the Claw (README.txt on the stick); it switches the EFI to "accel".
  If macOS then shows a black screen, run this script with -SetMode safe on Windows.

  The wujie variant (-Variant wujie, wujie-lnl/README.md) adapts the Mechrevo Wujie 14 Lunar Lake EFI instead. Run it
  on the Claw: it saves the Claw's ACPI tables (Dump-ClawAcpi.ps1), downloads the pinned Wujie 14 / H3C MegaBook
  sources, OpenCore and the upstream Metal runtime, builds the EFI with wujie-lnl/adapt_wujie_efi.py and puts the
  macOS graphics part (claw-gfx\claw-wujie-gfx.sh) on the stick. Modes: safe, display, accel.

  macOS images are downloaded from Apple on your PC; they are never redistributed.

.PARAMETER DiskNumber   Disk number to erase: a USB stick or an external SSD (skips the menu; still asks to confirm).
.PARAMETER EfiZip       Use a local ClawMac-EFI.zip instead of downloading.
.PARAMETER MacOS        tahoe (default) or sequoia.
.PARAMETER WorkDir      Download/cache folder (default: %USERPROFILE%\ClawMac).
.PARAMETER NoUsb        Prepare everything in WorkDir\usb but don't touch any disk.
.PARAMETER Variant      intelxe (default: the IntelXe Metal driver port), clawxe2 (the bring-up kext only) or wujie
                        (the Wujie 14 Lunar Lake EFI adapted to the Claw).
.PARAMETER AcpiDump     wujie: a folder from Dump-ClawAcpi.ps1 (default: dump this PC's tables; it must be the Claw).
.PARAMETER SetMode      safe | accel (| display for wujie): only edit EFI\OC\config.plist on -Drive (no download, no erase).
.PARAMETER MacPartition ask (default) | yes | no: also put a MACOS partition (the rest of a 60 GB+ drive) on it.
.PARAMETER Confirmed    Skip the ERASE prompt (ClawMacSetup's window asks itself). -DiskNumber is still required.
.PARAMETER Drive        Drive letter of the stick for -SetMode (e.g. E:). Default: the volume labelled CLAWMAC.

.EXAMPLE
  .\Make-ClawMacUSB.ps1
.EXAMPLE
  .\Make-ClawMacUSB.ps1 -NoUsb      # build the USB contents into a folder only
.EXAMPLE
  .\Make-ClawMacUSB.ps1 -SetMode safe   # rescue: GOP display again (IntelXe off)
.EXAMPLE
  .\Make-ClawMacUSB.ps1 -Variant wujie  # on the Claw: the Wujie 14 based EFI
#>
[CmdletBinding()]
param(
    [int]$DiskNumber = -1,
    [string]$EfiZip,
    [ValidateSet('tahoe', 'sequoia')][string]$MacOS = 'tahoe',
    [string]$WorkDir = (Join-Path $env:USERPROFILE 'ClawMac'),
    [switch]$NoUsb,
    [ValidateSet('intelxe', 'clawxe2', 'wujie')][string]$Variant = 'intelxe',
    [ValidateSet('safe', 'display', 'accel', 'keep')][string]$SetMode,
    [string]$WifiArgs,                    # with -SetMode (wujie): boot-args added in every mode, e.g. 'itlbzcore=92'
    [switch]$UpdateDrive,
    [ValidateSet('on', 'off')][string]$UsbMap,   # with -SetMode (wujie): ClawUSBMap.kext (all ports of the USB 2/3 controller)                 # with -SetMode (wujie): newest Wi-Fi builds and installer tools onto a made drive
    [switch]$NewSerial,                   # with -SetMode (wujie): fresh SMBIOS serial, MLB and UUID on a made drive
    [switch]$AddInstaller,                # with -DiskNumber -Confirmed: Apple's full installer on a MACINSTALL part (offline install)
    [string]$Drive,
    [string]$AcpiDump,
    [ValidateSet('ask', 'yes', 'no')][string]$MacPartition = 'ask',   # also put a MACOS partition on the drive (60 GB+)
    [switch]$Confirmed                                                 # the caller already confirmed erasing -DiskNumber
)
$ErrorActionPreference = 'Stop'
trap {   # one plain sentence for the window (ClawMacSetup shows the last ERROR: line), then where it came from
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)"
    Write-Host "  (at $(Split-Path -Leaf "$($_.InvocationInfo.ScriptName)"):$($_.InvocationInfo.ScriptLineNumber))"
    exit 1
}
$ProgressPreference = 'SilentlyContinue'   # makes Invoke-WebRequest much faster on 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Repo     = 'mohamedt1996/claw8-xe2-macos'
$EfiUrl   = "https://github.com/$Repo/releases/download/efi-latest/ClawMac-EFI.zip"
$IxEfiUrl = "https://github.com/$Repo/releases/download/intelxe-latest/ClawMac-IntelXe-EFI.zip"
$IxPkgUrl = "https://github.com/$Repo/releases/download/intelxe-latest/IntelXe-LNL-macOS.zip"
$AppleGuid = '7C436110-AB2A-4BBB-A880-FE41995C9F82'
$LadderGen = '2'   # claw-wujie-gfx.sh LADDER_GEN: a 'failed' Accel test result from other graphics fixes is cleared on Apply
$Amfi      = 'amfi_get_out_of_my_way=0x1'
if ($Variant -eq 'intelxe' -and -not $SetMode) { $EfiUrl = $IxEfiUrl }
$WujieDir  = Join-Path (Split-Path $PSScriptRoot -Parent) 'wujie-lnl'
$Boards   = @{
    tahoe   = @{ Board = 'Mac-CFF7D910A743CAAF'; Extra = @('-os', 'latest') }
    sequoia = @{ Board = 'Mac-7BA5B2D9E42DDD94'; Extra = @() }
}
$MacModel = 'MacBookPro16,2'      # SMBIOS model (not the PC's: see $pcModel)

function Step([string]$m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "    [OK] $m" -ForegroundColor Green }
function Warn([string]$m) { Write-Host "    [!]  $m" -ForegroundColor Yellow }

# ---------------------------------------------------------------- plist helpers
function Read-Plist([string]$path) {
    $settings = New-Object Xml.XmlReaderSettings
    $settings.DtdProcessing = [Xml.DtdProcessing]::Ignore
    $reader = [Xml.XmlReader]::Create($path, $settings)
    $doc = New-Object Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($reader); $reader.Close()
    return $doc
}
function Save-Plist($doc, [string]$path) {
    $utf8 = New-Object Text.UTF8Encoding($false)
    $w = New-Object IO.StreamWriter($path, $false, $utf8)
    $doc.Save($w); $w.Close()
}
function Get-DictValue($dict, [string]$key) {
    $k = $dict.SelectSingleNode("key[text()='$key']")
    if (-not $k) { throw "plist key $key not found" }
    $n = $k.NextSibling
    while ($n -and $n.NodeType -ne [Xml.XmlNodeType]::Element) { $n = $n.NextSibling }
    return $n
}
function Find-ArrayDict($array, [string]$key, [string]$value) {
    foreach ($d in $array.ChildNodes) {
        if ($d.NodeType -ne [Xml.XmlNodeType]::Element -or $d.Name -ne 'dict') { continue }
        $k = $d.SelectSingleNode("key[text()='$key']")
        if ($k -and (Get-DictValue $d $key).InnerText -eq $value) { return $d }
    }
    return $null
}
function Set-Enabled($doc, $dict, [bool]$on) {
    $old = Get-DictValue $dict 'Enabled'
    $new = $doc.CreateElement($(if ($on) { 'true' } else { 'false' }))
    [void]$dict.ReplaceChild($new, $old)
}
# IntelXe EFI mode: the IntelXe.kext entry, SSDT-GFXOFF, the GFX0 _DSM rename and the AMFI boot-arg, together
function Set-IntelXeMode([string]$config, [string]$mode) {
    $doc  = Read-Plist $config
    $root = $doc.SelectSingleNode('/plist/dict')
    $on   = $mode -eq 'accel'
    $k = Find-ArrayDict (Get-DictValue (Get-DictValue $root 'Kernel') 'Add') 'BundlePath' 'IntelXe.kext'
    if (-not $k) { throw 'config.plist has no IntelXe.kext entry (not an IntelXe EFI: rebuild the stick)' }
    Set-Enabled $doc $k $on
    $a = Find-ArrayDict (Get-DictValue (Get-DictValue $root 'ACPI') 'Add') 'Path' 'SSDT-GFXOFF.aml'
    if (-not $a) { throw 'config.plist has no SSDT-GFXOFF.aml entry' }
    Set-Enabled $doc $a $on
    $p = Find-ArrayDict (Get-DictValue (Get-DictValue $root 'ACPI') 'Patch') 'Comment' '[intelxe] GFX0 _DSM to XDSM'
    if ($p) { Set-Enabled $doc $p $on } else { Warn 'no GFX0 _DSM rename patch' }
    $nv = Get-DictValue (Get-DictValue (Get-DictValue $root 'NVRAM') 'Add') $AppleGuid
    $ba = Get-DictValue $nv 'boot-args'
    $tokens = @($ba.InnerText -split ' ' | Where-Object { $_ -and $_ -notlike 'amfi_get_out_of_my_way=*' })
    if ($on) { $tokens += $Amfi }
    $ba.InnerText = ($tokens -join ' ')
    Copy-Item $config "$config.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
    Save-Plist $doc $config
    Ok "EFI mode $mode (boot-args: $($ba.InnerText))"
}

# wujie-lnl EFI mode: boot-args = base + the mode's line of EFI\OC\ClawModes.txt; kext.X lines enable Kernel > Add X
function Merge-WifiArgs([string]$current, [string]$wifi) {   # replace only the Wi-Fi options in the extra boot-args
    $keep = @("$current" -split '\s+' | Where-Object { $_ -and $_ -notmatch '^(itlbzcore|itlwm_log)=' -and $_ -notin '-itlawdl', '-itlawdlcoex' })
    (@($keep) + @("$wifi" -split '\s+' | Where-Object { $_ })) -join ' '
}
function Set-WujieMode([string]$config, [string]$mode, [string]$extraArgs) {
    $file = Join-Path (Split-Path $config) 'ClawModes.txt'
    $modes = @{}; $kexts = @{}
    $lines = @(Get-Content $file)
    foreach ($l in $lines) {
        if ($l -match '^\s*#' -or $l -notmatch '=') { continue }
        $k, $v = $l -split '=', 2
        if ($k -like 'kext.*') { $kexts[$k.Substring(5)] = @($v -split ',') } else { $modes[$k] = $v.Trim() }
    }
    # a drive left in the Accel test (claw-wujie-gfx.sh ladder): plain accel line back, so Claw Setup offers the test again
    $ladderState = @($lines | Where-Object { $_ -like 'ladder=*' }) | Select-Object -Last 1
    if ($ladderState -and $ladderState -like 'ladder=running*') {
        $accelBase = @($lines | Where-Object { $_ -like 'accelbase=*' } | ForEach-Object { $_.Substring(10) }) | Select-Object -Last 1
        if (-not $accelBase) { $accelBase = $modes['accel'] }
        $ladderTokens = @('nmxgamma=0', '-intelxefb_noscale', '-intelxefb_norates', 'nmxflip=0', 'nmxasync=0', '-intelxefb_nohwcursor',
                          '-intelxefb_novrr', '-intelxefb_nopsr', 'intelxefb_hidpi=1', '-nvaccelverbose')
        $plainAccel = @("$accelBase" -split '\s+' | Where-Object { $_ -and $_ -notin $ladderTokens -and $_ -notlike 'clawladder=*' }) -join ' '
        $lines = @($lines | Where-Object { $_ -notmatch '^(accel|accelbase|ladder|laddergen)=' }) + "accel=$plainAccel"
        $modes['accel'] = $plainAccel
        Set-Content -Path $file -Value $lines -Encoding ASCII
        Ok "Accel test left running ($($ladderState.Substring(7))): ended, accel line restored"
    }
    # a "failed" from an earlier build's graphics fixes (claw-wujie-gfx.sh LADDER_GEN): cleared, so Claw Setup offers the test again
    $savedGen = @($lines | Where-Object { $_ -like 'laddergen=*' } | ForEach-Object { $_.Substring(10) }) | Select-Object -Last 1
    if ($ladderState -eq 'ladder=failed' -and "$savedGen" -ne $LadderGen) {
        $lines = @($lines | Where-Object { $_ -notmatch '^(ladder|laddergen)=' })
        Set-Content -Path $file -Value $lines -Encoding ASCII
        Ok "Accel test result 'failed' from an earlier build cleared: Claw Setup offers the test again"
    }
    $doc  = Read-Plist $config
    $root = $doc.SelectSingleNode('/plist/dict')
    $nv = Get-DictValue (Get-DictValue (Get-DictValue $root 'NVRAM') 'Add') $AppleGuid
    $ba = Get-DictValue $nv 'boot-args'
    if ($mode -eq 'keep') {                       # the mode the drive is in now, from its boot-args
        $mode = if ($ba.InnerText -match '-intelxefb_off') { 'safe' } elseif ($ba.InnerText -match '-nmxkeepmetal') { 'accel' } else { 'display' }
    }
    if (-not $modes.ContainsKey($mode)) { throw "ClawModes.txt has no '$mode' line" }
    if ($PSBoundParameters.ContainsKey('extraArgs')) {
        $modes['extra'] = Merge-WifiArgs $modes['extra'] $extraArgs     # other extras (alcid=, from Claw Sound) stay
        $lines = @($lines | Where-Object { $_ -notmatch '^extra=' }) + "extra=$($modes['extra'])"
        Set-Content -Path $file -Value $lines -Encoding ASCII
    }
    if ($UsbMap) {
        if (Find-ArrayDict (Get-DictValue (Get-DictValue $root 'Kernel') 'Add') 'BundlePath' 'ClawUSBMap.kext') {
            $kexts['ClawUSBMap.kext'] = @(if ($UsbMap -eq 'on') { 'safe', 'display', 'accel' })
            $lines = @($lines | Where-Object { $_ -notlike 'kext.ClawUSBMap.kext=*' }) + "kext.ClawUSBMap.kext=$($kexts['ClawUSBMap.kext'] -join ',')"
            Set-Content -Path $file -Value $lines -Encoding ASCII
            Ok "USB map $UsbMap"
        } else { Warn 'USB map: this drive has no ClawUSBMap.kext yet (the update did not run); nothing changed' }
    }
    foreach ($k in $kexts.Keys) {
        $d = Find-ArrayDict (Get-DictValue (Get-DictValue $root 'Kernel') 'Add') 'BundlePath' $k
        if (-not $d) { throw "config.plist has no Kernel > Add entry for $k" }
        Set-Enabled $doc $d ($kexts[$k] -contains $mode)
    }
    $ba.InnerText = (@($modes['base'], $modes[$mode], $modes['extra']) | Where-Object { $_ }) -join ' '
    Copy-Item $config "$config.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
    Save-Plist $doc $config
    Ok "EFI mode $mode (boot-args: $($ba.InnerText))"
}
function Get-ExtraKexts($pins, [string]$zip) {   # rolling release: always fresh; CI passes its own build
    Remove-Item $zip, "$zip.part" -ErrorAction SilentlyContinue
    if ($env:CLAWMAC_EXTRA_KEXTS_ZIP) { Copy-Item $env:CLAWMAC_EXTRA_KEXTS_ZIP $zip; Ok "extra kexts from $env:CLAWMAC_EXTRA_KEXTS_ZIP"; return }
    Get-Download $pins.EXTRA_KEXTS_URL $zip $null
}
function Repair-MacScripts([string]$root) {   # macOS's sh stops at a CR ("unexpected end of file"): LF only, whatever the checkout did
    $files = @(Get-ChildItem -LiteralPath $root -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.command', '.terminal', '.sh' -or $_.Name -eq 'i' })
    $gfx = Join-Path $root 'claw-gfx'
    if (Test-Path $gfx) {
        $files += @(Get-ChildItem -LiteralPath $gfx -File -Force | Where-Object { $_.Extension -in '.command', '.sh' -or $_.Name -eq 'clawpad' })
    }
    $n = 0
    foreach ($f in $files) {
        $b = [IO.File]::ReadAllBytes($f.FullName)
        if ($b -notcontains 13) { continue }
        if ($f.Name -ne 'i' -and $f.Extension -eq '' -and -not ($b.Length -gt 1 -and $b[0] -eq 35 -and $b[1] -eq 33)) { continue }   # extensionless: only #! scripts
        [IO.File]::WriteAllBytes($f.FullName, [byte[]]@($b | Where-Object { $_ -ne 13 })); $n++
    }
    if ($n) { Ok "$n Mac script(s) on the drive changed to Mac line endings" }
}
function Copy-InstallStarters([string]$root) {   # the offline install's script, startable by touch in the installer's Terminal
    $sc = Join-Path $WujieDir 'install-macos.command'
    Copy-Item $sc, (Join-Path $WujieDir 'wifi-report.command'), (Join-Path $WujieDir 'Install macOS.terminal') $root
    Copy-Item $sc (Join-Path $root 'i')                        # short to type; 'Install macOS.terminal' runs it by touch
    Copy-Item (Join-Path $WujieDir 'usb-report.command'), (Join-Path $WujieDir 'USB report.terminal') $root
    Copy-Item (Join-Path $WujieDir 'graphics-report.command'), (Join-Path $WujieDir 'Graphics report.terminal') $root   # Accel diagnosis
    Copy-Item (Join-Path $WujieDir 'login-keyboard.command'), (Join-Path $WujieDir 'Login keyboard.terminal') $root   # on-screen keyboard at login
    Copy-Item (Join-Path $WujieDir 'finish-setup.command'), (Join-Path $WujieDir 'Finish setup.terminal') $root   # setup hangs on a last screen
    Copy-Item (Join-Path $WujieDir 'new-serial.command') (Join-Path $root 'New serial.command')        # fresh SMBIOS serial from macOS
    Copy-Item (Join-Path $WujieDir 'claw-sound.command') (Join-Path $root 'Claw Sound.command')       # next AppleALC layout
    Copy-Item (Join-Path $WujieDir 'claw-sound.command') (Join-Path $root 'Claw Sound back.command')  # previous one
    Copy-Item (Join-Path $WujieDir 'controller-mouse.command') (Join-Path $root 'Controller mouse.command')      # sticks = pointer
    Copy-Item (Join-Path $WujieDir 'controller-gamepad.command') (Join-Path $root 'Controller gamepad.command')  # games
    Copy-Item (Join-Path $WujieDir 'claw-update.command') (Join-Path $root 'Claw Update.command')        # later updates from macOS
    Copy-Item (Join-Path $WujieDir 'claw-update-undo.command') (Join-Path $root 'Claw Update undo.command')
    Remove-Item (Join-Path $root 'Install macOS.command') -ErrorAction SilentlyContinue   # an earlier build's; Terminal didn't open it
    $bld = if ($env:CLAWMAC_BUILD) { $env:CLAWMAC_BUILD } else { 'unknown (not run from ClawMacSetup.exe)' }
    [IO.File]::WriteAllText((Join-Path $root 'claw-build.txt'), "$bld`n")   # which build's files (Claw Setup log, report)
    Repair-MacScripts $root
}
function Get-MacserialDir {   # OpenCore's macserial (Windows and macOS builds) from the pinned OpenCore zip
    $u = Join-Path $WorkDir 'efi\Utilities\macserial'
    if (Test-Path (Join-Path $u 'macserial.exe')) { return $u }
    $pins = Get-Pins
    $dl = Join-Path $WorkDir 'downloads'; New-Item -ItemType Directory -Force -Path $dl | Out-Null
    $z = Join-Path $dl (Split-Path $pins.OPENCORE_ZIP_URL -Leaf)
    Get-Download $pins.OPENCORE_ZIP_URL $z $pins.OPENCORE_ZIP_SHA256
    $o = Join-Path $WorkDir 's\opencore'
    if (Test-Path $o) { Remove-Item $o -Recurse -Force }
    Expand-Archive -Path $z -DestinationPath $o -Force
    Join-Path $o 'Utilities\macserial'
}
function Set-NewSerial([string]$cfg) {   # new serial | MLB | UUID; ROM and model kept; the old values saved beside it
    $exe = Join-Path (Get-MacserialDir) 'macserial.exe'
    $xml = Read-Plist $cfg
    $generic = Get-DictValue (Get-DictValue $xml.SelectSingleNode('/plist/dict') 'PlatformInfo') 'Generic'
    $model = (Get-DictValue $generic 'SystemProductName').InnerText
    $old = (Get-DictValue $generic 'SystemSerialNumber').InnerText
    $line = (& $exe -m $model -g -n 1 | Where-Object { $_ -match '\|' } | Select-Object -First 1)
    if (-not $line) { throw 'macserial produced no output' }
    $p = $line -split '\|' | ForEach-Object { $_.Trim() }
    if ($p[-2] -eq $old) { throw 'macserial gave the same serial again' }
    $root = Split-Path (Split-Path (Split-Path $cfg))
    Add-Content (Join-Path $root 'smbios-old.txt') "$(Get-Date -Format s) $model serial $old MLB $((Get-DictValue $generic 'MLB').InnerText) UUID $((Get-DictValue $generic 'SystemUUID').InnerText)"
    (Get-DictValue $generic 'SystemSerialNumber').InnerText = $p[-2]
    (Get-DictValue $generic 'MLB').InnerText = $p[-1]
    (Get-DictValue $generic 'SystemUUID').InnerText = [guid]::NewGuid().ToString().ToUpper()
    Save-Plist $xml $cfg
    Ok "new serial $($p[-2]) (was $old; old values in smbios-old.txt). Restart macOS from the drive to use it."
}
function Resolve-GfxTrial([string]$root, [string]$mode) {   # the graphics update's trial start (Claw Update in macOS) is still pending
    $b = Join-Path $root 'EFI\BOOT'; $orig = Join-Path $b 'BOOTx64-oc.efi'; $safe = Join-Path $root 'EFI\OCSAFE'
    if (-not (Test-Path $orig) -and -not (Test-Path $safe)) { return }
    if ($mode -ne 'safe') {
        throw "A graphics update trial is still pending on this drive. Start macOS once and leave it on for 5 minutes (it keeps or undoes the update by itself), or use Safe, which stops the trial. Nothing was changed."
    }
    if (Test-Path $orig) { Copy-Item $orig (Join-Path $b 'BOOTx64.efi') -Force; Remove-Item $orig -Force }
    if (Test-Path $safe) { Remove-Item $safe -Recurse -Force }
    Ok "graphics update trial stopped: OpenCore's own start file is back; macOS puts today's graphics driver back at its next start"
}
function Restore-GfxNext([string]$root) {   # an installed graphics update (Claw Update in macOS): its IntelXe.kext goes with its /Library part
    $m = Join-Path $root 'claw-gfx-next'; $k = Join-Path $m 'EFI\IntelXe.kext'
    if (-not (Test-Path (Join-Path $m 'state')) -or -not (Test-Path $k)) { return }
    if ((Get-Content (Join-Path $m 'state') -Raw).Trim() -ne 'installed') { return }
    $dst = Join-Path $root 'EFI\OC\Kexts\IntelXe.kext'
    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
    Copy-Item $k $dst -Recurse
    Ok "the graphics update's IntelXe.kext kept (installed in macOS with Claw Update)"
}
function Update-WujieDrive([string]$root) {   # keeps SMBIOS, mode and boot-args; only adds/refreshes files
    $py = Find-Python; $pins = Get-Pins
    $dl = Join-Path $WorkDir 'downloads'; New-Item -ItemType Directory -Force -Path $dl | Out-Null
    $zip = Join-Path $dl 'ClawMac-extra-kexts.zip'
    try { Get-ExtraKexts $pins $zip }
    catch { Warn "Wi-Fi drivers not updated (no download: $($_.Exception.Message))"; return }
    $x = Join-Path $WorkDir 'x'
    if (Test-Path $x) { Remove-Item $x -Recurse -Force }
    Expand-Archive -Path $zip -DestinationPath $x -Force
    $ua = @((Join-Path $WujieDir 'adapt_wujie_efi.py'), 'update', '--oc', (Join-Path $root 'EFI\OC'), '--extra-kexts', $x)
    $dsdt = Join-Path $WorkDir 'acpi\DSDT.aml'          # this machine's dump: the shutdown fixes only where its DSDT has the methods
    if (Test-Path $dsdt) { $ua += @('--dsdt', $dsdt) }
    Invoke-Python $py $ua
    Copy-Item (Join-Path $WujieDir 'README.md') (Join-Path $root 'README-wujie-lnl.md') -Force   # as a fresh drive has it
    Copy-Item (Join-Path $WujieDir 'Claw Setup.command') $root
    $g = Join-Path $root 'claw-gfx'
    if (Test-Path (Join-Path $g 'claw-wujie-gfx.sh')) {      # newer graphics installer; checksum list with macOS paths
        Copy-Item (Join-Path $WujieDir 'claw-wujie-gfx.sh') $g
        Copy-Item (Join-Path $WujieDir 'safari-wk.sh') $g   # Safari graphics (Claw Update's switch, off by default)
        foreach ($t in 'clawpad', 'clawbright', 'clawpower', 'ClawTrial.efi', 'clawvt') { if (Test-Path (Join-Path $x $t)) { Copy-Item (Join-Path $x $t) $g -Force } }   # 'Claw Setup' installs newer ones
        $fp = Join-Path $x 'fingerprint'   # Claw Update's Fingerprint (test) switch takes it from here
        if (Test-Path $fp) { Remove-Item (Join-Path $g 'fingerprint') -Recurse -Force -ErrorAction SilentlyContinue; Copy-Item $fp $g -Recurse }
        if (Test-Path (Join-Path $x 'vt-streams')) { Remove-Item (Join-Path $g 'vt-streams') -Recurse -Force -ErrorAction SilentlyContinue; Copy-Item (Join-Path $x 'vt-streams') $g -Recurse }
        foreach ($app in 'ClawKeyboard.app', 'ClawUpdate.app') {
            if (Test-Path (Join-Path $x $app)) {
                Remove-Item (Join-Path $g $app) -Recurse -Force -ErrorAction SilentlyContinue
                Copy-Item (Join-Path $x $app) $g -Recurse
            }
        }
        $src = Join-Path $g 'SOURCES.txt'
        if (Test-Path $src) { [IO.File]::WriteAllText($src, ([IO.File]::ReadAllText($src) -replace '\\', '/')) }
    }
    Copy-InstallStarters $root
    try { New-Item -ItemType Directory -Force (Join-Path $root 'tools') | Out-Null
          Copy-Item (Join-Path (Get-MacserialDir) 'macserial') (Join-Path $root 'tools\macserial') }   # for 'New serial.command'
    catch { Warn "macserial for macOS not copied ($($_.Exception.Message))" }
    Ok "drive updated: Wi-Fi drivers, wifi-report.command, 'Install macOS' starters (the MACOS and MACINSTALL parts are not touched)"
}
function Add-OfflineInstaller {
    if ($DiskNumber -lt 0 -or -not $Confirmed) { throw '-AddInstaller needs -DiskNumber N -Confirmed (the caller confirmed recreating the empty MACOS part)' }
    Step "Offline macOS installer on disk $DiskNumber"
    $parts = @(Get-Partition -DiskNumber $DiskNumber | Sort-Object Offset)
    $label = @{}
    foreach ($p in $parts) { $v = $p | Get-Volume -ErrorAction SilentlyContinue; $label[$p.PartitionNumber] = if ($v) { $v.FileSystemLabel } else { '' } }
    $claw = $parts | Where-Object { $label[$_.PartitionNumber] -eq 'CLAWMAC' } | Select-Object -First 1
    if (-not $claw) { throw "Disk $DiskNumber has no CLAWMAC part: make the macOS drive first." }
    if (-not $claw.DriveLetter) { $claw | Add-PartitionAccessPath -AssignDriveLetter; $claw = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $claw.PartitionNumber }
    $root = "$($claw.DriveLetter):\"
    $py = Find-Python
    $pa = @((Join-Path $WujieDir 'macos_installer.py'), 'info', '--major', '26')
    if ((Split-Path $py -Leaf) -eq 'py.exe') { $pa = @('-3') + $pa }
    $info = (& $py @pa | Select-Object -Last 1) | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or -not $info.size) { throw "Apple's catalog lists no macOS 26 full installer" }
    Ok "macOS $($info.version) ($($info.build)), $([math]::Round($info.size / 1GB, 1)) GB from Apple"
    $test = [int64]("0$env:CLAWMAC_TEST_INSTALLER_BYTES")      # CI: a prefix of the package only
    $need = if ($test) { 2GB } else { [int64]$info.size + 1GB }
    $inst = $parts | Where-Object { $label[$_.PartitionNumber] -eq 'MACINSTALL' } | Select-Object -First 1
    if ($inst -and $inst.Size -ge $need - 512MB) {     # an earlier build's part and its partial download are kept
        Ok "MACINSTALL part already there ($([math]::Round($inst.Size / 1GB)) GB); a broken download carries on"
    } else {
        $mac = $parts | Where-Object { $_.Offset -gt $claw.Offset -and $label[$_.PartitionNumber] -ne 'MACINSTALL' } | Select-Object -First 1
        if (-not $mac) { throw "Disk $DiskNumber has no MACOS part after CLAWMAC (it was made without 'Also install macOS on this drive')." }
        $mv = $mac | Get-Volume -ErrorAction SilentlyContinue
        if ($mv -and $mv.FileSystem -in 'exFAT', 'FAT32', 'NTFS') {
            if (-not $mac.DriveLetter) { $mac | Add-PartitionAccessPath -AssignDriveLetter; $mac = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $mac.PartitionNumber }
            # what Windows and a macOS start leave on an empty part (the installer mounts it): not files of his
            $sys = 'System Volume Information', '$RECYCLE.BIN', '.fseventsd', '.Spotlight-V100', '.Trashes', '.TemporaryItems', '.DS_Store', '.DocumentRevisions-V100', '.VolumeIcon.icns', '.apdisk'
            $files = @(Get-ChildItem -Force "$($mac.DriveLetter):\" -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin $sys -and $_.Name -notlike '._*' })
            if ($files.Count) { throw "The MACOS part holds files ($(@($files | Select-Object -First 5 | ForEach-Object Name) -join ', ')): nothing changed." }
            Ok "MACOS part is empty ($($mv.FileSystem), $([math]::Round($mac.Size / 1GB)) GB)"
        } elseif (-not $inst -and "$($mac.GptType)" -match '7c3457ef-0000-11aa-aa11-00306543ecac') {
            # macOS is installed and its space was given back (Claw Update): never recreate that part
            throw "macOS is installed on this drive (APFS) and it has no MACINSTALL part: nothing changed. Reinstall from macOS, or make the drive again."
        } else {
            Warn "The MACOS part is not readable from Windows ($(if ($mv) { $mv.FileSystem } else { 'no Windows file system' }); the macOS installer may have erased it as APFS). Recreating it, as confirmed."
        }
        $total = [int64]$mac.Size + $(if ($inst) { [int64]$inst.Size } else { 0 })
        if (-not $test -and $total - $need -lt 45GB) { throw "Not enough room: MACOS is $([math]::Round($total / 1GB)) GB, the installer needs $([math]::Round($need / 1GB)) GB and macOS 45 GB or more." }
        if ($inst) { Remove-Partition -DiskNumber $DiskNumber -PartitionNumber $inst.PartitionNumber -Confirm:$false }
        Remove-Partition -DiskNumber $DiskNumber -PartitionNumber $mac.PartitionNumber -Confirm:$false
        $m = New-Partition -DiskNumber $DiskNumber -Size ($total - $need) -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
        Format-Volume -Partition $m -FileSystem exFAT -NewFileSystemLabel 'MACOS' -Confirm:$false | Out-Null
        $inst = New-Partition -DiskNumber $DiskNumber -UseMaximumSize -AssignDriveLetter -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
        Format-Volume -Partition $inst -FileSystem exFAT -NewFileSystemLabel 'MACINSTALL' -Confirm:$false | Out-Null
        Ok "MACOS $([math]::Round($m.Size / 1GB)) GB (empty, for macOS) and MACINSTALL $([math]::Round($inst.Size / 1GB)) GB; EFI and CLAWMAC unchanged"
    }
    $inst = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $inst.PartitionNumber
    if (-not $inst.DriveLetter) { $inst | Add-PartitionAccessPath -AssignDriveLetter; $inst = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $inst.PartitionNumber }
    Step "Downloading Apple's full macOS installer to $($inst.DriveLetter): (resumes if stopped)"
    $da = @((Join-Path $WujieDir 'macos_installer.py'), 'download', '--out', "$($inst.DriveLetter):\", '--version', $info.version)
    if ($test) { $da += @('--max-bytes', "$test") }
    Invoke-Python $py $da
    Copy-InstallStarters $root
    Ok "'Install macOS' starters on $root"
    Write-Host @"

  Next, on the Claw, all by touch: start from the drive; in the macOS installer tap Utilities > Terminal, then
  Shell > Open..., pick CLAWMAC and 'Install macOS.terminal', tap Open. (With a keyboard: sh /Volumes/CLAWMAC/i)
  It erases the empty MACOS part as APFS, unpacks Apple's installer and opens its window. No internet needed.
"@
}
function Find-Python {
    if ($env:CLAWMAC_PYTHON -and (Test-Path $env:CLAWMAC_PYTHON)) { return $env:CLAWMAC_PYTHON }   # ClawMacSetup.exe's own
    foreach ($c in @('py', 'python', 'python3')) {
        $cmd = Get-Command $c -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source -notmatch 'WindowsApps') { return $cmd.Source }
    }
    Warn 'Python 3 not found.'
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        $ans = Read-Host '    Install Python 3.12 with winget now? (y/n)'
        if ($ans -eq 'y') {
            winget install -e --id Python.Python.3.12 --accept-package-agreements --accept-source-agreements
            $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
            $p = (Get-Command py -ErrorAction SilentlyContinue).Source
            if ($p) { return $p }
        }
    }
    throw 'Install Python 3 from python.org (tick "Add to PATH") and run again.'
}
function Invoke-Python([string]$py, [string[]]$pyArgs) {
    if ((Split-Path $py -Leaf) -eq 'py.exe') { $pyArgs = @('-3') + $pyArgs }
    & $py @pyArgs
    if ($LASTEXITCODE -ne 0) { throw "python $($pyArgs -join ' ') failed ($LASTEXITCODE)" }
}
function Get-Pins {
    $pins = @{}
    foreach ($l in Get-Content (Join-Path $WujieDir 'UPSTREAM')) {
        if ($l -match '^([A-Z0-9_]+)=(.+)$') { $pins[$Matches[1]] = $Matches[2].Trim() }
    }
    return $pins
}
function Receive-File([string]$url, [string]$part) {   # resumes $part after a broken connection (HTTP Range)
    for ($try = 1; ; $try++) {
        $have = if (Test-Path $part) { (Get-Item $part).Length } else { 0 }
        try {
            $req = [Net.HttpWebRequest]::Create($url)
            $req.UserAgent = 'ClawMacSetup'; $req.Timeout = 60000; $req.ReadWriteTimeout = 60000
            if ($have -gt 0) { $req.AddRange([int64]$have) }
            $resp = $req.GetResponse()
            $append = $have -gt 0 -and [int]$resp.StatusCode -eq 206
            if ($have -gt 0) { Write-Host "    $(if ($append) { "resuming at $([math]::Round($have / 1MB)) MB" } else { 'server cannot resume: starting over' })" }
            $out = New-Object IO.FileStream($part, $(if ($append) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }))
            try { $resp.GetResponseStream().CopyTo($out, 1MB) } finally { $out.Close(); $resp.Close() }
            return
        } catch [Net.WebException] {
            $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
            if ($code -eq 416) { return }                          # already complete
            if ($code -ge 400 -and $code -lt 500 -or $try -ge 5) { throw "$url : $($_.Exception.Message)" }
            Warn "download interrupted ($($_.Exception.Message)); retrying ($try/5)"
            Start-Sleep -Seconds (5 * $try)
        } catch [IO.IOException] {
            if ($try -ge 5) { throw }
            Warn "download interrupted ($($_.Exception.Message)); retrying ($try/5)"
            Start-Sleep -Seconds (5 * $try)
        }
    }
}
function Get-Download([string]$url, [string]$file, [string]$sha) {
    if ((Test-Path $file) -and (-not $sha -or (Get-FileHash $file -Algorithm SHA256).Hash -eq $sha.ToUpper())) { Ok "cached $(Split-Path $file -Leaf)"; return }
    Write-Host "    downloading $url"
    Receive-File $url "$file.part"
    if ($sha -and (Get-FileHash "$file.part" -Algorithm SHA256).Hash -ne $sha.ToUpper()) { Remove-Item "$file.part"; throw "$url : sha256 mismatch" }
    Move-Item -Force "$file.part" $file
    Ok "$(Split-Path $file -Leaf) ($([math]::Round((Get-Item $file).Length / 1MB)) MB)"
}
function Expand-Repo([string]$zip, [string]$dest) {   # GitHub archive zip -> its single top folder
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    Expand-Archive -Path $zip -DestinationPath $dest -Force
    $top = @(Get-ChildItem $dest -Directory)
    if ($top.Count -ne 1) { throw "$zip : unexpected layout" }
    return $top[0].FullName
}

# ---------------------------------------------------------------- -SetMode: edit an existing stick only
if ($SetMode) {
    Step "Switching the stick's EFI to '$SetMode'"
    if (-not $Drive) {
        $v = Get-Volume -FileSystemLabel 'CLAWMAC' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $v -or -not $v.DriveLetter) { throw 'No volume labelled CLAWMAC: pass -Drive E: (the stick)' }
        $Drive = "$($v.DriveLetter):"
    }
    $cfg = Join-Path ($Drive.TrimEnd('\') + '\') 'EFI\OC\config.plist'
    if (-not (Test-Path $cfg)) { throw "$cfg not found" }
    if (Test-Path (Join-Path (Split-Path $cfg) 'ClawModes.txt')) {
        $root = Split-Path (Split-Path (Split-Path $cfg))
        Resolve-GfxTrial $root $SetMode
        if ($UpdateDrive) { Update-WujieDrive $root; Restore-GfxNext $root }
        if ($PSBoundParameters.ContainsKey('WifiArgs')) { Set-WujieMode $cfg $SetMode $WifiArgs } else { Set-WujieMode $cfg $SetMode }
        if ($NewSerial) { Set-NewSerial $cfg }
        if ($SetMode -notin 'safe', 'keep') { Warn "$SetMode needs the graphics part installed in macOS (claw-gfx\claw-wujie-gfx.sh install)." }
        return
    }
    if ($SetMode -eq 'keep' -or $WifiArgs) { throw '-SetMode keep and -WifiArgs are for the wujie EFI only (this stick has no EFI\OC\ClawModes.txt)' }
    if ($SetMode -eq 'display') { throw 'display is a mode of the wujie EFI only (this stick has no EFI\OC\ClawModes.txt)' }
    Set-IntelXeMode $cfg $SetMode
    if ($SetMode -eq 'accel') { Warn 'accel needs IntelXeFB installed in macOS (claw-intelxe.sh install), or the display stays black.' }
    return
}

# ---------------------------------------------------------------- admin
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $NoUsb -and -not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run as Administrator (use Make-ClawMacUSB.bat, it elevates automatically).'
}
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
if ($AddInstaller) { Add-OfflineInstaller; return }

# ---------------------------------------------------------------- 1. EFI
Step 'OpenCore EFI'
$efiRoot = Join-Path $WorkDir 'efi'
$ixPkg = $null; $gfxDir = $null
if ($Variant -eq 'wujie') {
    if (-not (Test-Path (Join-Path $WujieDir 'adapt_wujie_efi.py'))) { throw "$WujieDir missing: run this from the downloaded repository" }
    $py   = Find-Python
    $pins = Get-Pins
    if (-not $AcpiDump) {
        $pcModel = (Get-CimInstance Win32_ComputerSystem).Model    # NOT $model: PowerShell names ignore case ($MacModel)
        if ($pcModel -notmatch 'Claw') { throw "This PC is '$pcModel'. Run on the Claw, or pass -AcpiDump with a folder from Dump-ClawAcpi.ps1 run on the Claw." }
        $AcpiDump = Join-Path $WorkDir 'acpi'
        & (Join-Path $PSScriptRoot 'Dump-ClawAcpi.ps1') -Out $AcpiDump
    }
    if (-not (Test-Path (Join-Path $AcpiDump 'APIC.aml'))) { Warn "$AcpiDump has no APIC.aml (the adapter looks at every table file in it)" }
    $dl = Join-Path $WorkDir 'downloads'; New-Item -ItemType Directory -Force -Path $dl | Out-Null
    Get-Download "$($pins.WUJIE_URL)/archive/$($pins.WUJIE_COMMIT).zip" (Join-Path $dl "wujie-$($pins.WUJIE_COMMIT).zip") $null
    Get-Download "$($pins.H3C_URL)/archive/$($pins.H3C_COMMIT).zip" (Join-Path $dl "h3c-$($pins.H3C_COMMIT).zip") $null
    Get-Download $pins.UPSTREAM_ZIP_URL (Join-Path $dl (Split-Path $pins.UPSTREAM_ZIP_URL -Leaf)) $pins.UPSTREAM_ZIP_SHA256
    Get-Download $pins.OPENCORE_ZIP_URL (Join-Path $dl (Split-Path $pins.OPENCORE_ZIP_URL -Leaf)) $pins.OPENCORE_ZIP_SHA256
    $extra = $null
    try {
        Get-ExtraKexts $pins (Join-Path $dl 'ClawMac-extra-kexts.zip')
        $extra = Join-Path $WorkDir 'x'
        if (Test-Path $extra) { Remove-Item $extra -Recurse -Force }
        Expand-Archive -Path (Join-Path $dl 'ClawMac-extra-kexts.zip') -DestinationPath $extra -Force
    } catch { Warn "Wi-Fi/controller kexts not downloaded ($($_.Exception.Message)): Wi-Fi off, controller in desktop mode only" }
    $src   = Join-Path $WorkDir 's'          # short: the archives' own folder names are long (MAX_PATH)
    $wujie = Expand-Repo (Join-Path $dl "wujie-$($pins.WUJIE_COMMIT).zip") (Join-Path $src 'w')
    $h3c   = Expand-Repo (Join-Path $dl "h3c-$($pins.H3C_COMMIT).zip") (Join-Path $src 'h')
    if (Test-Path $efiRoot) { Remove-Item $efiRoot -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $efiRoot | Out-Null
    $inv = Join-Path $AcpiDump 'inventory.json'
    $a = @((Join-Path $WujieDir 'adapt_wujie_efi.py'), 'efi', '--wujie', $wujie, '--acpi', $AcpiDump, '--out', $efiRoot)
    if (Test-Path $inv) { $a += @('--inventory', $inv) }
    if ($extra) { $a += @('--extra-kexts', $extra) }
    Invoke-Python $py $a
    $g = @((Join-Path $WujieDir 'adapt_wujie_efi.py'), 'gfx', '--h3c', $h3c, '--wujie', $wujie,
           '--upstream-zip', (Join-Path $dl (Split-Path $pins.UPSTREAM_ZIP_URL -Leaf)), '--out', $efiRoot)
    if ($extra) { $g += @('--extra-kexts', $extra) }
    if (Test-Path $inv) { $g += @('--inventory', $inv) }
    Invoke-Python $py $g
    $gfxDir = Join-Path $efiRoot 'claw-gfx'
    Copy-Item (Join-Path $WujieDir 'README.md') (Join-Path $efiRoot 'README-wujie-lnl.md')
    $oc = Join-Path $src 'opencore'
    if (Test-Path $oc) { Remove-Item $oc -Recurse -Force }
    Expand-Archive -Path (Join-Path $dl (Split-Path $pins.OPENCORE_ZIP_URL -Leaf)) -DestinationPath $oc -Force
    Copy-Item (Join-Path $oc 'Utilities') $efiRoot -Recurse -Force
    Ok "EFI adapted from the Wujie 14 ($($pins.WUJIE_COMMIT.Substring(0, 7))): see $efiRoot\CLAW-REPORT.txt"
    Step 'Hardware check (this Claw, from Windows)'
    Get-Content (Join-Path $efiRoot 'CLAW-CHECK.txt') | ForEach-Object {
        Write-Host $_ -ForegroundColor $(if ($_ -match '^\s*\[ok\]') { 'Green' } else { 'Yellow' })
    }
} else {
    if (-not $EfiZip) {
        $EfiZip = Join-Path $WorkDir 'ClawMac-EFI.zip'
        Write-Host "    downloading $EfiUrl"
        try { Invoke-WebRequest -Uri $EfiUrl -OutFile $EfiZip -UseBasicParsing }
        catch { throw "Download failed. Check that the GitHub Actions build passed and published release 'efi-latest'. ($($_.Exception.Message))" }
    }
    if (Test-Path $efiRoot) { Remove-Item $efiRoot -Recurse -Force }
    Expand-Archive -Path $EfiZip -DestinationPath $efiRoot -Force
    $config = Join-Path $efiRoot 'EFI\OC\config.plist'
    if (-not (Test-Path $config)) { throw "config.plist not found in $EfiZip" }
    if (Test-Path (Join-Path $efiRoot 'OPENCORE_VERSION.txt')) { Ok (Get-Content (Join-Path $efiRoot 'OPENCORE_VERSION.txt')) }
    Ok "EFI extracted to $efiRoot"
    if ($Variant -eq 'intelxe') {
        if (-not (Test-Path (Join-Path $efiRoot 'EFI\OC\Kexts\IntelXe.kext'))) { throw "$EfiZip has no IntelXe.kext: not the IntelXe EFI" }
        $ixPkg = Join-Path $WorkDir 'IntelXe-LNL-macOS.zip'
        Write-Host "    downloading $IxPkgUrl"
        try { Invoke-WebRequest -Uri $IxPkgUrl -OutFile $ixPkg -UseBasicParsing }
        catch { throw "Download failed: the IntelXe build (release 'intelxe-latest') is not published yet. ($($_.Exception.Message))" }
        Ok "IntelXe driver package $([math]::Round((Get-Item $ixPkg).Length / 1MB)) MB (installed from macOS later)"
    }
}
$config = Join-Path $efiRoot 'EFI\OC\config.plist'

# ---------------------------------------------------------------- 2. SMBIOS
Step "SMBIOS ($MacModel)"
if ($MacModel -notmatch '^[A-Za-z]+\d+,\d+$') { throw "internal: SMBIOS model '$MacModel' is not a Mac model" }
$macserial = Get-ChildItem -Path (Join-Path $efiRoot 'Utilities\macserial') -Filter 'macserial.exe' -Recurse | Select-Object -First 1
if (-not $macserial) { throw 'macserial.exe missing from the EFI zip' }
$line = (& $macserial.FullName -m $MacModel -g -n 1 | Where-Object { $_ -match '\|' } | Select-Object -First 1)
if (-not $line) { throw 'macserial produced no output' }
$parts  = $line -split '\|' | ForEach-Object { $_.Trim() }
$serial = $parts[-2]; $mlb = $parts[-1]      # "-m <model> -g" prints "serial | MLB"
$uuid   = [guid]::NewGuid().ToString().ToUpper()
$rom    = New-Object byte[] 6
(New-Object Security.Cryptography.RNGCryptoServiceProvider).GetBytes($rom)

$xml = Read-Plist $config
$root    = $xml.SelectSingleNode('/plist/dict')
$generic = Get-DictValue (Get-DictValue $root 'PlatformInfo') 'Generic'
(Get-DictValue $generic 'SystemSerialNumber').InnerText = $serial
(Get-DictValue $generic 'MLB').InnerText               = $mlb
(Get-DictValue $generic 'SystemUUID').InnerText        = $uuid
(Get-DictValue $generic 'ROM').InnerText               = [Convert]::ToBase64String($rom)
(Get-DictValue $generic 'SystemProductName').InnerText = $MacModel
Save-Plist $xml $config
Ok "serial $serial, MLB $mlb, UUID $uuid"
Set-Content -Path (Join-Path $WorkDir 'smbios.txt') -Value "Model $MacModel`nSerial $serial`nMLB $mlb`nUUID $uuid`nROM $([BitConverter]::ToString($rom))"

# ---------------------------------------------------------------- 3. Recovery
Step "macOS $MacOS recovery (from Apple)"
$recDir = Join-Path $WorkDir "recovery-$MacOS\com.apple.recovery.boot"
$recOk = Join-Path (Split-Path $recDir) 'complete.txt'          # written only after macrecovery verified the image
$dmg = if (Test-Path $recOk) { Get-ChildItem -Path $recDir -Filter '*.dmg' -ErrorAction SilentlyContinue | Select-Object -First 1 }
if ($dmg) {
    Ok "using cached $($dmg.FullName)"
} else {
    if (Test-Path $recDir) { Remove-Item $recDir -Recurse -Force }   # a half-finished earlier download
    $py = Find-Python
    $macrec = Get-ChildItem -Path (Join-Path $efiRoot 'Utilities\macrecovery') -Filter 'macrecovery.py' -Recurse | Select-Object -First 1
    if (-not $macrec) { throw 'macrecovery.py missing from the EFI zip' }
    New-Item -ItemType Directory -Force -Path $recDir | Out-Null
    $b = $Boards[$MacOS]
    $pyArgs = @($macrec.FullName, '-b', $b.Board, '-m', '00000000000000000') + $b.Extra + @('download', '-o', $recDir)
    if ((Split-Path $py -Leaf) -eq 'py.exe') { $pyArgs = @('-3') + $pyArgs }
    Write-Host "    $py $($pyArgs -join ' ')"
    & $py @pyArgs
    if ($LASTEXITCODE -ne 0) { throw "macrecovery failed ($LASTEXITCODE)" }
    $dmg = Get-ChildItem -Path $recDir -Filter '*.dmg' | Select-Object -First 1
    if (-not $dmg) { throw 'recovery image not downloaded' }
    Set-Content -Path $recOk -Value "$($dmg.Name) $($dmg.Length)"
    Ok "$($dmg.Name) ($([math]::Round($dmg.Length / 1MB)) MB)"
}

# ---------------------------------------------------------------- 4. USB
$usbStage = Join-Path $WorkDir 'usb'
if ($NoUsb) {
    Step 'Staging USB contents (no disk changes)'
    if (Test-Path $usbStage) { Remove-Item $usbStage -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $usbStage | Out-Null
    Copy-Item (Join-Path $efiRoot 'EFI') $usbStage -Recurse
    Copy-Item $recDir -Destination (Join-Path $usbStage 'com.apple.recovery.boot') -Recurse
    Copy-Item (Join-Path $efiRoot 'README.txt') $usbStage -ErrorAction SilentlyContinue
    Copy-Item (Join-Path $WorkDir 'smbios.txt') $usbStage
    if ($ixPkg) { Copy-Item $ixPkg $usbStage }
    if ($gfxDir) {
        Copy-Item $gfxDir $usbStage -Recurse; Copy-Item (Join-Path $efiRoot '*.md'), (Join-Path $efiRoot 'CLAW-REPORT.txt'), (Join-Path $efiRoot 'CLAW-CHECK.txt') $usbStage
        Copy-Item (Join-Path $WujieDir 'Claw Setup.command'), (Join-Path $WujieDir 'wifi-report.command'), (Join-Path $WujieDir 'install-macos.command') $usbStage
    }
    Ok "Copy the contents of $usbStage to a FAT32 USB stick."
    return
}

Step 'Select the drive: USB stick or external SSD (it will be ERASED)'
if ($Confirmed -and $DiskNumber -lt 0) { throw '-Confirmed needs -DiskNumber' }
$sysDisks = @(Get-Disk | Where-Object { $_.IsBoot -or $_.IsSystem } | ForEach-Object { $_.Number })
$busTypes = @('USB', 'NVMe', 'SATA', 'SCSI', 'SD', 'MMC')
if ($env:CLAWMAC_TEST_DISK) { $busTypes += 'File Backed Virtual' }   # CI: a virtual disk stands in for the stick
$disks = @(Get-Disk | Where-Object { "$($_.BusType)" -in $busTypes -and $_.Size -gt 4GB -and
                                      $sysDisks -notcontains $_.Number })      # never the disk Windows runs from
if ($disks.Count -eq 0) { throw 'No external drive >= 4 GB found. Plug in a USB stick or SSD and run again.' }
$disks | Format-Table Number, FriendlyName, BusType, @{n='Size (GB)'; e={[math]::Round($_.Size / 1GB, 1)}}, PartitionStyle -AutoSize | Out-Host
if ($DiskNumber -lt 0) { $DiskNumber = [int](Read-Host '    Disk number') }   # never picked for you
$disk = $disks | Where-Object Number -eq $DiskNumber
if (-not $disk) { throw "Disk $DiskNumber is not one of the drives listed." }
$withMac = $false
if ($disk.Size -ge 60GB -and $MacPartition -eq 'yes') { $withMac = $true }
elseif ($disk.Size -ge 60GB -and $MacPartition -eq 'ask') {
    $ans = Read-Host "    Install macOS on this same drive too? It gets a boot part (16 GB) and a MACOS part for the rest [Y/n]"
    $withMac = ($ans -notmatch '^[nN]')
}
if (-not $Confirmed) {
    $confirm = Read-Host "    Type ERASE to wipe '$($disk.FriendlyName)' ($([math]::Round($disk.Size / 1GB, 1)) GB)"
    if ($confirm -cne 'ERASE') { throw 'Cancelled.' }
}
Write-Host "    erasing disk $DiskNumber : $($disk.FriendlyName), $([math]::Round($disk.Size / 1GB, 1)) GB$(if ($withMac) { ', with a MACOS partition' })"

Step 'Formatting'
if ($disk.PartitionStyle -ne 'RAW') { Clear-Disk -Number $DiskNumber -RemoveData -RemoveOEM -Confirm:$false }
Initialize-Disk -Number $DiskNumber -PartitionStyle GPT -ErrorAction SilentlyContinue
if ($withMac) {   # macOS wants an EFI System Partition on the disk it installs to
    $esp = New-Partition -DiskNumber $DiskNumber -Size 300MB -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
    try { Format-Volume -Partition $esp -FileSystem FAT32 -NewFileSystemLabel 'EFI' -Confirm:$false | Out-Null }
    catch { Warn "EFI System Partition not formatted ($($_.Exception.Message)); macOS's installer formats it if needed" }
}
$size = [math]::Min([int64]$disk.Size - 64MB, 16GB)      # Windows formats FAT32 only up to 32 GB
$part = New-Partition -DiskNumber $DiskNumber -Size $size -AssignDriveLetter `
        -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
Format-Volume -Partition $part -FileSystem FAT32 -NewFileSystemLabel 'CLAWMAC' -Confirm:$false | Out-Null
$letter = (Get-Partition -DiskNumber $DiskNumber -PartitionNumber $part.PartitionNumber).DriveLetter
if (-not $letter) { throw 'No drive letter assigned to the new partition.' }
$usb = "$($letter):\"
Ok "FAT32 at $usb"
if ($withMac) {
    $mac = New-Partition -DiskNumber $DiskNumber -UseMaximumSize -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
    Format-Volume -Partition $mac -FileSystem exFAT -NewFileSystemLabel 'MACOS' -Confirm:$false | Out-Null
    Ok "MACOS part ($([math]::Round($mac.Size / 1GB)) GB): the macOS installer erases it as APFS"
}

Step 'Copying'
Copy-Item (Join-Path $efiRoot 'EFI') $usb -Recurse -Force
Copy-Item $recDir -Destination $usb -Recurse -Force
Copy-Item (Join-Path $efiRoot 'README.txt') $usb -ErrorAction SilentlyContinue
Copy-Item (Join-Path $WorkDir 'smbios.txt') $usb
if ($ixPkg) { Copy-Item $ixPkg $usb }
if ($gfxDir) {
    Copy-Item $gfxDir $usb -Recurse -Force; Copy-Item (Join-Path $efiRoot '*.md'), (Join-Path $efiRoot 'CLAW-REPORT.txt'), (Join-Path $efiRoot 'CLAW-CHECK.txt') $usb
    Copy-Item (Join-Path $WujieDir 'Claw Setup.command'), (Join-Path $WujieDir 'wifi-report.command'), (Join-Path $WujieDir 'install-macos.command') $usb
}
if ($gfxDir) { Copy-InstallStarters $usb
               New-Item -ItemType Directory -Force (Join-Path $usb 'tools') | Out-Null
               Copy-Item (Join-Path $efiRoot 'Utilities\macserial\macserial') (Join-Path $usb 'tools\macserial') -ErrorAction SilentlyContinue }
Repair-MacScripts $usb
Ok "EFI, com.apple.recovery.boot, README, smbios.txt$(if ($ixPkg) { ', IntelXe-LNL-macOS.zip' })$(if ($gfxDir) { ', claw-gfx, CLAW-REPORT.txt' })"

if (-not $gfxDir) { Write-Host @"

Done. Next:
  1. BIOS (hold Vol+ at power on): Secure Boot OFF, VT-d ON, DVMT max.
  2. Plug the USB stick and an external SSD (64 GB+) into the Claw.
  3. Boot menu -> CLAWMAC -> OpenCore picker -> 'macOS Base System'.
  4. In the installer use Disk Utility to erase the EXTERNAL SSD (APFS), then install.
  5. Never select the internal Windows drive.
"@ -ForegroundColor Green }
if ($ixPkg) { Write-Host @"
  6. In macOS (Terminal), install the GPU driver and switch the EFI to accel, then reboot:
       ditto -x -k /Volumes/CLAWMAC/IntelXe-LNL-macOS.zip ~/IntelXe
       sudo ~/IntelXe/IntelXe-LNL-*/claw-intelxe.sh install
  7. Black screen after that reboot: on Windows run  Make-ClawMacUSB.bat -SetMode safe
"@ -ForegroundColor Green }
if ($gfxDir) { Write-Host @"

Done. On the Claw:
  1. BIOS (hold Vol+ at power on): Secure Boot OFF. A USB keyboard/mouse helps until touch is confirmed.
  2. Boot menu -> CLAWMAC -> OpenCore picker -> 'macOS Base System' (the macOS installer).
  3. Disk Utility -> View > Show All Devices -> select $(if ($withMac) { "the MACOS partition on this drive" } else { 'your EXTERNAL SSD' })
     -> Erase -> APFS. Then install macOS there. Never pick the internal Windows drive.
  4. In macOS, open the CLAWMAC drive in Finder and double-click 'Claw Setup.command' (asks your Mac password):
     graphics driver, controller tool and on-screen keyboard. Then Allow it in Privacy & Security, and reboot.
  5. Black screen after that: run ClawMacSetup.exe again on Windows -> Rescue (safe mode).
  Send CLAW-REPORT.txt from the drive and $WorkDir\acpi\inventory.txt for the next fixes.
"@ -ForegroundColor Green }
