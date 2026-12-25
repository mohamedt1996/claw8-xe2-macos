#!/bin/sh
# Controller mouse: switches the Claw's controller to mouse and keyboard (sticks move the pointer, A clicks).
# Double-click on CLAWMAC. The first time, macOS asks to allow Terminal under Input Monitoring: allow it, then run again.
T=/usr/local/bin/clawpad
[ -x "$T" ] || { echo "clawpad is not installed: double-click 'Claw Setup' on CLAWMAC once."; exit 1; }
"$T" desktop && echo "Controller: mouse. (The other file on CLAWMAC switches back.)"
