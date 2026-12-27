#Requires -Version 5.1
<#
.SYNOPSIS
  ClawMacSetup.exe's window (WPF, made for touch on the Claw's 8-inch screen). Lists the external drives (never the one
  Windows runs from), makes the picked one the macOS drive with Make-ClawMacUSB.ps1 -Variant wujie after an erase
  confirmation, switches that drive's EFI mode, saves the hardware report. Work runs in a hidden Windows PowerShell;
  its output streams into the window and into %USERPROFILE%\ClawMac\logs.

  Test hooks (CI, .github/workflows/wujie-lnl.yml): CLAWMAC_GUI_TEST=render renders the window to CLAWMAC_TEST_SHOT
  without showing it; CLAWMAC_GUI_TEST=full shows it and presses its real buttons on disk CLAWMAC_TEST_DISK (a virtual
  disk), with CLAWMAC_TEST_ACPI as the ACPI dump.
#>
param()
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

$Here       = $PSScriptRoot
$MakeScript = Join-Path $Here 'Make-ClawMacUSB.ps1'
$DumpScript = Join-Path $Here 'Dump-ClawAcpi.ps1'
$PsExe      = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$LogDir     = Join-Path $env:USERPROFILE 'ClawMac\logs'
$ReportDir  = Join-Path $env:USERPROFILE 'ClawMac\acpi'
$TestMode   = "$env:CLAWMAC_GUI_TEST"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$Oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)

# ---------------------------------------------------------------- window
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Claw macOS setup" Width="1180" Height="800" MinWidth="880" MinHeight="600"
        WindowStartupLocation="CenterScreen" Background="#14151A" Foreground="#ECECF1"
        FontFamily="Segoe UI" FontSize="15" UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
    <SolidColorBrush x:Key="Card" Color="#1E1F27"/>
    <SolidColorBrush x:Key="Card2" Color="#262833"/>
    <SolidColorBrush x:Key="Line" Color="#30323E"/>
    <SolidColorBrush x:Key="Accent" Color="#4C8DFF"/>
    <SolidColorBrush x:Key="Muted" Color="#9C9EAD"/>
    <SolidColorBrush x:Key="Danger" Color="#E5484D"/>

    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="12"/>
      <Setter Property="MinWidth" Value="12"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track" IsDirectionReversed="True">
              <Track.Thumb>
                <Thumb>
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb"><Border CornerRadius="5" Background="#4A4D5C" Margin="2"/></ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="MinWidth" Value="0"/>
          <Setter Property="Height" Value="12"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="#ECECF1"/>
      <Setter Property="Background" Value="#2A2C38"/>
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="MinHeight" Value="48"/>
      <Setter Property="Padding" Value="18,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="10" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" TextBlock.TextAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.88"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.7"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="{StaticResource Accent}"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontSize" Value="18"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="MinHeight" Value="60"/>
    </Style>
    <Style x:Key="DangerBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="{StaticResource Danger}"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>

    <Style x:Key="Pill" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#ECECF1"/>
      <Setter Property="MinHeight" Value="44"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="b" Background="#2A2C38" CornerRadius="10" Padding="16,8" Margin="0,0,8,8" BorderThickness="2" BorderBrush="Transparent">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="b" Property="BorderBrush" Value="{StaticResource Accent}"/>
                <Setter TargetName="b" Property="Background" Value="#24304A"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Check" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#ECECF1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border x:Name="box" Width="28" Height="28" CornerRadius="7" BorderThickness="2" BorderBrush="#5A5D6E" Background="Transparent" VerticalAlignment="Center">
                <TextBlock x:Name="tick" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="16" Foreground="White"
                           HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
              </Border>
              <ContentPresenter Margin="12,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="box" Property="Background" Value="{StaticResource Accent}"/>
                <Setter TargetName="box" Property="BorderBrush" Value="{StaticResource Accent}"/>
                <Setter TargetName="tick" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="DriveItem" TargetType="ListBoxItem">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Border x:Name="b" Background="{StaticResource Card2}" CornerRadius="12" Padding="16,12" Margin="0,0,0,10"
                    BorderThickness="2" BorderBrush="Transparent">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="b" Property="BorderBrush" Value="{StaticResource Accent}"/>
                <Setter TargetName="b" Property="Background" Value="#24304A"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.5"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid>
    <Grid Margin="24,18,24,24">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>

      <StackPanel Grid.Row="0" Margin="4,0,0,16">
        <TextBlock Text="Claw macOS setup" FontSize="28" FontWeight="SemiBold"/>
        <TextBlock x:Name="SubTitle" Foreground="{StaticResource Muted}" FontSize="14" Margin="0,2,0,0" TextWrapping="Wrap"/>
      </StackPanel>

      <Grid Grid.Row="1">
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="20"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>

        <!-- left: drive and the main action -->
        <Border Grid.Column="0" Background="{StaticResource Card}" CornerRadius="16" Padding="20">
          <DockPanel LastChildFill="True">
            <Grid DockPanel.Dock="Top" Margin="0,0,0,6">
              <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBlock Text="1  Choose the drive" FontSize="20" FontWeight="SemiBold" VerticalAlignment="Center"/>
              <Button x:Name="RefreshButton" Grid.Column="1" Style="{StaticResource Btn}" MinHeight="40" Padding="14,6">
                <StackPanel Orientation="Horizontal">
                  <TextBlock Text="&#xE72C;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center" Margin="0,0,8,0"/>
                  <TextBlock Text="Refresh"/>
                </StackPanel>
              </Button>
            </Grid>
            <TextBlock DockPanel.Dock="Top" Foreground="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,12"
                       Text="Everything on the drive you pick will be erased. The drive Windows runs from is never listed."/>

            <StackPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
              <CheckBox x:Name="MacPartCheck" Style="{StaticResource Check}" IsChecked="True">
                <TextBlock Text="Also install macOS on this drive" FontSize="16"/>
              </CheckBox>
              <TextBlock x:Name="MacPartHint" Foreground="{StaticResource Muted}" TextWrapping="Wrap" Margin="40,4,0,14"/>
              <Button x:Name="MakeDriveButton" Style="{StaticResource Primary}" IsEnabled="False">
                <StackPanel Orientation="Horizontal">
                  <TextBlock Text="&#xE88E;" FontFamily="Segoe MDL2 Assets" FontSize="20" VerticalAlignment="Center" Margin="0,0,12,0"/>
                  <TextBlock Text="2  Make the macOS drive" VerticalAlignment="Center"/>
                </StackPanel>
              </Button>
            </StackPanel>

            <Grid>
              <ListBox x:Name="DriveList" Background="Transparent" BorderThickness="0" ItemContainerStyle="{StaticResource DriveItem}"
                       ScrollViewer.HorizontalScrollBarVisibility="Disabled">
                <ListBox.ItemTemplate>
                  <DataTemplate>
                    <Grid>
                      <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                      <TextBlock Text="{Binding Glyph}" FontFamily="Segoe MDL2 Assets" FontSize="28" Foreground="#C9CBDA"
                                 VerticalAlignment="Center" Margin="0,0,16,0"/>
                      <StackPanel Grid.Column="1" VerticalAlignment="Center">
                        <TextBlock Text="{Binding Model}" FontSize="17" FontWeight="SemiBold" Foreground="#ECECF1" TextTrimming="CharacterEllipsis"/>
                        <TextBlock Text="{Binding Details}" FontSize="13" Foreground="#9C9EAD" TextWrapping="Wrap" Margin="0,2,0,0"/>
                      </StackPanel>
                      <TextBlock Grid.Column="2" Text="{Binding SizeText}" FontSize="17" FontWeight="SemiBold" Foreground="#ECECF1"
                                 VerticalAlignment="Center" Margin="16,0,0,0"/>
                    </Grid>
                  </DataTemplate>
                </ListBox.ItemTemplate>
              </ListBox>
              <TextBlock x:Name="NoDrives" Visibility="Collapsed" Foreground="{StaticResource Muted}" TextWrapping="Wrap"
                         VerticalAlignment="Center" HorizontalAlignment="Center" TextAlignment="Center" FontSize="16"
                         Text="No external drive found.&#x0a;Plug in a USB stick or SSD and press Refresh."/>
            </Grid>
          </DockPanel>
        </Border>

        <!-- right: progress, log, tools -->
        <Grid Grid.Column="2">
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="12"/><RowDefinition Height="*"/><RowDefinition Height="12"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

          <Border Grid.Row="0" Background="{StaticResource Card}" CornerRadius="16" Padding="20,16">
            <StackPanel>
              <TextBlock x:Name="StepText" Text="Ready" FontSize="20" FontWeight="SemiBold" TextWrapping="Wrap"/>
              <TextBlock x:Name="StatusText" Foreground="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,4,0,10"
                         Text="Pick a drive on the left, then press Make the macOS drive."/>
              <ProgressBar x:Name="Progress" Height="6" Foreground="{StaticResource Accent}" Background="#2A2C38" BorderThickness="0"
                           Minimum="0" Maximum="100" Value="0"/>
            </StackPanel>
          </Border>

          <Border Grid.Row="2" Background="{StaticResource Card}" CornerRadius="16" Padding="16">
            <DockPanel>
              <Grid DockPanel.Dock="Top" Margin="4,0,0,8">
                <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <TextBlock Text="Details" FontSize="16" FontWeight="SemiBold" VerticalAlignment="Center"/>
                <Button x:Name="LogsButton" Grid.Column="1" Style="{StaticResource Btn}" MinHeight="36" Padding="12,4" FontSize="13"
                        Content="Open logs folder"/>
              </Grid>
              <TextBox x:Name="LogBox" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"
                       HorizontalScrollBarVisibility="Disabled" Background="#101116" Foreground="#C9CAD3" BorderThickness="0"
                       Padding="10" FontFamily="Cascadia Mono, Consolas" FontSize="13"/>
            </DockPanel>
          </Border>

          <Border Grid.Row="4" Background="{StaticResource Card}" CornerRadius="16" Padding="20,16">
            <StackPanel>
              <TextBlock Text="Drive tools" FontSize="16" FontWeight="SemiBold"/>
              <TextBlock Foreground="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,2,0,10" FontSize="13"
                         Text="For a drive you made: start mode (Safe is the rescue mode for a black screen) and Wi-Fi test options. Apply also brings its Wi-Fi drivers up to date; nothing is erased."/>
              <WrapPanel>
                <RadioButton x:Name="ModeSafe" Style="{StaticResource Pill}" GroupName="mode" Content="Safe" IsChecked="True"/>
                <RadioButton x:Name="ModeDisplay" Style="{StaticResource Pill}" GroupName="mode" Content="Display"/>
                <RadioButton x:Name="ModeAccel" Style="{StaticResource Pill}" GroupName="mode" Content="Accel (Metal)"/>
              </WrapPanel>
              <WrapPanel Margin="0,2,0,8">
                <CheckBox x:Name="WifiCheck" Style="{StaticResource Check}" IsChecked="True" Margin="0,0,16,0">
                  <TextBlock Text="Wi-Fi firmware 92 (worked on a Claw)" FontSize="14" TextWrapping="Wrap"/>
                </CheckBox>
                <CheckBox x:Name="WifiLogCheck" Style="{StaticResource Check}">
                  <TextBlock Text="Log the Wi-Fi driver" FontSize="14" TextWrapping="Wrap"/>
                </CheckBox>
                <CheckBox x:Name="AirDropCheck" Style="{StaticResource Check}" Margin="16,0,0,0">
                  <TextBlock Text="AirDrop (test; Wi-Fi may be less steady)" FontSize="14" TextWrapping="Wrap"/>
                </CheckBox>
                <CheckBox x:Name="UsbMapCheck" Style="{StaticResource Check}" Margin="16,0,0,0">
                  <TextBlock Text="USB map: all USB 2 ports (controller, mouse; test)" FontSize="14" TextWrapping="Wrap"/>
                </CheckBox>
              </WrapPanel>
              <WrapPanel>
                <Button x:Name="SwitchModeButton" Style="{StaticResource Btn}" Content="Apply to drive" MinHeight="44" Margin="0,0,8,8"/>
                <Button x:Name="SerialButton" Style="{StaticResource Btn}" Content="New serial number" MinHeight="44" Margin="0,0,8,8"/>
                <Button x:Name="InstallerButton" Style="{StaticResource Btn}" Content="Add offline macOS installer" MinHeight="44" Margin="0,0,8,8"/>
                <Button x:Name="ReportButton" Style="{StaticResource Btn}" Content="Save hardware report" MinHeight="44" Margin="0,0,8,8"/>
              </WrapPanel>
            </StackPanel>
          </Border>
        </Grid>
      </Grid>
    </Grid>

    <!-- dialog overlay -->
    <Grid x:Name="Overlay" Background="#CC0A0A0E" Visibility="Collapsed">
      <Border Background="{StaticResource Card}" CornerRadius="18" Padding="28" MaxWidth="620" Margin="24"
              HorizontalAlignment="Center" VerticalAlignment="Center" BorderBrush="{StaticResource Line}" BorderThickness="1">
        <StackPanel>
          <TextBlock x:Name="DlgTitle" FontSize="22" FontWeight="SemiBold" TextWrapping="Wrap"/>
          <TextBlock x:Name="DlgBody" Foreground="#C9CAD3" FontSize="15" TextWrapping="Wrap" Margin="0,12,0,24" LineHeight="22"/>
          <WrapPanel HorizontalAlignment="Right">
            <Button x:Name="DlgCancel" Style="{StaticResource Btn}" Content="Cancel" MinWidth="130" Margin="0,0,12,0"/>
            <Button x:Name="DlgOk" Style="{StaticResource Primary}" FontSize="16" MinHeight="48" MinWidth="160" Content="OK"/>
          </WrapPanel>
        </StackPanel>
      </Border>
    </Grid>
  </Grid>
</Window>
'@
$Win = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in 'SubTitle', 'RefreshButton', 'MacPartCheck', 'MacPartHint', 'MakeDriveButton', 'DriveList', 'NoDrives',
               'StepText', 'StatusText', 'Progress', 'LogsButton', 'LogBox', 'ModeSafe', 'ModeDisplay', 'ModeAccel',
               'SwitchModeButton', 'InstallerButton', 'WifiCheck', 'WifiLogCheck', 'AirDropCheck', 'UsbMapCheck', 'SerialButton', 'ReportButton', 'Overlay', 'DlgTitle', 'DlgBody', 'DlgCancel', 'DlgOk') {
    $ui[$n] = $Win.FindName($n)
    if (-not $ui[$n]) { throw "window element $n missing" }
}
$ui.SubTitle.Text = "Mechrevo Wujie 14 EFI adapted to the MSI Claw 8 AI+" + $(if ($env:CLAWMAC_BUILD) { "   |   build $env:CLAWMAC_BUILD" })

# ---------------------------------------------------------------- dialog (overlay inside the window)
$script:dlgOk = $null
function Show-Dialog([string]$title, [string]$body, [string]$okText, [string]$cancelText, [bool]$danger, [scriptblock]$onOk) {
    $ui.DlgTitle.Text = $title; $ui.DlgBody.Text = $body
    $ui.DlgOk.Content = $okText
    $ui.DlgOk.Style = $Win.FindResource($(if ($danger) { 'DangerBtn' } else { 'Primary' }))
    $ui.DlgCancel.Content = $cancelText
    $ui.DlgCancel.Visibility = if ($cancelText) { 'Visible' } else { 'Collapsed' }
    $script:dlgOk = $onOk
    $ui.Overlay.Visibility = 'Visible'
    if ($cancelText) { [void]$ui.DlgCancel.Focus() } else { [void]$ui.DlgOk.Focus() }   # the safe choice has the focus
}
function Close-Dialog { $ui.Overlay.Visibility = 'Collapsed'; $script:dlgOk = $null }
$ui.DlgCancel.Add_Click({ Close-Dialog })
$ui.DlgOk.Add_Click({ $cb = $script:dlgOk; Close-Dialog; if ($cb) { & $cb } })

# ---------------------------------------------------------------- drives
$BusTypes = @('USB', 'NVMe', 'SATA', 'SCSI', 'SD', 'MMC')
if ($env:CLAWMAC_TEST_DISK) { $BusTypes += 'File Backed Virtual' }      # CI: a virtual disk stands in for the stick

function Get-ClawVolume($d) {
    Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue |
        Where-Object { $_.FileSystemLabel -eq 'CLAWMAC' -and $_.DriveLetter } | Select-Object -First 1
}
$script:lastDisk = -1
function Get-ExternalDrives {
    $sys = @(Get-Disk | Where-Object { $_.IsBoot -or $_.IsSystem } | ForEach-Object { $_.Number })
    @(Get-Disk | Where-Object { "$($_.BusType)" -in $BusTypes -and $_.Size -gt 4GB -and $sys -notcontains $_.Number } |
      Sort-Object Number | ForEach-Object {
        $vols = @(Get-Partition -DiskNumber $_.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue |
                  ForEach-Object { if ($_.DriveLetter) { "$($_.DriveLetter): $($_.FileSystemLabel)".Trim() } elseif ($_.FileSystemLabel) { $_.FileSystemLabel } })
        $bus = "$($_.BusType)"
        $kind = if ($_.FriendlyName -match 'card reader|\bSD\b') { 'memory card' } elseif ($bus -eq 'USB') { 'USB' } else { $bus }
        [pscustomobject]@{
            Number   = [int]$_.Number
            Model    = $_.FriendlyName.Trim()
            GB       = [math]::Round($_.Size / 1GB, 1)
            SizeText = "{0:0.#} GB" -f ($_.Size / 1GB)
            Details  = "Disk $($_.Number)  |  $kind  |  " + $(if ($vols) { 'now holds ' + ($vols -join ', ') } else { 'no volumes' })
            Glyph    = if ($kind -eq 'memory card') { [string][char]0xE7F1 } else { [string][char]0xE88E }
            Volumes  = ($vols -join ', ')
        }
    })
}

function Update-Drives {
    $keep = if ($ui.DriveList.SelectedItem) { $ui.DriveList.SelectedItem.Number } else { -1 }
    $drives = [object[]]@(Get-ExternalDrives)          # @(): one drive must still be a list for ItemsSource
    $ui.DriveList.ItemsSource = $drives
    $ui.NoDrives.Visibility = if ($drives.Count) { 'Collapsed' } else { 'Visible' }
    $again = $drives | Where-Object Number -eq $keep | Select-Object -First 1   # same disk number only; nothing picked otherwise
    if ($again) { $ui.DriveList.SelectedItem = $again }
    Update-Selection
}

function Update-Selection {
    $d = $ui.DriveList.SelectedItem
    $busy = [bool]$script:job
    $ui.MakeDriveButton.IsEnabled = [bool]$d -and -not $busy
    $ui.SwitchModeButton.IsEnabled = [bool]$d -and -not $busy
    $ui.SerialButton.IsEnabled = [bool]$d -and -not $busy
    $ui.InstallerButton.IsEnabled = [bool]$d -and -not $busy -and $d.GB -ge 60
    if ($d -and $d.Number -ne $script:lastDisk) {      # show the Wi-Fi options the drive has now
        $script:lastDisk = $d.Number
        $v = Get-ClawVolume $d
        $ex = if ($v) { Get-Content "$($v.DriveLetter):\EFI\OC\ClawModes.txt" -ErrorAction SilentlyContinue | Where-Object { $_ -like 'extra=*' } | Select-Object -Last 1 }
        $ui.WifiCheck.IsChecked = (-not $ex) -or $ex -match 'itlbzcore=92'     # a drive from before the option: the default (on)
        $ui.WifiLogCheck.IsChecked = [bool]($ex -match 'itlwm_log=1')
        $ui.AirDropCheck.IsChecked = [bool]($ex -match '(^|\s)-itlawdl(\s|$)')
        $um = if ($v) { Get-Content "$($v.DriveLetter):\EFI\OC\ClawModes.txt" -ErrorAction SilentlyContinue | Where-Object { $_ -like 'kext.ClawUSBMap.kext=*' } | Select-Object -Last 1 }
        $ui.UsbMapCheck.IsChecked = [bool]($um -match '=\S')
    }
    if (-not $d) {
        $ui.MacPartCheck.IsEnabled = $false
        $ui.MacPartHint.Text = 'Pick a drive first.'
    } elseif ($d.GB -lt 60) {
        $ui.MacPartCheck.IsEnabled = $false; $ui.MacPartCheck.IsChecked = $false
        $ui.MacPartHint.Text = "This drive is $($d.SizeText): macOS needs 60 GB or more, so it becomes the installer only. Install macOS to another drive from the installer."
    } else {
        $ui.MacPartCheck.IsEnabled = -not $busy
        $ui.MacPartHint.Text = if ($ui.MacPartCheck.IsChecked) {
            "A 16 GB boot part and a MACOS part ($([math]::Floor($d.GB - 16.5)) GB). Afterwards this drive starts macOS."
        } else { 'The whole drive becomes the installer; install macOS to another drive.' }
    }
}

# ---------------------------------------------------------------- running a script hidden, output streamed into the window
$script:job = $null
function Q([string]$s) { if ($s -eq '' -or $s -match '[\s"]') { '"' + $s + '"' } else { $s } }

function Start-Work([string]$label, [string]$scriptPath, [string[]]$scriptArgs, [scriptblock]$onDone) {
    $log = Join-Path $LogDir ("{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    # cmd redirects at the OS level: Write-Host and native tools' stderr (python, macserial) land in the file as plain
    # text, and nothing is turned into a PowerShell error.
    $inner = (@((Q $PsExe), '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Q $scriptPath)) +
              @($scriptArgs | ForEach-Object { Q $_ })) -join ' '
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $psi.Arguments = '/d /s /c "' + $inner + ' > ' + (Q $log) + ' 2>&1"'
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['PYTHONUNBUFFERED'] = '1'
    $p = [Diagnostics.Process]::Start($psi)
    $script:job = @{ Proc = $p; Log = $log; Pos = [int64]0; Tail = ''; Done = $onDone; Label = $label }
    $ui.LogBox.Clear()
    $ui.StepText.Text = $label
    $ui.StatusText.Text = 'Working. The details below show each step.'
    $ui.Progress.IsIndeterminate = $true
    Set-Busy $true
    $timer.Start()
}

function Set-Busy([bool]$busy) {
    foreach ($c in 'RefreshButton', 'DriveList', 'ReportButton', 'ModeSafe', 'ModeDisplay', 'ModeAccel', 'WifiCheck', 'WifiLogCheck', 'AirDropCheck', 'UsbMapCheck') { $ui[$c].IsEnabled = -not $busy }
    Update-Selection
}

function Read-Log {
    $j = $script:job
    if (-not (Test-Path $j.Log)) { return }
    $fs = $null
    try {
        $fs = [IO.File]::Open($j.Log, 'Open', 'Read', 'ReadWrite')
        if ($fs.Length -le $j.Pos) { return }
        [void]$fs.Seek($j.Pos, 'Begin')
        $buf = New-Object byte[] ($fs.Length - $j.Pos)
        $n = $fs.Read($buf, 0, $buf.Length); $j.Pos += $n
        $text = $j.Tail + $Oem.GetString($buf, 0, $n)      # single-byte code page: no split characters
    } catch { return } finally { if ($fs) { $fs.Close() } }
    $lines = $text -split "`n"
    $j.Tail = $lines[-1]                                   # not finished yet
    $out = New-Object Text.StringBuilder
    if ($lines.Count -gt 1) {
        foreach ($l in $lines[0..($lines.Count - 2)]) {
            $l = ($l -split "`r" | Where-Object { $_.Trim() } | Select-Object -Last 1)   # progress bars redraw with CR
            if ($null -eq $l) { $l = '' }
            if ($l -match '^==> (.+)') { $ui.StepText.Text = $Matches[1].Trim() }
            [void]$out.AppendLine($l)
        }
    }
    $live = ($j.Tail -split "`r" | Where-Object { $_.Trim() } | Select-Object -Last 1)
    if ($live -match '([\d.]+)/([\d.]+) MB') {           # macrecovery's download bar
        $ui.Progress.IsIndeterminate = $false
        $ui.Progress.Value = [math]::Min(100, 100 * [double]$Matches[1] / [math]::Max(1, [double]$Matches[2]))
        $ui.StatusText.Text = "Downloading macOS recovery from Apple: $($Matches[1]) of $($Matches[2]) MB"
    } elseif ($out.Length) { $ui.Progress.IsIndeterminate = $true }
    if ($out.Length) { $ui.LogBox.AppendText($out.ToString()); $ui.LogBox.ScrollToEnd() }
}

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(300)
$timer.Add_Tick({
    $j = $script:job
    if (-not $j) { $timer.Stop(); return }
    Read-Log
    if ($j.Proc.HasExited) {
        $timer.Stop()
        Read-Log
        if ($j.Tail) { $ui.LogBox.AppendText($j.Tail + "`r`n"); $j.Tail = '' }
        $ui.LogBox.ScrollToEnd()
        $ok = $j.Proc.ExitCode -eq 0
        $script:results += @{ Label = $j.Label; Ok = $ok; Code = $j.Proc.ExitCode }
        $script:job = $null
        $ui.Progress.IsIndeterminate = $false; $ui.Progress.Value = if ($ok) { 100 } else { 0 }
        $ui.StepText.Text = if ($ok) { "$($j.Label): done" } else { "$($j.Label): stopped" }
        $why = if (-not $ok) { Get-Content $j.Log -ErrorAction SilentlyContinue | Where-Object { $_ -like 'ERROR: *' } | Select-Object -Last 1 }
        $ui.StatusText.Text = if ($ok) { 'Finished.' } elseif ($why) { $why.Substring(7) + ' (The full log is in the logs folder.)' }
                              else { "It stopped with an error (code $($j.Proc.ExitCode)). The last lines of the details say why; the full log is in the logs folder." }
        Set-Busy $false
        if ($j.Done) { & $j.Done $ok }
    }
})
$script:results = @()

# ---------------------------------------------------------------- actions
function Get-PickedDrive {
    $d = $ui.DriveList.SelectedItem
    if (-not $d) { return $null }
    $now = Get-Disk -Number $d.Number -ErrorAction SilentlyContinue      # still the same drive?
    if (-not $now -or $now.FriendlyName.Trim() -ne $d.Model) {
        Show-Dialog 'That drive changed' "Disk $($d.Number) is gone or is now a different drive. Check that it is plugged in firmly, then pick it again." 'OK' '' $false $null
        Update-Drives
        return $null
    }
    return $d
}

$ui.RefreshButton.Add_Click({ Update-Drives })
$ui.DriveList.Add_SelectionChanged({ Update-Selection })
$ui.MacPartCheck.Add_Click({ Update-Selection })
$ui.LogsButton.Add_Click({ if ($TestMode -ne 'full') { Start-Process explorer.exe $LogDir } })

$ui.MakeDriveButton.Add_Click({
    $d = Get-PickedDrive
    if (-not $d) { return }
    $mac = [bool]$ui.MacPartCheck.IsChecked -and $d.GB -ge 60
    $body = "$($d.Model)`n$($d.Details.Replace('  |  ', ', ')), $($d.SizeText)`n`nEverything on it will be deleted. " +
            $(if ($mac) { 'It gets a 16 GB boot part and a MACOS part; after the macOS install it starts macOS.' }
              else { 'It becomes the macOS installer drive.' }) +
            "`n`nThis takes 10 to 30 minutes, most of it downloading macOS recovery from Apple."
    $script:pending = @{ Number = $d.Number; Mac = $mac }
    Show-Dialog "Erase disk $($d.Number)?" $body 'Erase and make the drive' 'Cancel' $true {
        $p = $script:pending
        $a = @('-Variant', 'wujie', '-DiskNumber', "$($p.Number)", '-Confirmed', '-MacPartition', $(if ($p.Mac) { 'yes' } else { 'no' }))
        if ($env:CLAWMAC_TEST_ACPI) { $a += @('-AcpiDump', $env:CLAWMAC_TEST_ACPI) }
        Start-Work 'Making the macOS drive' $MakeScript $a {
            param($ok)
            Update-Drives
            if (-not $ok) { return }
            $sb = $null; try { $sb = Confirm-SecureBootUEFI } catch { }
            if ($sb -eq $true) {
                Show-Dialog 'The drive is ready. Secure Boot is on.' ("The Claw will not start the drive while Secure Boot is on. Restart into the BIOS now " +
                    "and set Security > Secure Boot to Disabled? Then start the Claw from the drive.") 'Restart into BIOS' 'Later' $false { & shutdown.exe /r /fw /t 5 }
            } else {
                Show-Dialog 'The drive is ready' ("Restart the Claw and start it from the drive (CLAWMAC). In the macOS installer, erase the MACOS " +
                    "part as APFS in Disk Utility and install there. The last lines of the details list every step.") 'OK' '' $false $null
            }
        }
    }
})

$ui.SwitchModeButton.Add_Click({
    $d = Get-PickedDrive
    if (-not $d) { return }
    $vol = Get-ClawVolume $d
    if (-not $vol) {
        Show-Dialog 'No macOS boot part on this drive' "$($d.Model) has no CLAWMAC part with a drive letter. Make the macOS drive first, or pick the drive you made." 'OK' '' $false $null
        return
    }
    $m = if ($ui.ModeAccel.IsChecked) { 'accel' } elseif ($ui.ModeDisplay.IsChecked) { 'display' } else { 'safe' }
    $w = (@($(if ($ui.WifiCheck.IsChecked) { 'itlbzcore=92' }), $(if ($ui.WifiLogCheck.IsChecked) { 'itlwm_log=1' }),
            $(if ($ui.AirDropCheck.IsChecked) { '-itlawdl alcdelay=3000' })) | Where-Object { $_ }) -join ' '   # with AirDrop, the sound chip's driver starts 3 s later (claw-wujie-gfx.sh ALC_DELAY)
    Start-Work "Applying $m mode$(if ($w) { " ($w)" }) to $($vol.DriveLetter):" $MakeScript @('-SetMode', $m, '-Drive', "$($vol.DriveLetter):", '-UpdateDrive', '-WifiArgs', $w, '-UsbMap', $(if ($ui.UsbMapCheck.IsChecked) { 'on' } else { 'off' })) $null
})

$ui.InstallerButton.Add_Click({
    $d = Get-PickedDrive
    if (-not $d) { return }
    if (-not (Get-ClawVolume $d)) {
        Show-Dialog 'No macOS boot part on this drive' "$($d.Model) has no CLAWMAC part. Make the macOS drive first, with 'Also install macOS on this drive' ticked." 'OK' '' $false $null
        return
    }
    $script:pending = @{ Number = $d.Number }
    Show-Dialog "Add the offline installer to disk $($d.Number)?" ("$($d.Model), $($d.SizeText)`n`nThis downloads Apple's full macOS installer " +
        "(about 18 GB) onto the drive, so macOS installs with no internet. The empty MACOS part is made smaller to hold it: " +
        "its contents are deleted, but it has to be empty anyway. The boot part (CLAWMAC) and its settings stay as they are.`n`n" +
        "If macOS is already installed on this drive, choose Cancel.") 'Add the installer' 'Cancel' $true {
        Start-Work 'Adding the offline macOS installer' $MakeScript @('-Variant', 'wujie', '-AddInstaller', '-DiskNumber', "$($script:pending.Number)", '-Confirmed') {
            param($ok)
            Update-Drives
            if ($ok) {
                Show-Dialog 'The offline installer is on the drive' ("Start the Claw from the drive. In the macOS installer, all by touch:`n`n" +
                    "1. Utilities > Terminal`n2. Shell > Open...`n3. CLAWMAC > Install macOS.terminal > Open`n`nIt erases the empty MACOS part, unpacks Apple's installer and opens its window. No internet and no keyboard needed.") 'OK' '' $false $null
            }
        }
    }
})

$ui.SerialButton.Add_Click({
    $d = Get-PickedDrive
    if (-not $d) { return }
    $vol = Get-ClawVolume $d
    if (-not $vol) {
        Show-Dialog 'No macOS boot part on this drive' "$($d.Model) has no CLAWMAC part with a drive letter. Pick the drive you made." 'OK' '' $false $null
        return
    }
    $script:pending = @{ Letter = $vol.DriveLetter }
    Show-Dialog 'Give this drive a new serial number?' ("macOS on this drive gets a new made-up serial number, board serial and UUID. " +
        "Use it when macOS setup shows 'Device Management' or Apple services refuse the Claw. Your files, macOS and the drive's settings stay. " +
        "The old numbers are kept in smbios-old.txt on CLAWMAC.`n`nIf you already signed in to your Apple ID on this drive, it will see a new Mac.") 'New serial' 'Cancel' $true {
        Start-Work 'Giving the drive a new serial' $MakeScript @('-SetMode', 'keep', '-Drive', "$($script:pending.Letter):", '-NewSerial') $null
    }
})

$ui.ReportButton.Add_Click({
    Start-Work 'Saving the hardware report' $DumpScript @('-Out', $ReportDir) {
        param($ok) if ($ok -and $TestMode -ne 'full') {
            $z = Join-Path ([Environment]::GetFolderPath('Desktop')) 'ClawMac-report.zip'
            if (Test-Path $z) { Start-Process explorer.exe "/select,`"$z`"" } else { Start-Process explorer.exe $ReportDir } }
    }
})

$Win.Add_Closing({
    param($s, $e)
    if ($script:job -and -not $script:job.Proc.HasExited -and $TestMode -ne 'full') {
        $e.Cancel = $true
        Show-Dialog 'Stop the work?' 'Work is still running. Stopping it now can leave the drive half made; you can make it again later.' 'Stop and close' 'Keep going' $true {
            try { & taskkill.exe /PID $script:job.Proc.Id /T /F | Out-Null } catch { }
            $script:job = $null; $Win.Close()
        }
    }
})

# ---------------------------------------------------------------- start: fit the Claw's screen, update check
$Win.Add_Loaded({
    $wa = [Windows.SystemParameters]::WorkArea
    if ($TestMode -ne 'full' -and ($wa.Width -lt 1300 -or $wa.Height -lt 840)) { $Win.WindowState = 'Maximized' }
    Update-Drives
    if (-not $env:CLAWMAC_BUILD -or $TestMode) { return }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $rel = Invoke-RestMethod -UseBasicParsing -TimeoutSec 8 -Headers @{ 'User-Agent' = 'ClawMacSetup' } `
               -Uri 'https://api.github.com/repos/mohamedt1996/claw8-xe2-macos/releases/tags/wujie-lnl-latest'
        if ($rel.body -match '@ ([0-9a-f]{7})' -and $env:CLAWMAC_BUILD -notlike "*$($Matches[1])") {
            $script:updateUrl = $rel.html_url
            Show-Dialog 'A newer version is out' "Build $($Matches[1]) is on the download page; this one is $env:CLAWMAC_BUILD." 'Open download page' 'Not now' $false { Start-Process $script:updateUrl }
        }
    } catch { }
})

function Save-Shot([string]$file, [double]$scale) {   # the window's content as it would look at that display scaling
    $root = $Win.Content
    $root.UpdateLayout()
    $w = [int]($root.ActualWidth * $scale); $h = [int]($root.ActualHeight * $scale)
    $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap($w, $h, (96 * $scale), (96 * $scale), [Windows.Media.PixelFormats]::Pbgra32)
    $bg = New-Object Windows.Media.DrawingVisual
    $dc = $bg.RenderOpen(); $dc.DrawRectangle($Win.Background, $null, (New-Object Windows.Rect(0, 0, $root.ActualWidth, $root.ActualHeight))); $dc.Close()
    $bmp.Render($bg); $bmp.Render($root)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $fs = [IO.File]::Create($file); try { $enc.Save($fs) } finally { $fs.Close() }
}

# ---------------------------------------------------------------- CI
if ($TestMode -eq 'render') {     # lay the window out at the Claw's size (1280x800 at 150 %) without showing it
    $root = $Win.Content
    Update-Drives
    $root.Measure((New-Object Windows.Size(1280, 800))); $root.Arrange((New-Object Windows.Rect(0, 0, 1280, 800))); $root.UpdateLayout()
    if ($env:CLAWMAC_TEST_SHOT) { Save-Shot $env:CLAWMAC_TEST_SHOT 1.5 }
    "window ok: $(@($ui.DriveList.ItemsSource).Count) drive(s)"
    exit 0
}
if ($TestMode -eq 'full') {       # press the real buttons: make the drive on the test disk, switch its mode, save the report
    $Win.Width = 1280; $Win.Height = 800
    $script:step = 0; $script:fail = ''
    $tester = New-Object Windows.Threading.DispatcherTimer
    $tester.Interval = [TimeSpan]::FromMilliseconds(500)
    function Press($b) { $b.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
    function Shot([string]$n) { if ($env:CLAWMAC_TEST_SHOT) { Save-Shot ($env:CLAWMAC_TEST_SHOT -replace '\.png$', "-$n.png") 1.5 } }
    $tester.Add_Tick({
        if ($script:job) { return }
        $disk = [int]$env:CLAWMAC_TEST_DISK
        switch ($script:step) {
            0 { $d = @($ui.DriveList.ItemsSource) | Where-Object Number -eq $disk
                if (-not $d) { $script:fail = "test disk $disk not listed"; $script:step = 99; break }
                if ($ui.MakeDriveButton.IsEnabled) { $script:fail = 'Make button enabled with nothing picked'; $script:step = 99; break }
                $ui.DriveList.SelectedItem = $d; $script:step = 1 }
            1 { Shot 'picked'; Press $ui.MakeDriveButton; $script:step = 2 }
            2 { if ($ui.Overlay.Visibility -ne 'Visible') { $script:fail = 'no erase confirmation'; $script:step = 99; break }
                Shot 'confirm'; Press $ui.DlgOk; $script:step = 3 }
            3 { Shot 'made'; if ($ui.Overlay.Visibility -eq 'Visible') { Press $ui.DlgOk }
                $ui.DriveList.SelectedItem = @($ui.DriveList.ItemsSource) | Where-Object Number -eq $disk
                $ui.ModeDisplay.IsChecked = $true; $script:step = 4 }
            4 { Press $ui.SwitchModeButton; $script:step = 5 }
            5 { if ($ui.Overlay.Visibility -eq 'Visible') { $script:fail = "mode switch: $($ui.DlgTitle.Text)"; $script:step = 99; break }
                Press $ui.ReportButton; $script:step = 6 }
            6 { Shot 'done'
                if (-not $ui.WifiCheck.IsChecked -or $ui.WifiLogCheck.IsChecked) { $script:fail = "new drive's Wi-Fi boxes: firmware 92 $($ui.WifiCheck.IsChecked), log $($ui.WifiLogCheck.IsChecked)"; $script:step = 99; break }
                $cm = (Get-ClawVolume $ui.DriveList.SelectedItem).DriveLetter      # as "Claw Sound" leaves it: alcid in the extras
                $mf = "$($cm):\EFI\OC\ClawModes.txt"; Set-Content $mf (@(Get-Content $mf | ForEach-Object { if ($_ -like 'extra=*') { "$_ alcid=13" } else { $_ } })) -Encoding ASCII
                $ui.WifiLogCheck.IsChecked = $true; $ui.UsbMapCheck.IsChecked = $true; Press $ui.SwitchModeButton; $script:step = 7 }
            7 { if (-not $ui.InstallerButton.IsEnabled) { $script:fail = 'offline installer button disabled'; $script:step = 99; break }
                # as after a start of the macOS installer: it mounts MACOS and leaves its folders there
                $mp = Get-Partition -DiskNumber $disk | Where-Object { ($_ | Get-Volume -ErrorAction SilentlyContinue).FileSystemLabel -eq 'MACOS' } | Select-Object -First 1
                if (-not $mp) { $script:fail = 'no MACOS part on the test disk'; $script:step = 99; break }
                if (-not $mp.DriveLetter) { $mp | Add-PartitionAccessPath -AssignDriveLetter; $mp = Get-Partition -DiskNumber $disk -PartitionNumber $mp.PartitionNumber }
                $mv = @{ DriveLetter = $mp.DriveLetter }
                if ($mv.DriveLetter) { foreach ($n in '.fseventsd', '.Spotlight-V100', '.Trashes', '.TemporaryItems') { New-Item -ItemType Directory -Force "$($mv.DriveLetter):\$n" | Out-Null }
                                       Set-Content "$($mv.DriveLetter):\._x" 'x'; Set-Content "$($mv.DriveLetter):\.DS_Store" 'x'
                                       Set-Content "$($mv.DriveLetter):\notes.txt" 'a real file' }   # must stop it first
                $script:macDrive = "$($mv.DriveLetter):"
                Press $ui.InstallerButton; $script:step = 20 }
            20 { if ($ui.Overlay.Visibility -ne 'Visible') { $script:fail = 'no offline installer confirmation'; $script:step = 99; break }
                 Press $ui.DlgOk; $script:step = 21 }
            21 { Shot 'installer-refused'
                 if ($ui.StatusText.Text -notlike 'The MACOS part holds files (notes.txt)*' -or $ui.StatusText.Text -like '*code 1*') {
                     $script:fail = "a real file on MACOS: window said '$($ui.StatusText.Text)'"; $script:step = 99; break }
                 Remove-Item "$script:macDrive\notes.txt"; Press $ui.InstallerButton; $script:step = 8 }
            8 { if ($ui.Overlay.Visibility -ne 'Visible') { $script:fail = 'no offline installer confirmation'; $script:step = 99; break }
                Shot 'installer-confirm'; Press $ui.DlgOk; $script:step = 9 }
            9 { Shot 'installer-done'; if ($ui.Overlay.Visibility -eq 'Visible') { Press $ui.DlgOk }; $script:step = 10 }
            10 { Press $ui.SwitchModeButton; $script:step = 11 }    # Apply on a drive that has the installer: leaves it alone
            11 { if (-not $ui.SerialButton.IsEnabled) { $script:fail = 'New serial button disabled'; $script:step = 99; break }
                 Press $ui.SerialButton; $script:step = 12 }
            12 { if ($ui.Overlay.Visibility -ne 'Visible') { $script:fail = 'no New serial confirmation'; $script:step = 99; break }
                 Shot 'serial-confirm'; Press $ui.DlgOk; $script:step = 99 }
            99 { $tester.Stop(); $Win.Close() }
        }
    })
    $Win.Add_ContentRendered({ $tester.Start() })
    [void]$Win.ShowDialog()
    $script:results | ForEach-Object { "{0}: {1} (exit {2})" -f $_.Label, $(if ($_.Ok) { 'ok' } else { 'FAILED' }), $_.Code }
    if ($script:fail) { "FAIL: $script:fail"; exit 1 }
    $bad = @($script:results | Where-Object { -not $_.Ok })      # one refusal is expected: a real file on MACOS
    if (@($script:results).Count -ne 8 -or $bad.Count -ne 1 -or $bad[0].Label -ne 'Adding the offline macOS installer') { 'FAIL: an action failed'; exit 1 }
    exit 0
}

[void]$Win.ShowDialog()
