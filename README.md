# claw8-xe2-macos

macOS Tahoe on the **MSI Claw 8 AI+** (Core Ultra 7 258V, Intel Arc 140V), booted from a USB drive with OpenCore.
A Windows app, **ClawMacSetup**, builds the drive on the Claw itself from the Claw's own ACPI tables.

The EFI is an adaptation of [Mechrevo-Wujie14-LunarLake-Hackintosh](https://github.com/EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh),
a Lunar Lake laptop with the same GPU. Details: [`wujie-lnl/README.md`](wujie-lnl/README.md).

## Status on a real Claw 8 AI+ (macOS 26.7.5)

### Works

| Part | Notes |
|---|---|
| Boot and install | macOS Tahoe 26.7.5 installed from an offline installer on the same USB drive; boots from the OpenCore picker |
| Touchscreen | in the installer and in macOS (VoodooI2C, polling). After a warm restart from Windows touch can be dead: power off fully first |
| Wi-Fi | Intel BE201 (Killer BE1750) with a CI build of Eric-AirportItlwm and firmware 92 (`itlbzcore=92`, the default) |
| Sound | built-in speakers, AppleALC layout 56 (ALC256) |
| Display | `display` mode: IntelXeFB drives the internal 1920×1200 panel at 120 Hz. No Metal yet, so no wallpaper and no acceleration |
| USB | `ClawUSBMap.kext` (USB map box in ClawMacSetup): macOS sees the built-in controller, Bluetooth and the fingerprint reader |
| Setup helpers | "New serial number" in ClawMacSetup (fresh SMBIOS serial), "Login keyboard" (Apple's on-screen keyboard at the login screen), automatic USB and graphics reports |

### Built, not yet confirmed on a Claw

| Part | Notes |
|---|---|
| Controller | appears as an Xbox 360 controller ([`clawpad/`](clawpad/README.md)); use in games not tested. Mouse/gamepad switch in the ClawKeyboard menu (⌨) or with `Controller mouse` / `Controller gamepad` on CLAWMAC |
| Shut down | `SSDT-PTSWAK` clears the USB controller's wake enable before power-off (without it the Claw stays on) |
| On-screen keyboard | ClawKeyboard.app opens in focused text fields; the quick-settings button shows or hides it |
| Bluetooth | detected; pairing not tested |
| Sleep, battery level, brightness | not tested |

### Doesn't work yet

| Part | Notes |
|---|---|
| Metal (`accel` mode) | the desktop restarts in a loop with the Wujie's settings. Claw Setup offers an Accel test that tries several settings over restarts by itself and keeps one that works, or goes back to `display` |
| USB tethering | iPhone and Android tethering didn't connect |
| Touch ID | not supported on non-Apple fingerprint readers |
| Apple-silicon-only apps | macOS sees an Intel Mac (SMBIOS MacBookPro16,2); Tahoe is the last macOS for Intel Macs |

## Quick start

1. In Windows on the Claw, download `ClawMacSetup.exe` (the same file is also there with the build in its name) from release
   [`wujie-lnl-latest`](https://github.com/Mohamedt1996/claw8-xe2-macos/releases/tag/wujie-lnl-latest) and run it.
2. Pick the USB drive (60 GB or more) and press **Make the macOS drive**; it erases only that drive, after you confirm.
   Then **Add offline macOS installer** puts the Tahoe installer on it.
3. BIOS: Secure Boot off. Boot the drive and install macOS on the `MACOS` partition.
4. In macOS, double-click **Claw Setup** on the CLAWMAC drive (graphics driver, controller tool, on-screen keyboard),
   then restart. Later builds: **Apply to drive** in ClawMacSetup, then one more double-click of Claw Setup.
5. Black screen: in Windows, choose **Safe** in ClawMacSetup and press **Apply to drive**.

Modes (`EFI/OC/ClawModes.txt`): `safe` (installer, no graphics driver), `display` (recommended), `accel` (Metal, not working yet).
The Accel test (`claw-wujie-gfx.sh ladder start`) writes what each setting did to `CLAWMAC/reports/accel-ladder.txt`.

## What's in this repository

| Folder | Contents |
|---|---|
| [`wujie-lnl/`](wujie-lnl/README.md) | the EFI adapter, the macOS graphics installer and the CLAWMAC helper scripts |
| [`windows/`](windows/) | ClawMacSetup (window, drive maker, ACPI dump, hardware report) |
| [`clawpad/`](clawpad/README.md) | ClawPad.kext (controller as an Xbox 360 controller) and the `clawpad` mode tool |
| [`clawkeyboard/`](clawkeyboard/) | ClawKeyboard.app, the on-screen keyboard |
| [`intelxe-lnl/`](intelxe-lnl/README.md) | an earlier hand port of the IntelXe Metal stack to Lunar Lake (untested, not used by ClawMacSetup) |
| `kext/`, `tools/` | ClawXe2.kext, a from-scratch research driver for the Arc 140V (GuC boot; no display or Metal): [`docs/CLAWXE2.md`](docs/CLAWXE2.md) |

## Credits and licences

- [EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh](https://github.com/EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh) and
  [yuanshuai2017/H3C-MegaBook-Hackintosh](https://github.com/yuanshuai2017/H3C-MegaBook-Hackintosh): the Lunar Lake EFI and graphics builds,
  downloaded at pinned commits (not committed here).
- Graphics: IntelXe / IntelXeFB by Yusuf İhsan Kılınç ([intel-gpu-macos-driver](https://github.com/yusufklncc/intel-gpu-macos-driver)) and
  [yuanshuai2017](https://github.com/yuanshuai2017/intel-gpu-macos-driver), on [NullMoth Systems](https://github.com/nullmoth/nvidia-macos-driver)' NMXAccel.
  IntelXeFB, NMXAccel, NMXAGDC and the Metal plugin are **PolyForm Noncommercial 1.0.0**: noncommercial use only.
  Required Notice: Copyright (c) 2026 NullMoth Systems (https://nullmothsystems.com).
- [Acidanthera](https://github.com/acidanthera) (OpenCore, Lilu, AppleALC, VirtualSMC), [VoodooI2C](https://github.com/VoodooI2C/VoodooI2C),
  [OpenIntelWireless](https://github.com/OpenIntelWireless), [Ersiter/Eric-AirportItlwm](https://github.com/Ersiter/Eric-AirportItlwm) and USBToolBox.
- Downloaded components keep their own licences (copied into `claw-gfx/LICENSES` on the drive).
  ClawXe2.kext: GPL-2.0-only (derived from Linux `drivers/gpu/drm/xe`). ClawPad: GPL-2.0-or-later. Other code here: MIT.

macOS is Apple's. ClawMacSetup downloads the installer from Apple; nothing of macOS is redistributed here.
