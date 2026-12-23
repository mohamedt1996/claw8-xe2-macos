#Requires -Version 5.1
<#
.SYNOPSIS
  ClawMacSetup.exe's menu (the exe unpacks this folder, its own Python and wujie-lnl, then runs this).
  Run on the MSI Claw 8 AI+ in Windows. Everything else is downloaded: the Wujie 14 / H3C sources, OpenCore, the Wi-Fi /
  controller / keyboard build (release wujie-lnl-latest) and macOS recovery from Apple.
#>
param()
$ErrorActionPreference = 'Stop'
try { $Host.UI.RawUI.WindowTitle = 'Claw macOS setup' } catch { }
$Here = $PSScriptRoot
$Make = Join-Path $Here 'Make-ClawMacUSB.ps1'

function Run([scriptblock]$b) {
    try { & $b; return $true }
    catch { Write-Host "`n    [X] $($_.Exception.Message)" -ForegroundColor Red; return $false }
}

while ($true) {
    Write-Host @'

  Claw macOS setup (Mechrevo Wujie 14 EFI adapted to the MSI Claw 8 AI+)

    1  Make the macOS drive: USB stick or external SSD (the drive is erased)
    2  Rescue: switch the drive to safe mode (black screen after the graphics install)
    3  Switch the drive to display mode
    4  Switch the drive to accel mode (Metal)
    5  Only save this Claw's hardware report (inventory.txt)
    Q  Quit
'@ -ForegroundColor Cyan
    $c = (Read-Host '  Choose').Trim()
    switch -Regex ($c) {
        '^1$' { [void](Run { & $Make -Variant wujie }) }
        '^2$' { [void](Run { & $Make -SetMode safe }) }
        '^3$' { [void](Run { & $Make -SetMode display }) }
        '^4$' { [void](Run { & $Make -SetMode accel }) }
        '^5$' { [void](Run { & (Join-Path $Here 'Dump-ClawAcpi.ps1') -Out (Join-Path $env:USERPROFILE 'ClawMac\acpi') }) }
        '^[qQ]$' { return }
        default { Write-Host '  1-5 or Q' }
    }
}
