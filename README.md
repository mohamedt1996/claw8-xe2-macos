# claw8-xe2-macos

macOS Tahoe on the **MSI Claw 8 AI+** (Core Ultra 7 258V, Intel Arc 140V), booted from a USB drive with OpenCore.
A Windows app, **ClawMacSetup**, builds the drive on the Claw itself from the Claw's own ACPI tables.

The EFI is an adaptation of [Mechrevo-Wujie14-LunarLake-Hackintosh](https://github.com/EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh),
a Lunar Lake laptop with the same GPU. Details: [`wujie-lnl/README.md`](wujie-lnl/README.md).

## Status on a real Claw 8 AI+ (macOS 26.7.5, December 2026)

### Works

| Part | Notes |
|---|---|
| Boot and install | macOS Tahoe 26.7.5 installed from an offline installer on the same USB drive; boots from the OpenCore picker |
| Graphics | **Metal 3** in `accel` mode (IntelXe / IntelXeFB / NMXAccel, experimental). Internal 1920×1200 panel at a true **120 Hz** |
| Touchscreen | taps, hold and lift (right click), hold then move (drag); VoodooI2C. After a warm restart from Windows touch can be dead: power off fully first |
| On-screen keyboard | ClawKeyboard.app: opens in text fields, full screen width; the quick-settings button shows or hides it |
| Controller | stick moves the pointer (A click, B right click, right stick scrolls) or acts as an Xbox 360 controller in games ([`clawpad/`](clawpad/README.md)); switch in the ClawKeyboard menu (⌨). Lights around the sticks and buttons can be set there |
| Wi-Fi | Intel BE201 (Killer BE1750) with a CI build of Eric-AirportItlwm and firmware 92 (`itlbzcore=92`, the default) |
| Sound | built-in speakers, AppleALC layout 56 (ALC256), built from source with the controller's wake fix; works with AirDrop on |
| Brightness | slider in the ClawKeyboard menu; follows the level macOS sets |
| Battery | level and health in Settings, from the battery's own figures (a cycle count of 0 means not known) |
| Fingerprint | test switch in Claw Update: Touch ID in apps, System Settings and `sudo`; the lock screen still asks for the password |
| Shut down | `SSDT-PTSWAK` clears the USB controller's wake enable before power-off |
| Updates | **Claw Update** app in macOS: downloads the newest build, checks it, updates the drive's EFI and tools, keeps the graphics mode, Accel result and serial numbers, and has Undo |
| USB | `ClawUSBMap.kext`: the built-in controller, Bluetooth and the fingerprint reader |

### Being fixed or not confirmed yet

| Part | Notes |
|---|---|
| Bluetooth | Intel BlazarI (8087:0037) with a patched IntelBluetoothFirmware. Some starts left it off when its firmware download stalled; the helper now resets it through the board's own power line and logs each step (not confirmed yet) |
| AirDrop | test switch (`-itlawdl`), with Wi-Fi country (for AirDrop) as a second switch; not confirmed |
| One-finger scrolling | in build 2339672 a swipe doesn't scroll on the Claw; a fix is in testing |
| Screen off while asleep, power button | screen and backlight off during display sleep, and the power button for the screen, are built but not confirmed |
| Game performance | not measured |

### Not available

| Part | Notes |
|---|---|
| Sleep (S0ix / S3) | off, and not tried: macOS runs from a USB drive, and sleep can power down the USB-C port, which would take the system disk away. Only the screen goes off |
| USB tethering | iPhone and Android tethering didn't connect |
| Apple-silicon-only apps | macOS sees an Intel Mac (SMBIOS MacBookPro16,2); Tahoe is the last macOS for Intel Macs |

## Quick start

1. In Windows on the Claw, download `ClawMacSetup.exe` from release
   [`wujie-lnl-latest`](https://github.com/Mohamedt1996/claw8-xe2-macos/releases/tag/wujie-lnl-latest) and run it.
2. Pick the USB drive (60 GB or more) and press **Make the macOS drive**; it erases only that drive, after you confirm.
   Then **Add offline macOS installer** puts the Tahoe installer on it.
3. BIOS: Secure Boot off. Boot the drive and install macOS on the `MACOS` partition.
4. In macOS, double-click **Claw Setup** on the CLAWMAC drive (graphics driver, controller tool, on-screen keyboard,
   Claw Update), restart, and let it run the Accel test, which finds the graphics settings that give Metal.
5. **Later builds:** open **Claw Update** in macOS and tap Update, then Restart now. No Windows or Secure Boot change
   is needed, unless the app says a build changes the graphics driver.
6. Black screen: in Windows, choose **Safe** in ClawMacSetup and press **Apply to drive**.

**Note:** pressing Apply with **Display** in ClawMacSetup turns Metal off again (it puts the drive back to `display`
mode). Use Claw Update in macOS for updates.

Modes (`EFI/OC/ClawModes.txt`): `safe` (installer, no graphics driver), `display` (panel only, no Metal), `accel` (Metal).
The Accel test (`claw-wujie-gfx.sh ladder start`) writes what each setting did to `CLAWMAC/reports/accel-ladder.txt`.

## What's in this repository

| Folder | Contents |
|---|---|
| [`wujie-lnl/`](wujie-lnl/README.md) | the EFI adapter, the macOS graphics installer and the CLAWMAC helper scripts |
| [`windows/`](windows/) | ClawMacSetup (window, drive maker, ACPI dump, hardware report) |
| [`clawpad/`](clawpad/README.md) | ClawPad.kext (controller as an Xbox 360 controller) and the `clawpad` mode tool |
| [`clawkeyboard/`](clawkeyboard/) | ClawKeyboard.app: on-screen keyboard, controller mouse, brightness, lights, touch scrolling |
| [`clawupdate/`](clawupdate/) | Claw Update.app: updates the drive from macOS |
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

The graphics driver is experimental. macOS is Apple's. ClawMacSetup downloads the installer from Apple; nothing of macOS is redistributed here.
