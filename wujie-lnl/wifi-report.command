#!/bin/sh
# Wi-Fi report for the Claw's BE201 (Eric-AirportItlwm). In the macOS installer: Utilities > Terminal, then
#   sh /Volumes/CLAWMAC/wifi-report.command
# In macOS: double-click it on the CLAWMAC drive. Writes wifi-report.txt next to itself (send it back).
cd "$(dirname "$0")" || exit 1
out=wifi-report.txt
{
	echo "== system"; sw_vers 2>/dev/null; uname -a; sysctl -n kern.osrelease kern.osversion 2>/dev/null
	echo; echo "== boot-args"; nvram boot-args 2>/dev/null
	echo; echo "== Wi-Fi card on PCI (8086:a840)"; ioreg -lw0 -r -c IOPCIDevice 2>/dev/null | grep -i -A2 '"device-id" = <40a8' | head -20
	echo; echo "== loaded Wi-Fi/network drivers"
	(kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E 'itlwm|Airport|HoRNDIS|IO80211|Skywalk'
	echo; echo "== AirportItlwm state"
	ioreg -lw0 -r -c AirportItlwm 2>/dev/null | grep -E 'AirportItlwm-|BZCore|IML|ALIVE|Firmware|fw_|IOClass' | head -60
	echo; echo "== network interfaces"; ifconfig -a 2>/dev/null | grep -E '^[a-z]|status|ether'
	echo; echo "== kernel log (Wi-Fi)"
	log show --last boot --style compact --predicate 'sender CONTAINS[c] "itlwm" OR eventMessage CONTAINS[c] "itlwm" OR eventMessage CONTAINS[c] "iwx"' 2>/dev/null | tail -300
	dmesg 2>/dev/null | grep -i -E 'itlwm|iwx|airport' | tail -200
} > "$out" 2>&1
echo "Saved $(pwd)/$out"
