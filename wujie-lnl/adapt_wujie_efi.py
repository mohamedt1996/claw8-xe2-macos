#!/usr/bin/env python3
"""Adapt the Mechrevo Wujie 14 (Lunar Lake) OpenCore EFI to the MSI Claw 8 AI+.

The Wujie 14 (EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh) has the Claw's SoC family and the same Arc 140V
(8086:64a0). Its EFI is used as is where the hardware is the SoC's, and changed where it is the laptop's:

  ACPI   APIC-Type0.aml and the hidden-processor renames are rebuilt from the Claw's own MADT/DSDT (the Wujie ones are
         keyed to its AMI tables). The Wujie EC/lid/battery SSDTs and renames are dropped. SSDT-EC-USBX becomes USBX
         only when the Claw already has an EC device named EC. AWAC, SBUS/MCHC and GPI0 are only loaded when the
         DSDT has what they patch.
  kexts  WujieBacklight, UTBMap (the Wujie USB map) and BrightnessKeys removed; the Wujie AirportItlwm (AX211 and
         BE200 firmware only) replaced by a CI build of Eric-AirportItlwm with BE201 support, and ClawPad.kext added
         (the controller as an Xbox 360 controller), both from --extra-kexts; VoodooI2C matches every Lunar Lake I2C
         controller (Wujie: I2C1 only); VoodooPS2 kept (the Claw's volume buttons are an i8042 keyboard); the Claw's
         Bluetooth USB ID is added to IntelBluetoothFirmware when the inventory shows it missing.
  audio  layout-id 33 is wired for the Wujie's ALC235; it is kept only if the Claw reports that codec.
  boot   three modes in EFI/OC/ClawModes.txt: safe (GOP display, IntelXe off), display (IntelXe + IntelXeFB, no
         Metal), accel (the Wujie graphics boot-args). The Wujie's HiDPI, PSR, China Wi-Fi region and EC-wake args are
         dropped; -v is on for bring-up.

usage:
  adapt_wujie_efi.py efi  --wujie <checkout> --acpi <Claw ACPI dump dir> [--inventory inventory.json]
                          [--extra-kexts <dir>] [--mode safe|display|accel] --out <dir>
                                                                        -> <dir>/EFI, <dir>/CLAW-REPORT.txt
  adapt_wujie_efi.py gfx  --h3c <checkout> --wujie <checkout> --upstream-zip <intel-gpu-macos-driver-0.1.4-tahoe.zip>
                          [--fb h3c|wujie] --out <dir>                   -> the /Library payload for claw-wujie-gfx.sh
  adapt_wujie_efi.py mode --config <EFI/OC/config.plist> safe|display|accel

Nothing here has run on a Claw. See wujie-lnl/README.md.
"""
import argparse
import hashlib
import json
import os
import plistlib
import shutil
import struct
import sys
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import claw_acpi  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
APPLE = "7C436110-AB2A-4BBB-A880-FE41995C9F82"
REV = "4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102"
MODES = ("safe", "display", "accel")

# ---------------------------------------------------------------- boot-args per mode
BASE_ARGS = ("-v keepsyms=1 debug=0x100 "
             "idlehalt=0 tlbto_us=0 -xcpm_ipi "              # Lunar Lake CPU (Wujie: mandatory)
             "hpmd3npu=1 hpmd3ish=1 "                         # HybridPM: NPU and ISH to D3 when idle
             "-vi2c-force-polling "                           # VoodooI2C without GPIO interrupts (Wujie)
             "-btlfxallowanyaddr")                            # BlueToolFixup
GFX_COMMON = "-intelxe_allow_lnl amfi_get_out_of_my_way=0x1 nmxheads=1 -intelxe_nodispboost"
# -intelxefb_pipeb (Type-C screen, second framebuffer) only in display: in accel on a real Claw (2026-12-25) NMXAccel
# found a framebuffer that "would not describe its scanout" (not lit) and WindowServer restarted every 10 s
MODE_ARGS = {
    "safe": "-intelxefb_off clawpadmode=desktop",          # controller = pointer + keys in the installer (ClawPadMode)
    "display": GFX_COMMON + " -intelxefb_pipeb -intelxe_noaccel -intelxe_nometal clawpadmode=xinput",
    "accel": GFX_COMMON + " -nmxkeepmetal nmxgamma=1 intelxe_surfvram=2 intelxe_sys_flat_ccs=2 clawpadmode=xinput",
}
MODE_KEXTS = {"IntelXe.kext": ("display", "accel"),       # Kernel > Add entries that follow the mode
              "ClawUSBMap.kext": ()}                     # off until ClawMacSetup's "USB map" box turns it on
DROPPED_ARGS = {"intelxefb_hidpi=1": "HiDPI for the Wujie's 2880x1800 panel; 1920x1200 would become 960x600",
                "intelxefb_psr=2": "panel self refresh tuned for the TL140ADXP26",
                "itlwm_cc=CN": "China Wi-Fi region",
                "-s0ixecwake": "the Wujie EC GPE 6E wake SSDT",
                "-s0ixpcidump": "debug dump",
                "-s0ixd3": "S0ixStandby: PCI functions with no driver 60 s after start go to D3hot; a slow start can put the "
                           "sound controller there before its driver (SimpleHDA) attaches, and that start has no sound "
                           "(H3C MegaBook, docs/AUDIO_ALC897_LNL.md). Sleep is off here; HybridPM handles the NPU and ISH"}

# AppleALC layouts (acidanthera/AppleALC wiki, Supported codecs): first guess, then the others to try with alcid=
ALC_LAYOUTS = {"10EC0256": (56, (11, 13, 21, 57, 66, 69, 97, 5, 14, 20, 28, 33, 38, 41, 67, 68, 70, 76, 77, 88, 95, 99))}

# ---------------------------------------------------------------- ACPI
WUJIE_ONLY_SSDTS = {"SSDT-HECR2.aml", "SSDT-LIDW6.aml", "SSDT-ECW4.aml", "APIC-Type0.aml"}
KEPT_PATCH_COMMENTS = {"GPI0 _STA to XSTA Rename", "_OSI to XOSI rename - requires SSDT-XOSI.aml"}

# ---------------------------------------------------------------- kexts
REMOVED_KEXTS = {"Wujie/WujieBacklight.kext": "Wujie panel brightness memory",
                 "UTBMap.kext": "the Wujie USB port map (the Claw's ports differ; map later with USBToolBox)",
                 "BrightnessKeys.kext": "no brightness keys on the Claw"}
OFF_KEXTS = {"AirportItlwm-Tahoe-BE200.kext":
             "the Claw's Killer BE1750 (BE201, 8086:a840) needs iwlwifi-bz-b0-fm firmware, which this build lacks"}
MOVED_KEXTS = {"Wujie/AppleALC.kext": "AppleALC.kext"}
LNL_I2C = "0xa8508086 0xa8518086 0xa8788086 0xa8798086 0xa87a8086 0xa87b8086"   # Linux intel-lpss-pci LNL-M


def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def load_plist(p):
    with open(p, "rb") as f:
        return plistlib.load(f)


def save_plist(obj, p):
    with open(p, "wb") as f:
        plistlib.dump(obj, f, sort_keys=False)


# ---------------------------------------------------------------- modes (also implemented in claw-wujie-gfx.sh and
# Make-ClawMacUSB.ps1 -SetMode; all three read EFI/OC/ClawModes.txt)
WIFI_DEFAULT_ARGS = "itlbzcore=92"   # BE201 firmware 92: Wi-Fi started with it on a real Claw (user report, 2026-12-24)


def modes_text():
    lines = ["# EFI modes for the Claw (wujie-lnl). boot-args = base + the mode's line; kext.X lists the modes that",
             "# enable Kernel > Add entry X. Edited by claw-wujie-gfx.sh mode / Make-ClawMacUSB.ps1 -SetMode.",
             f"base={BASE_ARGS}"]
    lines += [f"{m}={MODE_ARGS[m]}" for m in MODES]
    lines += ["# extra: boot-args added in every mode (ClawMacSetup's Wi-Fi options). itlbzcore=92: BE201 firmware 92, which",
              "# started Wi-Fi on a real Claw in the macOS 26.6.2 installer (2026-12-24); itlwm_log=1: verbose driver log",
              f"extra={WIFI_DEFAULT_ARGS}"]
    lines += [f"kext.{k}={','.join(v)}" for k, v in MODE_KEXTS.items()]
    return "\n".join(lines) + "\n"


def parse_modes(text):
    out = {"kext": {}}
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k.startswith("kext."):
            out["kext"][k[5:]] = [x for x in v.split(",") if x]
        else:
            out[k] = v.strip()
    return out


def apply_mode(cfg, modes, mode):
    if mode not in MODES:
        die(f"mode {mode}: one of {', '.join(MODES)}")
    cfg["NVRAM"]["Add"][APPLE]["boot-args"] = " ".join(x for x in (modes["base"], modes.get(mode, ""), modes.get("extra", "")) if x)
    for e in cfg["Kernel"]["Add"]:
        if e["BundlePath"] in modes["kext"]:
            e["Enabled"] = mode in modes["kext"][e["BundlePath"]]


# ---------------------------------------------------------------- efi
def eric_version(kext):
    try:
        p = load_plist(os.path.join(kext, "Contents", "Info.plist"))
        return f"{p.get('CFBundleShortVersionString', '?')} {p.get('AirportItlwmBuild', '')}".strip()
    except (OSError, plistlib.InvalidFileException):
        return "unknown version"


def hardware_summary(inv, notes, warns):
    """One line per part the user cares about: what this EFI does for it on this Claw, from the inventory."""
    pci = " ".join(inv.get("pci") or []).lower()
    usb = " ".join(inv.get("usb") or []).lower()

    def line(part, key, ok_text, want=None, missing=""):
        w = [x for x in warns if x.lower().startswith(key)]
        if w:
            return f"  [!]  {part:<12} {w[0].split(': ', 1)[-1]}"
        if inv and want is not None and not want:
            return f"  [?]  {part:<12} {missing}"
        return f"  [ok] {part:<12} {ok_text}"
    return [
        line("Touchscreen", "touchscreen", "I2C touchscreen on a controller VoodooI2C drives (VoodooI2CHID touchscreen driver)"),
        line("Wi-Fi", "wi-fi", "BE201 driver (Eric-AirportItlwm, experimental) with firmware 92 (itlbzcore=92), which started Wi-Fi on a real Claw",
             "8086:a840" in pci, "no 8086:a840 Wi-Fi card listed by Windows"),
        line("Bluetooth", "bluetooth", "Intel Bluetooth driver matches this Claw's ID", "8087:" in usb, "no Intel Bluetooth device listed"),
        line("Controller", "controller", "Xbox 360 controller in macOS (ClawPad); mouse and keys in the installer",
             "0db0:19" in usb, "no MSI gamepad (0db0:19xx) listed by Windows"),
        line("Audio", "audio", "HDA codec found"),
        "  [ok] Graphics     installer: firmware display; after 'Claw Setup': IntelXeFB, then Metal (accel mode)",
        "  [ok] Keyboard     on-screen keyboard (ClawKeyboard) after 'Claw Setup'; shows in text fields",
    ]


def touch_check(inv, tables, notes, warns):
    """Where the touchscreen sits (inventory from Dump-ClawAcpi.ps1) and whether VoodooI2C can reach it."""
    touch = inv.get("touch") or []
    if isinstance(touch, dict):
        touch = [touch]
    if not inv:
        warns.append("touchscreen: no inventory given, not checked")
        return
    if not touch:
        warns.append("touchscreen: Windows listed no touch screen (inventory.json 'touch'); is it enabled in Windows?")
        return
    blob = b"".join(t.data for t in tables if t.sig in ("DSDT", "SSDT"))
    for t in touch:
        bus = t.get("bus")
        if bus == "usb":
            warns.append(f"touchscreen: USB device {t.get('device')}: macOS has no driver for USB touchscreens, "
                         "it will not respond (VoodooI2C covers I2C only)")
            continue
        if bus != "i2c":
            warns.append(f"touchscreen: bus of {t.get('device')} unknown")
            continue
        ctl = (t.get("controller") or "").upper()
        dev = ctl.split("DEV_", 1)[1][:4].lower() if "DEV_" in ctl else ""
        on = dev and f"0x{dev}8086" in LNL_I2C.split()
        path = t.get("acpi_path") or ""
        name = path.rsplit("#", 1)[-1].replace("ACPI(", "").rstrip(")") if path else ""
        named = bool(name) and claw_acpi.device_named(blob, name.ljust(4, "_").encode()[:4])
        msg = (f"touchscreen: I2C HID {name or t.get('device')} ({path or 'no ACPI path'}) on controller 8086:{dev or '?'}"
               f" -> VoodooI2C {'matches it' if on else 'does NOT match it'}; "
               f"{'device found in the dumped DSDT' if named else 'device is in an SSDT Windows does not export (VoodooI2C still sees it)'}")
        (notes if on else warns).append(msg)


def build_efi(a):
    wujie_efi = os.path.join(a.wujie, "EFI")
    src_cfg = os.path.join(wujie_efi, "OC", "config.plist")
    if not os.path.exists(src_cfg):
        die(f"{src_cfg} missing: pass the Wujie repository checkout")
    notes, warns = [], []

    tables = claw_acpi.load_dump(a.acpi) if a.acpi else []
    madts = claw_acpi.find(tables, "APIC")
    if not madts:
        die(f"no MADT (APIC) in {a.acpi}: dump the Claw's ACPI tables first (windows/Dump-ClawAcpi.ps1)")
    if not claw_acpi.find(tables, "DSDT"):
        die(f"no DSDT in {a.acpi}")
    madt = madts[0]
    chk = claw_acpi.checks(tables)
    inv = {}
    if a.inventory:
        with open(a.inventory, encoding="utf-8-sig") as f:
            inv = json.load(f)

    out_efi = os.path.join(a.out, "EFI")
    if os.path.exists(out_efi):
        shutil.rmtree(out_efi)
    shutil.copytree(wujie_efi, out_efi, ignore=shutil.ignore_patterns(".content*", ".DS_Store"))
    oc = os.path.join(out_efi, "OC")
    cfg = load_plist(os.path.join(oc, "config.plist"))
    acpi_dir = os.path.join(oc, "ACPI")

    # ---- ACPI > Add
    for f in WUJIE_ONLY_SSDTS:
        p = os.path.join(acpi_dir, f)
        if os.path.exists(p):
            os.remove(p)
    add = [e for e in cfg["ACPI"]["Add"] if e["Path"] not in WUJIE_ONLY_SSDTS]
    notes.append("ACPI: removed the Wujie EC/lid/battery SSDTs (HECR2, LIDW6, ECW4) and its MADT")

    def entry(path):
        for e in add:
            if e["Path"] == path:
                return e
        return None

    lapic = claw_acpi.needs_lapic(madt.data)
    uids = claw_acpi.enabled_uids(madt.data)
    if lapic:
        with open(os.path.join(acpi_dir, "APIC-Type0.aml"), "wb") as f:
            f.write(claw_acpi.make_lapic_madt(madt.data))
        add.insert(0, {"Comment": "[claw] the Claw's MADT with its x2APIC processors as Local APIC entries",
                       "Enabled": True, "Path": "APIC-Type0.aml"})
        notes.append(f"ACPI: APIC-Type0.aml rebuilt from the Claw's x2APIC-only MADT ({len(madt.data)} bytes, "
                     f"{len(uids)} enabled processors)")
    else:
        notes.append("ACPI: the Claw's MADT already has Local APIC entries: no MADT replacement")

    if uids != set(range(8)):
        e = entry("SSDT-PLUG-ALT.aml")
        if e:
            e["Enabled"] = False
        warns.append(f"MADT enables UIDs {sorted(uids)}, not 0-7: SSDT-PLUG-ALT (C000-C007) is off; CPU power "
                     "management needs a matching SSDT")

    ec = entry("SSDT-EC-USBX.aml")
    if ec and (chk["EC device named EC"] or not chk["PC00.LPCB"]):
        os.remove(os.path.join(acpi_dir, "SSDT-EC-USBX.aml"))
        shutil.copy2(os.path.join(HERE, "acpi", "SSDT-USBX.aml"), acpi_dir)
        ec.update({"Path": "SSDT-USBX.aml", "Comment": "[claw] USBX only: the Claw's DSDT already has an EC device"
                   if chk["EC device named EC"] else "[claw] USBX only: no PC00.LPCB in the Claw's DSDT"})
        notes.append("ACPI: SSDT-EC-USBX -> SSDT-USBX (" + ec["Comment"].split(": ", 1)[1] + ")")
    for path, ok, why in (("SSDT-AWAC.aml", chk["STAS"], "no STAS in the Claw's DSDT"),
                          ("SSDT-SBUS-MCHC.aml", chk["SBUS"] and not chk["MCHC"],
                           "the Claw's DSDT already has MCHC" if chk["MCHC"] else "no SBUS in the Claw's DSDT"),
                          ("SSDT-GPI0.aml", chk["GPI0 _STA pattern"], "GPI0 _STA differs from the Wujie's")):
        e = entry(path)
        if e and not ok:
            e["Enabled"] = False
            warns.append(f"{path} off: {why}")
    cfg["ACPI"]["Add"] = add

    # ---- ACPI > Delete / Patch
    dele = [d for d in cfg["ACPI"]["Delete"] if d.get("TableSignature") != b"APIC"]
    for d in dele:
        if d.get("TableSignature") == b"DMAR":
            d.update({"OemTableId": bytes(8), "TableLength": 0, "All": True})
    if lapic:
        dele.append({"All": False, "Comment": "[claw] drop the firmware's x2APIC-only MADT (replaced by APIC-Type0)",
                     "Enabled": True, "OemTableId": madt.oem_table_id, "TableLength": len(madt.data),
                     "TableSignature": b"APIC"})
    cfg["ACPI"]["Delete"] = dele

    patches = []
    for p in cfg["ACPI"]["Patch"]:
        if p.get("Comment") not in KEPT_PATCH_COMMENTS:
            continue
        if p["Comment"].startswith("GPI0") and not chk["GPI0 _STA pattern"]:
            p["Enabled"] = False
        patches.append(p)
    template = cfg["ACPI"]["Patch"][0] if cfg["ACPI"]["Patch"] else {}
    hidden = claw_acpi.hidden_processor_patches(tables, uids)
    for h in hidden:
        p = dict(template)
        p.update({"Base": "", "BaseSkip": 0, "Enabled": True, "Limit": 0, "Mask": b"", "ReplaceMask": b"",
                  "Skip": 0, "TableLength": 0})
        p.update(h)
        patches.append(p)
    cfg["ACPI"]["Patch"] = patches
    add_ptswak(cfg, acpi_dir, notes, warns, claw_acpi.find(tables, "DSDT")[0].data)
    add_gprw(cfg, acpi_dir, notes, claw_acpi.find(tables, "DSDT")[0].data)
    add_clawbt(cfg, acpi_dir, notes, claw_acpi.find(tables, "DSDT")[0].data)
    notes.append(f"ACPI: {len(hidden)} hidden-processor renames from the Claw's tables (Wujie: PR08-PR47 in its "
                 "DSDT); dropped the Wujie H_EC/LID0/BAT0 renames")

    # ---- kexts
    kexts = os.path.join(oc, "Kexts")
    for rel in REMOVED_KEXTS:
        shutil.rmtree(os.path.join(kexts, rel), ignore_errors=True)
    for src, dst in MOVED_KEXTS.items():
        shutil.move(os.path.join(kexts, src), os.path.join(kexts, dst))
    shutil.rmtree(os.path.join(kexts, "Wujie"), ignore_errors=True)
    kadd = []
    for e in cfg["Kernel"]["Add"]:
        bp = e["BundlePath"]
        if any(bp == r or bp.startswith(r + "/") for r in REMOVED_KEXTS):
            continue
        if bp in MOVED_KEXTS:
            e["BundlePath"] = MOVED_KEXTS[bp]
            e["Comment"] = "AppleALC 1.9.9 (Wujie build: Lunar Lake 0xA828 HDA controller patch)"
        if bp in OFF_KEXTS:
            e["Enabled"] = False
            e["Comment"] = "[claw] off: " + OFF_KEXTS[bp]
        if bp == "IntelXe.kext":
            e["Comment"] = "[gfx] IntelXe 0.1.7 (LNL 8086:64a0, -intelxe_allow_lnl); on in display/accel modes"
        if bp == "VoodooI2C.kext":
            e["Comment"] = "VoodooI2C (Wujie LNL build; [claw] matches all six LNL I2C controllers)"
        if bp == "VoodooPS2Controller.kext/Contents/PlugIns/VoodooPS2Keyboard.kext":
            e["Comment"] = "[claw] the volume buttons are an i8042 keyboard (Linux i8042 quirk for Claw 8 AI+ A2VM)"
        kadd.append(e)
    cfg["Kernel"]["Add"] = kadd
    missing = [e["BundlePath"] for e in kadd if not os.path.isdir(os.path.join(kexts, e["BundlePath"]))]
    if missing:
        die("Kernel > Add points at missing kexts: " + ", ".join(missing))
    for p in cfg["Kernel"]["Patch"]:
        if p.get("Identifier") == "com.zxystd.AirportItlwm":
            p["Enabled"] = False
    notes.append("kexts: removed " + ", ".join(REMOVED_KEXTS) + "; the Wujie AirportItlwm build off (no BE201 "
                 "firmware) and its A840 DMA patch off")

    mark_tethering(kexts, notes)
    add_usbmap(cfg, kexts, notes)
    add_cardreader(cfg, kexts, a.extra_kexts, notes)
    add_alc(cfg, kexts, a.extra_kexts, notes)
    add_smcbattery(cfg, kexts, a.extra_kexts, notes)
    vi = os.path.join(kexts, "VoodooI2C.kext", "Contents", "Info.plist")
    vp = load_plist(vi)
    pers = vp["IOKitPersonalities"].get("VoodooI2CPCILunarLakeController")
    if not pers:
        die("VoodooI2C.kext has no VoodooI2CPCILunarLakeController personality")
    pers["IOPCIMatch"] = LNL_I2C
    save_plist(vp, vi)
    notes.append("kexts: VoodooI2C Lunar Lake personality now matches " + LNL_I2C)
    for e in cfg["Kernel"]["Add"]:
        if e["BundlePath"] == "VoodooI2CHID.kext" and not e["Enabled"]:
            e["Enabled"] = True
            notes.append("kexts: VoodooI2CHID on (touchscreen driver: VoodooI2CTouchscreenHIDEventDriver)")
    touch_check(inv, tables, notes, warns)

    # ---- extra kexts built by this repository's CI (release wujie-lnl-latest): Wi-Fi for the BE201, ClawPad
    extra = a.extra_kexts
    add_wifi(cfg, kexts, extra, notes, warns)
    pad = os.path.join(extra, "ClawPad.kext") if extra else ""
    if pad and os.path.isdir(pad):
        shutil.copytree(pad, os.path.join(kexts, "ClawPad.kext"))
        cfg["Kernel"]["Add"].append({
            "Arch": "x86_64", "BundlePath": "ClawPad.kext", "Comment": "[claw] the built-in controller in XInput "
            "mode as an Xbox 360 controller (clawpad/); in safe mode it switches the pad to mouse/keyboard (clawpadmode=desktop)", "Enabled": True,
            "ExecutablePath": "Contents/MacOS/ClawPad", "MaxKernel": "", "MinKernel": "20.0.0",
            "PlistPath": "Contents/Info.plist"})
        notes.append("controller: ClawPad.kext added (XInput -> Xbox 360 HID, as on Windows)")
    else:
        warns.append("controller: no ClawPad.kext given (--extra-kexts); the gamepad works only in desktop mode")

    # ---- Bluetooth: the CI's IntelBluetoothFirmware with the Claw's BlazarI firmware, and the Claw's USB ID
    bt_ids = sorted({u.split()[0].split(":")[1] for u in inv.get("usb") or [] if u.lower().startswith("8087:")} | {"0037"})  # 0037: the Claw 8 AI+'s BE201
    add_ibt(kexts, extra, bt_ids, notes, warns)

    # ---- audio
    hda = cfg["DeviceProperties"]["Add"].get("PciRoot(0x0)/Pci(0x1F,0x3)", {})
    codecs = inv.get("hda_codecs") or []
    codecs = [c.upper() for c in ([codecs] if isinstance(codecs, str) else codecs)]
    if inv.get("soundwire") and not codecs:
        warns.append("audio: the Claw reports SoundWire audio and no HDA codec; macOS has no SoundWire driver")
    lay = next((ALC_LAYOUTS[c[:8]] for c in codecs if c[:8] in ALC_LAYOUTS), None)
    if any(c.startswith("10EC0235") for c in codecs):
        warns.append("audio: the Claw reports ALC235 too; layout 33 kept, but its pins are the Wujie's (0x1b speaker)")
    elif lay:
        first, others = lay
        hda.pop("alctcsel", None)
        hda["layout-id"] = struct.pack("<I", first)
        cfg["DeviceProperties"]["Add"]["PciRoot(0x0)/Pci(0x1F,0x3)"] = hda
        notes.append(f"audio: codec {codecs[0][:8]} -> AppleALC layout-id {first}")
        warns.append(f"audio: layout {first} is a first guess for this codec; if there is no sound, try the boot-arg "
                     f"alcid=<n> with n from {', '.join(map(str, others))}")
    else:
        for k in ("layout-id", "alctcsel"):
            hda.pop(k, None)
        warns.append("audio: no layout-id (layout 33 is wired for the Wujie's ALC235). Codec reported: "
                     + (", ".join(codecs) if codecs else "unknown (run Dump-ClawAcpi.ps1)")
                     + ". Try alcid=<layout> from AppleALC's list for that codec.")

    # ---- NVRAM, platform, misc
    nv = cfg["NVRAM"]["Add"]
    nv[REV]["revcpuname"] = "Intel Core Ultra 7 258V"
    g = cfg["PlatformInfo"]["Generic"]
    g.update({"SystemProductName": "MacBookPro16,2", "SystemSerialNumber": "FILL_ME_SERIAL", "MLB": "FILL_ME_MLB",
              "SystemUUID": "00000000-0000-0000-0000-000000000000", "ROM": bytes(6)})
    cfg["Misc"]["Boot"].update({"Timeout": 10, "HideAuxiliary": False})
    with open(os.path.join(oc, "ClawModes.txt"), "w", newline="\n") as f:
        f.write(modes_text())
        if any(e["BundlePath"] == "RealtekCardReader.kext" for e in cfg["Kernel"]["Add"]):
            f.write("kext.RealtekCardReader.kext=\n")   # microSD reader: off (Claw Update's switch)
    apply_mode(cfg, parse_modes(modes_text()), a.mode)
    save_plist(cfg, os.path.join(oc, "config.plist"))

    # ---- report
    summary = hardware_summary(inv, notes, warns)
    with open(os.path.join(a.out, "CLAW-CHECK.txt"), "w", newline="\n") as f:
        f.write("\n".join(summary) + "\n")
    rep = ["ClawMac EFI from the Wujie 14 Lunar Lake EFI (wujie-lnl/adapt_wujie_efi.py). Untested on a Claw.",
           f"mode: {a.mode}   boot-args: {cfg['NVRAM']['Add'][APPLE]['boot-args']}", "", "Hardware check:"]
    rep += summary + ["", "Changes:"]
    rep += [f"  - {n}" for n in notes]
    rep += ["  - boot-args dropped: " + "; ".join(f"{k} ({v})" for k, v in DROPPED_ARGS.items())]
    rep += ["", "Check on the Claw:"] + [f"  ! {w}" for w in warns]
    rep += ["", "Claw ACPI:", claw_acpi.report(a.acpi)]
    if inv:
        rep += ["", "Claw inventory (Dump-ClawAcpi.ps1):", json.dumps(inv, indent=2)]
    with open(os.path.join(a.out, "CLAW-REPORT.txt"), "w", newline="\n") as f:
        f.write("\n".join(rep) + "\n")
    print("\n".join(rep[:4 + len(notes) + 1]))
    for w in warns:
        print("warning:", w)
    print("EFI:", out_efi)


# ---------------------------------------------------------------- gfx payload
def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def display_override(inv, out):
    """macOS display override for the Claw's panel (EDID from the inventory): HiDPI modes that look like 1280x800 etc.
    on the 1920x1200 8-inch panel. Installed to /Library/Displays/Contents/Resources/Overrides by claw-wujie-gfx.sh."""
    panels = [e for e in (inv.get("edid") or []) if len(e.get("hex", "")) >= 256]
    if not panels:
        return None
    e = bytes.fromhex(panels[0]["hex"][:256])
    vendor, product = (e[8] << 8) | e[9], e[10] | (e[11] << 8)
    w, h = e[56] | ((e[58] & 0xF0) << 4), e[59] | ((e[61] & 0xF0) << 4)
    if not (w and h):
        return None
    looks = sorted({(w * n // 12 & ~1, h * n // 12 & ~1) for n in (6, 8, 9, 10, 11)})   # 1/2 .. 11/12 of native
    d = os.path.join(out, "Displays", f"DisplayVendorID-{vendor:x}")
    os.makedirs(d, exist_ok=True)
    plist = {"DisplayProductName": f"MSI Claw panel ({panels[0].get('vendor', '')} {product:04x})",
             "DisplayVendorID": vendor, "DisplayProductID": product,
             "scale-resolutions": [struct.pack(">IIII", 2 * x, 2 * y, 1, 0x00200000) for x, y in looks]}
    with open(os.path.join(d, f"DisplayProductID-{product:x}"), "wb") as f:
        plistlib.dump(plist, f)
    return f"{w}x{h}: HiDPI " + ", ".join(f"{x}x{y}" for x, y in looks)


def build_gfx(a):
    pins = {}
    with open(os.path.join(HERE, "UPSTREAM")) as f:
        for line in f:
            if "=" in line and not line.lstrip().startswith("#"):
                k, v = line.strip().split("=", 1)
                pins[k] = v
    if sha256(a.upstream_zip) != pins["UPSTREAM_ZIP_SHA256"]:
        die(f"{a.upstream_zip}: sha256 differs from UPSTREAM_ZIP_SHA256")
    out = os.path.join(a.out, "claw-gfx")
    if os.path.exists(out):
        shutil.rmtree(out)
    lib = os.path.join(out, "Library")
    os.makedirs(os.path.join(lib, "Extensions"))
    h3c_lib = os.path.join(a.h3c, "kexts-and-tools", "Library")
    fb_src = h3c_lib + "/Extensions" if a.fb == "h3c" else os.path.join(a.wujie, "kexts")
    for k in ("IntelXeFB.kext", "NMXAccel.kext", "NMXAGDC.kext"):
        s = os.path.join(fb_src, k)
        if not os.path.isdir(s):
            die(f"{s} missing")
        shutil.copytree(s, os.path.join(lib, "Extensions", k))
    shutil.copytree(os.path.join(h3c_lib, "GPUBundles"), os.path.join(lib, "GPUBundles"))
    air = os.path.join(lib, "GPUBundles", "NVMTLDriverLib.bundle", "Contents", "MacOS", "air-runtime")
    os.makedirs(air, exist_ok=True)
    with zipfile.ZipFile(a.upstream_zip) as z:
        names = z.namelist()

        def member(suffix):
            m = [n for n in names if n.endswith(suffix) and "/system-volume/" not in n]
            if len(m) != 1:
                die(f"{suffix}: {len(m)} matches in {a.upstream_zip}")
            return m[0]
        with z.open(member("Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS/air-runtime/libLLVM.dylib")) as s, \
                open(os.path.join(air, "libLLVM.dylib"), "wb") as d:
            shutil.copyfileobj(s, d)
        with z.open(member("Library/GPUBundles/nvmtl-allow.txt")) as s, \
                open(os.path.join(lib, "GPUBundles", "nvmtl-allow.txt"), "wb") as d:
            shutil.copyfileobj(s, d)
    if sha256(os.path.join(air, "libLLVM.dylib")) != pins["LIBLLVM_SHA256"]:
        die("libLLVM.dylib sha256 differs from LIBLLVM_SHA256")
    lic = os.path.join(out, "LICENSES")
    shutil.copytree(os.path.join(a.wujie, "LICENSES"), lic)
    shutil.copy2(os.path.join(HERE, "claw-wujie-gfx.sh"), out)
    shutil.copy2(os.path.join(HERE, "safari-wk.sh"), out)     # Safari graphics (Claw Update's switch, off by default)
    for t in ("clawpad", "clawbright", "clawpower", "ClawTrial.efi", "clawvt"):
        tool = os.path.join(a.extra_kexts, t) if a.extra_kexts else ""
        if tool and os.path.isfile(tool):
            shutil.copy2(tool, out)
    vts = os.path.join(a.extra_kexts, "vt-streams") if a.extra_kexts else ""
    if vts and os.path.isdir(vts):          # unprotected test streams for clawvt (graphics report)
        shutil.copytree(vts, os.path.join(out, "vt-streams"))
    if a.inventory:
        with open(a.inventory, encoding="utf-8-sig") as f:
            ov = display_override(json.load(f), out)
        print("display override:", ov or "no panel EDID in the inventory")
    fpd = os.path.join(a.extra_kexts, "fingerprint") if a.extra_kexts else ""
    if fpd and os.path.isdir(fpd):      # Claw Update's "Fingerprint (test)" switch; nothing of it is on until that switch
        shutil.copytree(fpd, os.path.join(out, "fingerprint"))
    for app in ("ClawKeyboard.app", "ClawUpdate.app"):
        kb = os.path.join(a.extra_kexts, app) if a.extra_kexts else ""
        if kb and os.path.isdir(kb):
            shutil.copytree(kb, os.path.join(out, app))
    with open(os.path.join(out, "SOURCES.txt"), "w", newline="\n") as f:
        f.write(f"IntelXeFB/NMXAccel/NMXAGDC: {'H3C MegaBook ' + pins['H3C_COMMIT'] if a.fb == 'h3c' else 'Wujie 14 ' + pins['WUJIE_COMMIT'] + ' (BL3 backlight build)'}\n"
                f"GPUBundles (NVMTLDriverLib.bundle, nvmtl/): H3C MegaBook {pins['H3C_COMMIT']}\n"
                f"air-runtime/libLLVM.dylib (LLVM 21.1.8), nvmtl-allow.txt: {pins['UPSTREAM_ZIP_URL']}\n"
                "Graphics components: PolyForm Noncommercial 1.0.0 (Copyright (c) 2026 NullMoth Systems, "
                "https://nullmothsystems.com), see LICENSES/. Noncommercial use only.\n")
        for dp, _, fs in os.walk(lib):
            for fn in sorted(fs):
                p = os.path.join(dp, fn)
                rel = os.path.relpath(p, out).replace(os.sep, "/")      # macOS paths, also when built on Windows
                if "/MacOS/" in "/" + rel or rel.endswith(".dylib"):
                    f.write(f"{sha256(p)}  {rel}\n")
    print("gfx payload:", out)


ALC_COMMENT = ("AppleALC 1.9.9 (acidanthera + Lunar Lake 0xA828 HDA controller and the HDA D3hot wake before "
               "AppleHDAController starts, yuanshuai2017)")


def add_alc(cfg, kexts, extra, notes):
    """AppleALC built from source in CI (wujie-lnl/UPSTREAM APPLEALC_*): the Wujie build's Lunar Lake controller patch
    plus H3C's wake of the HDA PCI function from D3hot before AppleHDAController starts; replaces the Wujie binary."""
    src = os.path.join(extra, "AppleALC.kext") if extra else ""
    if not src or not os.path.isdir(src):
        return
    ent = [e for e in cfg["Kernel"]["Add"] if e["BundlePath"] == "AppleALC.kext"]
    if not ent:
        return
    shutil.rmtree(os.path.join(kexts, "AppleALC.kext"), ignore_errors=True)
    shutil.copytree(src, os.path.join(kexts, "AppleALC.kext"))
    for e in ent:
        e["Comment"] = ALC_COMMENT
    notes.append("audio: AppleALC.kext from source (Lunar Lake controller, HDA D3hot wake)")


def add_smcbattery(cfg, kexts, extra, notes):
    """SMCBatteryManager built from source in CI (wujie-lnl/UPSTREAM VIRTUALSMC_*, wujie-lnl/smcbattery-claw.patch):
    keeps the Claw's full charge above its design capacity as reported (upstream swaps them) and makes up no cycle
    count; replaces the Wujie binary of the same version (1.3.9). VirtualSMC.kext itself stays the Wujie's."""
    src = os.path.join(extra, "SMCBatteryManager.kext") if extra else ""
    if not src or not os.path.isdir(src):
        return
    ent = [e for e in cfg["Kernel"]["Add"] if e["BundlePath"] == "SMCBatteryManager.kext"]
    if not ent:
        return
    shutil.rmtree(os.path.join(kexts, "SMCBatteryManager.kext"), ignore_errors=True)
    shutil.copytree(src, os.path.join(kexts, "SMCBatteryManager.kext"))
    for e in ent:
        e["Comment"] = "SMCBatteryManager 1.3.9 ([claw] the battery's real design and full charge, no made-up cycle count)"
    notes.append("battery: SMCBatteryManager.kext from source (real design and full charge, no made-up cycle count)")


def add_cardreader(cfg, kexts, extra, notes):
    """RealtekCardReader.kext (0xFireWolf, BSD-3, beta) for the Claw's microSD reader (Realtek RTS525A, 10ec:525a);
    added switched off: Claw Update's "microSD reader (test)" switch, or kext.RealtekCardReader.kext in ClawModes.txt."""
    src = os.path.join(extra, "RealtekCardReader.kext") if extra else ""
    if not src or not os.path.isdir(src):
        return
    shutil.rmtree(os.path.join(kexts, "RealtekCardReader.kext"), ignore_errors=True)
    shutil.copytree(src, os.path.join(kexts, "RealtekCardReader.kext"))
    add = cfg["Kernel"]["Add"]
    if any(e["BundlePath"] == "RealtekCardReader.kext" for e in add):
        notes.append("microSD: RealtekCardReader.kext refreshed")
        return
    # right after ClawUSBMap, so a fresh drive and an updated one list it at the same place
    i = next((n + 1 for n, e in enumerate(add) if e["BundlePath"] == "ClawUSBMap.kext"), len(add))
    add.insert(i, {"Arch": "x86_64", "BundlePath": "RealtekCardReader.kext", "Enabled": False,
                "ExecutablePath": "Contents/MacOS/RealtekCardReader", "MaxKernel": "", "MinKernel": "",
                "PlistPath": "Contents/Info.plist",
                "Comment": "[claw] microSD reader (RTS525A), beta driver; off unless Claw Update's switch turns it on"})
    notes.append("microSD: RealtekCardReader.kext added, switched off")


def add_usbmap(cfg, kexts, notes):
    """ClawUSBMap.kext: every port of the USB 2/3 controller (8086:a87d) through USBToolBox; added switched off."""
    src = os.path.join(HERE, "kexts", "ClawUSBMap.kext")
    shutil.rmtree(os.path.join(kexts, "ClawUSBMap.kext"), ignore_errors=True)
    shutil.copytree(src, os.path.join(kexts, "ClawUSBMap.kext"))
    add = cfg["Kernel"]["Add"]
    old = next((e for e in add if e["BundlePath"] == "ClawUSBMap.kext"), None)
    if old:
        return
    i = next((n for n, e in enumerate(add) if e["BundlePath"] == "USBToolBox.kext"), None)
    if i is None:
        notes.append("USB map: no USBToolBox.kext in the EFI; ClawUSBMap not added")
        return
    add.insert(i + 1, {"Arch": "x86_64", "BundlePath": "ClawUSBMap.kext", "Enabled": False, "ExecutablePath": "",
                       "MaxKernel": "", "MinKernel": "", "PlistPath": "Contents/Info.plist",
                       "Comment": "[claw] all ports of the USB 2/3 controller 00:14.0 (built-in controller on HS02); "
                                  "off unless ClawMacSetup's USB map box is ticked"})
    notes.append("USB map: ClawUSBMap.kext added, switched off")


PTS_FIND = b"_PTS\x01"          # Method (_PTS, 1, NotSerialized) name + flags
PTS_REPL = b"ZPTS\x01"


def add_ptswak(cfg, acpi_dir, notes, warns, dsdt=None):
    """SSDT-PTSWAK + "_PTS to ZPTS": clears the XHCI's PME enable before S5 so the Claw powers off after Shut down."""
    if dsdt is not None:
        if dsdt.count(PTS_FIND) != 1 or b"XHCI" not in dsdt or b"ZPTS" in dsdt:
            warns.append("shutdown fix not added: the Claw's DSDT has no single _PTS method or no XHCI device")
            return
    shutil.copy2(os.path.join(HERE, "acpi", "SSDT-PTSWAK.aml"), acpi_dir)
    add = cfg["ACPI"]["Add"]
    if not any(e.get("Path") == "SSDT-PTSWAK.aml" for e in add):
        add.append({"Comment": "[claw] power off after Shut down: clear the XHCI PME enable before S5 (macOS only)",
                    "Enabled": True, "Path": "SSDT-PTSWAK.aml"})
    pat = cfg["ACPI"]["Patch"]
    if not any(p.get("Find") == PTS_FIND for p in pat):
        pat.append({"Base": "", "BaseSkip": 0, "Comment": "[claw] _PTS to ZPTS (for SSDT-PTSWAK)", "Count": 1,
                    "Enabled": True, "Find": PTS_FIND, "Limit": 0, "Mask": b"", "OemTableId": bytes(8),
                    "Replace": PTS_REPL, "ReplaceMask": b"", "Skip": 0, "TableLength": 0,
                    "TableSignature": b"DSDT"})
    notes.append("ACPI: shutdown fix (SSDT-PTSWAK, _PTS to ZPTS)")


GPRW_FIND = b"GPRW\x02"         # Method (GPRW, 2, NotSerialized) name + flags
GPRW_REPL = b"XPRW\x02"


def add_gprw(cfg, acpi_dir, notes, dsdt=None):
    """SSDT-GPRW + "GPRW to XPRW": no S5/sleep wake through GPE 0x6D/0x0D in macOS (Shut down left the Claw on)."""
    if dsdt is not None and (dsdt.count(GPRW_FIND) != 1 or b"XPRW" in dsdt):
        notes.append("ACPI: no single GPRW method in this DSDT, SSDT-GPRW not added")
        return
    shutil.copy2(os.path.join(HERE, "acpi", "SSDT-GPRW.aml"), acpi_dir)
    add = cfg["ACPI"]["Add"]
    if not any(e.get("Path") == "SSDT-GPRW.aml" for e in add):
        add.append({"Comment": "[claw] power off after Shut down: no wake through GPE 0x6D/0x0D (macOS only)",
                    "Enabled": True, "Path": "SSDT-GPRW.aml"})
    pat = cfg["ACPI"]["Patch"]
    if not any(p.get("Find") == GPRW_FIND for p in pat):
        pat.append({"Base": "", "BaseSkip": 0, "Comment": "[claw] GPRW to XPRW (for SSDT-GPRW)", "Count": 1,
                    "Enabled": True, "Find": GPRW_FIND, "Limit": 0, "Mask": b"", "OemTableId": bytes(8),
                    "Replace": GPRW_REPL, "ReplaceMask": b"", "Skip": 0, "TableLength": 0,
                    "TableSignature": b"DSDT"})
    notes.append("ACPI: shutdown fix 2 (SSDT-GPRW, GPRW to XPRW)")


def add_clawbt(cfg, acpi_dir, notes, dsdt=None):
    """SSDT-CLAWBT: \\_SB.CLBT.BRST, Bluetooth's hard reset for clawpower when its firmware download hangs (the board's
    own BTRK/GBTR under the CNMT lock, as CNVW's WRST._RST uses them). The table checks for the methods itself."""
    if dsdt is not None and not all(n in dsdt for n in (b"BTRK", b"GBTR", b"CNMT")):
        notes.append("ACPI: this DSDT doesn't use BTRK, GBTR and CNMT, SSDT-CLAWBT not added")
        return
    shutil.copy2(os.path.join(HERE, "acpi", "SSDT-CLAWBT.aml"), acpi_dir)
    add = cfg["ACPI"]["Add"]
    if not any(e.get("Path") == "SSDT-CLAWBT.aml" for e in add):
        add.append({"Comment": "[claw] Bluetooth hard reset for a hung firmware download (macOS only, on request)",
                    "Enabled": True, "Path": "SSDT-CLAWBT.aml"})
    notes.append("ACPI: Bluetooth hard reset (SSDT-CLAWBT)")


def mark_tethering(kexts, notes):
    """HoRNDIS (Android USB tethering) without OSBundleRequired may not load in the installer/recovery."""
    hp = os.path.join(kexts, "HoRNDIS.kext", "Contents", "Info.plist")
    if os.path.isfile(hp):
        h = load_plist(hp)
        if h.get("OSBundleRequired") != "Network-Root":
            h["OSBundleRequired"] = "Network-Root"
            save_plist(h, hp)
            notes.append("kexts: HoRNDIS marked OSBundleRequired=Network-Root so Android USB tethering also loads in the installer")


def add_ibt(kexts, extra, bt_ids, notes, warns):
    """IntelBluetoothFirmware: the CI's copy (tools/patch-ibt-blazari.py: firmware set ibt-0190-0291 for the Claw's
    BlazarI, 8087:0037) in place of the Wujie's when the extra kexts have it; then the USB IDs it must match."""
    dst = os.path.join(kexts, "IntelBluetoothFirmware.kext")
    src = os.path.join(extra, "IntelBluetoothFirmware.kext") if extra else ""
    if src and os.path.isdir(src) and os.path.isdir(dst):
        shutil.rmtree(dst)
        shutil.copytree(src, dst)
        notes.append("Bluetooth: IntelBluetoothFirmware with the BlazarI firmware (ibt-0190-0291) for the Claw's BE201")
    ibt = os.path.join(dst, "Contents", "Info.plist")
    if not (os.path.exists(ibt) and bt_ids):
        return
    ip = load_plist(ibt)
    pers = ip["IOKitPersonalities"]
    known = {v.get("idProduct") for v in pers.values()}
    tmpl = pers.get("IntelBluetoothFirmware_0036") or next(iter(pers.values()))
    added = []
    for pid in bt_ids:
        if int(pid, 16) not in known:
            d = dict(tmpl)
            d["idProduct"] = int(pid, 16)
            pers[f"IntelBluetoothFirmware_{pid}"] = d
            added.append(pid)
    if added:
        save_plist(ip, ibt)
        notes.append("Bluetooth: IntelBluetoothFirmware matches 8087:" + ", 8087:".join(added))
    else:
        notes.append("Bluetooth: 8087:" + ", 8087:".join(bt_ids) + " already matched by IntelBluetoothFirmware")


def add_wifi(cfg, kexts, extra, notes, warns):
    """Eric-AirportItlwm from this repository's CI: the 26.4+ build and the 26.0-26.3 build, each bounded by kernel."""
    cfg["Kernel"]["Add"] = [e for e in cfg["Kernel"]["Add"] if e["BundlePath"] != "AirportItlwm-26.0.kext"]
    shutil.rmtree(os.path.join(kexts, "AirportItlwm-26.0.kext"), ignore_errors=True)
    if any(e["BundlePath"] == "AirportItlwm.kext" for e in cfg["Kernel"]["Add"]):   # update of a made drive
        shutil.rmtree(os.path.join(kexts, "AirportItlwm.kext"), ignore_errors=True)
        for e in cfg["Kernel"]["Add"]:
            if e["BundlePath"] == "AirportItlwm.kext":
                e["BundlePath"] = "AirportItlwm-Tahoe-BE200.kext"
    wifi = os.path.join(extra, "AirportItlwm.kext") if extra else ""
    if wifi and os.path.isdir(wifi):
        old = "AirportItlwm-Tahoe-BE200.kext"
        shutil.rmtree(os.path.join(kexts, old), ignore_errors=True)
        shutil.copytree(wifi, os.path.join(kexts, "AirportItlwm.kext"))
        for e in cfg["Kernel"]["Add"]:
            if e["BundlePath"] == old:
                e.update({"BundlePath": "AirportItlwm.kext", "Enabled": True, "MinKernel": "25.4.0",
                          "MaxKernel": "25.99.99", "ExecutablePath": "Contents/MacOS/AirportItlwm",
                          "Comment": "[claw] Eric-AirportItlwm (BE201 / Killer BE1750 on 8086:a840, bz-b0-fm "
                                     "firmware), Tahoe 26.4+ build from this repository's CI"})
        notes.append("Wi-Fi: Eric-AirportItlwm with BE201 support replaces the Wujie build (" + eric_version(wifi) + ")")
        early = os.path.join(extra, "AirportItlwm-26.0.kext")     # Apple's Wi-Fi layout before 26.4 (installer images)
        if os.path.isdir(early):
            shutil.copytree(early, os.path.join(kexts, "AirportItlwm-26.0.kext"))
            i = next(n for n, e in enumerate(cfg["Kernel"]["Add"]) if e["BundlePath"] == "AirportItlwm.kext")
            cfg["Kernel"]["Add"].insert(i + 1, dict(cfg["Kernel"]["Add"][i], BundlePath="AirportItlwm-26.0.kext",
                MinKernel="25.0.0", MaxKernel="25.3.99",
                Comment="[claw] Eric-AirportItlwm, the same commit built for macOS 26.0-26.3 (-DITL_TAHOE_25D2140)"))
            notes.append("Wi-Fi: also the 26.0-26.3 build, for an installer or macOS older than 26.4")
    else:
        warns.append("Wi-Fi: no AirportItlwm.kext with BE201 support given (--extra-kexts); Wi-Fi stays off")


# Accel test (claw-wujie-gfx.sh ladder) settings: a drive left in a test ("ladder=running:N") gets its plain accel line
# back on any Apply/mode from Windows, so the next build's Claw Setup offers the test again.
LADDER_TOKENS = {"nmxgamma=0", "-intelxefb_noscale", "-intelxefb_norates", "nmxflip=0", "nmxasync=0", "-intelxefb_nohwcursor",
                 "-intelxefb_novrr", "-intelxefb_nopsr", "intelxefb_hidpi=1", "-nvaccelverbose"}


LADDER_GEN = "2"   # claw-wujie-gfx.sh LADDER_GEN: a "failed" from other graphics fixes is cleared, so the test is offered again


def end_ladder(oc, notes):
    mp = os.path.join(oc, "ClawModes.txt")
    if not os.path.isfile(mp):
        return
    lines = open(mp, newline="").read().replace("\r", "").split("\n")
    state = [ln[7:] for ln in lines if ln.startswith("ladder=")]
    gen = [ln[10:] for ln in lines if ln.startswith("laddergen=")]
    if state and state[-1] == "failed" and (gen[-1:] or [""])[0] != LADDER_GEN:
        out = [ln for ln in lines if not ln.startswith(("ladder=", "laddergen="))]
        while out and out[-1] == "":
            out.pop()
        with open(mp, "w", newline="\n") as f:
            f.write("\n".join(out) + "\n")
        notes.append("Accel test result 'failed' from an earlier build cleared: Claw Setup offers the test again")
        return
    if not state or not state[-1].startswith("running"):
        return
    base = [ln[10:] for ln in lines if ln.startswith("accelbase=")] or [ln[6:] for ln in lines if ln.startswith("accel=")]
    words = [w for w in base[-1].split() if w not in LADDER_TOKENS and not w.startswith("clawladder=")]
    out = [ln for ln in lines if not ln.startswith(("accel=", "accelbase=", "ladder=", "laddergen="))]
    while out and out[-1] == "":
        out.pop()
    out.append("accel=" + " ".join(words))
    with open(mp, "w", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    notes.append("Accel test left running (" + state[-1] + "): ended, accel line restored")


def update_drive(a):
    """A made drive: newest Wi-Fi builds from CI and tethering in the installer; keeps SMBIOS, mode and boot-args."""
    oc = os.path.abspath(a.oc)
    cp = os.path.join(oc, "config.plist")
    cfg = load_plist(cp)
    notes, warns = [], []
    kexts = os.path.join(oc, "Kexts")
    if not os.path.isdir(os.path.join(a.extra_kexts, "AirportItlwm.kext")):
        die("no AirportItlwm.kext in " + a.extra_kexts)
    add_wifi(cfg, kexts, a.extra_kexts, notes, warns)
    pad = os.path.join(a.extra_kexts, "ClawPad.kext")
    if os.path.isdir(pad) and any(e["BundlePath"] == "ClawPad.kext" for e in cfg["Kernel"]["Add"]):
        shutil.rmtree(os.path.join(kexts, "ClawPad.kext"), ignore_errors=True)
        shutil.copytree(pad, os.path.join(kexts, "ClawPad.kext"))
        notes.append("controller: ClawPad.kext refreshed")
    add_ibt(kexts, a.extra_kexts, ["0037"], notes, warns)   # the Claw 8 AI+'s Bluetooth (BlazarI) firmware and USB ID
    mark_tethering(kexts, notes)
    add_usbmap(cfg, kexts, notes)
    add_cardreader(cfg, kexts, a.extra_kexts, notes)
    add_alc(cfg, kexts, a.extra_kexts, notes)
    add_smcbattery(cfg, kexts, a.extra_kexts, notes)
    fp = os.path.join(a.extra_kexts, "fingerprint", "NativeTouchID.kext")   # only where the switch already put it on
    if os.path.isdir(fp) and any(e["BundlePath"] == "NativeTouchID.kext" for e in cfg["Kernel"]["Add"]):
        shutil.rmtree(os.path.join(kexts, "NativeTouchID.kext"), ignore_errors=True)
        shutil.copytree(fp, os.path.join(kexts, "NativeTouchID.kext"))
        notes.append("fingerprint (test): NativeTouchID.kext refreshed")
    # the shutdown fixes need the Claw's own DSDT methods: checked against its dump when Windows passes one
    dsdt = open(a.dsdt, "rb").read() if getattr(a, "dsdt", None) and os.path.isfile(a.dsdt) else None
    skipped = []
    add_ptswak(cfg, os.path.join(oc, "ACPI"), notes, skipped, dsdt)
    notes.extend(skipped)
    add_gprw(cfg, os.path.join(oc, "ACPI"), notes, dsdt)
    add_clawbt(cfg, os.path.join(oc, "ACPI"), notes, dsdt)
    mp = os.path.join(oc, "ClawModes.txt")          # a drive from before the USB map: its line, off
    if os.path.isfile(mp):
        text = open(mp, newline="").read()
        if "kext.ClawUSBMap.kext=" not in text:
            text += ("" if text.endswith("\n") else "\n") + "kext.ClawUSBMap.kext=\n"
        if "kext.RealtekCardReader.kext=" not in text and any(e["BundlePath"] == "RealtekCardReader.kext" for e in cfg["Kernel"]["Add"]):
            text += ("" if text.endswith("\n") else "\n") + "kext.RealtekCardReader.kext=\n"
        lines = text.split("\n")                    # accel without the second framebuffer (see GFX_COMMON)
        for i, ln in enumerate(lines):
            # S0ixStandby's -s0ixd3 out of a made drive's base line (see DROPPED_ARGS); the rest of the line as it was
            if ln.startswith("base=") and "-s0ixd3" in ln[5:].split():
                cr = "\r" if ln.endswith("\r") else ""
                lines[i] = "base=" + " ".join(x for x in ln[5:].rstrip("\r").split() if x != "-s0ixd3") + cr
                notes.append("boot-args: -s0ixd3 taken out (it could put the sound controller to sleep before its driver started)")
            if ln.startswith("accel=") and "-intelxefb_pipeb" in ln.split():
                lines[i] = "accel=" + " ".join(x for x in ln[6:].split() if x != "-intelxefb_pipeb")
                notes.append("accel mode: without the second framebuffer (-intelxefb_pipeb)")
        if "\n".join(lines) != open(mp, newline="").read():
            with open(mp, "w", newline="\n") as f:
                f.write("\n".join(lines))
    end_ladder(oc, notes)
    shutil.copy2(cp, cp + ".bak-update")
    save_plist(cfg, cp)
    for n in notes:
        print("  [OK]", n)
    for w in warns:
        print("  [!!]", w)
    if warns:
        sys.exit(1)


def set_mode(a):
    oc = os.path.dirname(os.path.abspath(a.config))
    n = []
    end_ladder(oc, n)
    for x in n:
        print("  [OK]", x)
    with open(os.path.join(oc, "ClawModes.txt")) as f:
        modes = parse_modes(f.read())
    cfg = load_plist(a.config)
    apply_mode(cfg, modes, a.mode)
    save_plist(cfg, a.config)
    print(f"mode {a.mode}: {cfg['NVRAM']['Add'][APPLE]['boot-args']}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    e = sub.add_parser("efi")
    e.add_argument("--wujie", required=True)
    e.add_argument("--acpi", required=True)
    e.add_argument("--inventory")
    e.add_argument("--extra-kexts", help="folder with AirportItlwm.kext (BE201) and ClawPad.kext from CI")
    e.add_argument("--mode", choices=MODES, default="safe")
    e.add_argument("--out", required=True)
    g = sub.add_parser("gfx")
    g.add_argument("--h3c", required=True)
    g.add_argument("--wujie", required=True)
    g.add_argument("--upstream-zip", required=True)
    g.add_argument("--fb", choices=("h3c", "wujie"), default="h3c")
    g.add_argument("--extra-kexts", help="folder with the clawpad tool and ClawKeyboard.app from CI")
    g.add_argument("--inventory", help="inventory.json (panel EDID -> HiDPI display override)")
    g.add_argument("--out", required=True)
    m = sub.add_parser("mode")
    m.add_argument("--config", required=True)
    m.add_argument("mode", choices=MODES)
    u = sub.add_parser("update")
    u.add_argument("--oc", required=True, help="EFI\\OC folder of a made drive")
    u.add_argument("--extra-kexts", required=True)
    u.add_argument("--dsdt", help="the Claw's DSDT.aml (ACPI dump): the shutdown fixes only where its methods are there")
    a = ap.parse_args()
    {"efi": build_efi, "gfx": build_gfx, "mode": set_mode, "update": update_drive}[a.cmd](a)


if __name__ == "__main__":
    main()
