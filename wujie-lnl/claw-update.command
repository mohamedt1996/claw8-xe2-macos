#!/bin/bash
# Claw Update: updates the Claw's macOS drive from macOS (no Windows, no Secure Boot switch). Download
# ClawMac-update.zip from the release page in Safari (Safari unpacks it to Downloads/ClawMac-update), then double-click
# this file (on CLAWMAC, or in that folder). Nothing here downloads.
# Keeps the serial numbers, the EFI mode, the boot-args and the Accel test's result; copies the whole EFI to
# CLAWMAC/efi-backups first ("Claw Update undo" puts it back). Then Claw Setup installs the new drivers in macOS.
C=${CLAW_CLAWMAC:-/Volumes/CLAWMAC}
URL=https://github.com/Mohamedt1996/claw8-xe2-macos/releases/tag/wujie-lnl-latest
self=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$C/reports" 2>/dev/null && exec > >(tee -a "$C/reports/claw-update.log") 2>&1
echo "== $(date '+%Y-%m-%d %H:%M:%S') Claw Update"
done_key() { [ -n "${CLAW_NO_SETUP:-}" ] || { echo; read -n 1 -r -s -p "Press any key to close this window."; echo; }; }
# the update folder: this file's own folder, else the newest ClawMac-update folder or zip in Downloads
P=${CLAW_UPDATE_DIR:-}
[ -z "$P" ] && [ -f "$self/wujie-lnl/adapt_wujie_efi.py" ] && P=$self
if [ -z "$P" ]; then
	for d in $(ls -dt "$HOME"/Downloads/ClawMac-update*/ 2>/dev/null); do
		[ -f "$d/wujie-lnl/adapt_wujie_efi.py" ] && { P=${d%/}; break; }
		[ -f "$d/ClawMac-update/wujie-lnl/adapt_wujie_efi.py" ] && { P=${d%/}/ClawMac-update; break; }
	done
fi
if [ -z "$P" ]; then
	z=$(ls -t "$HOME"/Downloads/ClawMac-update*.zip 2>/dev/null | head -1)
	if [ -n "$z" ]; then
		t=$(mktemp -d /tmp/claw-update.XXXXXX); ditto -x -k "$z" "$t" && P=$t/ClawMac-update
	fi
fi
if [ -z "$P" ] || [ ! -f "$P/wujie-lnl/adapt_wujie_efi.py" ]; then
	echo "No update found. In Safari, open:"
	echo "  $URL"
	echo "tap ClawMac-update.zip to download it, then double-click 'Claw Update' again."
	done_key; exit 1
fi
echo "Update: build $(cat "$P/claw-build.txt" 2>/dev/null) (the drive has build $(cat "$C/claw-build.txt" 2>/dev/null || echo unknown))"
if [ -f "$P/SHA256SUMS" ]; then
	(cd "$P" && shasum -a 256 -c SHA256SUMS --quiet) || { echo "The update's files are damaged or incomplete: download ClawMac-update.zip again."; done_key; exit 1; }
	echo "  ok    the update's files are complete"
fi
echo "macOS asks for your Mac password."
sudo xattr -cr "$P" 2>/dev/null      # a download is quarantined: its own Python would not start
if ! sudo env CLAW_CLAWMAC="$C" ${CLAW_EFI_DIR:+CLAW_EFI_DIR="$CLAW_EFI_DIR"} ${CLAW_DSDT:+CLAW_DSDT="$CLAW_DSDT"} ${CLAW_EFI_FREE_KB:+CLAW_EFI_FREE_KB="$CLAW_EFI_FREE_KB"} bash "$P/wujie-lnl/claw-wujie-gfx.sh" apply-update "$P"; then
	echo; echo "Not updated (the reason is above). Nothing on the drive changed, or the EFI backup is back in place."
	done_key; exit 1
fi
echo
if [ -n "${CLAW_NO_SETUP:-}" ]; then echo "(Claw Setup skipped: CLAW_NO_SETUP)"; exit 0; fi
echo "The drive is updated. Claw Setup now installs the new drivers in macOS (it asks to restart at the end)."
sleep 2
exec bash "$C/Claw Setup.command"
