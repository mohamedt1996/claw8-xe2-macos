#!/bin/sh
# Controller gamepad: switches the Claw's controller to gamepad mode (Xbox 360 controller for games).
# Double-click on CLAWMAC. The first time, macOS asks to allow Terminal under Input Monitoring: allow it, then run again.
T=/usr/local/bin/clawpad
[ -x "$T" ] || { echo "clawpad is not installed: double-click 'Claw Setup' on CLAWMAC once."; exit 1; }
"$T" xinput && echo "Controller: gamepad. (The other file on CLAWMAC switches back.)"
