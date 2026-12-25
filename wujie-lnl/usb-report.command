#!/bin/sh
# USB report for the Claw: what macOS sees on each USB controller and port. Prints a short summary that fits one
# screen (a photo is enough) and saves the full report as usb-report.txt on CLAWMAC (or /tmp if CLAWMAC is read-only).
# By touch in the installer or macOS: Terminal > Shell > Open... > CLAWMAC > "USB report.terminal" > Open.
out=${CLAW_REPORT_DIR:-/Volumes/CLAWMAC}/usb-report.txt
( : > "$out" ) 2>/dev/null || out=/tmp/usb-report.txt
{
	echo "== system"; sw_vers 2>/dev/null; uname -r; nvram boot-args 2>/dev/null
	echo; echo "== USB kexts"; (kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E 'usb|xhci|utb|clawpad|horndis'
	echo; echo "== XHCI controllers (PCI)"; ioreg -lw0 -r -c IOPCIDevice 2>/dev/null | grep -E '^\+-o|"IOName"|"device-id"|"vendor-id"|"acpi-path"' | grep -B1 -A3 -i 'xhc\|txhc\|8086' | head -80
	echo; echo "== controller drivers"; ioreg -lw0 -r -c AppleUSBXHCI 2>/dev/null | grep -E '^\+-o|"IOClass"|"UsbConnector"|"port"|"kUSBSleepPortCurrentLimit"|"IOPowerManagement"' | head -120
	echo; echo "== ports (IOService plane) and what is on them"; ioreg -r -c AppleUSBHostPort -d 2 -lw0 2>/dev/null | grep -E '\+-o|"UsbConnector"|"port" =|"USB Product Name"|"idVendor"|"idProduct"' | head -250
	echo; echo "== USB devices"; ioreg -p IOUSB -lw0 2>/dev/null | grep -E '\+-o|"USB Product Name"|"idVendor"|"idProduct"' | head -120
	echo; echo "== kernel log (USB)"; log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "usb" OR eventMessage CONTAINS[c] "xhci"' 2>/dev/null | tail -200
} > "$out" 2>&1
echo "USB report saved to $out"
echo
echo "---- summary (a photo of this is enough) ----"
uname -r
(kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E 'xhci|utb|clawpad|USBToolBox' | awk '{print $NF, $(NF-1)}' | cut -c1-70
echo "-- controllers:"
ioreg -lw0 -r -c AppleUSBXHCI 2>/dev/null | grep -E '^\+-o' | sed 's/ *<.*//' | cut -c1-70
echo "-- ports and devices on them:"
ioreg -r -c AppleUSBHostPort -d 2 -w0 2>/dev/null | grep -E '\+-o' | sed 's/ *<class \([A-Za-z0-9]*\).*/  \1/' | cut -c1-90 | head -30
