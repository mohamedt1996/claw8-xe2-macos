#!/bin/bash
# test/run.sh <Wujie checkout> <ocvalidate binary>: CI check for wujie-lnl (no Claw needed).
#  1. MADT x2APIC <-> Local APIC round trip on the Wujie's own converted table
#  2. a synthetic Claw ACPI dump (x2APIC MADT + test/SyntheticClaw-DSDT.dsl) through `adapt_wujie_efi.py efi`
#  3. ocvalidate on the result in all three modes, and the mode switch itself
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); W=${1:?wujie checkout}; OCV=${2:?ocvalidate}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
python3 -I - "$HERE/.." "$W/EFI/OC/ACPI/APIC-Type0.aml" "$T/dump/APIC.aml" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1]); import claw_acpi as c
d = open(sys.argv[2], "rb").read()
x = bytearray(c.make_x2apic_madt(d)); x[16:24] = b"MSI_NB  "; c.checksum_fix(x)
assert c.needs_lapic(bytes(x)) and len(x) == 216, len(x)
back = c.make_lapic_madt(bytes(x))
assert back[24:] == d[24:] and len(back) == len(d), "round trip"
assert sorted(c.enabled_uids(bytes(x))) == list(range(8))
os.makedirs(os.path.dirname(sys.argv[3]), exist_ok=True); open(sys.argv[3], "wb").write(x)
print("ok    MADT round trip (216-byte x2APIC table <-> 146-byte Local APIC table)")
PY
cp "$HERE/SyntheticClaw-DSDT.dsl" "$T/" && (cd "$T" && iasl -ve SyntheticClaw-DSDT.dsl >/dev/null) && mv "$T/SyntheticClaw-DSDT.aml" "$T/dump/DSDT.aml"
printf '{"hda_codecs":["10EC0256"],"usb":["8087:0037  Intel(R) Wireless Bluetooth(R)","0db0:1901  MSI Claw"],"touch":[{"name":"HID-compliant touch screen","bus":"i2c","device":"ACPI\\\\GXTP7386\\\\1","acpi_path":"ACPI(_SB_)#ACPI(PC00)#ACPI(I2C1)#ACPI(TPL1)","controller":"PCI\\\\VEN_8086&DEV_A851&SUBSYS_00000000&REV_10\\\\3&11583659&0&A9"}]}' > "$T/inv.json"
# stand-ins for the CI-built kexts (release wujie-lnl-latest): only their bundles matter here
mkdir -p "$T/extra/AirportItlwm.kext/Contents/MacOS" "$T/extra/ClawPad.kext/Contents/MacOS"
python3 -I -c "import plistlib,sys; plistlib.dump({'CFBundleIdentifier':'com.zxystd.AirportItlwm','CFBundleShortVersionString':'2.4.0','AirportItlwmBuild':'_test'}, open(sys.argv[1],'wb'))" "$T/extra/AirportItlwm.kext/Contents/Info.plist"
cp "$HERE/../../clawpad/kext/Info.plist" "$T/extra/ClawPad.kext/Contents/"
: > "$T/extra/AirportItlwm.kext/Contents/MacOS/AirportItlwm"; : > "$T/extra/ClawPad.kext/Contents/MacOS/ClawPad"
python3 -I "$HERE/../adapt_wujie_efi.py" efi --wujie "$W" --acpi "$T/dump" --inventory "$T/inv.json" --extra-kexts "$T/extra" --out "$T/out" >"$T/log"
CFG=$T/out/EFI/OC/config.plist
python3 -I - "$CFG" "$T/out/EFI/OC" <<'PY'
import os, plistlib, sys
c = plistlib.load(open(sys.argv[1], "rb")); oc = sys.argv[2]
add = {e["Path"]: e["Enabled"] for e in c["ACPI"]["Add"]}
assert add.get("SSDT-PTSWAK.aml") and [p for p in c["ACPI"]["Patch"] if p["Find"] == b"_PTS\x01" and p["Replace"] == b"ZPTS\x01"]
assert add.get("SSDT-GPRW.aml") and [p for p in c["ACPI"]["Patch"] if p["Find"] == b"GPRW\x02" and p["Replace"] == b"XPRW\x02"]
assert os.path.isfile(os.path.join(oc, "ACPI/SSDT-GPRW.aml"))
assert add.get("SSDT-CLAWBT.aml") and os.path.isfile(os.path.join(oc, "ACPI/SSDT-CLAWBT.aml")), "Bluetooth hard reset table"
assert add.get("APIC-Type0.aml") and "SSDT-USBX.aml" in add and "SSDT-EC-USBX.aml" not in add, add
assert not any(p in add for p in ("SSDT-HECR2.aml", "SSDT-LIDW6.aml", "SSDT-ECW4.aml")), add
hid = [p for p in c["ACPI"]["Patch"] if "Hide processor" in p["Comment"]]
assert len(hid) == 40 and hid[0]["OemTableId"] == b"MEGABOOK", len(hid)
assert [d for d in c["ACPI"]["Delete"] if d["TableSignature"] == b"APIC" and d["TableLength"] == 216]
k = {e["BundlePath"]: e["Enabled"] for e in c["Kernel"]["Add"]}
assert k["IntelXe.kext"] is False and k["ClawPad.kext"] is True and k["AirportItlwm.kext"] and k["AppleALC.kext"], k
assert "AirportItlwm-Tahoe-BE200.kext" not in k
assert not [p for p in c["Kernel"]["Patch"] if p.get("Identifier") == "com.zxystd.AirportItlwm" and p["Enabled"]]
bt = plistlib.load(open(os.path.join(oc, "Kexts/IntelBluetoothFirmware.kext/Contents/Info.plist"), "rb"))
assert bt["IOKitPersonalities"]["IntelBluetoothFirmware_0037"]["idProduct"] == 0x37
assert not any("Wujie" in b or b in ("UTBMap.kext", "BrightnessKeys.kext") for b in k), k
assert all(os.path.isdir(os.path.join(oc, "Kexts", b)) for b in k)
hda = c["DeviceProperties"]["Add"]["PciRoot(0x0)/Pci(0x1F,0x3)"]; assert hda["layout-id"] == bytes([56, 0, 0, 0]) and "alctcsel" not in hda, hda
ba = c["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]["boot-args"]
assert "-intelxefb_off" in ba and "clawpadmode=desktop" in ba and "itlwm_cc" not in ba and "hidpi" not in ba, ba
assert ba.split()[-1] == "itlbzcore=92" and "itlwm_log" not in ba, ba   # BE201 firmware 92 by default, no verbose log
v = plistlib.load(open(os.path.join(oc, "Kexts/VoodooI2C.kext/Contents/Info.plist"), "rb"))
assert "0xa8508086" in v["IOKitPersonalities"]["VoodooI2CPCILunarLakeController"]["IOPCIMatch"]
print("ok    adapted config: ACPI, kexts, Wi-Fi, ClawPad, Bluetooth ID, audio, boot-args")
PY
for m in safe display accel; do
  python3 -I "$HERE/../adapt_wujie_efi.py" mode --config "$CFG" $m >/dev/null
  "$OCV" "$CFG" | grep -q "No issues found" || { "$OCV" "$CFG"; exit 1; }
  echo "ok    ocvalidate ($m)"
done
grep -q 'kext.IntelXe.kext=display,accel' "$T/out/EFI/OC/ClawModes.txt"
python3 -I -c "import plistlib,sys; c=plistlib.load(open(sys.argv[1],'rb')); e={x['BundlePath']: x['Enabled'] for x in c['Kernel']['Add']}; assert e['IntelXe.kext'] and e['ClawPad.kext']" "$CFG"
echo "ok    mode switch"
grep -q 'touchscreen: I2C HID TPL1 .* on controller 8086:a851 -> VoodooI2C matches it' "$T/out/CLAW-REPORT.txt" || { grep -i touch "$T/out/CLAW-REPORT.txt"; exit 1; }
cat "$T/out/CLAW-CHECK.txt"; grep -q "\[ok\] Touchscreen" "$T/out/CLAW-CHECK.txt"
echo "ok    touchscreen check (I2C HID on a Lunar Lake controller)"
python3 -I - "$HERE/.." "$T/ovr" <<'PY'
import os, plistlib, struct, sys
sys.path.insert(0, sys.argv[1]); import adapt_wujie_efi as a
e = bytearray(128); e[:8] = bytes([0, 255, 255, 255, 255, 255, 255, 0]); e[8:12] = bytes([0x30, 0xe4, 0x50, 0x07])
e[56], e[58], e[59], e[61] = 1920 & 255, (1920 >> 8) << 4, 1200 & 255, (1200 >> 8) << 4
assert a.display_override({"edid": [{"vendor": "LGD", "hex": e.hex()}]}, sys.argv[2])
p = plistlib.load(open(os.path.join(sys.argv[2], "Displays/DisplayVendorID-30e4/DisplayProductID-750"), "rb"))
modes = [struct.unpack(">IIII", m)[:2] for m in p["scale-resolutions"]]
assert (2560, 1600) in modes and (2880, 1800) in modes, modes
print("ok    HiDPI display override (1920x1200 panel -> looks like 1280x800, 1440x900, ...)")
PY
# update a made drive: 26.0-26.3 Wi-Fi build added (kernel-bounded), HoRNDIS loads in the installer, mode/extra kept
for m in safe display accel; do python3 -I "$HERE/../adapt_wujie_efi.py" mode --config "$CFG" $m >/dev/null
  python3 -I -c "import plistlib,sys; b=plistlib.load(open(sys.argv[1],'rb'))['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82']['boot-args']; assert b.endswith(' itlbzcore=92'), b" "$CFG"; done
echo "ok    firmware 92 kept through every mode switch"
cp -R "$T/extra/AirportItlwm.kext" "$T/extra/AirportItlwm-26.0.kext"
python3 -I "$HERE/../adapt_wujie_efi.py" mode --config "$CFG" safe >/dev/null
printf 'extra=itlbzcore=92 itlwm_log=1\n' >> "$T/out/EFI/OC/ClawModes.txt"
sed -i 's/^accel=-intelxe_allow_lnl /accel=-intelxe_allow_lnl -intelxefb_pipeb /' "$T/out/EFI/OC/ClawModes.txt"   # a drive from before 2026-12-25
grep -q '^accel=.*-intelxefb_pipeb' "$T/out/EFI/OC/ClawModes.txt"
python3 -I "$HERE/../adapt_wujie_efi.py" mode --config "$CFG" display >/dev/null
python3 -I "$HERE/../adapt_wujie_efi.py" update --oc "$T/out/EFI/OC" --extra-kexts "$T/extra" >/dev/null
python3 -I "$HERE/../adapt_wujie_efi.py" update --oc "$T/out/EFI/OC" --extra-kexts "$T/extra" >/dev/null   # twice: no duplicates
"$OCV" "$CFG" | grep -q "No issues found" || { "$OCV" "$CFG"; exit 1; }
python3 -I - "$CFG" "$T/out/EFI/OC" <<'PY'
import os, plistlib, sys
c = plistlib.load(open(sys.argv[1], "rb")); oc = sys.argv[2]
w = [e for e in c["Kernel"]["Add"] if e["BundlePath"].startswith("AirportItlwm")]
assert [(e["BundlePath"], e["MinKernel"], e["MaxKernel"]) for e in w] == [
    ("AirportItlwm.kext", "25.4.0", "25.99.99"), ("AirportItlwm-26.0.kext", "25.0.0", "25.3.99")], w
assert all(os.path.isdir(os.path.join(oc, "Kexts", e["BundlePath"])) for e in w)
h = os.path.join(oc, "Kexts/HoRNDIS.kext/Contents/Info.plist")
if os.path.isfile(h): assert plistlib.load(open(h, "rb"))["OSBundleRequired"] == "Network-Root"
ba = c["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]["boot-args"]
assert ba.endswith("clawpadmode=xinput itlbzcore=92 itlwm_log=1") and "-intelxefb_off" not in ba, ba
u = [e for e in c["Kernel"]["Add"] if e["BundlePath"] == "ClawUSBMap.kext"]
names = [e["BundlePath"] for e in c["Kernel"]["Add"]]
assert len(u) == 1 and names[names.index("ClawUSBMap.kext") - 1] == "USBToolBox.kext" and os.path.isdir(os.path.join(oc, "Kexts/ClawUSBMap.kext")), u
m = plistlib.load(open(os.path.join(oc, "Kexts/ClawUSBMap.kext/Contents/Info.plist"), "rb"))["IOKitPersonalities"]["XHCI-a87d"]
assert m["IOPCIPrimaryMatch"] == "0xa87d8086" and len(m["IOProviderMergeProperties"]["ports"]) == 10, m
md = dict(l.split("=", 1) for l in open(os.path.join(oc, "ClawModes.txt")) if "=" in l and not l.startswith("#"))
assert "-intelxefb_pipeb" not in md["accel"].split() and "-intelxefb_pipeb" in md["display"].split(), md
assert [e for e in c["ACPI"]["Add"] if e["Path"] == "SSDT-PTSWAK.aml"] and os.path.isfile(os.path.join(oc, "ACPI/SSDT-PTSWAK.aml"))
assert len([p for p in c["ACPI"]["Patch"] if p["Find"] == b"_PTS\x01"]) == 1
assert len([p for p in c["ACPI"]["Patch"] if p["Find"] == b"GPRW\x02"]) == 1 and os.path.isfile(os.path.join(oc, "ACPI/SSDT-GPRW.aml"))
assert len([e for e in c["ACPI"]["Add"] if e["Path"] == "SSDT-CLAWBT.aml"]) == 1 and os.path.isfile(os.path.join(oc, "ACPI/SSDT-CLAWBT.aml"))
print("ok    update of a made drive: both Wi-Fi builds by kernel, HoRNDIS in the installer, mode and Wi-Fi options kept, USB map added (off), accel without pipe B, shutdown fix")
PY
# USB map: off on a new drive; the ClawModes line turns it on in every mode
python3 -I - "$CFG" <<'PY'
import plistlib, sys
c = plistlib.load(open(sys.argv[1], "rb"))
assert [e["Enabled"] for e in c["Kernel"]["Add"] if e["BundlePath"] == "ClawUSBMap.kext"] == [False]
PY
sed -i 's/^kext.ClawUSBMap.kext=.*/kext.ClawUSBMap.kext=safe,display,accel/' "$T/out/EFI/OC/ClawModes.txt"
for m in safe display; do python3 -I "$HERE/../adapt_wujie_efi.py" mode --config "$CFG" $m >/dev/null
  python3 -I -c "import plistlib,sys; c=plistlib.load(open(sys.argv[1],'rb')); assert [e['Enabled'] for e in c['Kernel']['Add'] if e['BundlePath']=='ClawUSBMap.kext']==[True]" "$CFG"
  "$OCV" "$CFG" | grep -q "No issues found" || { "$OCV" "$CFG"; exit 1; }; done
echo "ok    USB map: off by default, on in every mode from ClawModes.txt, ocvalidate clean"
