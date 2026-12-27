#!/bin/bash
# Builds ClawTrial.efi with gnu-efi (Debian/Ubuntu: apt install gnu-efi); "test" also builds the QEMU stand-ins.
set -euo pipefail
O=${1:-out}; mkdir -p "$O"; O=$(cd "$O" && pwd); cd "$(dirname "$0")"
INC=/usr/include/efi; LIB=/usr/lib; [ -f $LIB/crt0-efi-x86_64.o ] || LIB=/usr/lib/x86_64-linux-gnu
LDS=$LIB/elf_x86_64_efi.lds; [ -f "$LDS" ] || LDS=$(ls /usr/lib/*/elf_x86_64_efi.lds /usr/lib/elf_x86_64_efi.lds 2>/dev/null | head -1)
CF="-I$INC -I$INC/x86_64 -fpic -fshort-wchar -ffreestanding -fno-builtin -fno-stack-protector -fno-strict-aliasing -mno-red-zone -maccumulate-outgoing-args -DEFI_FUNCTION_WRAPPER -DGNU_EFI_USE_MS_ABI -Wall -Werror -O2"
mk() {   # out.efi src.c [cflags]
	local n=$1 src=$2; shift 2
	gcc $CF "$@" -c "$src" -o "$O/$n.o"
	ld -nostdlib -znocombreloc -shared -Bsymbolic -T "$LDS" -L$LIB "$LIB/crt0-efi-x86_64.o" "$O/$n.o" -o "$O/$n.so" -lefi -lgnuefi
	objcopy -j .text -j .sdata -j .data -j .rodata -j .dynamic -j .dynsym -j .rel -j .rela -j '.rel.*' -j '.rela.*' -j .reloc --target efi-app-x86_64 "$O/$n.so" "$O/$n.efi"
	if objdump -R "$O/$n.so" 2>/dev/null | grep -q JUMP_SLOT; then echo "$n: calls through the PLT (no such thing in UEFI)"; objdump -R "$O/$n.so" | grep JUMP_SLOT; exit 1; fi
	rm -f "$O/$n.o" "$O/$n.so"
}
mk ClawTrial clawtrial.c
if [ "${2:-}" = test ]; then
	mk set-armed test-app.c -DSET_STATE='"armed"'; mk set-ok test-app.c -DSET_STATE='"ok"'; mk set-junk test-app.c -DSET_STATE='"junk"'
	mk fake-oc test-app.c -DNAME='L"OC"'; mk fake-ocsafe test-app.c -DNAME='L"OCSAFE"'; mk fake-orig test-app.c -DNAME='L"ORIG"'
fi
ls -l "$O"
