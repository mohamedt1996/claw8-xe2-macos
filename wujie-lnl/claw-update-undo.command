#!/bin/bash
# Claw Update undo: puts the EFI back as it was before the last Claw Update (the newest CLAWMAC/efi-backups entry).
C=${CLAW_CLAWMAC:-/Volumes/CLAWMAC}
G=$C/claw-gfx/claw-wujie-gfx.sh
b=$(ls -d "$C"/efi-backups/*/ 2>/dev/null | grep -v -- "-before-airdrop-\|-before-fingerprint-\|-before-sdcard-\|-before-bootlog-\|-before-screen2-" | sort | tail -1)   # an AirDrop or fingerprint switch undoes itself
[ -n "$b" ] || { echo "No EFI backup on CLAWMAC (efi-backups is empty)."; read -n 1 -r -s -p "Press any key to close this window."; exit 1; }
echo "Puts back the EFI from ${b#$C/} (macOS asks for your Mac password)."
if [ -z "${CLAW_NO_SETUP:-}" ]; then read -r -p "Press Enter to go on, or close this window to stop: " _; fi
sudo env CLAW_CLAWMAC="$C" ${CLAW_EFI_DIR:+CLAW_EFI_DIR="$CLAW_EFI_DIR"} bash "$G" efi-restore "$b" && echo "Done: restart the Claw."
[ -n "${CLAW_NO_SETUP:-}" ] || read -n 1 -r -s -p "Press any key to close this window."
