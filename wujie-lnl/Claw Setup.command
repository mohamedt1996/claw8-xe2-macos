#!/bin/bash
# Double-click this in macOS (Finder, on the CLAWMAC drive). First time: installs the Claw's graphics driver, the
# controller tool (clawpad) and the on-screen keyboard (ClawKeyboard) from claw-gfx/, and switches the drive's EFI to
# display mode. After that: checks the drivers (touch, Wi-Fi, controller, keyboard, audio, graphics).
cd "$(dirname "$0")" || exit 1
G=./claw-gfx/claw-wujie-gfx.sh
echo "Claw setup: macOS asks for your Mac password (the one you made in the installer)."
echo
if [ -d /Library/Extensions/IntelXeFB.kext ] && ! bash "$G" gfx-current; then
	echo "The drive has a newer Claw graphics driver: installing it."
	sudo bash "$G" install --keep-mode
	echo
	echo "After the reboot, double-click 'Claw Setup' again to check the drivers."
elif [ -d /Library/Extensions/IntelXeFB.kext ]; then
	sudo bash "$G" status
	[ -f /Library/LaunchDaemons/com.claw.reports.plist ] || sudo bash "$G" reports
	sudo bash "$G" tools
	echo
	read -r -p "Reinstall the Claw drivers? [y/N] " a
	case $a in [yY]*) sudo bash "$G" install --keep-mode;; esac
else
	sudo bash "$G" install
	echo
	echo "After the reboot, double-click 'Claw Setup' again to check the drivers."
fi
echo
read -n 1 -r -s -p "Press any key to close this window."
echo
