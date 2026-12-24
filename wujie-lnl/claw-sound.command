#!/bin/sh
# Claw Sound: try the next AppleALC layout for the Claw's ALC256 (double-click "Claw Sound.command"), or go back one
# ("Claw Sound back.command"). It sets alcid=<layout> in the drive's boot-args, kept through mode changes and
# ClawMacSetup's "Apply to drive". Restart afterwards. No keyboard or password needed.
OC=${CLAW_OC:-/Volumes/CLAWMAC/EFI/OC}
M="$OC/ClawModes.txt"; CFG="$OC/config.plist"
KEY="NVRAM.Add.7C436110-AB2A-4BBB-A880-FE41995C9F82.boot-args"
LIST="56 11 13 21 57 66 69 97 5 14 20 28 33 38 41 67 68 70 76 77 88 95 99"   # AppleALC's ALC256 layouts, 56 first
[ -f "$M" ] && [ -f "$CFG" ] || { echo "No $M: is the CLAWMAC drive there?"; exit 1; }
case "$(basename "$0")" in *back*) dir=back;; *) dir=${CLAW_SOUND_DIR:-next};; esac
extra=$(grep '^extra=' "$M" | tail -1 | tr -d '\r'); extra=${extra#extra=}
cur=$(printf '%s\n' $extra | sed -n 's/^alcid=//p' | tail -1); cur=${cur:-56}
running=$(ioreg -lw0 2>/dev/null | sed -n 's/.*"alc-layout-id" = <\(..\).*/\1/p' | head -1)
n=$(echo $LIST | wc -w | tr -d ' '); i=1; for l in $LIST; do [ "$l" = "$cur" ] && break; i=$((i + 1)); done
[ $i -gt $n ] && i=1
if [ "$dir" = back ]; then j=$(( (i + n - 2) % n + 1 )); else j=$(( i % n + 1 )); fi
new=$(echo $LIST | cut -d' ' -f"$j")
keep=$(printf '%s\n' $extra | grep -v '^alcid=' | tr '\n' ' ')
newextra=$(echo $keep alcid=$new)
tmp="$M.tmp"; grep -v '^extra=' "$M" | tr -d '\r' > "$tmp" && echo "extra=$newextra" >> "$tmp" && mv "$tmp" "$M" || { echo "Could not write $M"; exit 1; }
ba=$(plutil -extract "$KEY" raw "$CFG") || { echo "Could not read boot-args from $CFG"; exit 1; }
ba=$(printf '%s\n' $ba | grep -v '^alcid=' | tr '\n' ' '); ba=$(echo $ba alcid=$new)
plutil -replace "$KEY" -string "$ba" "$CFG" || { echo "Could not write $CFG"; exit 1; }
echo "Sound layout: $new (was $cur; layout $j of $n)."
[ -n "$running" ] && echo "(The layout running now, before the restart: $((0x$running)).)"
echo "Restart the Claw to try it. No sound? Double-click \"Claw Sound\" again for the next one;"
echo "\"Claw Sound back\" goes to the previous one."
