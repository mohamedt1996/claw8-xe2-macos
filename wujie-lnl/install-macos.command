#!/bin/sh
# Installs macOS with no internet, from the full installer that ClawMacSetup put on the MACINSTALL part.
# In the macOS installer: Utilities > Terminal (a USB keyboard helps), then type
#   sh /Volumes/CLAWMAC/install-macos.command
# It erases the MACOS part as APFS "Macintosh HD" (asks first), unpacks Apple's installer onto it and starts it.
PKG=/Volumes/MACINSTALL/InstallAssistant.pkg
T="/Volumes/Macintosh HD"
[ -f "$PKG" ] || { echo "No $PKG: run 'Add offline macOS installer' in ClawMacSetup on Windows first."; exit 1; }
if [ ! -d "$T" ]; then
	whole=$(diskutil info /Volumes/CLAWMAC | awk -F': *' '/Part of Whole/ {print $2}')
	mac=$(diskutil list "$whole" | awk '/ MACOS / {print $NF}' | head -1)
	[ -n "$mac" ] || { echo "No MACOS part on $whole. In Disk Utility, erase the part for macOS as APFS named Macintosh HD, then run this again."; exit 1; }
	diskutil list "$whole"
	printf '\nErase %s (MACOS, on the same drive as CLAWMAC) as APFS "Macintosh HD"? Type y and press Return: ' "$mac"
	read -r ans
	[ "$ans" = y ] || { echo "Nothing changed."; exit 1; }
	diskutil eraseVolume APFS "Macintosh HD" "$mac" || exit 1
fi
echo "Unpacking Apple's installer onto Macintosh HD (about 10 minutes) ..."
installer -pkg "$PKG" -target "$T" || { echo "installer failed: the package may be damaged; run 'Add offline macOS installer' again on Windows."; exit 1; }
APP=$(ls -d "$T"/Applications/Install\ macOS*.app 2>/dev/null | head -1)
[ -n "$APP" ] || { echo "No 'Install macOS' app on Macintosh HD after unpacking."; exit 1; }
echo "Starting $(basename "$APP"). Agree to Apple's licence there and pick Macintosh HD."
if [ -x "$APP/Contents/MacOS/InstallAssistant_springboard" ]; then
	"$APP/Contents/MacOS/InstallAssistant_springboard"
else
	"$APP/Contents/MacOS/InstallAssistant"
fi
