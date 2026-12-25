#!/bin/sh
# Login keyboard: turns on the on-screen (Accessibility) keyboard at the macOS login window, for a Claw with no
# keyboard. Run from Recovery's Terminal (Shell > Open > CLAWMAC > Login keyboard.terminal). It sets loginwindow's
# accessibilitySettings (virtualKeyboardOnOff, AssistiveControlType 2 = keyboard: what the Lock Screen > Accessibility
# Options switch writes) on Macintosh HD - Data. Nothing else changes; delete the key to undo.
DATA=${CLAW_DATA:-}
if [ -z "$DATA" ]; then
  for v in "/Volumes/Macintosh HD - Data" "/Volumes/Data"; do [ -d "$v/Library" ] && [ -d "$v/private/var" ] && DATA=$v && break; done
fi
if [ -z "$DATA" ]; then        # not mounted yet: mount the Data volume next to "Macintosh HD"
  dev=$(diskutil list 2>/dev/null | awk '/Macintosh HD - Data/ {print $NF; exit}')
  [ -n "$dev" ] && diskutil mount "$dev" >/dev/null 2>&1
  for v in "/Volumes/Macintosh HD - Data" "/Volumes/Data"; do [ -d "$v/Library" ] && [ -d "$v/private/var" ] && DATA=$v && break; done
fi
[ -n "$DATA" ] || { echo "STOPPED: Macintosh HD - Data not found. Nothing changed."; exit 1; }
P="$DATA/Library/Preferences/com.apple.loginwindow.plist"
mkdir -p "$DATA/Library/Preferences"
PB=""; PL=""
for t in /usr/libexec/PlistBuddy "/Volumes/Macintosh HD/usr/libexec/PlistBuddy"; do [ -x "$t" ] && PB=$t && break; done
for t in /usr/bin/plutil "/Volumes/Macintosh HD/usr/bin/plutil"; do [ -x "$t" ] && PL=$t && break; done
if [ ! -s "$P" ]; then        # no file yet: write it whole
  cat > "$P" <<'PLIST' || { echo "STOPPED: could not write $P"; exit 1; }
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>accessibilitySettings</key>
	<dict>
		<key>AssistiveControlType</key>
		<integer>2</integer>
		<key>virtualKeyboardOnOff</key>
		<true/>
	</dict>
</dict>
</plist>
PLIST
elif [ -n "$PB" ]; then
  "$PB" -c "Delete :accessibilitySettings" "$P" >/dev/null 2>&1
  "$PB" -c "Add :accessibilitySettings dict" -c "Add :accessibilitySettings:virtualKeyboardOnOff bool true" \
        -c "Add :accessibilitySettings:AssistiveControlType integer 2" "$P" || { echo "STOPPED: could not change $P"; exit 1; }
elif [ -n "$PL" ]; then
  "$PL" -replace accessibilitySettings -json '{"virtualKeyboardOnOff":true,"AssistiveControlType":2}' "$P" || { echo "STOPPED: could not change $P"; exit 1; }
else
  echo "STOPPED: no plist tool found (PlistBuddy, plutil). Nothing changed."; exit 1
fi
chown 0:0 "$P" 2>/dev/null; chmod 644 "$P" 2>/dev/null
echo "On-screen keyboard turned on for the login window ($P)."
echo "Apple menu > Restart, start macOS from the Lexar: the keyboard shows at the login screen."
