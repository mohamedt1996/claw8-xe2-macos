#!/usr/bin/env python3
"""Adapt the Mechrevo Wujie 14 (Lunar Lake) OpenCore EFI to the MSI Claw 8 AI+.

The Wujie 14 (EndStarry/Mechrevo-Wujie14-LunarLake-Hackintosh) has the Claw's SoC family and the same Arc 140V
(8086:64a0). Its EFI is used as is where the hardware is the SoC's, and changed where it is the laptop's:

  ACPI   APIC-Type0.aml and the hidden-processor renames are rebuilt from the Claw's own MADT/DSDT (the Wujie ones are
         keyed to its AMI tables). The Wujie EC/lid/battery SSDTs and renames are dropped. SSDT-EC-USBX becomes USBX
         only when the Claw already has an EC device named EC. AWAC, SBUS/MCHC and GPI0 are only loaded when the
         DSDT has what they patch.
  kexts  WujieBacklight, UTBMap (the Wujie USB map) and BrightnessKeys removed; AirportItlwm off (its build carries
         the AX211-on-Lunar-Lake and BE200 firmware, not bz-b0-fm for the Claw's BE201); VoodooI2C matches every
         Lunar Lake I2C controller (Wujie: I2C1 only); VoodooPS2 kept (the Claw's volume buttons are an i8042 keyboard).
  audio  layout-id 33 is wired for the Wujie's ALC235; it is kept only if the Claw reports that codec.
  boot   three modes in EFI/OC/ClawModes.txt: safe (GOP display, IntelXe off), display (IntelXe + IntelXeFB, no
         Metal), accel (the Wujie graphics boot-args). The Wujie's HiDPI, PSR, China Wi-Fi region and EC-wake args are
         dropped; -v is on for bring-up.

usage:
  adapt_wujie_efi.py efi  --wujie <checkout> --acpi <Claw ACPI dump dir> [--inventory inventory.json]
                          [--mode safe|display|accel] --out <dir>        -> <dir>/EFI, <dir>/CLAW-REPORT.txt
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
             "-btlfxallowanyaddr -s0ixd3")                    # BlueToolFixup; S0ixStandby D3hot -> D0 rescue
GFX_COMMON = "-intelxe_allow_lnl amfi_get_out_of_my_way=0x1 -intelxefb_pipeb nmxheads=1 -intelxe_nodispboost"
MODE_ARGS = {
    "safe": "-intelxefb_off",
    "display": GFX_COMMON + " -intelxe_noaccel -intelxe_nometal",
    "accel": GFX_COMMON + " -nmxkeepmetal nmxgamma=1 intelxe_surfvram=2 intelxe_sys_flat_ccs=2",
}
MODE_KEXTS = {"IntelXe.kext": ("display", "accel")}     # Kernel > Add entries that follow the mode
DROPPED_ARGS = {"intelxefb_hidpi=1": "HiDPI for the Wujie's 2880x1800 panel; 1920x1200 would become 960x600",
                "intelxefb_psr=2": "panel self refresh tuned for the TL140ADXP26",
                "itlwm_cc=CN": "China Wi-Fi region",
                "-s0ixecwake": "the Wujie EC GPE 6E wake SSDT",
                "-s0ixpcidump": "debug dump"}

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
def modes_text():
    lines = ["# EFI modes for the Claw (wujie-lnl). boot-args = base + the mode's line; kext.X lists the modes that",
             "# enable Kernel > Add entry X. Edited by claw-wujie-gfx.sh mode / Make-ClawMacUSB.ps1 -SetMode.",
             f"base={BASE_ARGS}"]
    lines += [f"{m}={MODE_ARGS[m]}" for m in MODES]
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
    cfg["NVRAM"]["Add"][APPLE]["boot-args"] = (modes["base"] + " " + modes.get(mode, "")).strip()
    for e in cfg["Kernel"]["Add"]:
        if e["BundlePath"] in modes["kext"]:
            e["Enabled"] = mode in modes["kext"][e["BundlePath"]]


# ---------------------------------------------------------------- efi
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
    notes.append("kexts: removed " + ", ".join(REMOVED_KEXTS) + "; AirportItlwm off (BE201 firmware missing)")

    vi = os.path.join(kexts, "VoodooI2C.kext", "Contents", "Info.plist")
    vp = load_plist(vi)
    pers = vp["IOKitPersonalities"].get("VoodooI2CPCILunarLakeController")
    if not pers:
        die("VoodooI2C.kext has no VoodooI2CPCILunarLakeController personality")
    pers["IOPCIMatch"] = LNL_I2C
    save_plist(vp, vi)
    notes.append("kexts: VoodooI2C Lunar Lake personality now matches " + LNL_I2C)

    # ---- audio
    hda = cfg["DeviceProperties"]["Add"].get("PciRoot(0x0)/Pci(0x1F,0x3)", {})
    codecs = inv.get("hda_codecs") or []
    codecs = [c.upper() for c in ([codecs] if isinstance(codecs, str) else codecs)]
    if inv.get("soundwire") and not codecs:
        warns.append("audio: the Claw reports SoundWire audio and no HDA codec; macOS has no SoundWire driver")
    if any(c.startswith("10EC0235") for c in codecs):
        warns.append("audio: the Claw reports ALC235 too; layout 33 kept, but its pins are the Wujie's (0x1b speaker)")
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
    apply_mode(cfg, parse_modes(modes_text()), a.mode)
    save_plist(cfg, os.path.join(oc, "config.plist"))

    # ---- report
    rep = ["ClawMac EFI from the Wujie 14 Lunar Lake EFI (wujie-lnl/adapt_wujie_efi.py). Untested on a Claw.",
           f"mode: {a.mode}   boot-args: {cfg['NVRAM']['Add'][APPLE]['boot-args']}", "", "Changes:"]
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
    with open(os.path.join(out, "SOURCES.txt"), "w", newline="\n") as f:
        f.write(f"IntelXeFB/NMXAccel/NMXAGDC: {'H3C MegaBook ' + pins['H3C_COMMIT'] if a.fb == 'h3c' else 'Wujie 14 ' + pins['WUJIE_COMMIT'] + ' (BL3 backlight build)'}\n"
                f"GPUBundles (NVMTLDriverLib.bundle, nvmtl/): H3C MegaBook {pins['H3C_COMMIT']}\n"
                f"air-runtime/libLLVM.dylib (LLVM 21.1.8), nvmtl-allow.txt: {pins['UPSTREAM_ZIP_URL']}\n"
                "Graphics components: PolyForm Noncommercial 1.0.0 (Copyright (c) 2026 NullMoth Systems, "
                "https://nullmothsystems.com), see LICENSES/. Noncommercial use only.\n")
        for dp, _, fs in os.walk(lib):
            for fn in sorted(fs):
                p = os.path.join(dp, fn)
                if "/MacOS/" in p or p.endswith(".dylib"):
                    f.write(f"{sha256(p)}  {os.path.relpath(p, out)}\n")
    print("gfx payload:", out)


def set_mode(a):
    oc = os.path.dirname(os.path.abspath(a.config))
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
    e.add_argument("--mode", choices=MODES, default="safe")
    e.add_argument("--out", required=True)
    g = sub.add_parser("gfx")
    g.add_argument("--h3c", required=True)
    g.add_argument("--wujie", required=True)
    g.add_argument("--upstream-zip", required=True)
    g.add_argument("--fb", choices=("h3c", "wujie"), default="h3c")
    g.add_argument("--out", required=True)
    m = sub.add_parser("mode")
    m.add_argument("--config", required=True)
    m.add_argument("mode", choices=MODES)
    a = ap.parse_args()
    {"efi": build_efi, "gfx": build_gfx, "mode": set_mode}[a.cmd](a)


if __name__ == "__main__":
    main()
