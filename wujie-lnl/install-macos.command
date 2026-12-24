#!/bin/sh
# Installs macOS with no internet, from the full installer that ClawMacSetup put on the MACINSTALL part.
# In the macOS installer: Utilities > Terminal (needs a USB keyboard once), then type
#   sh /Volumes/CLAWMAC/i          (i is a copy of this file; Tab completes the path)
# It erases the MACOS part as APFS "Macintosh HD" (asks only if MACOS holds files), unpacks Apple's installer onto
# it and starts Apple's installer window, which works by touch.
PKG=/Volumes/MACINSTALL/InstallAssistant.pkg
NAME="${CLAW_TARGET_NAME:-Macintosh HD}"     # tests use another name (a normal Mac has /Volumes/Macintosh HD)
T="/Volumes/$NAME"
[ -f "$PKG" ] || { echo "No $PKG: run 'Add offline macOS installer' in ClawMacSetup on Windows first."; exit 1; }
if [ ! -d "$T" ] && diskutil info /Volumes/MACOS 2>/dev/null | grep -q 'APFS'; then T=/Volumes/MACOS; fi   # already erased as APFS
if [ ! -d "$T" ]; then
	whole=$(diskutil info /Volumes/CLAWMAC | awk -F': *' '/Part of Whole/ {print $2}')
	mac=$(diskutil list "$whole" | awk '/ MACOS / {print $NF}' | head -1)
	[ -n "$mac" ] || { echo "No MACOS part on $whole. In Disk Utility, erase the part for macOS as APFS named Macintosh HD, then run this again."; exit 1; }
	diskutil mount "$mac" >/dev/null 2>&1
	mp=$(diskutil info "$mac" | awk -F': *' '/Mount Point/ {print $2}')
	files=""
	# shellcheck disable=SC2010  # names are only shown and counted
	[ -n "$mp" ] && files=$(ls -A "$mp" 2>/dev/null | grep -v -E '^(\.fseventsd|\.Spotlight-V100|\.Trashes|\.TemporaryItems|System Volume Information|\._.*)$')
	if [ -n "$files" ]; then
		printf 'MACOS (%s) holds files:\n%s\nErase it as APFS "Macintosh HD"? Type y and press Return: ' "$mac" "$files"
		read -r ans
		[ "$ans" = y ] || { echo "Nothing changed."; exit 1; }
	fi
	echo "Erasing the MACOS part ($mac) as APFS \"Macintosh HD\" ..."
	diskutil eraseVolume APFS "$NAME" "$mac" || exit 1
fi
echo "Unpacking Apple's installer onto $T (about 10 minutes) ..."
installer -pkg "$PKG" -target "$T" || { echo "installer failed: the package may be damaged; run 'Add offline macOS installer' again on Windows."; exit 1; }
APP=$(ls -d "$T"/Applications/Install\ macOS*.app 2>/dev/null | head -1)
[ -n "$APP" ] || { echo "No 'Install macOS' app on $T after unpacking."; exit 1; }
echo "Starting $(basename "$APP"). Agree to Apple's licence there and pick $(basename "$T")."
if [ -x "$APP/Contents/MacOS/InstallAssistant_springboard" ]; then
	"$APP/Contents/MacOS/InstallAssistant_springboard"
else
	"$APP/Contents/MacOS/InstallAssistant"
fi
