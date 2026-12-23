# wujie-lnl: the Wujie 14 Lunar Lake EFI, adapted to the MSI Claw 8 AI+

[EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh](https://github.com/EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh)
boots macOS Tahoe 26.7.3 on a Lunar Lake laptop (Core Ultra 7 256V) with **Metal 3 on the same Arc 140V (8086:64a0)**
as the Claw. Its graphics stack is the NullMoth / IntelXe 0.1.7 line that `intelxe-lnl/` ports by hand, already running
on Lunar Lake. This folder turns that EFI into one for the Claw (Core Ultra 7 258V) and adds a USB test kit.

**Status: untested on a Claw.** The adapter is checked in CI against a synthetic Claw ACPI dump and `ocvalidate`.

Nothing from the Wujie or H3C repositories is committed here. `windows\Make-ClawMacUSB.bat -Variant wujie` downloads
them at the commits pinned in [`UPSTREAM`](UPSTREAM) on your PC and builds the EFI from **your Claw's own ACPI tables**.

## What carries over and what changes

| Area | Wujie 14 | Claw 8 AI+ (this port) |
|---|---|---|
| CPU | 256V, `HybridPM`, CPUID spoof, `idlehalt=0 tlbto_us=0 -xcpm_ipi` | kept (same SoC family, 4P+4LP-E) |
| MADT | AMI x2APIC-only MADT replaced by `APIC-Type0.aml` | **rebuilt from the Claw's MADT** (`claw_acpi.py`); the H3C MegaBook (Insyde) has the same 216-byte x2APIC table, so this is Lunar Lake firmware, not one vendor |
| Processors | PR08-PR47 hidden by renames keyed to its DSDT | **renames generated from the Claw's DSDT** for every processor the MADT doesn't enable |
| VT-d | DMAR dropped, `DisableIoMapper` | kept |
| EC / lid / battery | `SSDT-HECR2`, `-LIDW6`, `-ECW4` + 8 H_EC/LID0/BAT0 renames | **dropped** (Wujie EC). `SSDT-EC-USBX` becomes `SSDT-USBX` when the Claw already has an `EC` device |
| AWAC, SBUS/MCHC, GPI0 | loaded | loaded only if the Claw's DSDT has `STAS`, `SBUS` (no `MCHC`), the same GPI0 `_STA` |
| Graphics | IntelXe (EFI) + IntelXeFB BL3 / NMXAccel / NMXAGDC (`/Library`) | IntelXe kept (identical binary in the H3C EFI); `/Library` part from the **H3C MegaBook** build: rotation support, no Wujie backlight patch (BL3 forces a 16-bit right-aligned AUX level that the Wujie notes may misbehave on other panels) |
| Display args | `intelxefb_hidpi=1`, `intelxefb_psr=2` for its 2880×1800 panel | dropped; the driver adopts the GOP mode of the 1920×1200 panel |
| Audio | ALC235, layout 33 (its speaker pins) | AppleALC (LNL 0xA828 controller patch) + SimpleHDA kept; **layout-id removed** unless the Claw reports ALC235. Codec: see `inventory.txt` |
| Wi-Fi | AX211 CNVi on Lunar Lake (8086:a840), Eric-AirportItlwm FIX build | **[Eric-AirportItlwm](https://github.com/Ersiter/Eric-AirportItlwm) after its BE201 bring-up** (Killer BE1750 = BE201 on the same 8086:a840, `bz-b0-fm-c0` firmware c107/c106/92). No release has it yet, so this repository's CI builds it at a pinned commit (Tahoe 26.4+). Upstream calls BE201 experimental; if it doesn't start, try the boot-arg `itlbzcore=92`. USB Ethernet or Android tethering (`HoRNDIS`) as fallback |
| Bluetooth | 8087:0033 | kexts kept; the Claw's Intel Bluetooth USB ID from `inventory.txt` is added to IntelBluetoothFirmware if it isn't listed (untested on BE201) |
| Input | PS/2 keyboard, I²C touchpad on I2C1 (8086:a879) | `VoodooPS2Keyboard` kept for the volume buttons (Linux has an i8042 quirk for "Claw 8 AI+ A2VM"); VoodooI2C now matches all six LNL I²C controllers for the touchscreen (polling, as the Wujie) |
| Gamepad | none | **[ClawPad.kext](../clawpad/README.md)**: the controller stays in XInput mode as on Windows and appears as an Xbox 360 controller (SDL, Steam, emulators; rumble). `clawpad desktop` / `clawpad xinput` switch to mouse-and-keyboard mode and back |
| USB | Wujie port map (`UTBMap.kext`) | removed: Lunar Lake has fewer than 15 ports per controller, so no map is needed to boot. `USBToolBox` stays for a Claw map later |
| USB4 / sleep | `LNLUSB4`, `S0ixStandby` | kept; `-s0ixecwake` dropped (Wujie EC). Sleep untested |
| Boot | `-v` off, 5 s picker | `-v` on, 10 s picker, Reset NVRAM visible |

`CLAW-REPORT.txt` (next to the EFI) lists what the adapter changed for your Claw and what to check.

## Boot modes

`EFI/OC/ClawModes.txt` holds three sets of boot-args; `claw-wujie-gfx.sh mode` (macOS) and
`Make-ClawMacUSB.bat -SetMode` (Windows) switch between them.

| Mode | IntelXe.kext | boot-args added | Use |
|---|---|---|---|
| `safe` | off | `-intelxefb_off` | the installer; rescue. GOP framebuffer, no driver, no ClawPad |
| `display` | on | `-intelxe_allow_lnl -intelxe_noaccel -intelxe_nometal …` | first driver boot: IntelXeFB on the panel, no Metal; ClawPad on |
| `accel` | on | the Wujie graphics args (`-nmxkeepmetal nmxgamma=1 intelxe_surfvram=2 intelxe_sys_flat_ccs=2 …`) | Metal 3; ClawPad on |

Always on: `-v keepsyms=1 debug=0x100 idlehalt=0 tlbto_us=0 -xcpm_ipi hpmd3npu=1 hpmd3ish=1 -vi2c-force-polling -btlfxallowanyaddr -s0ixd3`.

## Steps

1. **Windows, on the Claw.** Download this repository (branch `wujie-lnl`), then run
   `windows\Make-ClawMacUSB.bat -Variant wujie`. It saves the Claw's ACPI tables and an inventory
   (`windows\Dump-ClawAcpi.ps1`, to `%USERPROFILE%\ClawMac\acpi`), downloads the pinned sources (≈210 MB) and the
   Wi-Fi/controller kexts from release `wujie-lnl-latest`, builds the
   EFI, fills SMBIOS with `macserial`, downloads Tahoe recovery from Apple and writes the stick. Building on another
   PC: run `Dump-ClawAcpi.ps1` on the Claw first and pass `-AcpiDump <folder>`.
2. **BIOS** (hold Vol+ at power on): Secure Boot off; VT-d may stay on; largest graphics memory if offered.
3. **USB keyboard.** The OpenCore picker needs one (a USB-C hub works). The Claw's buttons may not navigate it.
4. Boot the stick, choose *macOS Base System*, install Tahoe to an **external** SSD (never the Windows drive).
   The stick starts in `safe` mode.
5. **Graphics**, in macOS: `sudo bash /Volumes/CLAWMAC/claw-gfx/claw-wujie-gfx.sh install`, allow NMXAccel/NMXAGDC in
   Privacy & Security if asked, reboot (`display` mode). If the panel works:
   `sudo bash /Volumes/CLAWMAC/claw-gfx/claw-wujie-gfx.sh mode accel`, reboot.
   The controller works as an Xbox 360 controller from `display` mode on; `clawpad desktop` turns the sticks into
   mouse and keyboard, `clawpad xinput` back.
6. **Black screen**: Windows → `Make-ClawMacUSB.bat -SetMode safe`. Or pick macOS with `-x` (safe boot skips
   `/Library/Extensions`), or *Reset NVRAM* in the picker.

## Logs to send back

`CLAW-REPORT.txt` and `%USERPROFILE%\ClawMac\acpi\inventory.txt` from Windows; from macOS
`sudo bash /Volumes/CLAWMAC/claw-gfx/claw-wujie-gfx.sh status`,
`log show --last boot --predicate 'eventMessage CONTAINS "IntelXe"' > ~/intelxe.log`, and a photo of the screen where
a verbose boot stops.

## Unverified

- The Claw's real MADT and DSDT: the adapter refuses to run without them and reports what it found.
- Audio codec (HDA or SoundWire), touchscreen controller, Bluetooth USB ID, panel orientation and backlight type
  (IntelXeFB drives eDP AUX backlight only; a PWM backlight means no brightness control). `inventory.txt` answers
  most of these.
- `libLLVM.dylib` comes from the upstream 0.1.4 release (LLVM 21.1.8, the version the H3C translator loads); the
  H3C/Wujie builds were made with the same runtime, but the pairing is not tested.
- Wi-Fi: Eric-AirportItlwm's BE201 path has reached firmware selection in replays, not a scan and join on a real
  BE201; ClawPad has not run on a Claw.
- Long-term stability: the Wujie itself lists WindowServer crashes and Wi-Fi drops as open.

## Files

| File | Does |
|---|---|
| `adapt_wujie_efi.py` | `efi`: Wujie EFI + Claw ACPI dump → Claw EFI; `gfx`: the `/Library` payload; `mode`: switch modes |
| `claw_acpi.py` | MADT x2APIC → Local APIC, hidden-processor renames, DSDT presence checks (`report <dump>`) |
| `claw-wujie-gfx.sh` | macOS: install/uninstall the graphics part, switch EFI modes |
| `acpi/SSDT-USBX.dsl` | USBX without a fake EC |
| `test/run.sh` | CI self-test (`.github/workflows/wujie-lnl.yml`) |
| `../windows/Dump-ClawAcpi.ps1` | Windows: ACPI tables + inventory |
| `../clawpad/` | ClawPad.kext and the `clawpad` mode tool |

## Licences

Downloaded components keep their own licences (see the Wujie `CREDITS.md` and `LICENSES/`, copied into `claw-gfx`).
The graphics components (IntelXeFB, NMXAccel, NMXAGDC, the Metal plugin) are **PolyForm Noncommercial 1.0.0**:
noncommercial use only. Required Notice: Copyright (c) 2026 NullMoth Systems (https://nullmothsystems.com).
Code in this folder: MIT.
