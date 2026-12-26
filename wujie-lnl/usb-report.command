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
	echo; echo "== shutdown fix: ACPI tables macOS got (yes = in place)"
	A=$(ioreg -lw0 -c AppleACPIPlatformExpert 2>/dev/null | grep '"ACPI Tables"' | tr 'A-F' 'a-f')
	for x in "SSDT-PTSWAK:50545357414b" "_PTS renamed to ZPTS:5a50545301" "SSDT-GPRW:434c415700004750525700000000" "GPRW renamed to XPRW:5850525702"; do
		case "$A" in *"${x##*:}"*) echo "  ${x%%:*}: yes";; *) echo "  ${x%%:*}: no";; esac; done
	echo "-- previous shutdown cause (5 = normal Shut down)"; log show --last 3d --style compact --predicate 'eventMessage CONTAINS "Previous shutdown cause"' 2>/dev/null | tail -5
	echo; echo "== Bluetooth (Intel 8087:0037 on HS06): driver state, firmware it asked for, bluetoothd"
	(kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E 'bluetooth|btfixup|BlueTool|IntelBTPatcher' | awk '{print $NF, $(NF-1)}' | cut -c1-80
	ioreg -lw0 -r -c IntelBluetoothFirmware 2>/dev/null | grep -E '^\+-o|IBT|"fw|Firmware|"Stage|"Error' | cut -c1-200 | head -60
	ioreg -lw0 -r -c IOBluetoothHostControllerUSBTransport 2>/dev/null | grep -E '^\+-o|"Controller|"VendorID|"ProductID|"FirmwareVersion|"HCI' | cut -c1-160 | head -20
	system_profiler SPBluetoothDataType 2>/dev/null | head -25
	echo "-- bluetoothd crash reports"; ls -t /Library/Logs/DiagnosticReports/bluetoothd* /Library/Logs/DiagnosticReports/Retired/bluetoothd* 2>/dev/null | head -5
	for f in $(ls -t /Library/Logs/DiagnosticReports/bluetoothd*.ips 2>/dev/null | head -2); do
		j=$(tr -d '\n' < "$f"); echo "$j" | grep -o '"exception" *: *{[^}]*}' | head -1; echo "$j" | grep -o '"symbol" *: *"[^"]*"' | head -15 | sed 's/"symbol" *: *//' | tr '\n' ' '; echo; done
	echo "-- log this start (IntelBluetooth, IBT, bluetoothd errors)"
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "IntelBluetooth" OR senderImagePath CONTAINS[c] "IntelBTPatcher" OR senderImagePath CONTAINS[c] "BlueToolFixup" OR eventMessage CONTAINS[c] "IntelBluetooth" OR eventMessage CONTAINS "IBT" OR eventMessage CONTAINS[c] "BlueToolFixup" OR (process == "bluetoothd" AND messageType IN {16, 17})' 2>/dev/null | grep -v "Disconnected from bluetoothd" | tail -150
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
