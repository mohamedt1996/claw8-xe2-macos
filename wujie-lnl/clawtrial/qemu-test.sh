#!/bin/bash
# ClawTrial.efi on OVMF in QEMU: the note's path through armed -> started -> failed, a missing or unknown note, and the fallbacks, with stand-ins
# for OpenCore that print what started. NVRAM (OVMF_VARS) is kept between starts, as the Claw's firmware keeps it.
# Needs qemu-system-x86_64, OVMF (4M), mtools. Usage: qemu-test.sh <folder from "build.sh <folder> test">
set -euo pipefail
B=$(cd "$1" && pwd); W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
CODE=$(ls /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd 2>/dev/null | head -1 || true)
VARS=$(ls /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd 2>/dev/null | head -1 || true)
cp "$VARS" "$W/vars.fd"
IMG=$W/esp.img; dd if=/dev/zero of="$IMG" bs=1M count=48 status=none; mkfs.vfat -F 32 "$IMG" >/dev/null
export MTOOLS_SKIP_CHECK=1
mmd -i "$IMG" ::/EFI ::/EFI/BOOT ::/EFI/OC ::/EFI/OCSAFE
put() { mcopy -o -i "$IMG" "$B/$1" "::/EFI/$2"; }
del() { mdel -i "$IMG" "::/EFI/$1" 2>/dev/null || true; }
put fake-orig.efi BOOT/BOOTx64-oc.efi
boot() {   # expected "CLAWTEST" line
	local out; out=$(timeout 90 qemu-system-x86_64 -machine q35 -m 256 -nographic -no-reboot -net none \
		-drive if=pflash,format=raw,readonly=on,file="$CODE" -drive if=pflash,format=raw,file="$W/vars.fd" \
		-drive format=raw,file="$IMG" 2>&1 | tr -d '\r' | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' | grep -a 'ClawTrial:\|CLAWTEST' || true)
	echo "$out" | sed 's/^/    /'
	echo "$out" | grep -aq "^CLAWTEST $1\$" && echo "ok    $1" || { echo "FAIL  expected: CLAWTEST $1"; exit 1; }
}
setnote() { put "set-$1.efi" BOOT/BOOTx64.efi; boot "SET note=$1"; put ClawTrial.efi BOOT/BOOTx64.efi; }
put fake-oc.efi OC/OpenCore.efi; put fake-ocsafe.efi OCSAFE/OpenCore.efi
echo "== no note (never reached the firmware, or lost): OCSAFE"; put ClawTrial.efi BOOT/BOOTx64.efi; boot "OCSAFE note=none"
echo "== no note again: still OCSAFE"; boot "OCSAFE note=none"
echo "== armed: OC once, note started"; setnote armed; boot "OC note=started"
echo "== that start never reported back: OCSAFE, note failed"; boot "OCSAFE note=failed"
echo "== failed stays on OCSAFE"; boot "OCSAFE note=failed"
echo "== macOS cleared the note (ok): OC"; setnote ok; boot "OC note=ok"
echo "== armed, OC folder missing: OCSAFE"; setnote armed; del OC/OpenCore.efi; boot "OCSAFE note=started"
echo "== failed, OCSAFE folder missing: OC"; put fake-oc.efi OC/OpenCore.efi; boot "OCSAFE note=failed"; del OCSAFE/OpenCore.efi; boot "OC note=failed"
echo "== an unknown note: OCSAFE"; put fake-oc.efi OC/OpenCore.efi; put fake-ocsafe.efi OCSAFE/OpenCore.efi; setnote junk; boot "OCSAFE note=junk"
echo "== an unknown note, OCSAFE missing: OC"; del OCSAFE/OpenCore.efi; boot "OC note=junk"
echo "== no OpenCore folders at all: OpenCore's own start file"; setnote ok; del OC/OpenCore.efi; boot "ORIG note=ok"
echo "all ClawTrial checks passed"
