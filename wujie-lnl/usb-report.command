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
	echo; echo "== controller (MSI 0db0:1901): USB interfaces and their drivers, ClawPad, the mode switch, lights"
	ioreg -lw0 -r -c IOUSBHostDevice 2>/dev/null | awk '
		/\+-o /{ if (keep) print blk; blk=$0; keep=0; next }
		/"idVendor" = 3504|"VendorID" = 3504|"IOClass" = "(ClawPad|ClawPadMode|Xbox360ControllerClass|AppleUserHIDDevice|IOUSBHostHIDDevice)"/{ keep=1 }
		/"(bInterfaceNumber|bInterfaceClass|bcdDevice|PrimaryUsagePage|PrimaryUsage|ClawPad[A-Za-z]*|IOClass)" =/{ blk=blk "\n" $0 }
		END{ if (keep) print blk }' | cut -c1-160 | head -80
	echo "-- mode as the controller reports it (clawpad)"
	if [ -x /usr/local/bin/clawpad ]; then /usr/local/bin/clawpad 2>&1 & p=$!; ( sleep 10; kill $p 2>/dev/null ) & k=$!; wait $p; echo "(exit $?)"; kill $k 2>/dev/null
	else echo "clawpad not installed"; fi
	echo "-- ClawKeyboard log (menu choices, clawpad answers, controller as mouse)"
	for f in /Users/*/Library/Logs/ClawKeyboard.log; do [ -f "$f" ] && tail -40 "$f"; done
	echo "-- kernel log this start (ClawPad, USB HID drivers)"
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "ClawPad" OR eventMessage CONTAINS "IOUSBHostHIDDevice" OR eventMessage CONTAINS "AppleUserHIDDevice"' 2>/dev/null | tail -40
	echo; echo "== clock (the Claw started some times with the date months off)"
	date; date -u; sysctl -n kern.boottime
	systemsetup -getusingnetworktime 2>/dev/null; systemsetup -getnetworktimeserver 2>/dev/null
	log show --last boot --style compact --predicate 'process == "timed" OR (process == "kernel" AND eventMessage CONTAINS[c] "RTC")' 2>/dev/null | tail -25
	echo; echo "== audio"
	(kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E 'AppleALC|SimpleHDA|AppleHDA|VoodooHDA' | awk '{print $NF, $(NF-1)}'
	ioreg -lw0 -r -n HDEF 2>/dev/null | grep -E '"layout-id"|"alc-layout-id"|"IOName"' | head -5
	system_profiler SPAudioDataType 2>/dev/null | head -30
	echo; echo "== Wi-Fi (no network names)"
	(kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E 'itlwm|Airport' | awk '{print $NF, $(NF-1)}'
	system_profiler SPAirPortDataType -detailLevel mini 2>/dev/null | grep -E 'Card Type|Firmware Version|Status:|Supported PHY|Country Code|MAC Address' | sed 's/\(MAC Address: *\).*/\1(hidden)/' | head -10
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "Airport" AND messageType IN {16, 17}' 2>/dev/null | tail -20
	echo; echo "== touch (VoodooI2C)"
	(kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E 'VoodooI2C|VoodooInput' | awk '{print $NF, $(NF-1)}'
	ioreg -lw0 -r -c VoodooI2CHIDDevice 2>/dev/null | grep -E '^\+-o|"IOName"|"VendorID"|"ProductID"' | head -10
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "VoodooI2C"' 2>/dev/null | tail -30
	echo; echo "== battery"
	pmset -g batt 2>/dev/null
	ioreg -lw0 -r -c AppleSmartBattery 2>/dev/null | grep -E '"(CurrentCapacity|MaxCapacity|DesignCapacity|CycleCount|IsCharging|ExternalConnected|Voltage|InstantAmperage|Temperature)" =' | head -12
	(kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E 'SMCBattery|ECEnabler|VirtualSMC' | awk '{print $NF, $(NF-1)}'
	echo; echo "== sleep"
	pmset -g 2>/dev/null | head -30
	pmset -g log 2>/dev/null | grep -E ' (Sleep|Wake|DarkWake|Start|Shutdown) ' | tail -20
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
