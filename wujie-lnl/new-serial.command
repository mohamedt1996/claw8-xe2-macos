#!/bin/sh
# New serial: gives the drive a fresh SMBIOS serial number, board serial (MLB) and UUID, for when macOS setup says
# "Device Management ... owned by Unknown" (the made-up serial matched a company's Mac) or Apple services refuse it.
# Model and ROM stay. The old values go to smbios-old.txt on CLAWMAC. Restart afterwards. Double-click, no typing.
C=${CLAW_ROOT:-/Volumes/CLAWMAC}
CFG="$C/EFI/OC/config.plist"; G="PlatformInfo.Generic"
[ -f "$CFG" ] || { echo "No $CFG: is the CLAWMAC drive there?"; exit 1; }
[ -f "$C/tools/macserial" ] || { echo "No macserial on CLAWMAC: press \"Apply to drive\" in ClawMacSetup (Windows) once."; exit 1; }
t=$(mktemp -d) && cp "$C/tools/macserial" "$t/macserial" && chmod +x "$t/macserial" && xattr -c "$t/macserial" 2>/dev/null
model=$(plutil -extract "$G.SystemProductName" raw "$CFG") || { echo "Could not read $CFG"; exit 1; }
old=$(plutil -extract "$G.SystemSerialNumber" raw "$CFG"); oldmlb=$(plutil -extract "$G.MLB" raw "$CFG"); olduuid=$(plutil -extract "$G.SystemUUID" raw "$CFG")
line=$("$t/macserial" -m "$model" -g -n 1 | grep '|' | head -1)
serial=$(echo "$line" | awk -F'|' '{gsub(/ /,"",$(NF-1)); print $(NF-1)}'); mlb=$(echo "$line" | awk -F'|' '{gsub(/ /,"",$NF); print $NF}')
rm -rf "$t"
[ -n "$serial" ] && [ -n "$mlb" ] && [ "$serial" != "$old" ] || { echo "macserial gave no new serial (output: $line)"; exit 1; }
echo "$(date '+%Y-%m-%dT%H:%M:%S') $model serial $old MLB $oldmlb UUID $olduuid" >> "$C/smbios-old.txt"
plutil -replace "$G.SystemSerialNumber" -string "$serial" "$CFG" && plutil -replace "$G.MLB" -string "$mlb" "$CFG" &&
  plutil -replace "$G.SystemUUID" -string "$(uuidgen)" "$CFG" || { echo "Could not write $CFG"; exit 1; }
echo "New serial: $serial (was $old). The old values are in smbios-old.txt on CLAWMAC."
echo "Restart the Claw from this drive to use it, then sign in to your Apple ID."
