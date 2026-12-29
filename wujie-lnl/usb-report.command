#!/bin/sh
# USB report for the Claw: what macOS sees on each USB controller and port. Prints a short summary that fits one
# screen (a photo is enough) and saves the full report as usb-report.txt on CLAWMAC (or /tmp if CLAWMAC is read-only).
# By touch in the installer or macOS: Terminal > Shell > Open... > CLAWMAC > "USB report.terminal" > Open.
out=${CLAW_REPORT_DIR:-/Volumes/CLAWMAC}/usb-report.txt
( : > "$out" ) 2>/dev/null || out=/tmp/usb-report.txt
# loaded kexts as "bundle (version)": kmutil's last fields are the dependency list ("<1 3>"), not the name
tmo() { s=$1; shift; "$@" & p=$!; ( sleep "$s"; kill $p 2>/dev/null ) & k=$!; wait $p; r=$?; kill $k 2>/dev/null; return $r; }
kx() { (kmutil showloaded --list-only 2>/dev/null || kextstat 2>/dev/null) | grep -i -E "$1" | sed -E 's/^.* ([A-Za-z0-9._-]+ \([^)]*\)).*$/\1/' | cut -c1-90; }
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
	echo; echo "== Bluetooth (Intel 8087:0037 on HS06): driver state, firmware it asked for, bluetoothd"
	kx 'bluetooth|btfixup|BlueTool|IntelBTPatcher'
	echo "-- driver state (IntelBluetoothFirmware writes IBT-* and FirmwareLoaded on the USB device 8087:0037)"
	ioreg -lw0 2>/dev/null | grep -E '"IBT-|"FirmwareLoaded"|"CNV|"ImgType|"SbeType|IntelBluetoothFirmware[ <]' | cut -c1-200 | head -40
	ioreg -lw0 -r -c IOBluetoothHostControllerUSBTransport 2>/dev/null | grep -E '^\+-o|"Controller|"VendorID|"ProductID|"FirmwareVersion|"HCI' | cut -c1-160 | head -20
	# paired devices are listed by their names (often a person's name): the name lines go, their details stay
	system_profiler SPBluetoothDataType 2>/dev/null | awk '/^ *(Connected|Not Connected|Paired|Devices[^:]*):$/ {d=1; print; next} d && /^ {10}[^ ].*:$/ {print "          <device>:"; next} {print}' | head -30
	echo "-- bluetoothd crash reports"; ls -t /Library/Logs/DiagnosticReports/bluetoothd* /Library/Logs/DiagnosticReports/Retired/bluetoothd* 2>/dev/null | head -5
	for f in $(ls -t /Library/Logs/DiagnosticReports/bluetoothd*.ips 2>/dev/null | head -2); do
		j=$(tr -d '\n' < "$f"); echo "$j" | grep -o '"exception" *: *{[^}]*}' | head -1; echo "$j" | grep -o '"symbol" *: *"[^"]*"' | head -15 | sed 's/"symbol" *: *//' | tr '\n' ' '; echo; done
	echo "-- Bluetooth at each start (newest last; from the line beside the sound chip)"
	tail -n 15 /usr/local/share/claw/starts.txt 2>/dev/null | sed -n 's/.*\(start [0-9a-fA-F]*\).*\(bluetooth .*\)/\1 \2/p'
	echo "-- now: the USB device 8087:0037 present (count), firmware loaded, controller state"
	ioreg -r -c IOUSBHostDevice -l -w0 2>/dev/null | awk '/^\+-o/ {if (v && p) n++; v = p = 0} /"idVendor" = 32903$/ {v = 1} /"idProduct" = 55$/ {p = 1} END {if (v && p) n++; print "USB device 8087:0037: " n + 0}'
	ioreg -lw0 2>/dev/null | grep -m1 '"FirmwareLoaded"' | sed 's/^[ |]*//'
	system_profiler SPBluetoothDataType 2>/dev/null | grep -m2 -E '^ *(State|Firmware Version):' | sed 's/^ *//'
	echo "-- clawpower's log: Bluetooth retries (from 1 minute into a start where the firmware failed or stalled, or Restart Bluetooth), each step with its time, and fan tables"
	tail -n 50 /var/log/clawpower.log 2>/dev/null || echo "(no log yet)"
	echo "-- the shared chip: Wi-Fi driver resets and firmware errors this start (AirDrop uses the same chip as Bluetooth)"
	ioreg -lw0 2>/dev/null | grep -E '"AirportItlwm-(PcieFlrCount|FirmwareErrorCount|FirmwareErrorFirst[A-Za-z]*|FirmwareErrorDriver|AWDLSetupStage|CmdFirstTimeout)"' | sed 's/^[ |]*//' | cut -c1-200 | head -14
	echo "-- Wi-Fi resets and Bluetooth driver steps in one timeline (this start): the Bluetooth driver's own lines (IntelFirmware:),"
	echo "   the Wi-Fi driver's PCIe resets and failed firmware starts (itlwm:), ClawPad's hard resets, and the USB device 8087"
	log show --last boot --style compact --predicate 'process == "kernel" AND (eventMessage BEGINSWITH "IntelFirmware" OR eventMessage BEGINSWITH "itlwm: PCIe FLR" OR eventMessage BEGINSWITH "itlwm: firmware start failed" OR eventMessage BEGINSWITH "ClawCharge: Bluetooth" OR eventMessage CONTAINS "8087/" OR eventMessage CONTAINS "IOUSBHostDevice@14600000")' 2>/dev/null | cut -c1-240 | tail -150
	echo "-- other Bluetooth kexts this start (IntelBTPatcher, BlueToolFixup)"
	log show --last boot --style compact --predicate 'process == "kernel" AND (eventMessage CONTAINS[c] "IntelBTPatcher" OR eventMessage CONTAINS[c] "BlueToolFixup")' 2>/dev/null | cut -c1-240 | tail -40
	echo "-- the board's Bluetooth reset (SSDT-CLAWBT: methods 7 = BTRK, GBTR and the CNMT lock all there; GBTR 1 = line on) and Linux's inputs (HS06 _PRR, GLAI)"
	ioreg -lw0 -r -c ClawCharge 2>/dev/null | grep -E '"ClawBluetooth' | sed 's/^[ |]*//' | cut -c1-400
	echo "-- the radio link setting (DSBR) the board asks for: UefiCnvCommonDSBR (5 bytes: header, then the value: bit 0 enable, bits 4-7 value), the lock (GLUI: revision, status 1 locked); the driver's own line above says what it sent"
	for v in E65D8884-D4AF-4B20-8D03-772ECC3DA531:UefiCnvCommonDSBR 6C5BED75-0EE8-4D45-980B-4D8131BA84B5:UefiCnvCommonGLUI; do
		x=$(nvram -x "$v" 2>/dev/null | plutil -extract "$v" raw -o - - 2>/dev/null)
		[ -n "$x" ] && echo "$v: $(printf '%s' "$x" | base64 -D 2>/dev/null | xxd -p)" || echo "$v: none (or not readable from macOS)"
	done
	# what the board asks for beside what the driver sent at this start. Linux trusts the variable only when the lock reads
	# locked or test mode (GLUI, else GLAI on the port, which ClawPad.kext publishes from this build on); otherwise the
	# driver's default, enable 0 value 0. The update sets the driver's copy, reading the lock as the Mac then running has it.
	hx() { nvram -x "$1" 2>/dev/null | plutil -extract "$1" raw -o - - 2>/dev/null | base64 -D 2>/dev/null | xxd -p | tr -d '\n'; }
	dsbr=$(hx E65D8884-D4AF-4B20-8D03-772ECC3DA531:UefiCnvCommonDSBR); glui=$(hx 6C5BED75-0EE8-4D45-980B-4D8131BA84B5:UefiCnvCommonGLUI)
	lock=""; case $glui in 0001) lock="locked (GLUI)";; 0002) lock="test mode (GLUI)";; esac
	cc=$(ioreg -a -r -c ClawCharge 2>/dev/null)
	if [ -z "$lock" ] && [ "$(printf '%s' "$cc" | plutil -extract '0.ClawBluetoothAcpi.HS06 GLAI.0' raw -o - - 2>/dev/null)" = 0 ]; then
		for j in 1 2 3 4 5 6 7 8; do
			[ "$(printf '%s' "$cc" | plutil -extract "0.ClawBluetoothAcpi.HS06 GLAI.$j.0" raw -o - - 2>/dev/null)" = 18 ] || continue
			case $(printf '%s' "$cc" | plutil -extract "0.ClawBluetoothAcpi.HS06 GLAI.$j.1" raw -o - - 2>/dev/null) in
			1) lock="locked (GLAI)";; 2) lock="test mode (GLAI)";; esac
		done
	fi
	wen=0; wval=0
	if [ -z "$lock" ]; then why="the lock isn't readable as locked or test mode (GLUI ${glui:-none}, GLAI not found or not locked), so Linux would send the default"
	elif [ ${#dsbr} -ne 10 ]; then why="lock $lock, but the DSBR variable is ${dsbr:+not 5 bytes}${dsbr:-missing}, so Linux would send the default"
	else v=$(( 0x${dsbr:8:2}${dsbr:6:2}${dsbr:4:2}${dsbr:2:2} )); wen=$(( v & 1 )); wval=$(( (v >> 4) & 15 )); why="lock $lock, DSBR $dsbr"; fi
	sent=$(log show --last boot --style compact --predicate 'process == "kernel" AND eventMessage CONTAINS "Sending DSBR command"' 2>/dev/null | tail -1 | sed -n 's/.*enable=0x\([0-9a-fA-F]*\) value=0x\([0-9a-fA-F]*\).*/\1 \2/p')
	echo "-- DSBR: the board wants enable $wen value $(printf '0x%x' $wval) ($why)"
	if [ -z "$sent" ]; then echo "   the driver's line saying what it sent isn't in this start's log (its firmware load may have stopped before it)"
	else sen=$(( 0x${sent% *} )); sval=$(( 0x${sent#* } ))
		if [ $sen -eq $wen ] && [ $sval -eq $wval ]; then echo "   the driver sent the same at this start (enable $sen value $(printf '0x%x' $sval))"
		else echo "   DIFFERENT: the driver sent enable $sen value $(printf '0x%x' $sval) at this start, the board wants enable $wen value $(printf '0x%x' $wval).."; fi
	fi
	# the board's SSDT that defines BTRK and GBTR (the DSDT only calls them): as hex, for the next look at the reset
	i=0; ioreg -a -r -d1 -c AppleACPIPlatformExpert > /tmp/claw-acpi.$$ 2>/dev/null
	for k in SSDT $(seq -f 'SSDT-%g' 1 60); do
		x=$(plutil -extract "0.ACPI Tables.$k" raw -o - /tmp/claw-acpi.$$ 2>/dev/null) || continue
		[ -n "$x" ] || continue
		printf '%s' "$x" | base64 -D > /tmp/claw-ssdt.$$ 2>/dev/null || continue
		grep -q BTRK /tmp/claw-ssdt.$$ && grep -q GBTR /tmp/claw-ssdt.$$ || continue
		id=$(dd if=/tmp/claw-ssdt.$$ bs=1 skip=16 count=8 2>/dev/null | tr -cd 'A-Za-z0-9_')
		[ "$id" = CLAWBT ] && continue
		echo "board table $k ($id, $(wc -c < /tmp/claw-ssdt.$$ | tr -d ' ') bytes) has BTRK and GBTR: saved as acpi-$k-$id.hex"
		[ -n "${CLAW_REPORT_DIR:-}" ] && xxd -p /tmp/claw-ssdt.$$ > "$CLAW_REPORT_DIR/acpi-$k-$id.hex"; i=$((i + 1))
	done; rm -f /tmp/claw-ssdt.$$ /tmp/claw-acpi.$$; [ $i -gt 0 ] || echo "no board table with BTRK and GBTR found in ioreg"
	echo "-- bluetoothd: its first start this boot (errors), then how often it restarted"
	log show --last boot --style compact --predicate 'process == "bluetoothd" AND messageType IN {16, 17}' 2>/dev/null | grep -v "Disconnected from bluetoothd" > /tmp/clawbtd.$$
	head -60 /tmp/clawbtd.$$; echo "  ... $(grep -c 'Transport layer initialization failed' /tmp/clawbtd.$$) transport failures in all"; rm -f /tmp/clawbtd.$$
	echo; echo "== controller (MSI 0db0:1901): USB interfaces and their drivers, ClawPad, the mode switch, lights"
	ioreg -lw0 -r -c IOUSBHostDevice 2>/dev/null | awk '
		/\+-o /{ if (keep) print blk; blk=$0; keep=0; next }
		/"idVendor" = 3504|"VendorID" = 3504|"IOClass" = "(ClawPad|ClawPadMode|Xbox360ControllerClass|AppleUserHIDDevice|IOUSBHostHIDDevice)"/{ keep=1 }
		/"(bInterfaceNumber|bInterfaceClass|bcdDevice|PrimaryUsagePage|PrimaryUsage|ClawPad[A-Za-z]*|IOClass)" =/{ blk=blk "\n" $0 }
		END{ if (keep) print blk }' | cut -c1-160 | head -80
	echo "-- mode as the controller reports it (clawpad)"
	if [ -x /usr/local/bin/clawpad ]; then /usr/local/bin/clawpad 2>&1 & p=$!; ( sleep 10; kill $p 2>/dev/null ) & k=$!; wait $p; echo "(exit $?)"; kill $k 2>/dev/null
	else echo "clawpad not installed"; fi
	echo "-- M keys (function and mapping)"; [ -x /usr/local/bin/clawpad ] && tmo 10 /usr/local/bin/clawpad mkeys 2>&1 | head -3
	echo "-- controller driver (clawpad status: reads, input packets, last packet, pointer mode)"
	[ -x /usr/local/bin/clawpad ] && /usr/local/bin/clawpad status 2>&1 | head -30
	echo "-- interface 2 (ClawPadAux: its descriptors and packets)"
	ioreg -lw0 -r -c ClawPadAux 2>/dev/null | grep -E '"ClawPad' | cut -c1-2200
	echo "-- MSI WMI (ClawCharge: charge limit, the firmware's fan tables, temperatures and fan speeds; nothing here writes)"
	ioreg -lw0 -r -c ClawCharge 2>/dev/null | grep -E '"Claw(Charge|Fan|CPU)' | cut -c1-400
	[ -x /usr/local/bin/clawpower ] && /usr/local/bin/clawpower status 2>&1 | grep -E '^(fan|cpu_temp|charge)' | head -20
	echo "-- fingerprint (test): switch, ntidd, Touch ID for sudo, the driver's last lines (names left out)"
	[ -f /usr/local/share/claw/fingerprint-on ] && echo "fingerprint switch: on" || echo "fingerprint switch: off"
	pgrep -l ntidd 2>/dev/null | head -2; [ -x /usr/local/bin/ntidctl ] && tmo 10 /usr/local/bin/ntidctl status 2>&1 | head -20
	if [ -f /etc/pam.d/sudo_local ]; then echo "sudo_local: $(grep -c . /etc/pam.d/sudo_local) lines, ours: $([ -f /usr/local/share/claw/fingerprint-sudo-local ] && echo yes || echo no)"; grep -v '^#' /etc/pam.d/sudo_local | grep pam_; else echo "sudo_local: none (Touch ID for sudo off)"; fi
	for l in /var/log/ntidd.log /var/log/ntidd.err; do [ -f "$l" ] && { echo "-- $l"; tail -150 "$l" | sed -E 's/(name|label|user)[=:] *[^ ,]+/\1=<left out>/Ig'; }; done
	echo "-- fingerprint timeline: every line of ntidd, coreauthd, coreautha, biometrickitd, and of the app that asked (sudo and pam_tid, SecurityAgent, System Settings, LocalAuthentication) from 1 s before to 3 s after each match start, cancel, end, arming or grant (last 3 hours)"
	tmo 120 log show --last 3h --style compact --predicate 'process == "ntidd" OR process == "coreauthd" OR process == "coreautha" OR process == "biometrickitd" OR process == "sudo" OR process == "SecurityAgent" OR process == "authorizationhost" OR process == "System Settings" OR process == "LocalAuthenticationRemoteService" OR subsystem BEGINSWITH "com.apple.LocalAuthentication"' 2>/dev/null > /tmp/claw-fp-log.txt
	awk 'function sec(t,  a) { split(t, a, ":"); return a[1] * 3600 + a[2] * 60 + a[3] }
	     NR == FNR { if ($0 ~ /ntidd/ && $0 ~ /match start|match end|cancel op|match armed|match accepted|stale replies|reader reinit/) n[++k] = sec($2); next }
	     { if ($2 !~ /^[0-9][0-9]:/) next; s = sec($2); for (i = 1; i <= k; i++) if (s >= n[i] - 1 && s <= n[i] + 3) { print; break } }' /tmp/claw-fp-log.txt /tmp/claw-fp-log.txt | cut -c1-300 | sed -E 's/(name|label|user)[=:] *[^ ,]+/\1=<left out>/Ig' | tail -200
	rm -f /tmp/claw-fp-log.txt
	echo "-- front app and touches while a sign-in box was up (ClawKeyboard)"
	for f in /Users/*/Library/Logs/ClawKeyboard.log; do [ -f "$f" ] && grep -E 'front app:|sign-in box' "$f" | tail -60; done
	log show --last boot --style compact --predicate 'process == "ntidd" OR senderImagePath CONTAINS[c] "NativeTouchID" OR process == "biometrickitd" OR (process == "coreauthd" AND messageType IN {16, 17})' 2>/dev/null | grep -i -E 'match|grant|enrol|acm|keybag|gallery|template|cred|error|fail|session|stored|flash|timeout' | tail -40
	echo "-- ClawKeyboard log (menu choices, clawpad answers, controller as mouse)"
	for f in /Users/*/Library/Logs/ClawKeyboard.log; do [ -f "$f" ] && tail -40 "$f"; done
	echo "-- kernel log this start (ClawPad, USB HID drivers)"
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "ClawPad" OR eventMessage CONTAINS "ClawPad" OR eventMessage CONTAINS "IOUSBHostHIDDevice" OR eventMessage CONTAINS "AppleUserHIDDevice"' 2>/dev/null | tail -40
	echo; echo "== clock (the Claw started some times with the date months off)"
	date; date -u; sysctl -n kern.boottime
	systemsetup -getusingnetworktime 2>/dev/null; systemsetup -getnetworktimeserver 2>/dev/null
	log show --last boot --style compact --predicate 'process == "timed" OR (process == "kernel" AND eventMessage CONTAINS[c] "RTC")' 2>/dev/null | tail -25
	echo; echo "== audio"
	kx 'AppleALC|SimpleHDA|AppleHDA|VoodooHDA'
	ioreg -lw0 -r -n HDEF 2>/dev/null | grep -E '"layout-id"|"alc-layout-id"|"IOName"' | head -5
	system_profiler SPAudioDataType 2>/dev/null | head -30
	echo "-- Sound chip at each start (newest last; written about 3 minutes in)"
	tail -n 15 /usr/local/share/claw/starts.txt 2>/dev/null || echo "(no starts logged yet)"
	echo "-- the sound controller's start: HDEF busy time and power state; S0ixStandby's -s0ixd3 and the functions it put in D3hot"
	ioreg -r -n HDEF -d1 2>/dev/null | grep -o 'busy [0-9]* ([0-9]* ms)' | head -1
	ioreg -r -n HDEF -l -d1 2>/dev/null | grep '"IOPowerManagement"' | sed 's/^[ |]*//' | head -1
	case " $(sysctl -n kern.bootargs 2>/dev/null) " in *" -s0ixd3 "*) echo "-s0ixd3 on";; *) echo "-s0ixd3 off";; esac
	ioreg -lw0 2>/dev/null | grep -E '"(D3 devices|Version|HDA PCI power state)" = ' | grep -v CFBundle | sed 's/^[ |]*//' | cut -c1-600 | head -4
	echo "-- seconds from kernel start: first kernel lines about HDA (driver attach, codec probe)"
	b=$(sysctl -n kern.boottime | sed 's/.*{ sec = \([0-9]*\).*/\1/')
	log show --start "@$b" --end "@$((b + 240))" --style compact --predicate 'process == "kernel" AND eventMessage CONTAINS[c] "HDA"' 2>/dev/null | grep '^20' | head -8 | cut -c1-200
	echo "-- HDA: controller, codecs found (a missing codec means no sound), audio engines"
	ioreg -lw0 -r -c AppleHDAController 2>/dev/null | grep -E '^\+-o|"IOName"|CodecAddress|"IOHDACodec|"State' | head -12
	ioreg -lw0 -r -c IOHDACodecDevice 2>/dev/null | grep -E '^\+-o|"IOHDACodecVendorID"|"IOHDACodecAddress"|"IOHDACodecRevisionID"' | head -12 || true
	ioreg -lw0 -c IOAudioEngine 2>/dev/null | grep -E '^\+-o|"IOAudioEngineDescription"' | head -8
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "AppleHDA" OR senderImagePath CONTAINS[c] "AppleALC" OR senderImagePath CONTAINS[c] "SimpleHDA" OR eventMessage CONTAINS[c] "HDEF" OR eventMessage CONTAINS[c] "codec"' 2>/dev/null | tail -40
	echo; echo "== Wi-Fi (no network names)"
	kx 'itlwm|Airport'
	system_profiler SPAirPortDataType -detailLevel mini 2>/dev/null | grep -E 'Card Type|Firmware Version|Status:|Supported PHY|Country Code|MAC Address' | sed 's/\(MAC Address: *\).*/\1(hidden)/' | head -10
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "Airport" AND messageType IN {16, 17}' 2>/dev/null | tail -20
	echo "-- AirDrop: awdl0, the driver's AWDL lines, sharingd's errors"
	ifconfig awdl0 2>/dev/null | grep -E 'flags|status|inet6' | sed -E 's/([0-9a-f]{2}:){5}[0-9a-f]{2}/<address>/g' | head -4; [ -z "$(ifconfig awdl0 2>/dev/null)" ] && echo "no awdl0 interface"
	log show --last boot --style compact --predicate '(senderImagePath CONTAINS[c] "Airport" AND eventMessage CONTAINS[c] "awdl") OR (process == "sharingd" AND messageType IN {16, 17})' 2>/dev/null | tail -30
	# pf and the user-space network path ("pf" and 0: AirDrop's QUIC runs without pacing; OpenCore's
	# PowerTimeoutKernelPanic can cause it), and the driver's AirDrop queues (dropba=: receive sessions dropped when
	# the listener moved / DELBAs sent / renewed by the iPhone / given up)
	echo "pf / netagent: $(sysctl -n net.filter_state 2>/dev/null | tr '\n' ' ')/ $(sysctl -n net.link.generic.system.enable_netagent 2>/dev/null)"
	ioreg -lw0 2>/dev/null | grep -m1 -E '"AWDLQueues"' | sed -E 's/^[ |]*//; s/([0-9a-f]{2}:){5}[0-9a-f]{2}/<address>/g' | cut -c1-700
	ioreg -lw0 2>/dev/null | grep -E '"AWDL(Listener|ListenerPick|AdvertisedChanSeq|PeerChanSeq|ListenByChan|PeerSocialMap|RxUcChan44|RxUcChan149|RxUcChan6|RxUcData|DataRxUnicast|DataTxUnicast|BaRespSent|BaRespErr|MldTxBa)"' | sed -E 's/^[ |]*//; s/([0-9a-f]{2}:){5}[0-9a-f]{2}/<address>/g' | cut -c1-300 | head -20
	# AirDrop on the BE201 (wqhqq1/Airportitlwm-BE201, macOS 26.7.3) failed while the country stayed unset (ZZ / 0) and
	# worked once Wi-Fi off and on set it: the country now, the one logged at each start, the driver's country lines,
	# and the 5 GHz channels macOS lists (AirDrop listens on 44 or 149)
	echo "-- AirDrop: Wi-Fi country now, at each start, the driver's country lines, channels 44 and 149"
	system_profiler SPAirPortDataType 2>/dev/null | awk -F': *' '/Country Code:/ && !c {print "country now: " $2; c=1} /Supported Channels:/ && !s {print "supported channels: " $2; s=1} /AirDrop Channel:/ && !a {print "AirDrop channel: " $2; a=1} /Current Network Information:/ {n=1} n && /Channel:/ && !h {print "joined network channel: " $2; h=1}' | cut -c1-400
	echo "-- Wi-Fi country: what the driver told macOS and its three sources (firmware, macOS, joined network), each change with its time; the switch"
	ioreg -lw0 2>/dev/null | grep -m1 '"ItlwmCountry"' | sed 's/^[ |]*//'
	ioreg -lw0 2>/dev/null | grep -m1 '"ClawCountryTestMode"' | sed 's/^[ |]*//' || echo "country test mode: not used"
	case " $(sysctl -n kern.bootargs 2>/dev/null) " in *" itlwm_cc="*) echo "Wi-Fi country switch: on ($(sysctl -n kern.bootargs | tr ' ' '\n' | grep '^itlwm_cc='))";; *) echo "Wi-Fi country switch: off";; esac
	log show --last boot --style compact --predicate '(process == "kernel" AND eventMessage BEGINSWITH "itlwm: country") OR (process == "airportd" AND (eventMessage CONTAINS[c] "country" OR eventMessage CONTAINS[c] "awdl"))' 2>/dev/null | grep -v -i 'ssid' | sed -E "s/\"[^\"]*\"/\"<name>\"/g; s/'[^']*'/'<name>'/g" | cut -c1-220 | tail -60
	ioreg -lw0 2>/dev/null | grep -m1 '"ItlwmBssCountry"' | sed 's/^[ |]*/joined network'"'"'s country (driver): /' || echo "joined network's country (driver): none yet"
	grep -o 'start [0-9a-f]*\|wifi country [^,]*' /usr/local/share/claw/starts.txt 2>/dev/null | paste -d' ' - - | tail -5
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "Airport" AND (eventMessage CONTAINS[c] "country" OR eventMessage CONTAINS[c] "regdom" OR eventMessage CONTAINS[c] "IBSS")' 2>/dev/null | tail -12 | cut -c1-220
	echo; echo "== on-screen keyboard at login and on the lock screen (loginwindow accessibilitySettings), and the lock setting"
	/usr/libexec/PlistBuddy -c "Print :accessibilitySettings" /Library/Preferences/com.apple.loginwindow.plist 2>&1 | tr -s ' \n' ' ' | cut -c1-200; echo
	[ -f /usr/local/share/claw/login-keyboard-set ] && echo "turned on by Claw Update: $(cat /usr/local/share/claw/login-keyboard-set)"
	for f in /Users/*/Library/Logs/ClawKeyboard.log; do [ -f "$f" ] && grep 'lock-screen keyboard' "$f" | tail -12; done
	log show --last 3h --style compact --predicate 'process == "AssistiveControl" OR (process == "loginwindow" AND eventMessage CONTAINS[c] "lock")' 2>/dev/null | tail -12 | cut -c1-200
	echo; echo "== touch (VoodooI2C)"
	kx 'VoodooI2C|VoodooInput'
	ioreg -lw0 -r -c VoodooI2CHIDDevice 2>/dev/null | grep -E '^\+-o|"IOName"|"VendorID"|"ProductID"' | head -10
	log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "VoodooI2C"' 2>/dev/null | tail -30
	echo; echo "== battery"
	pmset -g batt 2>/dev/null
	ioreg -lw0 -r -c AppleSmartBattery 2>/dev/null | grep -E '"(CurrentCapacity|MaxCapacity|DesignCapacity|CycleCount|IsCharging|ExternalConnected|Voltage|InstantAmperage|Temperature)" =' | head -12
	kx 'SMCBattery|ECEnabler|VirtualSMC'
	# the firmware's own figures (ClawCharge reads _BIF and the EC's battery bytes; model and serial left out):
	# _BIF = unit, design capacity, full charge, technology, design voltage, warning, low, granularity 1 and 2, type, OEM
	ioreg -lw0 -r -c ClawCharge 2>/dev/null | grep -E '"ClawBattery(BIF|EC)"' | sed 's/^[ |]*//'
	echo; echo "== sleep"
	pmset -g 2>/dev/null | head -30
	pmset -g log 2>/dev/null | grep -E ' (Sleep|Wake|DarkWake|Start|Shutdown) ' | tail -20
	echo; echo "== kernel log (USB)"; log show --last boot --style compact --predicate 'senderImagePath CONTAINS[c] "usb" OR eventMessage CONTAINS[c] "xhci"' 2>/dev/null | tail -200
	# last: it reads more of the log than the rest, and a slow one must not cut the sections above
	echo; echo "== previous shutdown cause (5 = normal Shut down), last 24 hours"
	tmo 60 log show --last 24h --style compact --predicate 'eventMessage CONTAINS "Previous shutdown cause"' 2>/dev/null | tail -5
} > "$out" 2>&1
echo "USB report saved to $out"
echo
echo "---- summary (a photo of this is enough) ----"
uname -r
kx 'xhci|utb|clawpad|USBToolBox'
echo "-- controllers:"
ioreg -lw0 -r -c AppleUSBXHCI 2>/dev/null | grep -E '^\+-o' | sed 's/ *<.*//' | cut -c1-70
echo "-- ports and devices on them:"
ioreg -r -c AppleUSBHostPort -d 2 -w0 2>/dev/null | grep -E '\+-o' | sed 's/ *<class \([A-Za-z0-9]*\).*/  \1/' | cut -c1-90 | head -30
