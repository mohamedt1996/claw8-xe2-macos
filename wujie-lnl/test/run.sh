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
printf '{"hda_codecs":["10EC0287"]}' > "$T/inv.json"
python3 -I "$HERE/../adapt_wujie_efi.py" efi --wujie "$W" --acpi "$T/dump" --inventory "$T/inv.json" --out "$T/out" >"$T/log"
CFG=$T/out/EFI/OC/config.plist
python3 -I - "$CFG" "$T/out/EFI/OC" <<'PY'
import os, plistlib, sys
c = plistlib.load(open(sys.argv[1], "rb")); oc = sys.argv[2]
add = {e["Path"]: e["Enabled"] for e in c["ACPI"]["Add"]}
assert add.get("APIC-Type0.aml") and "SSDT-USBX.aml" in add and "SSDT-EC-USBX.aml" not in add, add
assert not any(p in add for p in ("SSDT-HECR2.aml", "SSDT-LIDW6.aml", "SSDT-ECW4.aml")), add
hid = [p for p in c["ACPI"]["Patch"] if "Hide processor" in p["Comment"]]
assert len(hid) == 40 and hid[0]["OemTableId"] == b"MEGABOOK", len(hid)
assert [d for d in c["ACPI"]["Delete"] if d["TableSignature"] == b"APIC" and d["TableLength"] == 216]
k = {e["BundlePath"]: e["Enabled"] for e in c["Kernel"]["Add"]}
assert k["IntelXe.kext"] is False and k["AirportItlwm-Tahoe-BE200.kext"] is False and k["AppleALC.kext"]
assert not any("Wujie" in b or b in ("UTBMap.kext", "BrightnessKeys.kext") for b in k), k
assert all(os.path.isdir(os.path.join(oc, "Kexts", b)) for b in k)
assert "layout-id" not in c["DeviceProperties"]["Add"]["PciRoot(0x0)/Pci(0x1F,0x3)"]
ba = c["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]["boot-args"]
assert "-intelxefb_off" in ba and "itlwm_cc" not in ba and "hidpi" not in ba, ba
v = plistlib.load(open(os.path.join(oc, "Kexts/VoodooI2C.kext/Contents/Info.plist"), "rb"))
assert "0xa8508086" in v["IOKitPersonalities"]["VoodooI2CPCILunarLakeController"]["IOPCIMatch"]
print("ok    adapted config: ACPI, kexts, audio, boot-args")
PY
for m in safe display accel; do
  python3 -I "$HERE/../adapt_wujie_efi.py" mode --config "$CFG" $m >/dev/null
  "$OCV" "$CFG" | grep -q "No issues found" || { "$OCV" "$CFG"; exit 1; }
  echo "ok    ocvalidate ($m)"
done
grep -q 'kext.IntelXe.kext=display,accel' "$T/out/EFI/OC/ClawModes.txt"
python3 -I -c "import plistlib,sys; c=plistlib.load(open(sys.argv[1],'rb')); e=[x for x in c['Kernel']['Add'] if x['BundlePath']=='IntelXe.kext'][0]; assert e['Enabled']" "$CFG"
echo "ok    mode switch"
