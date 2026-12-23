#!/bin/bash
# Double-click this in macOS (Finder, on the CLAWMAC drive): installs the Claw's graphics driver, the controller tool
# (clawpad) and the on-screen keyboard (ClawKeyboard) from claw-gfx/, and switches the drive's EFI to display mode.
cd "$(dirname "$0")" || exit 1
echo "Claw setup: macOS asks for your Mac password (the one you made in the installer)."
echo
sudo bash ./claw-gfx/claw-wujie-gfx.sh install
echo
read -n 1 -r -s -p "Press any key to close this window."
echo
