# wujie-lnl: the Wujie 14 Lunar Lake EFI, adapted to the MSI Claw 8 AI+

[EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh](https://github.com/EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh)
boots macOS Tahoe 26.7.3 on a Lunar Lake laptop (Core Ultra 7 256V) with **Metal 3 on the same Arc 140V (8086:64a0)**
as the Claw. Its graphics stack is the NullMoth / IntelXe 0.1.7 line that `intelxe-lnl/` ports by hand, already running
on Lunar Lake. This folder turns that EFI into one for the Claw (Core Ultra 7 258V) and adds a USB test kit.

**Status on a real Claw (Metal 3 works in `accel` mode): see the [top-level README](../README.md).** The adapter is also checked in CI against a synthetic Claw ACPI dump and `ocvalidate`.

Nothing from the Wujie or H3C repositories is committed here. `windows\Make-ClawMacUSB.bat -Variant wujie` downloads
them at the commits pinned in [`UPSTREAM`](UPSTREAM) on your PC and builds the EFI from **your Claw's own ACPI tables**.

## What carries over and what changes

| Area | Wujie 14 | Claw 8 AI+ (this port) |
|---|---|---|
| CPU | 256V, `HybridPM`, CPUID spoof, `idlehalt=0 tlbto_us=0 -xcpm_ipi` | kept (same SoC family, 4P+4LP-E) |
| MADT | AMI x2APIC-only MADT replaced by `APIC-Type0.aml` | **rebuilt from the Claw's MADT** (`claw_acpi.py`); the H3C MegaBook (Insyde) has the same 216-byte x2APIC table, so this is Lunar Lake firmware, not one vendor |
| Processors | PR08-PR47 hidden by renames keyed to its DSDT | **renames generated from the Claw's DSDT** for every processor the MADT doesn't enable |
| VT-d | DMAR dropped, `DisableIoMapper` | kept |
| Battery figures | `SMCBatteryManager` 1.3.9 built from source with `smcbattery-claw.patch` | the Claw's design capacity and full charge as its firmware gives them (no swap when the battery holds more than its rating). The firmware gives macOS no cycle count, so **a cycle count of 0 means "not known"**, not a new battery |
| EC / lid / battery | `SSDT-HECR2`, `-LIDW6`, `-ECW4` + 8 H_EC/LID0/BAT0 renames | **dropped** (Wujie EC). `SSDT-EC-USBX` becomes `SSDT-USBX` when the Claw already has an `EC` device |
| AWAC, SBUS/MCHC, GPI0 | loaded | loaded only if the Claw's DSDT has `STAS`, `SBUS` (no `MCHC`), the same GPI0 `_STA` |
| Graphics | IntelXe (EFI) + IntelXeFB BL3 / NMXAccel / NMXAGDC (`/Library`) | IntelXe kept (identical binary in the H3C EFI); `/Library` part from the **H3C MegaBook** build: rotation support, no Wujie backlight patch (BL3 forces a 16-bit right-aligned AUX level that the Wujie notes may misbehave on other panels) |
| Display args | `intelxefb_hidpi=1`, `intelxefb_psr=2` for its 2880×1800 panel | dropped; the driver adopts the GOP mode of the 1920×1200 panel |
| Audio | ALC235, layout 33 (its speaker pins) | AppleALC (LNL 0xA828 controller patch) + SimpleHDA kept; **layout-id removed** unless the Claw reports ALC235. Codec: see `inventory.txt` |
| Wi-Fi | AX211 CNVi on Lunar Lake (8086:a840), Eric-AirportItlwm FIX build | **[Eric-AirportItlwm](https://github.com/Ersiter/Eric-AirportItlwm) after its BE201 bring-up** (Killer BE1750 = BE201 on the same 8086:a840), built by this repository's CI at a pinned commit. Firmware 92 (`itlbzcore=92`) is on by default; Wi-Fi works on the Claw with it. ClawMacSetup's "Wi-Fi firmware 92" box turns it off, "Log the Wi-Fi driver" adds `itlwm_log=1`. Tethering didn't connect |
| Bluetooth | 8087:0033 | the Claw's BlazarI (8087:0037): IntelBluetoothFirmware with the BlazarI firmware patched in (`tools/patch-ibt-blazari.py`, checked by `tools/ibt_fwcheck.py`); works on the Claw |
| Input | PS/2 keyboard, I²C touchpad on I2C1 (8086:a879) | `VoodooPS2Keyboard` kept for the volume buttons (Linux has an i8042 quirk for "Claw 8 AI+ A2VM"); VoodooI2C now matches all six LNL I²C controllers for the touchscreen (polling, as the Wujie) |
| Gamepad | none | **[ClawPad.kext](../clawpad/README.md)**: the controller stays in XInput mode as on Windows and appears as an Xbox 360 controller (SDL, Steam, emulators; rumble). `clawpad desktop` / `clawpad xinput` switch to mouse-and-keyboard mode and back |
| USB | Wujie port map (`UTBMap.kext`) | removed: Lunar Lake has fewer than 15 ports per controller, so no map is needed to boot. `USBToolBox` stays for a Claw map later |
| USB4 / sleep | `LNLUSB4`, `S0ixStandby` | kept; `-s0ixecwake` dropped (Wujie EC). Sleep stays off: macOS runs from a USB drive on the USB-C port, which S0 idle can power down, taking the system disk away |
| Boot | `-v` off, 5 s picker | `-v` on, 10 s picker, Reset NVRAM visible |

`CLAW-REPORT.txt` (next to the EFI) lists what the adapter changed for your Claw and what to check.

## Boot modes

`EFI/OC/ClawModes.txt` holds three sets of boot-args; `claw-wujie-gfx.sh mode` (macOS) and
`Make-ClawMacUSB.bat -SetMode` (Windows) switch between them.

| Mode | IntelXe.kext | boot-args added | Use |
|---|---|---|---|
| `safe` | off | `-intelxefb_off` | the installer; rescue. GOP framebuffer, no driver, no ClawPad |
| `display` | on | `-intelxe_allow_lnl -intelxe_noaccel -intelxe_nometal …` | panel only, no Metal; fallback |
| `accel` | on | the Wujie graphics args (`-nmxkeepmetal nmxgamma=1 intelxe_surfvram=2 intelxe_sys_flat_ccs=2 …`) | Metal 3 (works on the Claw); ClawPad on. The Accel test picks the settings |

Always on: `-v keepsyms=1 debug=0x100 idlehalt=0 tlbto_us=0 -xcpm_ipi hpmd3npu=1 hpmd3ish=1 -vi2c-force-polling -btlfxallowanyaddr`. `-s0ixd3` (S0ixStandby: driverless PCI functions to D3hot after 60 s) is left out: on a slow start it can put the sound controller to sleep before its driver attaches.

## Steps

1. **Windows, on the Claw.** Download `ClawMacSetup.exe` from release
   [`wujie-lnl-latest`](https://github.com/Mohamedt1996/claw8-xe2-macos/releases/tag/wujie-lnl-latest) and run it
   (Windows SmartScreen: *More info* → *Run anyway*; it asks for administrator rights; it says when a newer build is
   out). In its window, pick the drive in the list (model, connection, size and current volumes are shown; nothing is
   picked for you), leave *Install macOS on this drive too* ticked for a 60 GB+ drive, press **Make the macOS drive**
   and confirm the erase. `ClawMacSetup.exe --console` gives the text menu instead. Downloads resume after a broken
   connection; the log is also saved in `%USERPROFILE%\ClawMac\logs`. It carries its
   own Python and these scripts, saves the Claw's ACPI tables and inventory (`%USERPROFILE%\ClawMac\acpi`), downloads
   the pinned sources (≈210 MB), the Wi-Fi/controller/keyboard build and Tahoe recovery from Apple, builds the EFI,
   fills SMBIOS with `macserial`, prints a hardware check (`CLAW-CHECK.txt`: touchscreen, Wi-Fi, Bluetooth,
   controller, audio) and writes the drive. Drives of 60 GB or more can hold macOS too (answer **Y**): partitions
   `EFI` (300 MB), `CLAWMAC` (16 GB, OpenCore + installer) and `MACOS` (the rest), so one drive ends up as the
   macOS drive. Finally it checks Secure Boot and offers to restart into the BIOS.
   Same without the exe: `windows\Make-ClawMacUSB.bat -Variant wujie` from a checkout of this branch (needs Python 3).
2. **BIOS** (hold Vol+ at power on): Secure Boot off.
3. **Keyboard/mouse.** In `safe` mode (the installer) the controller is switched to mouse/keyboard
   (`clawpadmode=desktop`), and touch should work (VoodooI2C); a USB keyboard is the fallback for the OpenCore picker.
4. Boot the drive, choose *macOS Base System*. Disk Utility → *View → Show All Devices* → erase the `MACOS`
   partition (or an external SSD) as APFS, install Tahoe there. Never the internal Windows drive. Afterwards the
   OpenCore picker on the same drive boots the installed macOS.
5. **In macOS**, double-click `Claw Setup.command` on the `CLAWMAC` drive: graphics (`/Library`), `clawpad`,
   ClawKeyboard, HiDPI modes for the panel (Displays → larger sizes), and flash-drive/stability settings (Spotlight
   index off, no sleep image or sleep, Time Machine off, less transparency and motion); EFI → `display`. Allow NMXAccel/NMXAGDC in Privacy & Security if asked and turn on ClawKeyboard
   under Accessibility, reboot. Double-click it again to check the drivers (touch, Wi-Fi, controller, keyboard,
   audio, graphics). If the panel works: `sudo bash /Volumes/CLAWMAC/claw-gfx/claw-wujie-gfx.sh mode accel`.
   The controller works as an Xbox 360 controller from `display` mode on; `clawpad desktop` turns the sticks into
   mouse and keyboard, `clawpad xinput` back. ClawKeyboard (menu bar ⌨) opens in focused text fields.
6. **Later builds**: the **Claw Update** app in macOS (`/Applications`) downloads, checks and applies them and keeps
   the mode, Accel result and serials; Undo puts the last EFI back. ClawMacSetup's **Apply** also works, but Apply
   with Display turns Metal off.
7. **Black screen**: Windows → `ClawMacSetup.exe` → **2** (safe mode). Or pick macOS with `-x` (safe boot skips
   `/Library/Extensions`), or *Reset NVRAM* in the picker.

## Logs to send back

`CLAW-REPORT.txt` and `%USERPROFILE%\ClawMac\acpi\inventory.txt` from Windows; from macOS
`sudo bash /Volumes/CLAWMAC/claw-gfx/claw-wujie-gfx.sh status`,
`log show --last boot --predicate 'eventMessage CONTAINS "IntelXe"' > ~/intelxe.log`, and a photo of the screen where
a verbose boot stops.

## Unverified

- Real sleep (S0ix/S3), one-finger touch scrolling (fix in testing), screen off during display sleep and the power
  button on a Claw.
- Long-term stability: the Wujie itself lists WindowServer crashes and Wi-Fi drops as open.
- `libLLVM.dylib` comes from the upstream 0.1.4 release (LLVM 21.1.8, the version the H3C translator loads).

## Files

| File | Does |
|---|---|
| `adapt_wujie_efi.py` | `efi`: Wujie EFI + Claw ACPI dump → Claw EFI; `gfx`: the `/Library` payload; `mode`: switch modes |
| `claw_acpi.py` | MADT x2APIC → Local APIC, hidden-processor renames, DSDT presence checks (`report <dump>`) |
| `claw-wujie-gfx.sh` | macOS: install/uninstall the graphics part, switch EFI modes, apply updates (used by Claw Update) |
| `acpi/SSDT-USBX.dsl` | USBX without a fake EC |
| `test/run.sh` | CI self-test (`.github/workflows/wujie-lnl.yml`) |
| `../windows/Dump-ClawAcpi.ps1` | Windows: ACPI tables + inventory |
| `Claw Setup.command` | macOS: double-click installer and driver check (runs `claw-wujie-gfx.sh`) |
| `../clawpad/` | ClawPad.kext and the `clawpad` mode tool |
| `../clawkeyboard/` | ClawKeyboard.app: on-screen keyboard, controller mouse, brightness, lights, touch scrolling |
| `../clawupdate/` | Claw Update.app: updates the drive from macOS, with Undo |
| `../windows/launcher/` | ClawMacSetup.exe (built by CI with the scripts, `wujie-lnl/` and Python inside) |
| `../windows/ClawMacGui.ps1` | ClawMacSetup.exe's window: drive list, make the drive, switch modes, hardware report |

## Licences

Downloaded components keep their own licences (see the Wujie `CREDITS.md` and `LICENSES/`, copied into `claw-gfx`).
The graphics components (IntelXeFB, NMXAccel, NMXAGDC, the Metal plugin) are **PolyForm Noncommercial 1.0.0**:
noncommercial use only. Required Notice: Copyright (c) 2026 NullMoth Systems (https://nullmothsystems.com).
Code in this folder: MIT.
