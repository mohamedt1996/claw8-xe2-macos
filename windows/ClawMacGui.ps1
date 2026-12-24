#Requires -Version 5.1
<#
.SYNOPSIS
  ClawMacSetup.exe's window. Lists the external drives (never the one Windows runs from), makes the chosen one the macOS
  drive with Make-ClawMacUSB.ps1 -Variant wujie, switches a drive's EFI mode, saves the hardware report. The work runs in
  a hidden Windows PowerShell whose output is shown in the log box.
#>
param()
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Namespace ClawGui -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'
[void][ClawGui.Native]::SetProcessDPIAware()
[Windows.Forms.Application]::EnableVisualStyles()
trap { [void][Windows.Forms.MessageBox]::Show("ClawMacSetup stopped:`n`n$($_.Exception.Message)", 'ClawMacSetup', 'OK', 'Error'); exit 1 }

$Here = $PSScriptRoot
$Make = Join-Path $Here 'Make-ClawMacUSB.ps1'
$Dump = Join-Path $Here 'Dump-ClawAcpi.ps1'
$Ps   = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$Logs = Join-Path $env:USERPROFILE 'ClawMac\logs'
New-Item -ItemType Directory -Force -Path $Logs | Out-Null
$script:job = $null          # @{ Proc; Out; Err; OutPos; ErrPos; Done }

# ---------------------------------------------------------------- drives
function Get-ExternalDrives {
    $sys = @(Get-Disk | Where-Object { $_.IsBoot -or $_.IsSystem } | ForEach-Object { $_.Number })
    Get-Disk | Where-Object { $_.BusType -in @('USB', 'NVMe', 'SATA', 'SCSI', 'SD', 'MMC') -and $_.Size -gt 4GB -and
                              $sys -notcontains $_.Number } | Sort-Object Number | ForEach-Object {
        $vols = @(Get-Partition -DiskNumber $_.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue |
                  ForEach-Object { if ($_.DriveLetter) { "$($_.DriveLetter): $($_.FileSystemLabel)" } elseif ($_.FileSystemLabel) { $_.FileSystemLabel } })
        [pscustomobject]@{ Number = $_.Number; Model = $_.FriendlyName.Trim(); Bus = "$($_.BusType)"
                           GB = [math]::Round($_.Size / 1GB, 1); Volumes = ($vols -join ', ') }
    }
}

# ---------------------------------------------------------------- window
$font  = New-Object Drawing.Font('Segoe UI', 11)
$mono  = New-Object Drawing.Font('Consolas', 9.5)
$form  = New-Object Windows.Forms.Form
$form.Text = "Claw macOS setup  ($env:CLAWMAC_BUILD)"
$form.Font = $font; $form.AutoScaleMode = 'Dpi'; $form.StartPosition = 'CenterScreen'
$form.ClientSize = New-Object Drawing.Size(1000, 720); $form.MinimumSize = New-Object Drawing.Size(760, 560)

$layout = New-Object Windows.Forms.TableLayoutPanel
$layout.Dock = 'Fill'; $layout.ColumnCount = 1; $layout.RowCount = 6; $layout.Padding = '10,10,10,10'
foreach ($h in 'AutoSize', 'Percent', 'AutoSize', 'AutoSize', 'AutoSize', 'Percent') {
    $st = New-Object Windows.Forms.RowStyle; $st.SizeType = $h; if ($h -eq 'Percent') { $st.Height = 50 }
    [void]$layout.RowStyles.Add($st)
}
$form.Controls.Add($layout)

$title = New-Object Windows.Forms.Label
$title.AutoSize = $true; $title.Font = New-Object Drawing.Font('Segoe UI', 13, [Drawing.FontStyle]::Bold)
$title.Text = '1. Pick the drive for macOS. Everything on it will be erased.'
$layout.Controls.Add($title)

$list = New-Object Windows.Forms.ListView
$list.View = 'Details'; $list.FullRowSelect = $true; $list.MultiSelect = $false; $list.HideSelection = $false
$list.Dock = 'Fill'; $list.GridLines = $true
foreach ($c in @(@('Disk', 60), @('Model', 330), @('Connection', 110), @('Size', 100), @('Current volumes', 330))) {
    [void]$list.Columns.Add($c[0], $c[1])
}
$layout.Controls.Add($list)

$row1 = New-Object Windows.Forms.FlowLayoutPanel
$row1.AutoSize = $true; $row1.Dock = 'Fill'; $row1.WrapContents = $true
function New-Button([string]$text, [int]$w = 230) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text; $b.Width = $w; $b.Height = 48; $b.Margin = '0,6,10,6'
    return $b
}
$refresh = New-Button 'Refresh drives' 170
$withMac = New-Object Windows.Forms.CheckBox
$withMac.Text = 'Install macOS on this drive too (60 GB or more)'; $withMac.Checked = $true
$withMac.AutoSize = $true; $withMac.Margin = '0,18,10,6'
$row1.Controls.AddRange(@($refresh, $withMac))
$layout.Controls.Add($row1)

$row2 = New-Object Windows.Forms.FlowLayoutPanel
$row2.AutoSize = $true; $row2.Dock = 'Fill'; $row2.WrapContents = $true
$make = New-Button '2. Make the macOS drive' 280
$make.Font = New-Object Drawing.Font('Segoe UI', 11, [Drawing.FontStyle]::Bold)
$modeBox = New-Object Windows.Forms.ComboBox
$modeBox.DropDownStyle = 'DropDownList'; $modeBox.Width = 170; $modeBox.Margin = '20,16,6,6'
[void]$modeBox.Items.AddRange(@('safe (rescue)', 'display', 'accel (Metal)')); $modeBox.SelectedIndex = 0
$setMode = New-Button 'Switch drive mode' 200
$report  = New-Button 'Save hardware report' 220
$row2.Controls.AddRange(@($make, $modeBox, $setMode, $report))
$layout.Controls.Add($row2)

$status = New-Object Windows.Forms.Label
$status.AutoSize = $true; $status.Margin = '0,8,0,4'; $status.Text = 'Pick a drive, then press 2.'
$layout.Controls.Add($status)

$log = New-Object Windows.Forms.TextBox
$log.Multiline = $true; $log.ReadOnly = $true; $log.ScrollBars = 'Both'; $log.WordWrap = $false
$log.Dock = 'Fill'; $log.Font = $mono; $log.BackColor = [Drawing.Color]::White
$layout.Controls.Add($log)

function Add-Log([string]$text) {
    if (-not $text) { return }
    $log.AppendText(($text -replace "`r?`n", "`r`n"))
}

function Update-Drives {
    $list.Items.Clear()
    $drives = @(Get-ExternalDrives)
    foreach ($d in $drives) {
        $it = New-Object Windows.Forms.ListViewItem([string]$d.Number)
        [void]$it.SubItems.Add($d.Model); [void]$it.SubItems.Add($d.Bus)
        [void]$it.SubItems.Add("$($d.GB) GB"); [void]$it.SubItems.Add($d.Volumes)
        $it.Tag = $d
        [void]$list.Items.Add($it)
    }
    $status.Text = if ($drives.Count) { "$($drives.Count) external drive(s). Pick one: nothing is picked for you." }
                   else { 'No external drive found. Plug one in and press Refresh drives.' }
}

function Set-Busy([bool]$busy) {
    foreach ($c in $refresh, $make, $setMode, $report, $list, $withMac, $modeBox) { $c.Enabled = -not $busy }
    $form.UseWaitCursor = $busy
}

# ---------------------------------------------------------------- running a script hidden, output into the log box
function Q([string]$s) { "'" + ($s -replace "'", "''") + "'" }   # PowerShell single-quoted literal

function Start-Work([string]$label, [string]$call, [scriptblock]$onDone) {
    # $call: PowerShell text, e.g. "& 'C:\...\Make-ClawMacUSB.ps1' -SetMode safe". Runs hidden; every output line,
    # Write-Host included, goes to the log file the timer reads.
    $out = Join-Path $Logs ("{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $text = @"
`$ErrorActionPreference = 'Stop'; `$ProgressPreference = 'SilentlyContinue'; `$env:PYTHONUNBUFFERED = '1'
function Log([string]`$t) { Add-Content -LiteralPath $(Q $out) -Value `$t -Encoding UTF8 }
try { $call *>&1 | ForEach-Object { Log "`$_" }; exit 0 }
catch { Log ''; Log ("ERROR: " + `$_.Exception.Message); exit 1 }
"@
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Ps
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' +
                     [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($text))
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $script:job = @{ Proc = $p; Out = $out; OutPos = [int64]0; Done = $onDone; Label = $label }
    Set-Busy $true
    $status.Text = "$label ...   (log: $out)"
    $timer.Start()
}

function Read-New([string]$file, [ref]$pos) {
    if (-not (Test-Path $file)) { return '' }
    try {
        $fs = [IO.File]::Open($file, 'Open', 'Read', 'ReadWrite')
        try {
            if ($fs.Length -le $pos.Value) { return '' }
            [void]$fs.Seek($pos.Value, 'Begin')
            $buf = New-Object byte[] ($fs.Length - $pos.Value)
            $n = $fs.Read($buf, 0, $buf.Length); $pos.Value += $n
            return [Text.Encoding]::UTF8.GetString($buf, 0, $n).TrimStart([char]0xFEFF)
        } finally { $fs.Close() }
    } catch { return '' }
}

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 400
$timer.Add_Tick({
    $j = $script:job
    if (-not $j) { $timer.Stop(); return }
    $o = $j.OutPos
    Add-Log (Read-New $j.Out ([ref]$o)); $j.OutPos = $o
    if ($j.Proc.HasExited) {
        $timer.Stop()
        Add-Log (Read-New $j.Out ([ref]$o))
        $script:job = $null
        Set-Busy $false
        $ok = $j.Proc.ExitCode -eq 0
        $status.Text = if ($ok) { "$($j.Label): done." } else { "$($j.Label): failed (exit $($j.Proc.ExitCode)). The log above says why." }
        if ($j.Done) { & $j.Done $ok }
    }
})

# ---------------------------------------------------------------- actions
$refresh.Add_Click({ Update-Drives })

$make.Add_Click({
    if ($list.SelectedItems.Count -ne 1) {
        [void][Windows.Forms.MessageBox]::Show($form, 'Pick the drive in the list first.', 'Claw macOS setup'); return
    }
    $d = $list.SelectedItems[0].Tag
    $now = Get-Disk -Number $d.Number -ErrorAction SilentlyContinue      # still the same drive?
    if (-not $now -or $now.FriendlyName.Trim() -ne $d.Model) {
        [void][Windows.Forms.MessageBox]::Show($form, 'That drive is gone or changed. Press Refresh drives and pick again.', 'Claw macOS setup')
        Update-Drives; return
    }
    $mac = $withMac.Checked -and $d.GB -ge 60
    $msg = "Erase this drive?`n`n    Disk $($d.Number):  $($d.Model)`n    $($d.Bus), $($d.GB) GB`n    Now holds: " +
           $(if ($d.Volumes) { $d.Volumes } else { 'no volumes with a letter' }) + "`n`nEverything on it will be deleted. " +
           $(if ($mac) { 'It gets a boot part (16 GB) and a MACOS part for macOS.' } else { 'It becomes the macOS installer drive only.' })
    $a = [Windows.Forms.MessageBox]::Show($form, $msg, 'Erase drive', 'YesNo', 'Warning', 'Button2')
    if ($a -ne 'Yes') { return }
    $log.Clear()
    Start-Work 'Making the macOS drive' ("& $(Q $Make) -Variant wujie -DiskNumber $($d.Number) -Confirmed -MacPartition " +
        $(if ($mac) { 'yes' } else { 'no' })) {
        param($ok)
        Update-Drives
        if (-not $ok) { return }
        $sb = $null; try { $sb = Confirm-SecureBootUEFI } catch { }
        if ($sb -eq $true) {
            $r = [Windows.Forms.MessageBox]::Show($form, "The drive is ready.`n`nSecure Boot is ON, so the Claw will not start the drive. " +
                 "Restart into the BIOS now to turn it off (Security > Secure Boot > Disabled)?", 'Secure Boot', 'YesNo', 'Question', 'Button2')
            if ($r -eq 'Yes') { & shutdown.exe /r /fw /t 5 }
        } else {
            [void][Windows.Forms.MessageBox]::Show($form, "The drive is ready. Restart and boot from it (CLAWMAC).`nSteps are at the end of the log.", 'Done')
        }
    }
})

$setMode.Add_Click({
    $m = @('safe', 'display', 'accel')[$modeBox.SelectedIndex]
    $log.Clear()
    Start-Work "Switching the drive to $m" "& $(Q $Make) -SetMode $m" $null
})

$report.Add_Click({
    $dir = Join-Path $env:USERPROFILE 'ClawMac\acpi'
    $log.Clear()
    Start-Work 'Saving the hardware report' "& $(Q $Dump) -Out $(Q $dir)" { param($ok) if ($ok) { Start-Process explorer.exe $dir } }
})

$form.Add_FormClosing({
    param($s, $e)
    if ($script:job -and -not $script:job.Proc.HasExited) {
        $a = [Windows.Forms.MessageBox]::Show($form, 'Work is still running. Stop it and close?', 'Claw macOS setup', 'YesNo', 'Warning', 'Button2')
        if ($a -ne 'Yes') { $e.Cancel = $true; return }
        try { & taskkill.exe /PID $script:job.Proc.Id /T /F | Out-Null } catch { }
    }
})

# ---------------------------------------------------------------- update check, then show
$form.Add_Shown({
    Update-Drives
    $build = $env:CLAWMAC_BUILD
    if (-not $build) { return }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $rel = Invoke-RestMethod -UseBasicParsing -TimeoutSec 10 -Headers @{ 'User-Agent' = 'ClawMacSetup' } `
               -Uri 'https://api.github.com/repos/mohamedt1996/claw8-xe2-macos/releases/tags/wujie-lnl-latest'
        if ($rel.body -match '@ ([0-9a-f]{7})' -and $build -notlike "*$($Matches[1])") {
            $a = [Windows.Forms.MessageBox]::Show($form, "A newer ClawMacSetup.exe is out (build $($Matches[1]); this is $build). Open the download page?",
                 'Update', 'YesNo', 'Information', 'Button1')
            if ($a -eq 'Yes') { Start-Process $rel.html_url }
        }
    } catch { }
})
if ($env:CLAWMAC_GUI_TEST) {      # CI: build the window and list drives without showing it
    Update-Drives; $form.CreateControl()
    "window ok: $($list.Items.Count) drive(s) listed; status: $($status.Text)"; exit 0
}
[void]$form.ShowDialog()
