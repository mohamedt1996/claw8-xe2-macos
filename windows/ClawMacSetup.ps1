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

function Test-Update {   # the release notes name the commit the published exe was built from
    $build = $env:CLAWMAC_BUILD
    if (-not $build) { return }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $rel = Invoke-RestMethod -UseBasicParsing -TimeoutSec 15 -Headers @{ 'User-Agent' = 'ClawMacSetup' } `
               -Uri 'https://api.github.com/repos/mohamedt1996/claw8-xe2-macos/releases/tags/wujie-lnl-latest'
        if ($rel.body -match '@ ([0-9a-f]{7})' -and $build -notlike "*$($Matches[1])") {
            Write-Host "  A newer ClawMacSetup.exe is out (build $($Matches[1]); this one is $build)." -ForegroundColor Yellow
            if ((Read-Host '  Open the download page? [y/N]') -match '^[yY]') { Start-Process $rel.html_url }
        }
    } catch { }
}

function Test-SecureBoot {   # after the drive is made: macOS from the drive needs Secure Boot off
    $on = $null
    try { $on = Confirm-SecureBootUEFI } catch { }
    if ($on -eq $true) {
        Write-Host "`n    [!] Secure Boot is ON: the Claw will not start OpenCore from the drive." -ForegroundColor Yellow
        $a = Read-Host '    Restart into the BIOS now to turn it off (Security > Secure Boot > Disabled)? [y/N]'
        if ($a -match '^[yY]') { shutdown.exe /r /fw /t 5; Write-Host '    Restarting into the BIOS in 5 seconds.' }
    } elseif ($on -eq $false) {
        Write-Host '    [OK] Secure Boot is off' -ForegroundColor Green
    }
}

function Run([scriptblock]$b) {
    try { & $b | Out-Host; return $true }
    catch { Write-Host "`n    [X] $($_.Exception.Message)" -ForegroundColor Red; return $false }
}

Write-Host "  build $env:CLAWMAC_BUILD"
Test-Update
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
        '^1$' { if (Run { & $Make -Variant wujie }) { Test-SecureBoot } }
        '^2$' { [void](Run { & $Make -SetMode safe }) }
        '^3$' { [void](Run { & $Make -SetMode display }) }
        '^4$' { [void](Run { & $Make -SetMode accel }) }
        '^5$' { [void](Run { & (Join-Path $Here 'Dump-ClawAcpi.ps1') -Out (Join-Path $env:USERPROFILE 'ClawMac\acpi') }) }
        '^[qQ]$' { return }
        default { Write-Host '  1-5 or Q' }
    }
}
