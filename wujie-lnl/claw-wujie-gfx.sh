#!/bin/bash
# SPDX-License-Identifier: MIT
# claw-wujie-gfx.sh: Arc 140V graphics for the Wujie-based Claw EFI (wujie-lnl), run in macOS on the MSI Claw 8 AI+.
# Run from the claw-gfx folder on the USB stick (Make-ClawMacUSB.ps1 -Variant wujie puts it there).
#
#   sudo ./claw-wujie-gfx.sh status            what is installed, which EFI mode is set
#   sudo ./claw-wujie-gfx.sh install           /Library: IntelXeFB, NMXAccel, NMXAGDC, the Metal/Vulkan user space,
#                                              /usr/local/bin/clawpad (controller mode switch),
#                                              /Applications/ClawKeyboard.app (on-screen keyboard, starts at login),
#                                              HiDPI modes for the panel, flash-drive/stability settings (no Spotlight
#                                              index, no sleep image or sleep, no Time Machine, less transparency);
#                                              rebuilds the Auxiliary Kernel Collection; EFI -> "display"
#   sudo ./claw-wujie-gfx.sh install --accel   the same, EFI -> "accel" straight away
#   sudo ./claw-wujie-gfx.sh install --keep-mode   the same, EFI mode left as it is (unless it is safe)
#   sudo ./claw-wujie-gfx.sh mode safe|display|accel
#   sudo ./claw-wujie-gfx.sh ladder start      the Accel test: tries several Accel settings over restarts by itself
#   ./claw-wujie-gfx.sh gfx-current           exit 0 when the installed graphics part is the stick's
#   sudo ./claw-wujie-gfx.sh tools             newer clawpad and ClawKeyboard from the stick (nothing if up to date)
#   sudo ./claw-wujie-gfx.sh reports           a boot job that saves the USB and graphics reports to CLAWMAC/reports
#   sudo ./claw-wujie-gfx.sh uninstall         removes the /Library part, EFI -> "safe"
#   --efi <diskXsY | /Volumes/...>             the EFI to edit (default: the one OpenCore booted from)
#
# Modes (EFI/OC/ClawModes.txt): safe = GOP display, IntelXe off (the installer's mode); display = IntelXe + IntelXeFB,
# no Metal; accel = the Wujie 14 graphics boot-args (Metal 3). Black screen: boot Windows and run
# Make-ClawMacUSB.bat -SetMode safe, or boot macOS in safe mode (-x skips /Library/Extensions).
# Install steps follow H3C-MegaBook-Hackintosh scripts/arc130v/install_lnl_ui.sh.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
APPLE=7C436110-AB2A-4BBB-A880-FE41995C9F82
PB=/usr/libexec/PlistBuddy     # reads; writes go through plutil -replace (values with spaces)
KEXTS="IntelXeFB.kext NMXAccel.kext NMXAGDC.kext"
EFIARG=""; ACCEL=no; KEEP=no
CMD=${1:-status}; shift || true
MODE=""
if [ "$CMD" = mode ]; then MODE=${1:-}; shift || true; fi
MODE_ARG=""; if [ "$CMD" = ladder ]; then MODE_ARG=${1:-start}; shift || true; fi
GFXN_DIR=""; [ "$CMD" = gfx-next ] && [ "${1:-}" = install ] && GFXN_DIR=${2:-}
POS=""; case $CMD in apply-update|efi-restore|airdrop|wificc|safari-wk|fingerprint|sdcard|backup|restore-backup|bootlog|screen2|reclaim|gfx-next|reports-zip|airdrop-record) case ${1:-} in --*|"") ;; *) POS=$1; shift;; esac;; esac
[ "$CMD" = gfx-next ] && [ "$POS" = install ] && [ -n "$GFXN_DIR" ] && shift
while [ $# -gt 0 ]; do case $1 in --efi) EFIARG=${2:-}; shift 2;; --accel) ACCEL=yes; shift;; --keep-mode) KEEP=yes; shift;;
	*) echo "unknown argument $1"; exit 2;; esac; done

ok()   { printf '  ok    %s\n' "$*"; }
warn() { printf '  warn  %s\n' "$*"; }
bad()  { printf '  FAIL  %s\n' "$*"; }
die()  { printf '  FAIL  %s\n' "$*"; exit 1; }

[ "$(uname -s)" = Darwin ] || die "run this on macOS on the Claw"
need_root() { [ "$(id -u)" = 0 ] || die "run with sudo"; }

# ---- the partition OpenCore booted from (as tools/claw-intelxe.sh; the stick's FAT32 partition counts too)
efi_dev() {
	if [ -n "$EFIARG" ]; then
		case $EFIARG in /Volumes/*) diskutil info "$EFIARG" 2>/dev/null | awk -F': *' '/Device Identifier/{print $2; exit}';;
		*) echo "${EFIARG#/dev/}";; esac
		return
	fi
	local bp uuid d
	bp=$(nvram 4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102:boot-path 2>/dev/null | cut -f2-)
	uuid=$(printf '%s' "$bp" | sed -n 's/.*GPT,\([0-9A-Fa-f-]\{36\}\).*/\1/p' | tr a-f A-F)
	[ -n "$uuid" ] || return 1
	for d in $(diskutil list 2>/dev/null | awk '/(EFI|Microsoft Basic Data|DOS_FAT_32|Windows_FAT_32)/{print $NF}'); do
		[ "$(diskutil info "$d" 2>/dev/null | awk -F': *' '/Disk \/ Partition UUID/{print toupper($2); exit}')" = "$uuid" ] && { echo "$d"; return; }
	done
	return 1
}
MNT=""; MOUNTED_HERE=no
efi_mend() {   # a power cut between the two renames of a staged update or restore: put a checked copy in place
	[ -d "$MNT/EFI/OC" ] && return 0
	local c; for c in OC.new OC.restoring; do
		[ -f "$MNT/EFI/$c/.claw-checked" ] && mv "$MNT/EFI/$c" "$MNT/EFI/OC" && { rm -f "$MNT/EFI/OC/.claw-checked"; warn "EFI/OC put back from the checked $c"; return 0; }
	done
	[ -d "$MNT/EFI/OC.old" ] && mv "$MNT/EFI/OC.old" "$MNT/EFI/OC" && warn "EFI/OC put back from OC.old"
	true
}
efi_mount() {
	if [ -n "${CLAW_EFI_DIR:-}" ]; then MNT=$CLAW_EFI_DIR; efi_mend; [ -f "$MNT/EFI/OC/ClawModes.txt" ] || die "$MNT: no EFI/OC/ClawModes.txt"; return 0; fi   # tests
	local d; d=$(efi_dev) || die "cannot tell which partition OpenCore booted from: pass --efi diskXsY (diskutil list)"
	MNT=$(diskutil info "$d" 2>/dev/null | awk -F': *' '/Mount Point/{print $2; exit}')
	if [ -z "$MNT" ]; then diskutil mount "$d" >/dev/null || die "diskutil mount $d failed"; MOUNTED_HERE=yes
		MNT=$(diskutil info "$d" | awk -F': *' '/Mount Point/{print $2; exit}'); fi
	efi_mend
	[ -f "$MNT/EFI/OC/config.plist" ] || die "$d ($MNT) has no EFI/OC/config.plist"
	[ -f "$MNT/EFI/OC/ClawModes.txt" ] || die "$MNT/EFI/OC/ClawModes.txt missing: not a wujie-lnl EFI"
	ok "EFI $d at $MNT"
}
efi_unmount() { [ "$MOUNTED_HERE" = yes ] && diskutil unmount "$MNT" >/dev/null 2>&1; true; }
OCN=OC   # the OpenCore folder that CFG, modes_get and modes_set work on (OC.new while an update is staged)
CFG() { printf '%s' "$MNT/EFI/$OCN/config.plist"; }
modes_get() { sed -n "s/^$1=//p" "$MNT/EFI/$OCN/ClawModes.txt" | tr -d '\r' | tail -1; }   # last line wins (extra= may be appended)
find_idx() { # array key value -> index of the first dict in array whose key equals value
	local i=0 v
	while v=$($PB -c "Print :$1:$i:$2" "$(CFG)" 2>/dev/null); do
		[ "$v" = "$3" ] && { echo $i; return 0; }
		i=$((i + 1))
	done
	return 1
}
mode_of() {
	local ba m; ba=$($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)" 2>/dev/null)
	ba=$(echo $ba)
	if [ -n "$(modes_get screen2)" ]; then   # the USB-C screen switch's additions (accel only) aren't a hand edit
		ba=" $ba "; ba=${ba// -intelxefb_pipeb / }; ba=${ba// clawscreen2=1 / }; ba=${ba// nmxheads=2 / nmxheads=1 }; ba=$(echo $ba)
	fi
	for m in safe display accel; do   # set_mode writes base + mode + extra (Wi-Fi and sound options)
		[ "$ba" = "$(echo $(modes_get base) $(modes_get $m) $(modes_get extra))" ] && { echo $m; return; }
		[ "$ba" = "$(echo $(modes_get base) $(modes_get $m))" ] && { echo $m; return; }
	done
	echo "custom (boot-args edited by hand)"
}
set_mode() { # safe|display|accel
	local m=$1 ba line k modes i on
	case $m in safe|display|accel) ;; *) die "mode safe|display|accel";; esac
	cp "$(CFG)" "$(CFG).bak-$(date +%Y%m%d-%H%M%S)" && ok "backup $(CFG).bak-*"
	ba="$(modes_get base) $(modes_get "$m") $(modes_get extra)"; ba=$(echo $ba)   # echo: one space between words
	# Accel test start: no debug=0x100, which keeps a panic on screen. Without it a panic on a test start or its restart
	# restarts the Claw, and the test carries on instead of stopping on the panic text.
	case " $ba " in *" clawladder="*) ba=" $ba "; ba=${ba// debug=0x100 / }; ba=$(echo $ba);; esac
	# USB-C screen (test, accel only): the second framebuffer and two NMXAccel heads; "try" carries clawscreen2=1, which
	# the start-up check reads to keep it or turn it off again. Windows' Apply doesn't know the key, so it drops it.
	local s2; s2=$(modes_get screen2)
	if [ "$m" = accel ] && { [ "$s2" = try ] || [ "$s2" = on ]; }; then
		ba=" $ba "; ba=${ba// nmxheads=1 / nmxheads=2 }; ba=$(echo $ba)
		case " $ba " in *" nmxheads=2 "*) ;; *) ba="$ba nmxheads=2";; esac
		ba="$ba -intelxefb_pipeb"; [ "$s2" = try ] && ba="$ba clawscreen2=1"
	fi
	plutil -replace "NVRAM.Add.$APPLE.boot-args" -string "$ba" "$(CFG)" || die "could not set boot-args"
	while IFS= read -r line; do
		line=${line%$'\r'}; k=${line%%=*}; k=${k#kext.}; modes=${line#*=}
		i=$(find_idx Kernel:Add BundlePath "$k") || die "no Kernel > Add entry for $k"
		on=false; case ",$modes," in *",$m,"*) on=true;; esac
		plutil -replace "Kernel.Add.$i.Enabled" -bool "$on" "$(CFG)" || die "could not set $k Enabled"
		ok "$k Enabled=$on"
	done < <(grep '^kext\.' "$MNT/EFI/$OCN/ClawModes.txt")
	[ -n "${CLAW_EFI_DIR:-}" ] || [ "$OCN" != OC ] || nvram boot-args="$ba" 2>/dev/null || true   # OpenCore writes the config's value again at the next boot
	ok "EFI mode $m (boot-args: $ba)"
}

gpu_check() {
	local pci; pci=$(ioreg -r -c IOPCIDevice -l 2>/dev/null || true)
	if [[ "$pci" == *'"device-id" = <a0640000>'* ]]; then ok "Arc 140V (8086:64a0) on the PCI bus"
	else bad "no Arc 140V (8086:64a0) found"; fi
}
csr_check() {
	case "$(csrutil status 2>/dev/null)" in *enabled.*) warn "SIP is enabled: the EFI sets csr-active-config 0x803; reset NVRAM from the OpenCore picker";;
		*) ok "SIP relaxed (csr-active-config from the EFI)";; esac
}

status() {
	gpu_check; csr_check
	local k; for k in $KEXTS; do
		if [ -d "/Library/Extensions/$k" ]; then ok "/Library/Extensions/$k $(defaults read "/Library/Extensions/$k/Contents/Info" CFBundleVersion 2>/dev/null)"
		else warn "/Library/Extensions/$k not installed"; fi
	done
	if [ -f /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS/air-runtime/libLLVM.dylib ]; then ok "Metal user space in /Library/GPUBundles"
	else warn "no /Library/GPUBundles/NVMTLDriverLib.bundle"; fi
	kextstat 2>/dev/null | grep -E "IntelXe|NMXA" | awk '{print "  loaded", $6, $7}'
	sysctl debug.intelxe.state 2>/dev/null | sed 's/^/  /'
	case "$(nvram boot-args 2>/dev/null)" in *-intelxe_allow_lnl*) ok "IntelXe allowed on Lunar Lake this boot";; *) warn "no -intelxe_allow_lnl this boot (safe mode)";; esac
	devices_check
	efi_mount; echo "        EFI mode: $(mode_of)"; efi_unmount
}

devices_check() {   # the Claw's other parts, as macOS sees them this boot
	local io; io=$(ioreg -l -w0 2>/dev/null)
	if grep -q VoodooI2CTouchscreenHIDEventDriver <<<"$io"; then ok "touchscreen (VoodooI2C touchscreen driver attached)"
	elif grep -q VoodooI2CHIDDevice <<<"$io"; then warn "touch: an I2C HID device is attached, but not as a touchscreen"
	else warn "touchscreen: no I2C HID device attached (send CLAW-REPORT.txt and: ioreg -lw0 -c VoodooI2CController)"; fi
	if kextstat 2>/dev/null | grep -q AirportItlwm; then ok "Wi-Fi driver loaded (AirportItlwm)"
	else warn "Wi-Fi driver not loaded (ClawMacSetup: tick Wi-Fi firmware 92, Apply to drive)"; fi
	if grep -q '"Product" = "Xbox 360 Wired Controller (MSI Claw)"' <<<"$io"; then ok "controller (ClawPad, Xbox 360)"
	else warn "controller: ClawPad not attached (try: clawpad xinput)"; fi
	if pgrep -qx ClawKeyboard; then ok "on-screen keyboard running"
	elif [ -d /Applications/ClawKeyboard.app ]; then warn "on-screen keyboard installed but not running (log out and in)"
	else warn "on-screen keyboard not installed"; fi
	if system_profiler SPAudioDataType 2>/dev/null | grep -q "Output Source"; then ok "audio output device present"
	else warn "no audio output device"; fi
}

aux_kc() {
	local KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc LOG=/tmp/claw-auxkc.log
	local KA=(--allow-missing-kdk); [ -f /System/Library/Kernels/kernel ] && KA+=(--kernel /System/Library/Kernels/kernel)
	if kmutil create -n aux --volume-root / "${KA[@]}" -B /System/Library/KernelCollections/BootKernelExtensions.kc \
		-S /System/Library/KernelCollections/SystemKernelExtensions.kc --repository /Library/Extensions -A "$KC.new" -z >"$LOG" 2>&1 \
		&& [ -s "$KC.new" ]; then
		mv -f "$KC.new" "$KC"; ok "rebuilt $KC"
	else
		rm -f "$KC.new"; cat "$LOG"; return 1
	fi
}

TOOLS_STAMP=/usr/local/share/claw/tools.sha
gfx_sum() { cat "$HERE/SOURCES.txt" "$HERE/claw-wujie-gfx.sh" 2>/dev/null | shasum -a 256 | cut -d' ' -f1; }
tools_sum() { cat "$HERE/clawpad" "$HERE/clawbright" "$HERE/clawpower" "$HERE/claw-wujie-gfx.sh" "$HERE/safari-wk.sh" "$HERE/ClawKeyboard.app/Contents/MacOS/ClawKeyboard" "$HERE/ClawUpdate.app/Contents/MacOS/ClawUpdate" "$HERE/../graphics-report.command" "$HERE/../usb-report.command" 2>/dev/null | shasum -a 256 | cut -d' ' -f1; }
# The on-screen keyboard on the login screen (the Claw has no keyboard): macOS's own Accessibility Keyboard, the switch
# in Lock Screen > Accessibility Options (loginwindow's accessibilitySettings:
# virtualKeyboardOnOff, AssistiveControlType 2), as login-keyboard.command sets it from Recovery. Only that key is
# added; the other loginwindow settings, his password setting and his own keyboard settings stay as they are. Nothing
# is typed or stored by us. Turned off in Lock Screen > Accessibility Options, it stays off. This setting alone shows
# nothing on the lock screen after sleep: ClawKeyboard turns the keyboard on there (LockKeyboard).
LW=${CLAW_LOGINWINDOW:-/Library/Preferences/com.apple.loginwindow.plist}
login_keyboard() {
	local on t
	on=$($PB -c "Print :accessibilitySettings:virtualKeyboardOnOff" "$LW" 2>/dev/null)
	t=$($PB -c "Print :accessibilitySettings:AssistiveControlType" "$LW" 2>/dev/null)
	[ "$on" = true ] && [ "$t" = 2 ] && { ok "on-screen keyboard on the login screen: on"; return 0; }
	# he turned it off himself after we set it once: left off
	[ -f /usr/local/share/claw/login-keyboard-set ] && [ -n "$on" ] && { ok "on-screen keyboard on the login screen: off (Lock Screen > Accessibility Options)"; return 0; }
	[ -f "$LW" ] || { mkdir -p "$(dirname "$LW")"; plutil -create xml1 "$LW" 2>/dev/null || printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict/></plist>\n' > "$LW"; }
	$PB -c "Print :accessibilitySettings" "$LW" >/dev/null 2>&1 || $PB -c "Add :accessibilitySettings dict" "$LW" || { warn "on-screen keyboard on the login screen: could not change $LW"; return 1; }
	$PB -c "Delete :accessibilitySettings:virtualKeyboardOnOff" -c "Delete :accessibilitySettings:AssistiveControlType" "$LW" >/dev/null 2>&1
	$PB -c "Add :accessibilitySettings:virtualKeyboardOnOff bool true" -c "Add :accessibilitySettings:AssistiveControlType integer 2" "$LW" \
		|| { warn "on-screen keyboard on the login screen: could not change $LW"; return 1; }
	chown 0:0 "$LW" 2>/dev/null; chmod 644 "$LW" 2>/dev/null
	mkdir -p /usr/local/share/claw; date '+%Y-%m-%d %H:%M:%S' > /usr/local/share/claw/login-keyboard-set
	ok "on-screen keyboard on the login screen: turned on (Lock Screen > Accessibility Options; from the next start)"
}
install_tools() {   # clawpad + ClawKeyboard + the report job; without "force" only when the stick has newer ones than the last install
	local sum; sum=$(tools_sum)
	fix_modes; [ -d /Library/GPUBundles/NVMTLDriverLib.bundle ] && { gfx_readable || true; }
	login_keyboard || true
	if [ "${1:-}" != force ] && [ -f "$TOOLS_STAMP" ] && [ "$(cat "$TOOLS_STAMP")" = "$sum" ]; then
		ok "controller tool and on-screen keyboard up to date"; return 0
	fi
	if [ -f "$HERE/clawpad" ]; then
		mkdir -p /usr/local/bin
		install -o root -g wheel -m 755 "$HERE/clawpad" /usr/local/bin/clawpad
		xattr -c /usr/local/bin/clawpad 2>/dev/null || true
		/usr/bin/codesign -f -s - /usr/local/bin/clawpad >/dev/null 2>&1 || true
		ok "/usr/local/bin/clawpad (controller mode: clawpad xinput|desktop|toggle)"
	fi
	local fail=0
	install_keyboard || fail=1
	install_updater || fail=1
	install_brightness
	install_power
	install_safariwk
	install_reports
	[ "${1:-}" = force ] || warn "if the on-screen keyboard stops typing: Privacy & Security > Accessibility, turn ClawKeyboard off and on"
	[ $fail = 0 ] || { warn "not every app was installed (above): run Claw Setup on CLAWMAC"; return 1; }   # stamp left old: tried again next time
	mkdir -p "$(dirname "$TOOLS_STAMP")"; echo "$sum" > "$TOOLS_STAMP"
}

# an app in /Applications replaced whole or not at all: copied next to it first, then two renames. macOS's App
# Management protection can refuse the renames when an app (not Terminal) runs this; the old app then stays.
app_swap() {   # <new app> <installed app>
	local src=$1 A=$2
	rm -rf "$A.new" "$A.old"
	ditto "$src" "$A.new" || { rm -rf "$A.new"; warn "could not copy $(basename "$A")"; return 1; }
	if [ -e "$A" ]; then
		mv "$A" "$A.old" 2>/dev/null || { rm -rf "$A.new"; warn "$(basename "$A") not replaced: macOS refused (Privacy & Security > App Management, or run Claw Setup in Terminal)"; return 1; }
	fi
	mv "$A.new" "$A" || { mv "$A.old" "$A" 2>/dev/null; warn "$(basename "$A") not replaced; the old one stays"; return 1; }
	rm -rf "$A.old"
}
BR_DAEMON=/Library/LaunchDaemons/com.claw.brightness.plist
install_brightness() {   # clawbright follow: the panel's PWM duty follows macOS's brightness level (see clawbright.c)
	[ -f "$HERE/clawbright" ] || return 0
	launchctl bootout system/com.claw.brightness >/dev/null 2>&1
	install -o root -g wheel -m 755 "$HERE/clawbright" /usr/local/bin/clawbright
	xattr -c /usr/local/bin/clawbright 2>/dev/null || true; /usr/bin/codesign -f -s - /usr/local/bin/clawbright >/dev/null 2>&1 || true
	cat > "$BR_DAEMON" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.claw.brightness</string>
<key>ProgramArguments</key><array><string>/usr/local/bin/clawbright</string><string>follow</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>10</integer>
<key>ProcessType</key><string>Background</string>
</dict></plist>
PL
	chown root:wheel "$BR_DAEMON"; chmod 644 "$BR_DAEMON"
	launchctl bootstrap system "$BR_DAEMON" >/dev/null 2>&1 || true
	ok "/usr/local/bin/clawbright (screen brightness: the Displays slider and ClawKeyboard set the panel's PWM)"
}
PW_DAEMON=/Library/LaunchDaemons/com.claw.power.plist
install_power() {   # clawpower follow: power limit and speed mode through HybridPM's sysctls (see clawpower.c)
	[ -f "$HERE/clawpower" ] || return 0
	launchctl bootout system/com.claw.power >/dev/null 2>&1
	install -o root -g wheel -m 755 "$HERE/clawpower" /usr/local/bin/clawpower
	xattr -c /usr/local/bin/clawpower 2>/dev/null || true; /usr/bin/codesign -f -s - /usr/local/bin/clawpower >/dev/null 2>&1 || true
	cat > "$PW_DAEMON" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.claw.power</string>
<key>ProgramArguments</key><array><string>/usr/local/bin/clawpower</string><string>follow</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>10</integer>
<key>ProcessType</key><string>Background</string>
<key>StandardErrorPath</key><string>/var/log/clawpower.log</string>
</dict></plist>
PL
	chown root:wheel "$PW_DAEMON"; chmod 644 "$PW_DAEMON"
	launchctl bootstrap system "$PW_DAEMON" >/dev/null 2>&1 || true
	ok "/usr/local/bin/clawpower (power limit and speed mode from the ClawKeyboard menu; firmware values after a restart)"
}
# Safari graphics (safari-wk.sh, see there): its helper, run by launchd at every start. It does nothing while the
# switch is off (the default); turning it on is his own step in Claw Update, after the Safari Technology Preview test.
WK_DAEMON=/Library/LaunchDaemons/com.claw.safariwk.plist
WK_BIN=/usr/local/libexec/claw-safari-wk
install_safariwk() {
	[ -f "$HERE/safari-wk.sh" ] || return 0
	if [ -f "$WK_DAEMON" ] && cmp -s "$HERE/safari-wk.sh" "$WK_BIN"; then return 0; fi
	# the running helper first stops (its TERM marks the start shut-down; a mount of ours stays and the new one keeps it)
	launchctl bootout system/com.claw.safariwk >/dev/null 2>&1
	local i; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do launchctl print system/com.claw.safariwk >/dev/null 2>&1 || break; sleep 1; done
	mkdir -p /usr/local/libexec; install -o root -g wheel -m 755 "$HERE/safari-wk.sh" "$WK_BIN"
	cat > "$WK_DAEMON" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.claw.safariwk</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>$WK_BIN</string><string>daemon</string></array>
<key>RunAtLoad</key><true/><key>ExitTimeOut</key><integer>10</integer>
<key>ProcessType</key><string>Background</string>
</dict></plist>
PL
	chown root:wheel "$WK_DAEMON"; chmod 644 "$WK_DAEMON"
	launchctl bootstrap system "$WK_DAEMON" >/dev/null 2>&1 || { sleep 3; launchctl bootstrap system "$WK_DAEMON" >/dev/null 2>&1; } || warn "the Safari graphics helper didn't start: it starts at the next restart"
	ok "Safari graphics helper (off until you turn it on in Claw Update, after the Safari Technology Preview test)"
}
safariwk() {   # test|on|off|status
	case $1 in test|on|off|status) ;; *) die "safari-wk test|on|off|status";; esac
	[ -f "$HERE/safari-wk.sh" ] || die "no safari-wk.sh in claw-gfx: install the update first"
	[ "$1" = status ] || { need_root; install_safariwk; }
	CLAW_CLAWMAC="$CLAWMAC_ROOT" bash "$( [ -f "$WK_BIN" ] && cmp -s "$HERE/safari-wk.sh" "$WK_BIN" && echo "$WK_BIN" || echo "$HERE/safari-wk.sh")" "$1"
}
install_updater() {   # Claw Update.app in Applications: updates this drive from macOS (see ClawUpdate.app on CLAWMAC)
	[ -d "$HERE/ClawUpdate.app" ] || return 0
	local A="/Applications/Claw Update.app"
	app_swap "$HERE/ClawUpdate.app" "$A" || return 1
	xattr -cr "$A" 2>/dev/null || true
	chown -R root:wheel "$A"; open_modes "$A"
	/usr/bin/codesign -f -s - -r='designated => identifier "io.github.mohamedt1996.clawupdate"' "$A" >/dev/null 2>&1 || warn "codesign Claw Update.app"
	ok "/Applications/Claw Update.app (updates this drive from macOS)"
}
KB_AGENT=/Library/LaunchAgents/io.github.mohamedt1996.clawkeyboard.plist
console_uid() { stat -f %u /dev/console 2>/dev/null; }
# Files copied from CLAWMAC (FAT32) come out owner-only (drwx------: macOS 26 mounts FAT through FSKit with mode 700).
# Owned by root, other users then cannot read them: WindowServer runs as _windowserver (uid 88) and logged "Cannot
# find executable for CFBundle NVMTLDriverLib.bundle" on every Accel start, so it had no Metal device and CoreDisplay
# asserted (his Dec 26 Accel test); a user-run ClawKeyboard.app would fail the same way. Everyone reads, root writes.
open_modes() { chmod -R u+rwX,go+rX,go-w "$@" 2>/dev/null; }
GFX_READ="/Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/nvmtl /Library/GPUBundles/nvmtl-allow.txt /Applications/ClawKeyboard.app"
fix_modes() {   # what is installed already (an install from an older build): readable for WindowServer and the user
	local p; for p in $GFX_READ; do [ -e "$p" ] && open_modes "$p"; done; true
}
gfx_readable() {   # as WindowServer's own user: can it open the Metal driver bundle and its executable?
	local B=/Library/GPUBundles/NVMTLDriverLib.bundle f bad=0
	for f in "$B/Contents/Info.plist" "$B/Contents/MacOS/NVMTLDriver" "$B/Contents/MacOS/air-runtime/libLLVM.dylib"; do
		if ! sudo -u _windowserver /bin/test -r "$f"; then warn "_windowserver cannot read $f ($(ls -ld "$f" 2>&1 | cut -c1-11))"; bad=1; fi
	done
	[ $bad = 0 ] && ok "WindowServer's user can read the Metal driver"
	return $bad
}
install_keyboard() {
	[ -d "$HERE/ClawKeyboard.app" ] || { warn "ClawKeyboard.app not on the stick: no on-screen keyboard"; return 0; }
	echo "== On-screen keyboard"
	local u A=/Applications/ClawKeyboard.app new old stale=no
	u=$(console_uid)
	new=$(shasum -a 256 < "$HERE/ClawKeyboard.app/Contents/MacOS/ClawKeyboard" | cut -c1-64)
	old=$(cat /usr/local/share/claw/keyboard.sha 2>/dev/null)   # the stick's binary at the last install (the installed one is re-signed)
	[ -d "$A" ] || old=""
	# Accessibility (typing) is tied to the app's signature. Builds before 2026-12-26 were signed so that every
	# update looked like a new app: the switch stayed on and typing did nothing. This build signs with a fixed
	# requirement (identifier only); an app replaced over an old-style one gets its stale entry cleared once.
	if [ -d "$A" ] && ! codesign -d -r- "$A" 2>&1 | grep -q 'designated => identifier "io.github.mohamedt1996.clawkeyboard"'; then stale=yes; fi
	if [ "$new" != "$old" ] || [ $stale = yes ]; then
		[ -n "$u" ] && [ "$u" != 0 ] && launchctl bootout "gui/$u" "$KB_AGENT" >/dev/null 2>&1
		app_swap "$HERE/ClawKeyboard.app" "$A" || return 1
		xattr -cr "$A" 2>/dev/null || true
		chown -R root:wheel "$A"
		open_modes "$A"
		/usr/bin/codesign -f -s - -r='designated => identifier "io.github.mohamedt1996.clawkeyboard"' "$A" >/dev/null 2>&1 || warn "codesign ClawKeyboard.app"
		mkdir -p /usr/local/share/claw; echo "$new" > /usr/local/share/claw/keyboard.sha
		if [ $stale = yes ]; then tccutil reset Accessibility io.github.mohamedt1996.clawkeyboard >/dev/null 2>&1 || true
			warn "ClawKeyboard: turn it on once more in Privacy & Security > Accessibility (it asks when it starts); later updates keep it"; fi
	else
		open_modes "$A"; ok "ClawKeyboard.app unchanged (typing permission kept)"
	fi
	cat > "$KB_AGENT" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>io.github.mohamedt1996.clawkeyboard</string>
<key>ProgramArguments</key><array><string>/Applications/ClawKeyboard.app/Contents/MacOS/ClawKeyboard</string></array>
<key>RunAtLoad</key><true/>
<key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
PL
	chown root:wheel "$KB_AGENT"; chmod 644 "$KB_AGENT"
	[ -n "$u" ] && [ "$u" != 0 ] && launchctl bootstrap "gui/$u" "$KB_AGENT" >/dev/null 2>&1
	ok "/Applications/ClawKeyboard.app (starts at login; menu bar icon ⌨)"
}
uninstall_keyboard() {
	local u; u=$(console_uid)
	[ -f "$KB_AGENT" ] && [ -n "$u" ] && launchctl bootout "gui/$u" "$KB_AGENT" >/dev/null 2>&1
	rm -rf /Applications/ClawKeyboard.app "$KB_AGENT"; rm -f "$TOOLS_STAMP"
}

OVR=/Library/Displays/Contents/Resources/Overrides
install_display() {   # HiDPI "looks like" modes for the Claw's panel (Displays settings > Larger Text)
	[ -d "$HERE/Displays" ] || return 0
	echo "== Display"
	mkdir -p "$OVR"
	local d; for d in "$HERE/Displays"/DisplayVendorID-*; do
		mkdir -p "$OVR/$(basename "$d")"
		cp "$d"/DisplayProductID-* "$OVR/$(basename "$d")/"
		chmod 644 "$OVR/$(basename "$d")"/*
	done
	ok "HiDPI modes for the panel: System Settings > Displays > pick a larger size (after the reboot)"
}

tune_macos() {   # a flash drive and an experimental graphics driver: fewer background writes, no sleep at first
	echo "== macOS settings for the Claw"
	mdutil -i off / >/dev/null 2>&1 && ok "Spotlight indexing off for this drive (undo: sudo mdutil -i on /)"
	pmset -a hibernatemode 0 standby 0 autopoweroff 0 powernap 0 >/dev/null 2>&1
	rm -f /var/vm/sleepimage
	pmset -a sleep 0 disksleep 0 displaysleep 10 >/dev/null 2>&1 && ok "sleep off, screen off after 10 min (undo: sudo pmset -a sleep 15)"
	tmutil disable >/dev/null 2>&1 && ok "Time Machine off (no local snapshots on the drive)"
	local u; u=$(stat -f %Su /dev/console 2>/dev/null)
	if [ -n "$u" ] && [ "$u" != root ] &&
	   sudo -u "$u" defaults write com.apple.universalaccess reduceTransparency -bool true 2>/dev/null &&
	   sudo -u "$u" defaults write com.apple.universalaccess reduceMotion -bool true 2>/dev/null; then
		ok "reduced transparency and motion (lighter on the graphics driver)"
	else
		warn "turn on Reduce transparency and Reduce motion in System Settings > Accessibility > Display"
	fi
}

install_reports() {   # a boot-time job that saves the USB and graphics reports to CLAWMAC/reports (read by ClawMacSetup)
	local D=/usr/local/share/claw P=/Library/LaunchDaemons/com.claw.reports.plist f
	mkdir -p "$D"
	for f in usb-report.command graphics-report.command; do
		[ -f "$HERE/../$f" ] && tr -d '\r' < "$HERE/../$f" > "$D/$f" && chmod 755 "$D/$f"
	done
	tr -d '\r' < "$HERE/claw-wujie-gfx.sh" > "$D/claw-wujie-gfx.sh" 2>/dev/null && chmod 755 "$D/claw-wujie-gfx.sh"   # the Accel test runs from here when CLAWMAC is not mounted
	cat > "$D/claw-reports.sh" <<'JOB'
#!/bin/bash
# At every start: mounts CLAWMAC itself (macOS mounts the drive's other partitions only after a login, and a failing
# Accel step never reaches the login window), saves both reports about 3 minutes in and again 5 minutes later, and runs
# the Accel test's check on a test start. Nothing here needs a login or a working desktop.
D=/usr/local/share/claw
# The crash reports already there when this start began: crashes of this start are the ones not in this list, which
# does not depend on the clock (the Claw's clock can be months off until Wi-Fi sets it, and then it jumps).
# installed files that an older build left owner-only (copied from FAT32): readable for WindowServer from the next start
chmod -R u+rwX,go+rX,go-w /Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/nvmtl /Applications/ClawKeyboard.app 2>/dev/null
{ sysctl -n kern.bootsessionuuid; ls /Library/Logs/DiagnosticReports/WindowServer*.ips /Library/Logs/DiagnosticReports/Retired/WindowServer*.ips 2>/dev/null; } > /var/tmp/claw-ips-at-boot.txt
C=""   # where CLAWMAC is mounted
is_mnt() { [ -d "$1" ] && [ "$(stat -f %d "$1")" != "$(stat -f %d /Volumes)" ]; }
mount_clawmac() {
	[ -n "$C" ] && is_mnt "$C" && return 0
	local dev mp
	dev=$(diskutil list 2>/dev/null | awk '/ CLAWMAC  / {print $NF; exit}')
	if [ -z "$dev" ]; then for dev in $(diskutil list 2>/dev/null | awk '/^ +[0-9]+:/ {print $NF}'); do
		diskutil info "$dev" 2>/dev/null | grep -Eq 'Volume Name: +CLAWMAC$' && break; dev=""; done; fi
	[ -n "$dev" ] || return 1
	mp=$(diskutil info "$dev" 2>/dev/null | awk -F': *' '/Mount Point/ {print $2; exit}')
	if [ -z "$mp" ]; then
		# an older job made a plain /Volumes/CLAWMAC/reports folder when the drive was not mounted: the drive then
		# mounted as "CLAWMAC 1". Remove that folder (only if it holds nothing else) so the drive gets its own name.
		if [ -d /Volumes/CLAWMAC ] && ! is_mnt /Volumes/CLAWMAC; then
			case "$(ls -A /Volumes/CLAWMAC)" in ""|reports) rm -rf /Volumes/CLAWMAC;; esac; fi
		diskutil mount "$dev" >/dev/null 2>&1
		mp=$(diskutil info "$dev" 2>/dev/null | awk -F': *' '/Mount Point/ {print $2; exit}')
	fi
	[ -n "$mp" ] && is_mnt "$mp" && C=$mp
}
limit() { "$@" & local p=$!; ( sleep "${CLAW_LIMIT:-420}"; kill $p 2>/dev/null ) & local k=$!; wait $p; kill $k 2>/dev/null; }   # no step may hang the job
i=0; until mount_clawmac || [ $i -ge 36 ]; do sleep 5; i=$((i + 1)); done
for pass in 1 2; do
	if [ $pass = 1 ]; then
		bt=$(sysctl -n kern.boottime | sed 's/.*{ sec = \([0-9]*\).*/\1/'); now=$(date +%s)
		w=$((bt + 180 - now)); [ $w -lt 30 ] && w=30; sleep $w
	else [ -n "${CLAW_ONE_PASS:-}" ] && break; sleep 300; fi   # CLAW_*: tests
	mount_clawmac
	if [ -n "$C" ]; then R=$C/reports; mkdir -p "$R"; else R=/var/tmp/claw-reports; mkdir -p "$R"; fi
	if [ $pass = 1 ]; then   # one line per start: was the sound chip found (a lost codec shows without a sound test)
		codecs=$(ioreg -r -c IOHDACodecDevice 2>/dev/null | grep -c '^+-o')
		engines=$(ioreg -r -c IOAudioEngine 2>/dev/null | grep -c '^+-o')
		hda=$(ioreg -r -c AppleHDAController 2>/dev/null | grep -c '^+-o')
		ba=$(sysctl -n kern.bootargs 2>/dev/null); sw=""
		for k in -itlawdl -intelxefb_pipeb clawscreen2=1 -v; do case " $ba " in *" $k "*) sw="$sw $k";; esac; done
		snd=found; [ "$codecs" -gt 0 ] || snd=MISSING
		# the sound controller's start: IOKit's busy time on HDEF and its power state, seconds from kernel start to the
		# first kernel line about HDA and to powerd (how slow the start was), and S0ixStandby's -s0ixd3 with the
		# functions it put in D3hot ("D3 devices"): with -s0ixd3, a function with no driver 60 s in goes to D3hot, and
		# a sound controller whose driver came later found nothing (H3C MegaBook, same controller 8086:a828)
		hbusy=$(ioreg -r -n HDEF -d1 2>/dev/null | sed -n 's/.*busy [0-9]* (\([0-9]*\) ms).*/\1/p' | head -1)
		hpow=$(ioreg -r -n HDEF -l -d1 2>/dev/null | sed -n 's/.*"IOPowerManagement" = .*"CurrentPowerState"=\([0-9]*\).*/\1/p' | head -1)
		secs() { [ -n "$1" ] && echo $(( $(date -j -f '%Y-%m-%d %H:%M:%S' "${1%.*}" +%s 2>/dev/null || echo $bt) - bt )) s || echo "?"; }
		hts=$(CLAW_LIMIT=60 limit log show --start "@$bt" --end "@$((bt + 240))" --style compact --predicate 'process == "kernel" AND eventMessage CONTAINS[c] "HDA"' 2>/dev/null | awk '/^20[0-9][0-9]-/ {print $1" "$2; exit}')
		pdl=$(ps -o lstart= -p "$(pgrep -x powerd | head -1)" 2>/dev/null); pds="?"
		[ -n "$pdl" ] && pds="$(( $(date -j -f '%a %b %d %T %Y' "$(echo $pdl)" +%s 2>/dev/null || echo $bt) - bt )) s"
		s0=off; case " $ba " in *" -s0ixd3 "*) s0=on;; esac
		d3=$(ioreg -lw0 2>/dev/null | grep -m1 '"D3 devices"' | sed 's/.*"D3 devices" = //' | cut -c1-160)
		wcc=$(CLAW_LIMIT=30 limit system_profiler SPAirPortDataType 2>/dev/null | awk -F': *' '/Country Code:/ {print $2; exit}')
		btusb=$(ioreg -r -c IOUSBHostDevice -l -w0 2>/dev/null | awk '/^\+-o/ {if (v && p) n++; v = p = 0} /"idVendor" = 32903$/ {v = 1} /"idProduct" = 55$/ {p = 1} END {if (v && p) n++; print n + 0}')
		btfw=$(ioreg -lw0 2>/dev/null | grep -m1 '"FirmwareLoaded"' | sed 's/.*= *//')
		btst=$(CLAW_LIMIT=30 limit system_profiler SPBluetoothDataType 2>/dev/null | awk -F': *' '/^ *State:/ {print $2; exit}')
		flr=$(ioreg -lw0 2>/dev/null | awk -F'= *' '/"AirportItlwm-PcieFlrCount"/ {f=$2} /"AirportItlwm-FirmwareErrorCount"/ {e=$2} END {print "wifi resets " (f == "" ? 0 : f) ", wifi fw errors " (e == "" ? 0 : e)}')
		echo "$(date '+%Y-%m-%d %H:%M') start $(sysctl -n kern.bootsessionuuid 2>/dev/null | cut -c1-8) build $(cat "$C/claw-build.txt" 2>/dev/null || echo ?) sound chip $snd (controller $hda, codecs $codecs, engines $engines, HDA start ${hbusy:-?} ms, power state ${hpow:-?}, first HDA kernel line $(secs "$hts"), powerd $pds, s0ixd3 $s0${d3:+, D3 devices $d3}) switches:${sw:- none} $flr, wifi country ${wcc:-?}, bluetooth $([ "$btusb" -gt 0 ] && echo found || echo MISSING) (usb $btusb, firmware ${btfw:-?}, state ${btst:-?})" >> $D/starts.txt
		tail -n 60 $D/starts.txt > $D/starts.tmp && mv -f $D/starts.tmp $D/starts.txt
	fi
	for f in usb graphics; do
		[ -f "$R/$f-report.txt" ] && mv -f "$R/$f-report.txt" "$R/$f-report-previous.txt"
		S="$C/$f-report.command"; [ -n "$C" ] && [ -f "$S" ] || S="$D/$f-report.command"   # the drive's is the newest
		tr -d '\r' < "$S" > "/tmp/claw-$f-report.sh" && limit env CLAW_REPORT_DIR="$R" sh "/tmp/claw-$f-report.sh" > /dev/null 2>&1
	done
	date > "$R/saved-at.txt"
	L=/var/log/ntidd.log; if [ -f $L ] && [ "$(stat -f %z $L 2>/dev/null || echo 0)" -gt 1048576 ]; then tail -c 262144 $L > $L.tmp && cat $L.tmp > $L; rm -f $L.tmp; fi
	L=/var/log/clawpower.log; if [ -f $L ] && [ "$(stat -f %z $L 2>/dev/null || echo 0)" -gt 262144 ]; then tail -c 65536 $L > $L.tmp && cat $L.tmp > $L; rm -f $L.tmp; fi
	if [ $pass = 1 ] && { [ -n "${CLAW_LADDER_STEP:-}" ] || sysctl -n kern.bootargs | grep -q 'clawladder='; }; then
		G="$C/claw-gfx/claw-wujie-gfx.sh"; [ -n "$C" ] && [ -f "$G" ] || G=$D/claw-wujie-gfx.sh
		tr -d '\r' < "$G" > /tmp/claw-ladder.sh
		CLAW_LADDER_LOG=$R/accel-ladder.txt bash /tmp/claw-ladder.sh ladder check >> "$R/accel-ladder-run.txt" 2>&1
	fi
	if [ $pass = 1 ] && nvram 3C1A7D52-9B4E-4F6A-8D2E-C1A5E0F7B913:ClawGfxTrial 2>/dev/null | grep -Eq '[[:space:]](armed|started|failed)$'; then
		G="$C/claw-gfx/claw-wujie-gfx.sh"; [ -n "$C" ] && [ -f "$G" ] || G=$D/claw-wujie-gfx.sh
		tr -d '\r' < "$G" > /tmp/claw-gfxn.sh
		CLAW_LADDER_LOG=$R/accel-ladder.txt bash /tmp/claw-gfxn.sh gfx-next check >> "$R/graphics-update-run.txt" 2>&1
	fi
	if [ $pass = 1 ] && sysctl -n kern.bootargs | grep -q 'clawscreen2=1'; then
		G="$C/claw-gfx/claw-wujie-gfx.sh"; [ -n "$C" ] && [ -f "$G" ] || G=$D/claw-wujie-gfx.sh
		tr -d '\r' < "$G" > /tmp/claw-screen2.sh
		CLAW_LADDER_LOG=$R/accel-ladder.txt bash /tmp/claw-screen2.sh screen2 check >> "$R/accel-ladder-run.txt" 2>&1
	fi
done
JOB
	chmod 755 "$D/claw-reports.sh"
	cat > "$P" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>com.claw.reports</string>
	<key>ProgramArguments</key><array><string>/bin/bash</string><string>$D/claw-reports.sh</string></array>
	<key>RunAtLoad</key><true/>
	<key>LowPriorityIO</key><true/>
	<key>Nice</key><integer>10</integer>
</dict></plist>
PL
	chown root:wheel "$P"; chmod 644 "$P"
	launchctl bootout system/com.claw.reports >/dev/null 2>&1; launchctl bootstrap system "$P" >/dev/null 2>&1 || true
	ok "reports saved to CLAWMAC/reports at every start (USB, graphics)"
}

install_lib() {
	local L=$HERE/Library k
	[ -f "$GN/.installed" ] && [ -z "${CLAW_GFXN_REPLACE:-}" ] && die "the graphics update is installed: undo it in Claw Update first (nothing changed)"
	[ -d "$L/Extensions/IntelXeFB.kext" ] && [ -d "$L/GPUBundles/NVMTLDriverLib.bundle" ] || die "$L incomplete: run this from the stick's claw-gfx folder"
	[ -f "$L/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS/air-runtime/libLLVM.dylib" ] || die "libLLVM.dylib missing from the payload"
	if [ -f "$HERE/SOURCES.txt" ]; then
		(cd "$HERE" && grep -E '^[0-9a-f]{64}  ' SOURCES.txt | tr '\\' '/' | shasum -a 256 -c --quiet) || die "payload checksums (SOURCES.txt) do not match"
		ok "payload checksums"
	fi
	mkdir -p /usr/local/share/claw; gfx_sum > /usr/local/share/claw/gfx.sha
	echo "== /Library/Extensions"
	for k in $KEXTS; do
		rm -rf "/Library/Extensions/$k"
		ditto "$L/Extensions/$k" "/Library/Extensions/$k"
		xattr -cr "/Library/Extensions/$k" 2>/dev/null || true
		chown -R root:wheel "/Library/Extensions/$k"; open_modes "/Library/Extensions/$k"
		chmod 755 "/Library/Extensions/$k/Contents/MacOS/"*
		/usr/bin/codesign -f -s - "/Library/Extensions/$k" >/dev/null 2>&1 || warn "codesign $k"
		ok "/Library/Extensions/$k"
	done
	echo "== /Library/GPUBundles"
	mkdir -p /Library/GPUBundles
	rm -rf /Library/GPUBundles/NVMTLDriver.bundle /Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/nvmtl
	ditto "$L/GPUBundles/NVMTLDriverLib.bundle" /Library/GPUBundles/NVMTLDriverLib.bundle
	ditto "$L/GPUBundles/nvmtl" /Library/GPUBundles/nvmtl
	install -o root -g wheel -m 644 "$L/GPUBundles/nvmtl-allow.txt" /Library/GPUBundles/nvmtl-allow.txt
	xattr -cr /Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/nvmtl 2>/dev/null || true
	chown -R root:wheel /Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/nvmtl
	open_modes /Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/nvmtl
	# FAT32 keeps no modes or signatures: executables back to 755, ad-hoc signed as install_lnl_ui.sh does
	find /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS /Library/GPUBundles/nvmtl -type f ! -name '*.json' \
		-exec chmod 755 {} \; -exec /usr/bin/codesign -f -s - {} \; >/dev/null 2>&1
	/usr/bin/codesign -f -s - /Library/GPUBundles/NVMTLDriverLib.bundle >/dev/null 2>&1 || warn "codesign NVMTLDriverLib.bundle"
	gfx_readable || die "WindowServer (_windowserver) still cannot read the Metal driver: see the lines above"
	ok "/Library/GPUBundles/NVMTLDriverLib.bundle + nvmtl"
	install_tools force
	install_display
	tune_macos
	echo "== Auxiliary Kernel Collection"
	aux_kc || die "kmutil failed (log above, /tmp/claw-auxkc.log): the EFI was not changed"
	kmutil load -p /Library/Extensions/NMXAccel.kext >/dev/null 2>&1 || true
	kmutil load -p /Library/Extensions/NMXAGDC.kext >/dev/null 2>&1 || true
}

uninstall_lib() {
	local k; for k in $KEXTS; do rm -rf "/Library/Extensions/$k"; done
	rm -rf /Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/NVMTLDriver.bundle /Library/GPUBundles/nvmtl /Library/GPUBundles/nvmtl-allow.txt
	uninstall_keyboard
	local d f; for d in "$HERE/Displays"/DisplayVendorID-*; do [ -d "$d" ] || continue
		for f in "$d"/DisplayProductID-*; do rm -f "$OVR/$(basename "$d")/$(basename "$f")"; done; done
	aux_kc || warn "kmutil failed (see /tmp/claw-auxkc.log)"
	ok "removed the /Library graphics part"
}

# ---- Accel ladder: one Accel build that tries several settings over successive starts. Step 1 is the Wujie's own
# settings (since the Metal driver became readable for WindowServer, Dec 26, the likeliest to work). `ladder start` sets step 1
# (the accel line plus that step's boot-args and clawladder=1) and restarts. At every start the report job runs
# `ladder check` about 3 minutes in: a healthy accelerated desktop keeps that step and ends the ladder; a failed one
# moves to the next step and restarts; after the last step the drive goes back to display mode. The IntelXeFB boot
# guard still works underneath: a step that hangs before macOS is up is held by it after a few starts, and the held
# start counts as a failure here. ClawMacSetup in Windows (Display, Apply to drive) ends it at any time.
LADDER=(
	""
	""
	"nmxgamma=0 -intelxefb_novrr"
	"nmxgamma=0 -intelxefb_novrr -intelxefb_nohwcursor -intelxefb_noscale -intelxefb_norates nmxasync=0 nmxflip=0"
	"intelxefb_hidpi=1 nmxgamma=0 -intelxefb_novrr"
)
# LADDER_GEN: the graphics fixes the test's result belongs to. A "failed" saved under another generation (or none, as
# from builds before Dec 26) counts as no result, so Claw Setup offers the test again; Apply from Windows clears it too.
# Raise it (here, in adapt_wujie_efi.py and in Make-ClawMacUSB.ps1: CI checks they agree) when the graphics fix changes.
LADDER_GEN=2
LADDER_TOKENS=" nmxgamma=0 -intelxefb_noscale -intelxefb_norates nmxflip=0 nmxasync=0 -intelxefb_nohwcursor -intelxefb_novrr -intelxefb_nopsr intelxefb_hidpi=1 -nvaccelverbose "
LADDER_LOG=${CLAW_LADDER_LOG:-/var/tmp/claw-reports/accel-ladder.txt}   # never create /Volumes/CLAWMAC as a folder
[ -z "${CLAW_LADDER_LOG:-}" ] && [ -d /Volumes/CLAWMAC/claw-gfx ] && LADDER_LOG=/Volumes/CLAWMAC/reports/accel-ladder.txt
modes_set() {   # key value: the key's first line replaced in place (later ones dropped), or added at the end
	local f="$MNT/EFI/$OCN/ClawModes.txt" t; t=$(mktemp)
	tr -d '\r' < "$f" | K="$1" V="$2" awk 'index($0, ENVIRON["K"] "=") == 1 { if (!done) print ENVIRON["K"] "=" ENVIRON["V"]; done = 1; next }
		{ print } END { if (!done) print ENVIRON["K"] "=" ENVIRON["V"] }' > "$t"
	cat "$t" > "$f"; rm -f "$t"
}
ladder_base() {   # the accel line without any ladder setting or marker
	local b w out=""; b=$(modes_get accelbase); [ -n "$b" ] || b=$(modes_get accel)
	for w in $b; do case "$LADDER_TOKENS" in *" $w "*) continue;; esac; case $w in clawladder=*) continue;; esac; out="$out $w"; done
	echo $out
}
ladder_note() { mkdir -p "$(dirname "$LADDER_LOG")" 2>/dev/null; echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LADDER_LOG"; }
ladder_guard_reset() { [ -n "${CLAW_EFI_DIR:-}" ] && return 0; nvram intelxe-guard=ok >/dev/null 2>&1; nvram intelxe-accel-off=ok >/dev/null 2>&1; true; }
ladder_reboot() { if [ -n "${CLAW_NO_REBOOT:-}" ]; then echo "(restart skipped: CLAW_NO_REBOOT)"; else sync; shutdown -r now >/dev/null 2>&1 || reboot; fi; }
ladder_line() {   # base step: the base without the keys the step sets (the kernel takes a boot-arg's first value), then the step
	local base=$1 step=$2 w k out=""
	for w in $base; do k=${w%%=*}; [ "$k" != "$w" ] && case " $step " in *" $k="*) continue;; esac; out="$out $w"; done
	echo $out $step
}
ladder_step() {   # n: the EFI to accel with step n
	local n=$1 base; base=$(ladder_base)
	modes_set accelbase "$base"
	modes_set accel "$(ladder_line "$base" "${LADDER[$n]}") -nvaccelverbose clawladder=$n"
	modes_set ladder "running:$n"
	modes_set laddergen "$LADDER_GEN"
	set_mode accel >/dev/null
	ladder_guard_reset
	ladder_note "step $n of $((${#LADDER[@]} - 1)): ${LADDER[$n]}"
}
secs() { local t=$1 d=0 h=0 m=0 s=0; case $t in *-*) d=${t%%-*}; t=${t#*-};; esac   # ps etime -> seconds
	IFS=: read -r a b c <<<"$t"; if [ -n "$c" ]; then h=$a; m=$b; s=$c; else m=$a; s=$b; fi
	echo $(( 10#$d * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#${s:-0} )); }
tmo() { local s=$1; shift; "$@" & local p=$!; ( sleep "$s"; kill $p 2>/dev/null ) & local k=$!; wait $p; local r=$?; kill $k 2>/dev/null; return $r; }
ws_crashes_now() {   # WindowServer crash reports written since this start began
	local f n=0 snap=/var/tmp/claw-ips-at-boot.txt bt
	if [ -f "$snap" ] && [ "$(head -1 "$snap")" = "$(sysctl -n kern.bootsessionuuid 2>/dev/null)" ]; then
		for f in /Library/Logs/DiagnosticReports/WindowServer*.ips /Library/Logs/DiagnosticReports/Retired/WindowServer*.ips; do
			[ -f "$f" ] && ! grep -qxF "$f" "$snap" && n=$((n + 1)); done
	else   # no list from this start: by date (wrong when the clock is off)
		bt=$(sysctl -n kern.boottime 2>/dev/null | sed 's/.*{ sec = \([0-9]*\).*/\1/')
		for f in /Library/Logs/DiagnosticReports/WindowServer*.ips /Library/Logs/DiagnosticReports/Retired/WindowServer*.ips; do
			[ -f "$f" ] && [ "$(stat -f %m "$f")" -ge "${bt:-0}" ] && n=$((n + 1)); done
	fi
	echo $n
}
ladder_health() {   # prints "healthy|failed|unsure <details>"; nothing here reads the clock
	if [ -n "${CLAW_LADDER_HEALTH:-}" ]; then echo "$CLAW_LADDER_HEALTH (test)"; return; fi
	local crashes pid pid2 steady=no metal=no held="" fb
	crashes=$(ws_crashes_now)
	pid=$(pgrep -x WindowServer | head -1)
	sleep "${CLAW_STEADY_SECS:-45}"   # the same WindowServer and no new crash over this wait = steady
	pid2=$(pgrep -x WindowServer | head -1); crashes=$(ws_crashes_now)
	[ -n "$pid" ] && [ "$pid" = "$pid2" ] && steady=yes
	tmo 60 system_profiler SPDisplaysDataType 2>/dev/null | grep -Eqi 'Metal( Support| Family)?: *(Metal|Supported)' && metal=yes
	fb=$(tmo 30 ioreg -lw0 -c IntelXeFramebuffer 2>/dev/null)
	grep -q '"IntelXeFBGuard" = "cleared: healthy"' <<<"$fb" && grep -q '"IntelXeFBAccelAllowed" = Yes' <<<"$fb" && metal=yes   # the driver's own check: 120 accelerated frames, a minute steady
	grep -q '"IntelXeFBAccelHeld"' <<<"$fb" && held=$(sed -n 's/.*"IntelXeFBAccelHeld" = "\(.*\)"/\1/p' <<<"$fb" | head -1)
	local d="WindowServer crashes this start $crashes, steady $steady, Metal $metal${held:+, acceleration held: $held}"
	if [ -n "$held" ] || [ "$crashes" -ge 1 ] || [ -z "$pid2" ]; then echo "failed $d"
	elif [ $steady = yes ] && [ $metal = yes ]; then echo "healthy $d"
	else echo "unsure $d"; fi
}
ladder_state() {   # "ladder: <state>": empty when there is no result for this build's graphics fixes, so the test is offered
	local s g; s=$(modes_get ladder); g=$(modes_get laddergen)
	case $s in
	failed) [ "$g" = "$LADDER_GEN" ] || { echo "ladder: "; echo "note: 'failed' from an earlier build (fixes ${g:-before 2}): the test is offered again"; return 0; };;
	running*) [ -n "${CLAW_LADDER_STEP:-}" ] || sysctl -n kern.bootargs 2>/dev/null | grep -q 'clawladder=' ||
		{ echo "ladder: "; echo "note: '$s' but this start is not a test start (the drive went back from Windows): the test is offered again"; return 0; };;
	esac
	echo "ladder: $s"
}
ladder_check() {   # at every start (report job); nothing unless this start is a ladder step
	local n h last=$((${#LADDER[@]} - 1))
	n=$(sysctl -n kern.bootargs 2>/dev/null | tr ' ' '\n' | sed -n 's/^clawladder=\([0-9]*\)$/\1/p' | tail -1)
	[ -n "${CLAW_LADDER_STEP:-}" ] && n=$CLAW_LADDER_STEP   # tests
	[ -n "$n" ] || return 0
	efi_mount
	[ "$(modes_get ladder)" = "running:$n" ] || { ladder_note "start with step $n but the drive says '$(modes_get ladder)': nothing done"; efi_unmount; return 0; }
	h=$(ladder_health)
	if [ "${h%% *}" = unsure ]; then [ -n "${CLAW_LADDER_HEALTH:-}" ] || sleep 120; h=$(ladder_health); [ "${h%% *}" = unsure ] && h="failed ${h#* } (not steady after 5 min)"; fi
	ladder_note "step $n: ${h%% *} (${h#* })"
	local R; R=$(dirname "$LADDER_LOG"); [ -f "$R/graphics-report.txt" ] && cp -f "$R/graphics-report.txt" "$R/graphics-report-step$n.txt" 2>/dev/null
	if [ "${h%% *}" = healthy ]; then
		modes_set accel "$(ladder_line "$(ladder_base)" "${LADDER[$n]}")"; modes_set ladder "done:$n"; set_mode accel >/dev/null
		ladder_note "Accel works with step $n: kept (${LADDER[$n]:-no extra settings})"
		efi_unmount; return 0
	fi
	if [ "$n" -lt "$last" ]; then ladder_step $((n + 1)); efi_unmount; ladder_reboot; return 0; fi
	modes_set accel "$(ladder_base)"; modes_set ladder "failed"; set_mode display >/dev/null; ladder_guard_reset
	ladder_note "no step gave a steady accelerated desktop: back to display mode"
	efi_unmount; ladder_reboot
}


# ---- Update from macOS (no Windows round, no Secure Boot switch): a ClawMac-update folder from the release
# (ClawMac-update.zip, downloaded by him; nothing here downloads). Same as ClawMacSetup's Apply: adapt_wujie_efi.py
# update on the EFI (newest drivers; serials, mode, boot-args and the Accel result kept), then the drive's scripts.
# The whole EFI folder is copied to CLAWMAC/efi-backups first; `efi-restore` puts the newest backup back.
UPD_STARTERS='install-macos.command|install-macos.command
install-macos.command|i
wifi-report.command|wifi-report.command
Install macOS.terminal|Install macOS.terminal
usb-report.command|usb-report.command
USB report.terminal|USB report.terminal
graphics-report.command|graphics-report.command
Graphics report.terminal|Graphics report.terminal
login-keyboard.command|login-keyboard.command
Login keyboard.terminal|Login keyboard.terminal
finish-setup.command|finish-setup.command
Finish setup.terminal|Finish setup.terminal
new-serial.command|New serial.command
claw-sound.command|Claw Sound.command
claw-sound.command|Claw Sound back.command
controller-mouse.command|Controller mouse.command
controller-gamepad.command|Controller gamepad.command
Claw Setup.command|Claw Setup.command
claw-update.command|Claw Update.command
claw-update-undo.command|Claw Update undo.command'
CLAWMAC_ROOT=${CLAW_CLAWMAC:-/Volumes/CLAWMAC}
apply_update() {   # <ClawMac-update folder>
	local P=$1 py ba0 ba1 m st bk old new L src dst
	[ -f "$P/wujie-lnl/adapt_wujie_efi.py" ] && [ -d "$P/x" ] || die "$P is not a ClawMac update folder"
	py=$P/python/bin/python3
	[ -x "$py" ] || chmod -R u+x "$P/python/bin" 2>/dev/null
	"$py" -I -c 'import plistlib' 2>/dev/null || die "the update's own Python does not run ($py)"
	[ -d "$CLAWMAC_ROOT/claw-gfx" ] || die "$CLAWMAC_ROOT is not the CLAWMAC drive (no claw-gfx)"
	efi_mount
	st=$(modes_get ladder)
	case $st in running*) die "an Accel test is running ($st): let it finish, then update";; esac
	case $(gt_get) in armed|started|failed) die "the graphics update's trial start hasn't finished: restart once and leave the Claw on for 5 minutes, then update";; esac
	# the drive's graphics payload (claw-gfx, made in Windows from pinned sources) has to be the one this update
	# expects: its SOURCES.txt names the pins; a newer graphics driver comes only through ClawMacSetup's Apply
	local pin v
	for pin in H3C_COMMIT UPSTREAM_ZIP_URL; do
		v=$(sed -n "s/^$pin=//p" "$P/wujie-lnl/UPSTREAM" | tr -d '\r')
		[ -z "$v" ] || grep -qF "$v" "$CLAWMAC_ROOT/claw-gfx/SOURCES.txt" 2>/dev/null ||
			die "this update has a new graphics driver ($pin): use ClawMacSetup's Apply in Windows for it"
	done
	m=$(mode_of); case $m in safe|display|accel) ;; *) die "boot-args were edited by hand ($m): not updated";; esac
	ba0=$($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)")
	# room for a second copy of OC next to the first (the EFI partition is usually 200-300 MB, OC about 45 MB)
	local free need; free=$(df -k "$MNT" | awk 'NR==2 {print $4}'); need=$(( $(du -sk "$MNT/EFI/OC" | cut -f1) * 2 + 20480 ))
	[ -z "${CLAW_EFI_DIR:-}" ] || free=${CLAW_EFI_FREE_KB:-$free}
	[ "$free" -ge "$need" ] || die "the EFI partition has $((free / 1024)) MB free, the update needs $((need / 1024)) MB: nothing changed"
	bk="$CLAWMAC_ROOT/efi-backups/$(date +%Y%m%d-%H%M%S)-before-$(tr -dc 'A-Za-z0-9.' < "$P/claw-build.txt" | cut -c1-20)"
	mkdir -p "$bk" && ditto "$MNT/EFI" "$bk/EFI" && diff -rq "$MNT/EFI" "$bk/EFI" >/dev/null || die "could not back up the EFI to $bk: nothing changed"
	ok "EFI backed up to ${bk#$CLAWMAC_ROOT/}"
	# staged: the update is made in EFI/OC.new and checked; the drive keeps starting from EFI/OC until the swap,
	# two renames on the same partition (a power cut between them leaves OC.old and a checked OC.new: efi_mend)
	rm -rf "$MNT/EFI/OC.new" "$MNT/EFI/OC.old"
	ditto "$MNT/EFI/OC" "$MNT/EFI/OC.new" || { rm -rf "$MNT/EFI/OC.new"; die "could not copy EFI/OC: nothing changed"; }
	OCN=OC.new
	# CLAW_DSDT: an ACPI dump's DSDT, as ClawMacSetup passes its own (tests); in macOS the drive already has the
	# Claw's shutdown fixes from Windows, and update only adds what is missing
	if ! "$py" -I "$P/wujie-lnl/adapt_wujie_efi.py" update --oc "$MNT/EFI/OC.new" --extra-kexts "$P/x" ${CLAW_DSDT:+--dsdt "$CLAW_DSDT"}; then
		rm -rf "$MNT/EFI/OC.new"; die "the EFI update failed: nothing on the EFI changed"
	fi
	set_mode "$m" >/dev/null      # kernel extension switches from ClawModes.txt for the same mode, as Apply does
	if [ -f "$GN/.installed" ] && [ -d "$GN/EFI/IntelXe.kext" ]; then   # the graphics update stays: its IntelXe over the build's
		rm -rf "$MNT/EFI/OC.new/Kexts/IntelXe.kext"; ditto "$GN/EFI/IntelXe.kext" "$MNT/EFI/OC.new/Kexts/IntelXe.kext" ||
			{ rm -rf "$MNT/EFI/OC.new"; die "could not keep the graphics update's IntelXe.kext: nothing on the EFI changed"; }
		ok "the graphics update's IntelXe.kext kept"
	fi
	ba1=$($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)")
	if ! "$py" -I "$P/wujie-lnl/check_oc.py" "$MNT/EFI/OC.new"; then
		rm -rf "$MNT/EFI/OC.new"; die "the updated EFI did not pass its check: nothing on the EFI changed"
	fi
	local ibt="$MNT/EFI/OC.new/Kexts/IntelBluetoothFirmware.kext/Contents/MacOS/IntelBluetoothFirmware"
	if [ -f "$P/ibt_fwcheck.py" ] && [ -f "$ibt" ] && ! "$py" -I "$P/ibt_fwcheck.py" "$ibt"; then
		rm -rf "$MNT/EFI/OC.new"; die "the Bluetooth driver in the update would find no firmware: nothing on the EFI changed"
	fi
	# the Bluetooth radio link's drive strength (DSBR) from the board's UEFI variable, as Linux sends it: the driver's
	# fresh copy is patched or left at its default (ibt_dsbr.py: only the expected bytes, only a trusted variable)
	if [ -f "$P/ibt_dsbr.py" ] && [ -f "$ibt" ]; then "$py" -I "$P/ibt_dsbr.py" apply "$ibt" | sed 's/^/  ok    /' || warn "Bluetooth link setting not checked"; fi
	[ "$(modes_get ladder)" = "$st" ] || { rm -rf "$MNT/EFI/OC.new"; die "the Accel test result would change ('$st'): nothing on the EFI changed"; }
	: > "$MNT/EFI/OC.new/.claw-checked"; sync
	mv "$MNT/EFI/OC" "$MNT/EFI/OC.old" && mv "$MNT/EFI/OC.new" "$MNT/EFI/OC" || { [ -d "$MNT/EFI/OC" ] || mv "$MNT/EFI/OC.old" "$MNT/EFI/OC"; die "could not swap EFI/OC: the old one is in place"; }
	OCN=OC; rm -f "$MNT/EFI/OC/.claw-checked"; rm -rf "$MNT/EFI/OC.old"; sync
	if [ "$ba0" = "$ba1" ]; then ok "EFI updated; mode $m and its boot-args unchanged"
	else warn "boot-args changed: before '$ba0', now '$ba1'"; fi
	# the drive's scripts and tools, as ClawMacSetup's Apply copies them
	L=$P/wujie-lnl
	cp "$L/claw-wujie-gfx.sh" "$CLAWMAC_ROOT/claw-gfx/claw-wujie-gfx.sh"
	[ -f "$P/x/clawpad" ] && cp "$P/x/clawpad" "$CLAWMAC_ROOT/claw-gfx/clawpad"
	[ -f "$P/x/clawbright" ] && cp "$P/x/clawbright" "$CLAWMAC_ROOT/claw-gfx/clawbright"
	[ -f "$P/x/clawpower" ] && cp "$P/x/clawpower" "$CLAWMAC_ROOT/claw-gfx/clawpower"
	[ -f "$P/x/ClawTrial.efi" ] && cp "$P/x/ClawTrial.efi" "$CLAWMAC_ROOT/claw-gfx/ClawTrial.efi"
	[ -f "$P/x/clawvt" ] && cp "$P/x/clawvt" "$CLAWMAC_ROOT/claw-gfx/clawvt"
	cp "$L/safari-wk.sh" "$CLAWMAC_ROOT/claw-gfx/safari-wk.sh"
	[ -d "$P/x/vt-streams" ] && { rm -rf "$CLAWMAC_ROOT/claw-gfx/vt-streams"; cp -R "$P/x/vt-streams" "$CLAWMAC_ROOT/claw-gfx/vt-streams"; }
	[ -d "$P/x/ClawKeyboard.app" ] && { rm -rf "$CLAWMAC_ROOT/claw-gfx/ClawKeyboard.app"; cp -R "$P/x/ClawKeyboard.app" "$CLAWMAC_ROOT/claw-gfx/"; }
	[ -d "$P/x/ClawUpdate.app" ] && { rm -rf "$CLAWMAC_ROOT/claw-gfx/ClawUpdate.app"; cp -R "$P/x/ClawUpdate.app" "$CLAWMAC_ROOT/claw-gfx/"; }
	[ -d "$P/x/fingerprint" ] && { rm -rf "$CLAWMAC_ROOT/claw-gfx/fingerprint"; cp -R "$P/x/fingerprint" "$CLAWMAC_ROOT/claw-gfx/"; }
	# with the fingerprint on: the new daemon settings (its log) and the new ntidd, ntidd restarted
	if [ -z "${CLAW_EFI_DIR:-}" ] && [ -f "$FP_STAMP" ] && [ -f "$(FP_SRC)/$FP_LABEL.plist" ] && [ -f "$(FP_SRC)/ntidd" ]; then
		launchctl bootout system/$FP_LABEL 2>/dev/null || true
		install -o root -g wheel -m 0755 "$(FP_SRC)/ntidd" /usr/local/libexec/ntidd
		install -o root -g wheel -m 0644 "$(FP_SRC)/$FP_LABEL.plist" /Library/LaunchDaemons/$FP_LABEL.plist
		touch /var/log/ntidd.log; chmod 600 /var/log/ntidd.log
		launchctl bootstrap system /Library/LaunchDaemons/$FP_LABEL.plist 2>/dev/null || true
		ok "fingerprint daemon refreshed (it now keeps a log for the report)"
	fi
	while IFS='|' read -r src dst; do
		[ -f "$L/$src" ] && cp "$L/$src" "$CLAWMAC_ROOT/$dst"
	done <<<"$UPD_STARTERS"
	rm -f "$CLAWMAC_ROOT/Install macOS.command"
	[ -f "$L/README.md" ] && cp "$L/README.md" "$CLAWMAC_ROOT/README-wujie-lnl.md"
	cp "$P/claw-build.txt" "$CLAWMAC_ROOT/claw-build.txt"
	ok "drive scripts and tools from build $(cat "$P/claw-build.txt")"
	efi_unmount
}
# AirDrop (experimental in Eric-AirportItlwm: -itlawdl turns on AWDL; BE200 transfers observed upstream, BE201 not
# confirmed): only the extra= options change, so the same mode, its boot-args otherwise, the Accel result and the
# serials stay. The EFI is backed up first; "airdrop off" takes the option out again.
airdrop() {   # on|off|status
	local want=$1 m ex new w ba0 ba1 st bk
	efi_mount
	ex=$(modes_get extra)
	case $want in
	status)
		case " $ex " in *" -itlawdl "*) ok "AirDrop option on in the EFI (-itlawdl)";; *) ok "AirDrop option off in the EFI";; esac
		case " $(nvram boot-args 2>/dev/null | cut -f2-) " in *" -itlawdl "*) ok "running with -itlawdl";; *) ok "running without -itlawdl";; esac
		efi_unmount; return 0;;
	on|off) ;;
	*) die "airdrop on|off|status";;
	esac
	st=$(modes_get ladder); case $st in running*) die "an Accel test is running ($st): let it finish first";; esac
	m=$(mode_of); case $m in safe|display|accel) ;; *) die "boot-args were edited by hand ($m): not changed";; esac
	new=""; for w in $ex; do case $w in -itlawdl|-itlawdlcoex) ;; *) new="$new $w";; esac; done
	[ $want = on ] && new="$new -itlawdl"
	if [ "$(echo $new)" = "$(echo $ex)" ]; then ok "AirDrop option already $want"; efi_unmount; return 0; fi
	bk="$CLAWMAC_ROOT/efi-backups/$(date +%Y%m%d-%H%M%S)-before-airdrop-$want"
	mkdir -p "$bk" && ditto "$MNT/EFI" "$bk/EFI" || die "could not back up the EFI: nothing changed"
	ok "EFI backed up to ${bk#$CLAWMAC_ROOT/}"
	ba0=$($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)")
	# the extra line edited in place, line ending kept (a Windows-made drive has CRLF), so off gives back the same file
	local f="$MNT/EFI/$OCN/ClawModes.txt"
	grep -q '^extra=' "$f" || printf 'extra=\n' >> "$f"
	# our words out, wherever they stand (also right after "extra=", as a Windows-made or an updated line can have them)
	perl -pi -e 's/(?<=[= ])-itlawdl(coex)?(?=[ \r\n]|$) ?//g if /^extra=/; s/ (?=[\r\n]|$)// if /^extra=/' "$f"
	[ $want = on ] && perl -pi -e 's/^(extra=[^\r\n]*)/$1 -itlawdl/' "$f"
	set_mode "$m" >/dev/null
	ba1=$($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)")
	[ "$(modes_get ladder)" = "$st" ] || warn "Accel test result was '$st', now '$(modes_get ladder)'"
	ok "AirDrop option $want (mode $m kept); boot-args now: $ba1"
	echo "Restart the Claw to use it. With AirDrop on, Wi-Fi stays connected but can slow down during a transfer; if it drops, turn Wi-Fi off and on. 'airdrop off' (Claw Update) takes it out."
	efi_unmount
}
# Wi-Fi country (for AirDrop), its own switch beside AirDrop, off by default: itlwm_cc=<country> in the extra line, the
# Wi-Fi driver's own boot argument (Eric-AirportItlwm: the firmware takes the host's country, MCC source ME, as Linux
# does for a regulatory hint). Without it the driver reports the firmware's own choice (from nearby networks: DE on his
# Claw) or, until the firmware has one, the joined network's (US): never his own country. AirDrop's channel follows the
# country, and a phone where 5 GHz ends at channel 64 (EG) can't meet a Mac on 149. The country is the one of the
# Mac's time zone (zone.tab). It is turned on only while the joined network is on 2.4 GHz or 5 GHz channels 36-48,
# which nearly every country allows; a 5 GHz network on a higher channel may disappear with it on. Off takes the word
# out again, so the driver chooses as before. The network's channel is kept in /usr/local/share/claw (on this Mac only)
# for the notice at a later start. CLAW_WIFICC_TZ, CLAW_WIFICC_CHANNEL: tests.
WCC_NOTE=/usr/local/share/claw/wificc
wificc_tz() { echo "${CLAW_WIFICC_TZ:-$(readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||')}"; }
wificc_country() {   # the time zone's country, or nothing
	local tz; tz=$(wificc_tz); [ -n "$tz" ] || return 0
	awk -F'\t' -v t="$tz" '!/^#/ && $3 == t {print $1; exit}' /usr/share/zoneinfo/zone.tab 2>/dev/null | grep -E '^[A-Z]{2}$' || true
}
wificc_channel() {   # the joined network's channel as system_profiler gives it ("36 (5GHz, 80MHz)"), or "none"
	[ -n "${CLAW_WIFICC_CHANNEL:-}" ] && { echo "$CLAW_WIFICC_CHANNEL"; return; }
	system_profiler SPAirPortDataType 2>/dev/null | awk '/Current Network Information:/ {c=1; next} c && /Channel:/ {sub(/^[^:]*: */, ""); print; f=1; exit} END {if (!f) print "none"}'
}
wificc() {   # on|off|status|preview
	local want=$1 m ex new w st bk cc tz ch n
	case $want in
	preview)
		cc=$(wificc_country); tz=$(wificc_tz)
		[ -n "$cc" ] && echo "country: $cc (time zone $tz)" || echo "country: none (time zone ${tz:-unknown} isn't in zone.tab)"
		echo "network channel now: $(wificc_channel)"; return 0;;
	status)
		efi_mount; ex=$(modes_get extra)
		cc=$(echo " $ex " | sed -n 's/.* itlwm_cc=\([A-Z][A-Z]\) .*/\1/p')
		[ -n "$cc" ] && ok "Wi-Fi country (for AirDrop) on in the EFI: $cc" || ok "Wi-Fi country (for AirDrop) off in the EFI: the driver chooses"
		efi_unmount; return 0;;
	on|off) ;;
	*) die "wificc on|off|status|preview";;
	esac
	if [ $want = on ]; then
		cc=$(wificc_country); [ -n "$cc" ] || die "this Mac's time zone ($(wificc_tz)) gives no country: set the time zone in System Settings > General > Date & Time first"
		ch=$(wificc_channel); n=${ch%% *}
		case "$ch" in
		none) warn "no Wi-Fi network joined now, so its channel isn't checked";;
		*2GHz*|*2.4GHz*) ;;
		*5GHz*) [ "$n" -ge 36 ] 2>/dev/null && [ "$n" -le 48 ] || die "your network is on 5 GHz channel $n: with the country set to $cc it may disappear. Not changed. (Set your router to channel 36-48 or 2.4 GHz first, or leave this off.)";;
		*) die "your network is on channel $ch: with the country set to $cc it may disappear. Not changed.";;
		esac
	fi
	efi_mount
	ex=$(modes_get extra)
	st=$(modes_get ladder); case $st in running*) die "an Accel test is running ($st): let it finish first";; esac
	m=$(mode_of); case $m in safe|display|accel) ;; *) die "boot-args were edited by hand ($m): not changed";; esac
	new=""; for w in $ex; do case $w in itlwm_cc=*) ;; *) new="$new $w";; esac; done
	[ $want = on ] && new="$new itlwm_cc=$cc"
	if [ "$(echo $new)" = "$(echo $ex)" ]; then ok "Wi-Fi country (for AirDrop) already $want${cc:+ ($cc)}"; efi_unmount; return 0; fi
	bk="$CLAWMAC_ROOT/efi-backups/$(date +%Y%m%d-%H%M%S)-before-wificc-$want"
	mkdir -p "$bk" && ditto "$MNT/EFI" "$bk/EFI" || die "could not back up the EFI: nothing changed"
	ok "EFI backed up to ${bk#$CLAWMAC_ROOT/}"
	local f="$MNT/EFI/$OCN/ClawModes.txt"
	grep -q '^extra=' "$f" || printf 'extra=\n' >> "$f"
	perl -pi -e 's/(?<=[= ])itlwm_cc=[A-Z]{2}(?=[ \r\n]|$) ?//g if /^extra=/; s/ (?=[\r\n]|$)// if /^extra=/' "$f"
	[ $want = on ] && CLAW_CC=$cc perl -pi -e 's/^(extra=[^\r\n]*)/$1 itlwm_cc=$ENV{CLAW_CC}/' "$f"
	set_mode "$m" >/dev/null
	[ "$(modes_get ladder)" = "$st" ] || warn "Accel test result was '$st', now '$(modes_get ladder)'"
	mkdir -p "${WCC_NOTE%/*}" 2>/dev/null
	if [ $want = on ]; then echo "$cc $ch" > "$WCC_NOTE" 2>/dev/null || true; else rm -f "$WCC_NOTE"; fi
	ok "Wi-Fi country (for AirDrop) $want${cc:+: $cc} (mode $m kept); boot-args now: $($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)")"
	echo "Restart the Claw to use it.${cc:+ If your 5 GHz network disappears, turn this off in Claw Update.}"
	efi_unmount
}
# The installer's space back for macOS: MACINSTALL (Apple's full installer, put there by ClawMacSetup) is taken off
# and macOS's APFS container grows into its space. Only when: MACINSTALL is on the same disk as the running macOS,
# directly after its APFS part, holds nothing but Apple's installer, the disk's map verifies, and the Claw is plugged
# in or above half charged. EFI, CLAWMAC and Macintosh HD stay as they are. A resize that fails leaves free space
# after the APFS part (macOS runs as before): "reclaim run" again does only the resize.
# CLAW_RECLAIM_STORE (tests): the APFS part to use in place of the running system's.
RC_JUNK='^(\.fseventsd|\.Spotlight-V100|\.Trashes|\.TemporaryItems|\.DS_Store|\.DocumentRevisions-V100|\.VolumeIcon\.icns|\.apdisk|System Volume Information|\$RECYCLE\.BIN|\._.*)$'
RC_OK='^(InstallAssistant\.pkg|InstallAssistant\.pkg\.part|InstallAssistant\.pkg\.download|Install macOS.*\.app)$'
rc_plist() {   # plist text, key:path -> the value; fails (no output) when the key isn't there
	local f r; f=$(mktemp); printf '%s' "$1" > "$f"
	r=$(plutil -extract "${2//:/.}" raw -o - "$f" 2>/dev/null) || { rm -f "$f"; return 1; }
	rm -f "$f"; printf '%s\n' "$r"
}
rc_find() {   # sets RC_STORE RC_DISK RC_NEXT RC_NEXTNAME RC_NEXTSIZE RC_FREE (bytes of free space right after the APFS part)
	local info cont i n id
	RC_STORE=${CLAW_RECLAIM_STORE:-}
	if [ -z "$RC_STORE" ]; then
		cont=$(diskutil info -plist / 2>/dev/null); cont=$(rc_plist "$cont" APFSContainerReference)
		[ -n "$cont" ] || { echo "the running macOS isn't on APFS"; return 1; }
		info=$(diskutil apfs list -plist "$cont" 2>/dev/null)
		RC_STORE=$(rc_plist "$info" Containers:0:PhysicalStores:0:DeviceIdentifier)
	fi
	[ -n "$RC_STORE" ] || { echo "no APFS part found"; return 1; }
	RC_DISK=$(rc_plist "$(diskutil info -plist "$RC_STORE")" ParentWholeDisk)
	info=$(diskutil list -plist "$RC_DISK" 2>/dev/null)
	n=0; while [ $n -lt 64 ] && rc_plist "$info" AllDisksAndPartitions:0:Partitions:$n:DeviceIdentifier >/dev/null; do n=$((n + 1)); done
	RC_NEXT=""; RC_NEXTNAME=""; RC_NEXTSIZE=0; RC_FREE=0
	for ((i = 0; i < n; i++)); do
		id=$(rc_plist "$info" AllDisksAndPartitions:0:Partitions:$i:DeviceIdentifier)
		if [ "$id" = "$RC_STORE" ] && [ $((i + 1)) -lt $n ]; then
			RC_NEXT=$(rc_plist "$info" AllDisksAndPartitions:0:Partitions:$((i + 1)):DeviceIdentifier)
			RC_NEXTNAME=$(rc_plist "$info" AllDisksAndPartitions:0:Partitions:$((i + 1)):VolumeName)
			RC_NEXTSIZE=$(rc_plist "$info" AllDisksAndPartitions:0:Partitions:$((i + 1)):Size)
		fi
	done
	# free space right after the store: the disk's end or the next part's start minus the store's end
	local so ss end nx
	so=$(rc_plist "$(diskutil info -plist "$RC_STORE")" PartitionMapPartitionOffset); ss=$(rc_plist "$(diskutil info -plist "$RC_STORE")" TotalSize)
	end=$((so + ss))
	if [ -n "$RC_NEXT" ]; then nx=$(rc_plist "$(diskutil info -plist "$RC_NEXT")" PartitionMapPartitionOffset)
	else nx=$(rc_plist "$(diskutil info -plist "$RC_DISK")" TotalSize); nx=$((nx - 20480)); fi   # the backup GPT at the end
	RC_FREE=$((nx - end)); [ $RC_FREE -lt 0 ] && RC_FREE=0
	return 0
}
rc_gb() { awk -v b="$1" 'BEGIN { printf "%.1f GB", b / 1e9 }'; }
rc_power_ok() {
	[ -n "${CLAW_RECLAIM_POWER_OK:-}" ] && return 0
	local p; p=$(pmset -g batt 2>/dev/null)
	grep -q "AC Power" <<<"$p" && return 0
	local pc; pc=$(grep -o '[0-9]*%' <<<"$p" | head -1 | tr -d %)
	[ -n "$pc" ] && [ "$pc" -ge 50 ]
}
reclaim() {   # status|run
	local what=$1 mp files extra r
	rc_find || die "can't find the macOS part: nothing changed"
	echo "  note  macOS part $RC_STORE on ${RC_DISK:-?}; next part ${RC_NEXT:-none} ${RC_NEXTNAME:+($RC_NEXTNAME)}; free after it $(rc_gb ${RC_FREE:-0})"
	if [ -z "$RC_NEXT" ] || [ "$RC_NEXTNAME" != MACINSTALL ]; then
		if [ "$RC_FREE" -gt 1000000000 ]; then
			[ "$what" = status ] && { ok "free space after macOS: $(rc_gb $RC_FREE), ready to add (an earlier resize didn't finish)"; return 0; }
		else
			ok "no MACINSTALL part after macOS: nothing to reclaim"; ls -d /Applications/Install\ macOS*.app 2>/dev/null | sed 's/^/  note  leftover installer app: /'
			return 0
		fi
	fi
	if [ "$RC_NEXTNAME" = MACINSTALL ]; then
		mp=$(rc_plist "$(diskutil info -plist "$RC_NEXT")" MountPoint)
		if [ -z "$mp" ]; then diskutil mount readOnly "$RC_NEXT" >/dev/null 2>&1; mp=$(rc_plist "$(diskutil info -plist "$RC_NEXT")" MountPoint); fi
		[ -n "$mp" ] || die "can't open MACINSTALL ($RC_NEXT) to look inside: nothing changed"
		files=$(ls -A "$mp" 2>/dev/null)
		extra=$(grep -Ev "$RC_JUNK" <<<"$files" | grep -Ev "$RC_OK" | grep -v '^$' || true)
		if [ "$what" = status ]; then
			ok "MACINSTALL $RC_NEXT, $(rc_gb $RC_NEXTSIZE), right after macOS ($RC_STORE) on $RC_DISK"
			grep -Ev "$RC_JUNK" <<<"$files" | grep -v '^$' | sed 's/^/  holds /'
			[ -n "$extra" ] && warn "it holds other files: they would be lost, so it won't be removed"
			ls -d /Applications/Install\ macOS*.app 2>/dev/null | sed 's/^/  note  leftover installer app: /'
			return 0
		fi
		need_root
		[ -z "$extra" ] || die "MACINSTALL holds other files ($(echo $extra | cut -c1-120)): nothing changed"
		rc_power_ok || die "plug the Claw in (or charge it above 50 %) first: nothing changed"
		diskutil verifyDisk "$RC_DISK" >/dev/null 2>&1 || die "the disk's partition map didn't verify: nothing changed"
		diskutil unmount force "$RC_NEXT" >/dev/null 2>&1
		diskutil eraseVolume free none "$RC_NEXT" >/dev/null 2>&1 || die "MACINSTALL couldn't be removed: nothing changed (it is still there)"
		ok "MACINSTALL removed: $(rc_gb $RC_NEXTSIZE) free right after macOS"
		rc_find >/dev/null
	fi
	[ "$what" = run ] || return 0
	need_root
	rc_power_ok || die "plug the Claw in (or charge it above 50 %) first: the free space stays, macOS runs as before"
	if [ -n "${CLAW_RECLAIM_FAIL_RESIZE:-}" ]; then r=1; else diskutil apfs resizeContainer "$RC_STORE" 0 2>&1 | tail -5; r=${PIPESTATUS[0]}; fi
	if [ "$r" != 0 ]; then
		die "macOS's part didn't grow. The drive: EFI, CLAWMAC and macOS as before, $(rc_gb $RC_FREE) free after macOS, MACINSTALL gone. macOS works; press the button again later to try the resize again"
	fi
	ok "macOS's part grew into the installer's space"
}
# USB-C screen (test): off by default; "on" makes the next start a trial (screen2=try). At that start the report job
# checks the desktop like the Accel test does: healthy keeps it (screen2=on), anything else turns it off and restarts.
screen2() {   # on|off|status|check
	local want=$1 m st bk f cur h
	efi_mount
	cur=$(modes_get screen2)
	case $want in
	status) ok "USB-C screen ${cur:-off}"; efi_unmount; return 0;;
	check)
		sysctl -n kern.bootargs 2>/dev/null | grep -q 'clawscreen2=1' || [ -n "${CLAW_SCREEN2_CHECK:-}" ] || { efi_unmount; return 0; }
		h=$(ladder_health)
		# kept only with a second screen connected: with none it does nothing useful and has been on in starts without sound
		local nd; nd=${CLAW_SCREEN2_DISPLAYS:-$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c 'Resolution:')}
		if [ "${h%% *}" = healthy ] && [ "${nd:-0}" -lt 2 ]; then
			modes_set screen2 ""; set_mode accel >/dev/null; ladder_note "USB-C screen trial: $h, but no second screen connected ($nd screen); turned off from the next start"
			efi_unmount; return 0
		fi
		if [ "${h%% *}" = healthy ]; then
			modes_set screen2 on; set_mode accel >/dev/null; ladder_note "USB-C screen trial: $h, $nd screens; kept"
			efi_unmount; return 0
		fi
		modes_set screen2 ""; set_mode accel >/dev/null; ladder_note "USB-C screen trial: $h; turned off, restarting"
		efi_unmount; ladder_reboot; return 0;;
	on|off) ;;
	*) efi_unmount; die "screen2 on|off|status";;
	esac
	st=$(modes_get ladder); case $st in running*) efi_unmount; die "an Accel test is running ($st): let it finish first";; esac
	m=$(mode_of); [ "$m" = accel ] || { efi_unmount; die "the USB-C screen switch is for accel mode (now: $m)"; }
	if { [ $want = on ] && [ -n "$cur" ]; } || { [ $want = off ] && [ -z "$cur" ]; }; then ok "USB-C screen already $want"; efi_unmount; return 0; fi
	bk="$CLAWMAC_ROOT/efi-backups/$(date +%Y%m%d-%H%M%S)-before-screen2-$want"
	mkdir -p "$bk" && ditto "$MNT/EFI" "$bk/EFI" || { efi_unmount; die "could not back up the EFI: nothing changed"; }
	f="$MNT/EFI/$OCN/ClawModes.txt"
	if [ $want = on ]; then
		if grep -q '^screen2=' "$f"; then perl -pi -e 's/^(screen2=)[^\r\n]*/${1}try/' "$f"; else printf 'screen2=try\n' >> "$f"; fi
	else perl -ni -e 'print unless /^screen2=/' "$f"; fi
	set_mode accel >/dev/null
	ok "USB-C screen $want; boot-args now: $($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)")"
	[ $want = on ] && echo "Connect the USB-C screen, then restart. About 3 minutes after the start the Claw checks the desktop: if it isn't steady, it turns this off and restarts by itself; with no second screen connected it turns this off from the next start."
	efi_unmount
}
# Boot messages: "off" takes -v (the scrolling text at start) and itlwm_log=1 out of the boot-args, "on" puts -v back.
# Only the base= and extra= lines change, in place (line endings kept); mode, Accel result and serials stay.
bootlog() {   # on|off|status
	local want=$1 m st bk f cur
	efi_mount
	f="$MNT/EFI/$OCN/ClawModes.txt"
	case " $(modes_get base) " in *" -v "*) cur=on;; *) cur=off;; esac
	case $want in
	status) ok "boot messages $cur"; efi_unmount; return 0;;
	on|off) ;;
	*) efi_unmount; die "bootlog on|off|status";;
	esac
	[ "$cur" = "$want" ] && { ok "boot messages already $want"; efi_unmount; return 0; }
	st=$(modes_get ladder); case $st in running*) efi_unmount; die "an Accel test is running ($st): let it finish first";; esac
	m=$(mode_of); case $m in safe|display|accel) ;; *) efi_unmount; die "boot-args were edited by hand ($m): not changed";; esac
	bk="$CLAWMAC_ROOT/efi-backups/$(date +%Y%m%d-%H%M%S)-before-bootlog-$want"
	mkdir -p "$bk" && ditto "$MNT/EFI" "$bk/EFI" || { efi_unmount; die "could not back up the EFI: nothing changed"; }
	if [ $want = off ]; then
		perl -pi -e 's/(?<=[= ])-v(?=[ \r\n]|$) ?//g if /^base=/; s/ ?itlwm_log=1(?=[ \r\n]|$)//g if /^extra=/' "$f"
	else
		perl -pi -e 's/^base=/base=-v / if /^base=/' "$f"
	fi
	set_mode "$m" >/dev/null
	ok "boot messages $want (mode $m kept); boot-args now: $($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)")"
	efi_unmount
}
# microSD reader (test): RealtekCardReader.kext (0xFireWolf, beta) for the RTS525A, on the EFI switched off; this
# turns its ClawModes.txt line on for display and accel (never safe, so Safe mode in ClawMacSetup is the way back).
sdcard() {   # on|off|status
	local m st bk f="" want=$1 cur
	efi_mount
	f="$MNT/EFI/$OCN/ClawModes.txt"
	grep -q '^kext.RealtekCardReader.kext=' "$f" || { efi_unmount; die "this drive has no microSD driver yet: update it first"; }
	cur=$(modes_get kext.RealtekCardReader.kext)
	case $want in
	status) [ -n "$cur" ] && ok "microSD reader on ($cur)" || ok "microSD reader off"
		ioreg -r -c IOPCIDevice -l 2>/dev/null | grep -q '"device-id" = <5a520000>' && ok "card reader 10ec:525a on the PCI bus"
		kextstat 2>/dev/null | grep -q RealtekCardReader && ok "RealtekCardReader loaded" || ok "RealtekCardReader not loaded"
		efi_unmount; return 0;;
	on|off) ;;
	*) efi_unmount; die "sdcard on|off|status";;
	esac
	st=$(modes_get ladder); case $st in running*) efi_unmount; die "an Accel test is running ($st): let it finish first";; esac
	m=$(mode_of); case $m in safe|display|accel) ;; *) efi_unmount; die "boot-args were edited by hand ($m): not changed";; esac
	if { [ $want = on ] && [ -n "$cur" ]; } || { [ $want = off ] && [ -z "$cur" ]; }; then ok "microSD reader already $want"; efi_unmount; return 0; fi
	bk="$CLAWMAC_ROOT/efi-backups/$(date +%Y%m%d-%H%M%S)-before-sdcard-$want"
	mkdir -p "$bk" && ditto "$MNT/EFI" "$bk/EFI" || { efi_unmount; die "could not back up the EFI: nothing changed"; }
	ok "EFI backed up to ${bk#$CLAWMAC_ROOT/}"
	if [ $want = on ]; then perl -pi -e 's/^(kext\.RealtekCardReader\.kext=)[^\r\n]*/${1}display,accel/' "$f"
	else perl -pi -e 's/^(kext\.RealtekCardReader\.kext=)[^\r\n]*/$1/' "$f"; fi
	set_mode "$m" >/dev/null
	ok "microSD reader $want (mode $m kept). Restart the Claw to use it."
	[ $want = on ] && echo "If macOS doesn't start: in Windows, ClawMacSetup > Safe > Apply, then turn this off again; the EFI backup is in ${bk#$CLAWMAC_ROOT/}."
	efi_unmount
}
# Fingerprint (test): NativeTouchID (lzhoang2801, BSD-3) built without its lock-screen keybag cache, so nothing made
# from the Mac password is kept; Touch ID for sudo (separate switch), saved passwords and passkeys. The kext goes on the
# EFI after Lilu (backup first), the daemon to the same places as upstream. "off" takes out all of it: kext, Kernel >
# Add entry, daemon, ntidctl, its state folder and our sudo_local; off first clears the fingers added in macOS (only those: NativeTouchID's own tag).
FP_SRC() { echo "$CLAWMAC_ROOT/claw-gfx/fingerprint"; }
FP_STAMP=/usr/local/share/claw/fingerprint-on
FP_SUDO=/usr/local/share/claw/fingerprint-sudo-local
FP_LABEL=com.lzhoang2801.ntidd
# Graphics update (test, opt-in from Claw Update): a newer graphics driver (ClawMac-gfx-next: IntelXe in the EFI,
# IntelXeFB/NMXAccel/NMXAGDC and the Metal plugin in /Library) tried with one start that undoes itself.
#   install: today's files kept in $GP; EFI/OCSAFE = a copy of EFI/OC in Safe mode (clawgfxsafe=1); the new files in
#            place (Auxiliary Kernel Collection rebuilt); ClawTrial.efi as EFI/BOOT/BOOTx64.efi (OpenCore's own kept as
#            BOOTx64-oc.efi); NVRAM note ClawGfxTrial=armed.
#   ClawTrial.efi (before macOS, see clawtrial/clawtrial.c): armed -> started, EFI/OC (new driver); started again
#            (that start never reported back: panic, hang, power cut) -> failed, EFI/OCSAFE; failed -> EFI/OCSAFE.
#   check (the report job, about 3 minutes into every start): started and a healthy accelerated desktop -> kept
#            (OpenCore's start file back, OCSAFE removed); anything else -> today's files back, restart.
# The /Library kexts and the Metal plugin go together (one interface between IntelXeFB and NMXAccel); nvmtl (Vulkan,
# video) stays. Safe mode keeps IntelXe off and IntelXeFB out, so the new /Library files can't run in OCSAFE.
GT_VAR=3C1A7D52-9B4E-4F6A-8D2E-C1A5E0F7B913:ClawGfxTrial
GN=${CLAW_GFXN_DIR:-/usr/local/share/claw/gfx-next}   # the installed update (its files, for the EFI after normal updates)
GP=${CLAW_GFXP_DIR:-/usr/local/share/claw/gfx-prev}   # what it replaced
GFXN_LOG=$(dirname "$LADDER_LOG")/graphics-update.txt
gt_get() { if [ -n "${CLAW_GT_FILE:-}" ]; then cat "$CLAW_GT_FILE" 2>/dev/null; else nvram "$GT_VAR" 2>/dev/null | awk '{print $2}'; fi | tr -d '\r\n'; }
gt_set() { if [ -n "${CLAW_GT_FILE:-}" ]; then printf '%s' "$1" > "$CLAW_GT_FILE"; else nvram "$GT_VAR=$1"; fi; }
gfxn_note() { mkdir -p "$(dirname "$GFXN_LOG")" 2>/dev/null; echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$GFXN_LOG"; }
gfxn_lib() {   # <folder with Extensions/ and GPUBundles/NVMTLDriverLib.bundle>: the /Library part, then the kernel collection
	local L=$1 k
	[ -n "${CLAW_EFI_DIR:-}" ] && { echo "(test: /Library left alone)"; return 0; }
	for k in $KEXTS; do [ -d "$L/Extensions/$k" ] || { echo "missing $L/Extensions/$k"; return 1; }; done
	[ -d "$L/GPUBundles/NVMTLDriverLib.bundle" ] || { echo "missing $L/GPUBundles/NVMTLDriverLib.bundle"; return 1; }
	for k in $KEXTS; do
		rm -rf "/Library/Extensions/$k"; ditto "$L/Extensions/$k" "/Library/Extensions/$k" || return 1
		xattr -cr "/Library/Extensions/$k" 2>/dev/null; chown -R root:wheel "/Library/Extensions/$k"; open_modes "/Library/Extensions/$k"
		chmod 755 "/Library/Extensions/$k/Contents/MacOS/"*; /usr/bin/codesign -f -s - "/Library/Extensions/$k" >/dev/null 2>&1
	done
	rm -rf /Library/GPUBundles/NVMTLDriverLib.bundle; ditto "$L/GPUBundles/NVMTLDriverLib.bundle" /Library/GPUBundles/NVMTLDriverLib.bundle || return 1
	xattr -cr /Library/GPUBundles/NVMTLDriverLib.bundle 2>/dev/null; chown -R root:wheel /Library/GPUBundles/NVMTLDriverLib.bundle
	open_modes /Library/GPUBundles/NVMTLDriverLib.bundle
	find /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS -type f ! -name '*.json' -exec chmod 755 {} \; -exec /usr/bin/codesign -f -s - {} \; >/dev/null 2>&1
	/usr/bin/codesign -f -s - /Library/GPUBundles/NVMTLDriverLib.bundle >/dev/null 2>&1
	gfx_readable || return 1
	aux_kc
}
gfxn_efi_kext() {   # <IntelXe.kext>: into EFI/OC (staged next to it, then swapped)
	local K="$MNT/EFI/OC/Kexts"
	rm -rf "$K/IntelXe.kext.new"; ditto "$1" "$K/IntelXe.kext.new" || { rm -rf "$K/IntelXe.kext.new"; return 1; }
	rm -rf "$K/IntelXe.kext.old"; mv "$K/IntelXe.kext" "$K/IntelXe.kext.old" && mv "$K/IntelXe.kext.new" "$K/IntelXe.kext" || { [ -d "$K/IntelXe.kext" ] || mv "$K/IntelXe.kext.old" "$K/IntelXe.kext"; return 1; }
	rm -rf "$K/IntelXe.kext.old"
}
gfxn_boot_restore() {   # OpenCore's own start file back, the Safe copy gone
	[ -f "$MNT/EFI/BOOT/BOOTx64-oc.efi" ] && cp "$MNT/EFI/BOOT/BOOTx64-oc.efi" "$MNT/EFI/BOOT/BOOTx64.efi" && cmp -s "$MNT/EFI/BOOT/BOOTx64-oc.efi" "$MNT/EFI/BOOT/BOOTx64.efi" && rm -f "$MNT/EFI/BOOT/BOOTx64-oc.efi"
	rm -rf "$MNT/EFI/OCSAFE"; sync
}
gfxn_mark() {   # trial|installed|off: CLAWMAC/claw-gfx-next, so Windows' ClawMacSetup knows (it keeps this IntelXe.kext or stops the trial)
	local M="$CLAWMAC_ROOT/claw-gfx-next"
	case $1 in
	off) rm -rf "$M";;
	*) mkdir -p "$M/EFI" && rm -rf "$M/EFI/IntelXe.kext" && ditto "$GN/EFI/IntelXe.kext" "$M/EFI/IntelXe.kext" && printf '%s\n' "$1" > "$M/state" || warn "could not write $M";;
	esac
}
gfxn_status() {
	local st; st=$(gt_get)
	echo "trial: ${st:-none}"
	if [ -f "$GN/.installed" ]; then echo "installed: $(cat "$GN/.installed")"; else echo "installed: no"; fi
	[ -f "$GN/VERSIONS.txt" ] && sed 's/^/  new: /' "$GN/VERSIONS.txt"
	[ -f "$GFXN_LOG" ] && { echo "last:"; tail -3 "$GFXN_LOG" | sed 's/^/  /'; }
	[ -f "$HERE/ClawTrial.efi" ] && echo "trial start file: on the drive" || echo "trial start file: missing (update the drive first)"
}
gfxn_install() {   # <unpacked ClawMac-gfx-next folder>
	local P=$1 m st k bk free need
	[ -d "$P/EFI/IntelXe.kext" ] && [ -f "$P/SHA256SUMS" ] || die "$P is not a graphics update folder"
	(cd "$P" && shasum -a 256 -c --quiet SHA256SUMS) || die "the graphics update's files are damaged: nothing changed"
	for k in $KEXTS; do [ -d "$P/Library/Extensions/$k" ] || die "the graphics update has no $k: nothing changed"; done
	[ -f "$P/Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS/air-runtime/libLLVM.dylib" ] || die "the graphics update's Metal plugin has no libLLVM.dylib: nothing changed"
	[ -f "$HERE/ClawTrial.efi" ] || die "the drive has no ClawTrial.efi: update the drive in Claw Update first (nothing changed)"
	st=$(gt_get); case $st in ""|ok) ;; *) die "a graphics trial is already on ($st): nothing changed";; esac
	[ -f "$GN/.installed" ] && die "a graphics update is installed already: undo it first (nothing changed)"
	[ -n "${CLAW_EFI_DIR:-}" ] || [ -d /Library/Extensions/IntelXeFB.kext ] || die "today's graphics driver isn't installed: nothing changed"
	efi_mount
	m=$(mode_of); [ "$m" = accel ] || die "the Claw isn't in Accel mode ($m): nothing changed"
	case $(modes_get ladder) in running*) die "an Accel test is running: nothing changed";; esac
	[ "$(modes_get screen2)" = try ] && die "the USB-C screen trial is on: let it finish first (nothing changed)"
	free=$(df -k "$MNT" | awk 'NR==2 {print $4}'); need=$(( $(du -sk "$MNT/EFI/OC" | cut -f1) + 20480 ))
	[ -z "${CLAW_EFI_DIR:-}" ] || free=${CLAW_EFI_FREE_KB:-$free}
	[ "$free" -ge "$need" ] || die "the EFI partition has $((free / 1024)) MB free, the trial needs $((need / 1024)) MB: nothing changed"
	bk="$CLAWMAC_ROOT/efi-backups/$(date +%Y%m%d-%H%M%S)-before-gfx-next"
	mkdir -p "$bk" && ditto "$MNT/EFI" "$bk/EFI" || die "could not back up the EFI: nothing changed"
	# today's files
	rm -rf "$GP"; mkdir -p "$GP/Extensions" "$GP/GPUBundles" "$GP/EFI" || die "could not write $GP: nothing changed"
	ditto "$MNT/EFI/OC/Kexts/IntelXe.kext" "$GP/EFI/IntelXe.kext" || die "could not keep today's IntelXe.kext: nothing changed"
	if [ -z "${CLAW_EFI_DIR:-}" ]; then
		for k in $KEXTS; do ditto "/Library/Extensions/$k" "$GP/Extensions/$k" || die "could not keep today's $k: nothing changed"; done
		ditto /Library/GPUBundles/NVMTLDriverLib.bundle "$GP/GPUBundles/NVMTLDriverLib.bundle" || die "could not keep today's Metal plugin: nothing changed"
	fi
	: > "$GP/.complete"
	# the fallback: OC in Safe mode
	rm -rf "$MNT/EFI/OCSAFE"; ditto "$MNT/EFI/OC" "$MNT/EFI/OCSAFE" || { rm -rf "$MNT/EFI/OCSAFE"; die "could not copy EFI/OC: nothing changed"; }
	OCN=OCSAFE; set_mode safe >/dev/null || { OCN=OC; rm -rf "$MNT/EFI/OCSAFE"; die "could not set the Safe copy: nothing changed"; }
	plutil -replace "NVRAM.Add.$APPLE.boot-args" -string "$($PB -c "Print :NVRAM:Add:$APPLE:boot-args" "$(CFG)") clawgfxsafe=1" "$(CFG)"
	rm -f "$MNT/EFI/OCSAFE/config.plist.bak-"*; OCN=OC
	ok "EFI/OCSAFE: the same EFI in Safe mode, for a start that doesn't finish"
	# the note and the trial's start file before any new file: from here a power cut or an unplugged drive ends in the
	# check's undo (no "ready" mark in OCSAFE), and a start that doesn't finish ends in OCSAFE
	gt_set armed
	[ "$(gt_get)" = armed ] || { rm -rf "$MNT/EFI/OCSAFE"; die "the Claw didn't keep the trial's note in NVRAM: nothing changed"; }
	[ -f "$MNT/EFI/BOOT/BOOTx64-oc.efi" ] || cp "$MNT/EFI/BOOT/BOOTx64.efi" "$MNT/EFI/BOOT/BOOTx64-oc.efi"
	cmp -s "$MNT/EFI/BOOT/BOOTx64.efi" "$MNT/EFI/BOOT/BOOTx64-oc.efi" || cmp -s "$MNT/EFI/BOOT/BOOTx64.efi" "$HERE/ClawTrial.efi" ||
		{ gt_set ok; rm -rf "$MNT/EFI/OCSAFE"; die "EFI/BOOT/BOOTx64.efi isn't OpenCore's: nothing changed"; }
	cp "$HERE/ClawTrial.efi" "$MNT/EFI/BOOT/BOOTx64.efi.new" && cmp -s "$HERE/ClawTrial.efi" "$MNT/EFI/BOOT/BOOTx64.efi.new" &&
		mv -f "$MNT/EFI/BOOT/BOOTx64.efi.new" "$MNT/EFI/BOOT/BOOTx64.efi" ||
		{ rm -f "$MNT/EFI/BOOT/BOOTx64.efi.new"; gfxn_boot_restore; gt_set ok; die "could not write the trial's start file: nothing changed"; }
	sync
	# the new files
	echo "== new graphics driver: /Library"
	if ! gfxn_lib "$P/Library"; then
		warn "the new driver could not be installed: putting today's back"
		gfxn_undo_files >/dev/null 2>&1; die "nothing kept (today's driver back)"
	fi
	gfxn_efi_kext "$P/EFI/IntelXe.kext" || { gfxn_undo_files >/dev/null 2>&1; die "could not put the new IntelXe.kext in EFI/OC: today's driver back"; }
	ok "EFI/OC: new IntelXe.kext"
	rm -rf "$GN"; ditto "$P" "$GN"; rm -f "$GN/.installed"
	gfxn_mark trial
	[ -n "${CLAW_EFI_DIR:-}" ] || install_reports
	: > "$MNT/EFI/OCSAFE/.claw-gfx-ready"; sync
	efi_unmount
	gfxn_note "installed for one trial start: $(tr '\n' ' ' < "$GN/VERSIONS.txt" 2>/dev/null)"
	ok "ready: restart. If the first start doesn't finish, the next start puts today's driver back by itself."
}
gfxn_undo_files() {   # today's files back (EFI mounted): /Library, IntelXe.kext, OpenCore's start file; the note cleared
	local r=0
	gfxn_lib "$GP" || { warn "/Library: today's driver could not be put back"; r=1; }
	gfxn_efi_kext "$GP/EFI/IntelXe.kext" || { warn "EFI/OC: today's IntelXe.kext could not be put back"; r=1; }
	if [ $r = 0 ]; then gfxn_boot_restore; gt_set ok; rm -rf "$GN"; gfxn_mark off; else gt_set failed; fi   # failed: the next starts stay in Safe mode
	return $r
}
gfxn_check() {   # report job, every start: the trial's result
	local st h
	st=$(gt_get)
	case $st in armed|started|failed) ;; *) return 0;; esac
	efi_mount
	if [ "$st" = failed ] || grep -q 'clawgfxsafe=1' <<<"$(sysctl -n kern.bootargs 2>/dev/null) ${CLAW_TEST_BOOTARGS:-}"; then
		gfxn_note "the trial start didn't finish (note: $st): putting today's graphics driver back"
		if gfxn_undo_files; then gfxn_note "today's driver is back: restarting"; efi_unmount; ladder_reboot
		else gfxn_note "not all of today's driver could be put back: the Claw keeps starting in Safe mode (see above)"; efi_unmount; fi
		return 0
	fi
	if [ ! -f "$MNT/EFI/OCSAFE/.claw-gfx-ready" ]; then   # the install was cut short (power, unplugged), or Windows stopped the trial
		gfxn_note "the graphics update's install didn't finish or was stopped (note: $st): putting today's graphics driver back"
		if gfxn_undo_files; then gfxn_note "today's driver is back: restarting"; else gfxn_note "not all of today's driver could be put back (see above)"; fi
		efi_unmount; ladder_reboot; return 0
	fi
	h=$(ladder_health)
	if [ "${h%% *}" = unsure ]; then [ -n "${CLAW_LADDER_HEALTH:-}" ] || sleep 120; h=$(ladder_health); [ "${h%% *}" = unsure ] && h="failed ${h#* } (not steady after 5 min)"; fi
	gfxn_note "trial start: ${h%% *} (${h#* })"
	if [ "${h%% *}" = healthy ]; then
		gfxn_boot_restore; gt_set ok; date '+%Y-%m-%d %H:%M' > "$GN/.installed"; gfxn_mark installed
		gfxn_note "the new graphics driver is kept"
		efi_unmount; return 0
	fi
	if gfxn_undo_files; then gfxn_note "today's driver is back: restarting"; else gfxn_note "not all of today's driver could be put back: the Claw starts in Safe mode next"; fi
	efi_unmount; ladder_reboot
}
gfxn_undo_manual() {   # Claw Update's "go back": today's files back, used from the next start
	[ -f "$GN/.installed" ] || die "no graphics update is installed"
	[ -f "$GP/.complete" ] || die "today's driver wasn't kept ($GP): use Windows' ClawMacSetup to put it back"
	efi_mount
	gfxn_undo_files || die "not all of today's driver could be put back (see above)"
	efi_unmount; gfxn_note "went back to the earlier graphics driver"
	ok "the earlier graphics driver is back: restart to use it"
}
# One AirDrop try, recorded (as Eric-AirportItlwm's "Grab bug logs", trimmed): for CLAW_AD_SECS (180) seconds the
# AirDrop daemons' and the Wi-Fi driver's log lines, awdl0's TCP and UDP headers (no contents, no 5353), and every
# 5 seconds awdl0's counters and the driver's AWDL values that changed. Then the report zip as Save report makes it,
# with the recording in it (addresses become peer numbers there; names, accounts and device names are left out).
airdrop_record() {   # <folder>
	local dest=$1 R W secs=${CLAW_AD_SECS:-180} t prev cur u
	[ -d "$dest" ] || die "no folder $dest"
	# nothing to record while the driver's AirDrop part is off (CLAW_AD_ANY: the CI runner has no such driver)
	case " $(sysctl -n kern.bootargs 2>/dev/null) " in *" -itlawdl "*) ;;
	*) [ -n "${CLAW_AD_ANY:-}" ] || die "AirDrop is off in this start: turn on AirDrop (test) in Claw Update, restart, then record";; esac
	R="$CLAWMAC_ROOT/reports"; mkdir -p "$R" 2>/dev/null || R=/var/tmp/claw-reports; mkdir -p "$R"
	W=$(mktemp -d /tmp/claw-airdrop.XXXXXX)
	AD_W=$W AD_P1="" AD_P2="" AD_P3=""
	# stopped midway (Claw Update closed, Ctrl-C): the log stream and tcpdump end with it and its folder goes
	# dns-sd gets INT, which it ends on normally, so what it buffered reaches its file (bash starts a background job
	# with INT ignored: perl puts it back); one that hasn't ended 3 s later is killed, so nothing waits on it
	ad_end3() { [ -n "$AD_P3" ] || return 0; kill -INT $AD_P3 2>/dev/null; local i=0
		while kill -0 $AD_P3 2>/dev/null && [ $i -lt 30 ]; do sleep 0.1; i=$((i + 1)); done; kill -KILL $AD_P3 2>/dev/null; }
	ad_stop() { ad_end3; [ -n "$AD_P1$AD_P2" ] && kill $AD_P1 $AD_P2 2>/dev/null; AD_P1="" AD_P2="" AD_P3=""; }
	trap 'ad_stop; rm -rf "$AD_W"' EXIT
	trap 'ad_stop; rm -rf "$AD_W"; exit 130' INT TERM HUP
	{
		echo "== AirDrop recording $(date '+%Y-%m-%d %H:%M:%S') for $secs s, build $(cat "$CLAWMAC_ROOT/claw-build.txt" 2>/dev/null || echo ?)"
		echo "macOS $(sw_vers -productVersion 2>/dev/null) ($(sw_vers -buildVersion 2>/dev/null))"
		echo "switches: $(sysctl -n kern.bootargs 2>/dev/null | tr ' ' '\n' | grep -E '^-itlawdl|^itlwm_cc=' | tr '\n' ' ')"
		# pf and the user-space network path (ForbiddenItlwm TROUBLESHOOTING: "pf" and 0 mean AirDrop's QUIC runs
		# without pacing; OpenCore's PowerTimeoutKernelPanic can cause it)
		echo "pf / netagent: $(sysctl -n net.filter_state 2>/dev/null | tr '\n' ' ')/ $(sysctl -n net.link.generic.system.enable_netagent 2>/dev/null)"
		u=$(stat -f %Su /dev/console 2>/dev/null)
		[ -n "$u" ] && [ "$u" != root ] && echo "AirDrop receiving: $(sudo -u "$u" defaults read com.apple.sharingd DiscoverableMode 2>/dev/null || echo "not set (Contacts Only)")"
		ifconfig awdl0 2>/dev/null | grep -E 'flags|status' | head -2 || echo "no awdl0"
		# interface numbers, for the "if" column of the AirDrop services below
		# ifconfig gives the number in hexadecimal (scopeid 0x10), dns-sd in decimal (16)
		for i in awdl0 en0 llw0; do x=$(ifconfig "$i" 2>/dev/null | sed -n 's/.*scopeid 0x\([0-9a-f]*\).*/\1/p' | head -1)
			echo "$i: index ${x:+$(printf '%d' "0x$x")}"; done | tr '\n' ' '; echo
	} > "$W/head.txt"
	# the daemons and the driver each in a stream of their own, so the driver's lines can't crowd out the daemons'
	/usr/bin/log stream --style compact --info --predicate 'process IN {"sharingd","rapportd","wifip2pd","nearbyd"} OR (process == "mDNSResponder" AND eventMessage CONTAINS[c] "awdl0")' > "$W/daemons.txt" 2>&1 & AD_P1=$!
	/usr/bin/log stream --style compact --predicate 'process == "kernel" AND (eventMessage CONTAINS[c] "awdl" OR eventMessage CONTAINS[c] "itlwm")' > "$W/driver.txt" 2>&1 & AD_P2="$! "
	/usr/sbin/tcpdump -p -n -i awdl0 -tttt -l -q -s 96 'tcp or (udp and not port 5353)' > "$W/tcp.txt" 2>&1 & AD_P2="$AD_P2$!"
	# the AirDrop services seen, each with its interface (the iPhone listing the Claw twice: one Claw on two interfaces,
	# or an old instance beside a new one); instance names are random, not device names
	/usr/bin/perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' /usr/bin/dns-sd -B _airdrop._tcp local. > "$W/dnssd.txt" 2>&1 & AD_P3=$!
	echo "  recording for $secs seconds: send from the iPhone now; if it asks for a code, click Get AirDrop Code in the notification on the Claw"
	t=0; prev="$W/none"; : > "$prev"   # the first sample prints every value; later ones only what changed
	while [ $t -lt $secs ]; do
		cur="$W/a$t"
		{ echo "-- +${t}s awdl0: $(netstat -nI awdl0 -b 2>/dev/null | awk '/Link#/ {print "in", $5, "pkts", $7, "bytes, out", $8, "pkts", $10, "bytes"; exit}')"
		  netstat -an -p tcp 2>/dev/null | grep -c '\.8770 ' | sed 's/^/   AirDrop connections (8770): /'
		  ${CLAW_AD_IOREG:-ioreg -rw0 -c AirportItlwm -d1} 2>/dev/null | grep -E '^ *"AWDL' | sed 's/^ *//' | sort > "$cur"
		  comm -13 "$prev" "$cur" | cut -c1-400 | sed 's/^/   /'
		} >> "$W/samples.txt"
		rm -f "$prev"; prev=$cur
		sleep 5; t=$((t + 5))
	done
	ad_end3; kill $AD_P1 $AD_P2 2>/dev/null; wait $AD_P1 $AD_P2 $AD_P3 2>/dev/null; AD_P1="" AD_P2="" AD_P3=""
	# a long file keeps its start and its end (the try is usually in the first minute, the stall at the end)
	ends() {   # <file> <lines at each end>
		local n; n=$(wc -l < "$1" | tr -d ' ')
		if [ "$n" -le $(($2 * 2)) ]; then cat "$1"; else head -n "$2" "$1"; echo "   ... $((n - $2 * 2)) lines left out ..."; tail -n "$2" "$1"; fi
	}
	q() { sed -E "s/\"[^\"]*\"/\"<q>\"/g; s/'[^']*'/'<q>'/g" | cut -c1-400; }
	{ cat "$W/head.txt"; echo; echo "== counters every 5 s, and the driver's AWDL values (all at +0s, then what changed)"; cat "$W/samples.txt"
	  echo; echo "== AirDrop daemons (sharingd, rapportd, nearbyd, wifip2pd; quoted text left out)"; ends "$W/daemons.txt" 12000 | q
	  echo; echo "== AirDrop services seen (dns-sd -B _airdrop._tcp: Add or Rmv, interface index, instance)"; { [ -s "$W/dnssd.txt" ] && ends "$W/dnssd.txt" 500 || echo "(none seen)"; }
	  echo; echo "== awdl0 TCP and UDP headers (5353 left out)"; ends "$W/tcp.txt" 2000
	  echo; echo "== the driver's AWDL and itlwm lines"; ends "$W/driver.txt" 3000 | q; } > "$R/airdrop-recording.txt"
	rm -rf "$W"; trap - EXIT INT TERM HUP
	ok "AirDrop try recorded ($(wc -l < "$R/airdrop-recording.txt" | tr -d ' ') lines); making the report"
	reports_zip "$dest"
}
reports_zip() {   # <folder>: both reports made now, with the saved ones from CLAWMAC/reports, in one zip; private details left out
	local dest=$1 W n u full host f sn uuid mlb rom z
	[ -d "$dest" ] || die "no folder $dest"
	W=$(mktemp -d /tmp/claw-report.XXXXXX); n=ClawMac-report-$(date +%Y%m%d-%H%M); mkdir -p "$W/$n"
	echo "  making the USB and graphics reports together (up to 7 minutes)"
	for f in usb graphics; do
		[ -f "$HERE/../$f-report.command" ] || continue
		tr -d '\r' < "$HERE/../$f-report.command" > "$W/$f.sh"
		( CLAW_REPORT_DIR="$W/$n" CLAW_CLAWMAC="$CLAWMAC_ROOT" tmo 420 sh "$W/$f.sh" > /dev/null 2>&1 ) &
	done
	wait
	if [ ! -s "$W/$n/graphics-report.txt" ]; then echo "== the graphics report printed nothing (it did not start: sh refused it, or it was stopped at once)" >> "$W/$n/graphics-report.txt"
	elif ! grep -q '^== report complete' "$W/$n/graphics-report.txt"; then echo "== report cut short here (it ran out of time)" >> "$W/$n/graphics-report.txt"; fi
	for f in "$CLAWMAC_ROOT"/reports/*.txt; do [ -f "$f" ] && cp "$f" "$W/$n/saved-$(basename "$f")"; done
	# what identifies him or this Claw: serial, UUIDs, MLB, ROM, his names, the Mac's name, addresses, device names
	u=$(stat -f %Su /dev/console 2>/dev/null); full=$(id -F "$u" 2>/dev/null); host=$(scutil --get ComputerName 2>/dev/null)
	sn=$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformSerialNumber" = "\(.*\)"/\1/p')
	uuid=$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformUUID" = "\(.*\)"/\1/p')
	mlb=$(nvram 4D1EDE05-38C7-4A6A-9CC6-4BCCA8B38C14:MLB 2>/dev/null | awk '{print $2}'); rom=$(nvram 4D1EDE05-38C7-4A6A-9CC6-4BCCA8B38C14:ROM 2>/dev/null | awk '{print $2}')
	for f in "$W/$n"/*; do
		[ -f "$f" ] || continue
		CLAW_X="$sn|$uuid|$mlb|$rom|$full|$host|$u" perl -pi -e '
			BEGIN { @x = grep { length($_) >= 3 } split /\|/, $ENV{CLAW_X}; @x = sort { length($b) <=> length($a) } @x; }
			for my $v (@x) { s/\Q$v\E/<left out>/g; }
			# one address keeps its number within a file, so each device can be followed (peer 1, peer 2)
			s/\b((?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2})\b/"<address ".($m{lc $1} ||= ++$mn).">"/ge;
			s/\b(fe80::[0-9A-Fa-f:]+)/"<peer ".($m{lc $1} ||= ++$mn).">"/ge;
			s/\b[\w.-]+(?:\x27|\xe2\x80\x99)s\s+(?:iPhone|iPad|iMac|Mac(?:Book)?(?:\s+(?:Pro|Air))?|Apple Watch|AirPods\w*)\b/<device>/g;
			s/\+\d[\d ()-]{7,}\d/<number>/g;
			s/\b(?:[0-9a-f]{40}|[0-9a-f]{64})\b/<hash>/gi if $ARGV =~ /airdrop-recording/;
			s/(?<![\w.-])(?!_)[\w-]+(?:\.[\w-]+)*?\.local\b/<host>.local/g;   # not a service type (_tcp.local)
			s/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<account>/g;
			s/[a-z]+:\/\/[^\s"<>]+/<link>/g;
			s/("?\b(?:USB Serial Number|kUSBSerialNumberString|IOPlatformSerialNumber|IOPlatformUUID|Serial Number(?: \(system\))?|Hardware UUID|Provisioning UDID|MLB|ROM)"?\s*[=:]\s*)"?[^",\n]+"?/$1<left out>/g;
			s/^(\s+)[^:\n]*\x27s [^:\n]+:$/$1<device>:/;
			s/\/Users\/[^\/\s]+/\/Users\/<user>/g;
		' "$f"
	done
	z="$dest/$n.zip"
	(cd "$W" && ditto -c -k --keepParent "$n" "$z") || die "could not write $z"
	[ -n "$u" ] && chown "$u" "$z" 2>/dev/null
	rm -rf "$W"
	ok "report saved: $z (serial, UUIDs, your names, addresses and device names left out)"
}
fp_efi() {   # add|remove
	local i bk st
	efi_mount
	st=$(modes_get ladder); case $st in running*) efi_unmount; die "an Accel test is running ($st): let it finish first";; esac
	bk="$CLAWMAC_ROOT/efi-backups/$(date +%Y%m%d-%H%M%S)-before-fingerprint-$1"
	mkdir -p "$bk" && ditto "$MNT/EFI" "$bk/EFI" || die "could not back up the EFI: nothing changed"
	ok "EFI backed up to ${bk#$CLAWMAC_ROOT/}"
	cp "$(CFG)" "$(CFG).bak-$(date +%Y%m%d-%H%M%S)"
	if [ $1 = add ]; then
		find_idx Kernel:Add BundlePath Lilu.kext >/dev/null || { efi_unmount; die "no Lilu.kext on the EFI"; }
		rm -rf "$MNT/EFI/$OCN/Kexts/NativeTouchID.kext"; ditto "$(FP_SRC)/NativeTouchID.kext" "$MNT/EFI/$OCN/Kexts/NativeTouchID.kext"
		if ! i=$(find_idx Kernel:Add BundlePath NativeTouchID.kext); then
			i=$($PB -c "Print :Kernel:Add" "$(CFG)" | grep -c '^    Dict {')
			$PB -c "Add :Kernel:Add:$i dict" -c "Add :Kernel:Add:$i:Arch string x86_64" -c "Add :Kernel:Add:$i:BundlePath string NativeTouchID.kext" \
				-c "Add :Kernel:Add:$i:Comment string Fingerprint (test), Claw Update" -c "Add :Kernel:Add:$i:Enabled bool true" \
				-c "Add :Kernel:Add:$i:ExecutablePath string Contents/MacOS/NativeTouchID" -c "Add :Kernel:Add:$i:MaxKernel string" \
				-c "Add :Kernel:Add:$i:MinKernel string 22.0.0" -c "Add :Kernel:Add:$i:PlistPath string Contents/Info.plist" "$(CFG)" \
				|| { efi_unmount; die "could not add the Kernel > Add entry"; }
		fi
		# the way back without macOS: Safe mode (ClawMacSetup > Safe > Apply in Windows) starts without it
		local mf="$MNT/EFI/$OCN/ClawModes.txt"   # edited in place, its line endings kept
		if grep -q '^kext\.NativeTouchID\.kext=' "$mf"; then perl -pi -e 's/^(kext\.NativeTouchID\.kext=)[^\r\n]*/${1}display,accel/' "$mf"
		elif grep -q $'\r' "$mf"; then printf 'kext.NativeTouchID.kext=display,accel\r\n' >> "$mf"
		else printf 'kext.NativeTouchID.kext=display,accel\n' >> "$mf"; fi
		local en=true; [ "$(mode_of)" = safe ] && en=false
		plutil -replace "Kernel.Add.$i.Enabled" -bool $en "$(CFG)"
		ok "NativeTouchID.kext on the EFI (Kernel > Add $i, after Lilu; off in Safe mode)"
	else
		perl -ni -e 'print unless /^kext\.NativeTouchID\.kext=/' "$MNT/EFI/$OCN/ClawModes.txt"
		while i=$(find_idx Kernel:Add BundlePath NativeTouchID.kext); do $PB -c "Delete :Kernel:Add:$i" "$(CFG)"; done
		rm -rf "$MNT/EFI/$OCN/Kexts/NativeTouchID.kext"
		ok "NativeTouchID.kext and its entry taken off the EFI"
	fi
	if [ $1 = add ] && { [ ! -f "$MNT/EFI/$OCN/Kexts/NativeTouchID.kext/Contents/Info.plist" ] || [ ! -f "$MNT/EFI/$OCN/Kexts/NativeTouchID.kext/Contents/MacOS/NativeTouchID" ] \
		|| ! plutil -lint "$(CFG)" >/dev/null; }; then
		rm -rf "$MNT/EFI/$OCN/Kexts/NativeTouchID.kext"; cp "$bk/EFI/$OCN/config.plist" "$(CFG)"
		cp "$bk/EFI/$OCN/ClawModes.txt" "$MNT/EFI/$OCN/ClawModes.txt" 2>/dev/null; efi_unmount; die "EFI check failed: put back as before"
	fi
	efi_unmount
}
fp_sudo() {   # on|off: Touch ID for sudo through /etc/pam.d/sudo_local (survives macOS updates); the password always works
	case $1 in
	on)
		if [ -e /etc/pam.d/sudo_local ]; then
			grep -q '^auth[[:space:]].*pam_tid.so' /etc/pam.d/sudo_local && { ok "sudo_local already has Touch ID"; return 0; }
			die "/etc/pam.d/sudo_local exists and isn't ours: not changed"
		fi
		printf '%s\n' "# Touch ID for sudo, added by Claw Update (fingerprint); the password still works" \
			"auth       sufficient     pam_tid.so" > /etc/pam.d/sudo_local
		chmod 444 /etc/pam.d/sudo_local; mkdir -p "$(dirname $FP_SUDO)"; touch "$FP_SUDO"; ok "Touch ID for sudo on";;
	off)
		if [ -f "$FP_SUDO" ] && grep -q 'added by Claw Update (fingerprint)' /etc/pam.d/sudo_local 2>/dev/null; then rm -f /etc/pam.d/sudo_local; ok "Touch ID for sudo off"; fi
		rm -f "$FP_SUDO";;
	esac
}
fingerprint() {   # on|off|sudo-on|sudo-off|status
	case $1 in
	status)
		[ -f $FP_STAMP ] && ok "fingerprint (test) on" || ok "fingerprint (test) off"
		[ -f $FP_SUDO ] && ok "Touch ID for sudo on"
		launchctl print system/$FP_LABEL >/dev/null 2>&1 && ok "ntidd running" || ok "ntidd not running"
		kextstat 2>/dev/null | grep -q NativeTouchID && ok "NativeTouchID loaded" || ok "NativeTouchID not loaded"
		[ -x /usr/local/bin/ntidctl ] && /usr/local/bin/ntidctl status 2>/dev/null | head -20
		return 0;;
	on)
		[ -d "$(FP_SRC)/NativeTouchID.kext" ] || die "no fingerprint files on CLAWMAC (claw-gfx/fingerprint)"
		(cd "$(FP_SRC)" && shasum -a 256 -c --quiet SHA256SUMS) || die "fingerprint files damaged: nothing changed"
		fp_efi add
		launchctl bootout system/$FP_LABEL 2>/dev/null || true
		install -d -m 0755 /usr/local/libexec /usr/local/bin
		install -o root -g wheel -m 0755 "$(FP_SRC)/ntidd" /usr/local/libexec/ntidd
		install -o root -g wheel -m 0755 "$(FP_SRC)/ntidctl" /usr/local/bin/ntidctl
		install -o root -g wheel -m 0644 "$(FP_SRC)/$FP_LABEL.plist" /Library/LaunchDaemons/$FP_LABEL.plist
		touch /var/log/ntidd.log; chmod 600 /var/log/ntidd.log
		xattr -c /usr/local/libexec/ntidd /usr/local/bin/ntidctl /Library/LaunchDaemons/$FP_LABEL.plist 2>/dev/null || true
		launchctl bootstrap system /Library/LaunchDaemons/$FP_LABEL.plist 2>/dev/null || true
		mkdir -p "$(dirname $FP_STAMP)"; touch $FP_STAMP
		ok "fingerprint (test) on: restart, then System Settings > Touch ID & Password > Add Fingerprint"
		echo "The lock screen keeps asking for your password: this build keeps nothing made from it."
		echo "The reader gets its settings for each session; if it refuses that, they are stored on it (ntidd's log says which). The effect on Windows Hello is untested on this Claw.";;
	off)
		# the prints macOS added (tagged by NativeTouchID) come off the reader first; ntidd is started for it if it isn't
		# running. If that fails, everything stays as it is and off stops here, so they can still be cleared.
		if [ -f $FP_STAMP ] || [ -x /usr/local/libexec/ntidd ]; then
			if ! launchctl print system/$FP_LABEL >/dev/null 2>&1 && [ -f /Library/LaunchDaemons/$FP_LABEL.plist ]; then
				launchctl bootstrap system /Library/LaunchDaemons/$FP_LABEL.plist 2>/dev/null; sleep 3
			fi
			r=""; [ -x /usr/local/bin/ntidctl ] && r=$(tmo 20 /usr/local/bin/ntidctl clear 2>&1 | head -3)
			if [[ "$r" == ok:* ]]; then ok "macOS fingerprints cleared from the reader"
			elif [ -z "${CLAW_FP_FORCE_OFF:-}" ]; then
				die "the fingers added in macOS couldn't be cleared from the reader (${r:-ntidd did not answer}), so nothing was removed. Restart and turn it off again; or, to remove it anyway (those fingers stay on the reader, unused, until the fingerprint is turned on and off again): sudo CLAW_FP_FORCE_OFF=1 bash claw-wujie-gfx.sh fingerprint off"
			else warn "fingers added in macOS left on the reader (${r:-ntidd did not answer}); removing the rest as asked"; fi
		fi
		fp_sudo off
		launchctl bootout system/$FP_LABEL 2>/dev/null || true
		rm -f /Library/LaunchDaemons/$FP_LABEL.plist /usr/local/libexec/ntidd /usr/local/bin/ntidctl /var/run/ntid.sock   # /var/log/ntidd.log stays: it says whether the reader stored the settings
		rm -rf /var/db/NativeTouchID
		fp_efi remove
		rm -f $FP_STAMP
		ok "fingerprint (test) off: restart to unload it. Nothing here deletes Windows Hello's prints";;
	sudo-on) [ -f $FP_STAMP ] || die "turn the fingerprint on first"; fp_sudo on;;
	sudo-off) fp_sudo off;;
	*) die "fingerprint on|off|sudo-on|sudo-off|status";;
	esac
}
# One-tap backup of the setup, to a folder he picks (never uploaded): the EFI (with his serial numbers), the graphics
# driver in /Library and the drive's tools, with RESTORE.txt. "restore-backup <folder>" puts them back.
backup_setup() {   # <destination folder>
	local dest=${1:?destination folder} out
	[ -d "$dest" ] || die "no folder $dest"
	out="$dest/ClawMac-backup-$(date +%Y%m%d-%H%M%S)"
	mkdir -p "$out/Library/Extensions" "$out/Library/GPUBundles" || die "can't write to $dest"
	efi_mount
	ditto "$MNT/EFI" "$out/EFI" || { efi_unmount; rm -rf "$out"; die "could not copy the EFI: no backup made"; }
	efi_unmount
	local k; for k in $KEXTS; do [ -d "/Library/Extensions/$k" ] && ditto "/Library/Extensions/$k" "$out/Library/Extensions/$k"; done
	for k in NVMTLDriverLib.bundle nvmtl nvmtl-allow.txt; do [ -e "/Library/GPUBundles/$k" ] && ditto "/Library/GPUBundles/$k" "$out/Library/GPUBundles/$k"; done
	ditto "$HERE" "$out/claw-gfx" 2>/dev/null || true
	cp "$CLAWMAC_ROOT/claw-build.txt" "$out/" 2>/dev/null || true
	cat > "$out/RESTORE.txt" <<TXT
ClawMac backup, $(date '+%Y-%m-%d %H:%M'), build $(cat "$CLAWMAC_ROOT/claw-build.txt" 2>/dev/null || echo unknown).
Holds: the drive's EFI folder (OpenCore, its settings and YOUR SERIAL NUMBERS: keep it private, don't upload it),
the graphics driver from /Library (IntelXeFB, NMXAccel, NMXAGDC, the Metal libraries) and the drive's tools.
Restore in macOS: Terminal, then
  sudo bash /Volumes/CLAWMAC/claw-gfx/claw-wujie-gfx.sh restore-backup "<this folder>"
and restart. If macOS doesn't start: in Windows, copy this folder's EFI over the drive's EFI partition (ClawMacSetup's
Safe mode also gets you to a desktop).
TXT
	(cd "$out" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 shasum -a 256 > SHA256SUMS)
	ok "backup in $out ($(du -sh "$out" | cut -f1)); it holds your serial numbers, so keep it private"
}
restore_backup() {   # <ClawMac-backup folder>
	local b=${1:?backup folder} k
	[ -d "$b/EFI/OC" ] && [ -f "$b/SHA256SUMS" ] || die "$b is not a ClawMac backup"
	(cd "$b" && shasum -a 256 -c --quiet SHA256SUMS) || die "the backup's files are damaged: nothing changed"
	efi_restore "$b"
	for k in $KEXTS; do [ -d "$b/Library/Extensions/$k" ] && { rm -rf "/Library/Extensions/$k"; ditto "$b/Library/Extensions/$k" "/Library/Extensions/$k"; chown -R root:wheel "/Library/Extensions/$k"; }; done
	for k in NVMTLDriverLib.bundle nvmtl nvmtl-allow.txt; do [ -e "$b/Library/GPUBundles/$k" ] && { rm -rf "/Library/GPUBundles/$k"; ditto "$b/Library/GPUBundles/$k" "/Library/GPUBundles/$k"; }; done
	[ -n "${CLAW_EFI_DIR:-}" ] || aux_kc || warn "kernel extension collection not rebuilt"
	ok "restored from $b: restart the Claw"
}
efi_restore() {   # [backup folder]: the newest efi-backups entry back onto the EFI
	local bk=${1:-}
	# Undo means the last update: the backups taken before an AirDrop switch are left out (that switch undoes itself)
	[ -n "$bk" ] || bk=$(ls -d "$CLAWMAC_ROOT"/efi-backups/*/ 2>/dev/null | grep -v -- '-before-airdrop-\|-before-fingerprint-\|-before-sdcard-\|-before-bootlog-\|-before-screen2-\|-before-gfx-next' | sort | tail -1)
	[ -d "$bk/EFI/OC" ] || die "no EFI backup in $CLAWMAC_ROOT/efi-backups"
	case $(gt_get) in armed|started|failed) die "the graphics update's trial start hasn't finished: restart once and wait 5 minutes first";; esac
	efi_mount
	rm -rf "$MNT/EFI/OC.restoring" "$MNT/EFI/OC.old" && ditto "$bk/EFI/OC" "$MNT/EFI/OC.restoring" && diff -rq "$bk/EFI/OC" "$MNT/EFI/OC.restoring" >/dev/null ||
		{ rm -rf "$MNT/EFI/OC.restoring"; die "could not copy $bk: nothing changed"; }
	: > "$MNT/EFI/OC.restoring/.claw-checked"; sync
	mv "$MNT/EFI/OC" "$MNT/EFI/OC.old" && mv "$MNT/EFI/OC.restoring" "$MNT/EFI/OC" || { [ -d "$MNT/EFI/OC" ] || mv "$MNT/EFI/OC.old" "$MNT/EFI/OC"; die "restore failed: the backup is still in $bk"; }
	rm -f "$MNT/EFI/OC/.claw-checked"; rm -rf "$MNT/EFI/OC.old"; sync
	ok "EFI restored from ${bk#$CLAWMAC_ROOT/}"
	if [ -f "$GN/.installed" ] && [ -d "$GN/EFI/IntelXe.kext" ] && ! diff -rq "$GN/EFI/IntelXe.kext" "$MNT/EFI/OC/Kexts/IntelXe.kext" >/dev/null 2>&1; then
		gfxn_efi_kext "$GN/EFI/IntelXe.kext" && ok "the graphics update's IntelXe.kext kept (it goes with its /Library part)" || warn "could not put the graphics update's IntelXe.kext back"
	fi
	efi_unmount
}

case $CMD in
status) status;;
install)
	need_root; gpu_check
	install_lib
	if [ $KEEP = yes ] && ! grep -q -- '-intelxefb_off' <<<"$(nvram boot-args 2>/dev/null)"; then ok "EFI mode kept"
	else efi_mount; if [ $ACCEL = yes ]; then set_mode accel; else set_mode display; fi; efi_unmount; fi
	echo
	echo "Next:"
	echo "  1. System Settings > Privacy & Security: if blocked system software (NMXAccel/NMXAGDC) is listed, click Allow."
	[ -d /Applications/ClawKeyboard.app ] && echo "     Privacy & Security > Accessibility: turn on ClawKeyboard (the on-screen keyboard needs it)."
	echo "  2. Reboot from the CLAWMAC stick."
	if [ $ACCEL = yes ]; then echo "     Expect Metal 3: About This Mac > Graphics shows Intel Arc 140V."
	else echo "     Display mode: IntelXeFB drives the panel, no Metal yet. If that works: sudo bash $0 mode accel"; fi
	echo "  3. Black screen: boot Windows and run Make-ClawMacUSB.bat -SetMode safe."
	;;
mode)
	need_root; efi_mount; set_mode "$MODE"; efi_unmount
	if [ "$MODE" != safe ] && [ ! -d /Library/Extensions/IntelXeFB.kext ]; then warn "IntelXeFB.kext is not installed: run install first"; fi
	;;
reports) need_root; install_reports;;
tools) need_root; install_tools;;
ladder) need_root; case ${MODE_ARG:-start} in
	start) efi_mount; [ -n "$(modes_get accel)" ] || die "no accel line in ClawModes.txt"; ladder_step 1; efi_unmount
	       echo "Accel test set up: the Claw restarts by itself a few times (each start takes about 4 minutes, up to 4 settings) and ends on a working setting or back in display mode.";;
	check) ladder_check;;
	state) efi_mount; ladder_state; efi_unmount;;
	health) ladder_health;;
	*) die "ladder start|check|state|health";; esac;;
apply-update) need_root; apply_update "${POS:?update folder}";;
airdrop) [ "${POS:-status}" = status ] || need_root; airdrop "${POS:-status}";;
safari-wk) safariwk "${POS:-status}";;
wificc) case "${POS:-status}" in status|preview) ;; *) need_root;; esac; wificc "${POS:-status}";;
fingerprint) [ "${POS:-status}" = status ] || need_root; fingerprint "${POS:-status}";;
sdcard) [ "${POS:-status}" = status ] || need_root; sdcard "${POS:-status}";;
bootlog) [ "${POS:-status}" = status ] || need_root; bootlog "${POS:-status}";;
screen2) [ "${POS:-status}" = status ] || need_root; screen2 "${POS:-status}";;
reclaim) reclaim "${POS:-status}";;
reports-zip) need_root; reports_zip "${POS:?destination folder}";;
airdrop-record) need_root; airdrop_record "${POS:?destination folder}";;
login-keyboard) need_root; login_keyboard;;
backup) need_root; backup_setup "${POS:?destination folder}";;
restore-backup) need_root; restore_backup "${POS:?backup folder}";;
efi-restore) need_root; efi_restore "$POS";;
gfx-current) [ -f "$GN/.installed" ] || { [ -f /usr/local/share/claw/gfx.sha ] && [ "$(cat /usr/local/share/claw/gfx.sha)" = "$(gfx_sum)" ]; };;
gfx-next) case ${POS:-status} in status) gfxn_status;; check) need_root; gfxn_check;; undo) need_root; gfxn_undo_manual;;
	install) need_root; gfxn_install "${GFXN_DIR:?folder}";; *) die "gfx-next status|install <folder>|check|undo";; esac;;
uninstall) need_root; launchctl bootout system/com.claw.reports >/dev/null 2>&1; rm -f /Library/LaunchDaemons/com.claw.reports.plist
	[ -f "$WK_BIN" ] && bash "$WK_BIN" off >/dev/null 2>&1; launchctl bootout system/com.claw.safariwk >/dev/null 2>&1; rm -f "$WK_DAEMON" "$WK_BIN"
	launchctl bootout system/com.claw.brightness >/dev/null 2>&1; rm -f "$BR_DAEMON" /usr/local/bin/clawbright;
	launchctl bootout system/com.claw.power >/dev/null 2>&1; rm -f "$PW_DAEMON" /usr/local/bin/clawpower; rm -rf /var/run/claw /var/run/claw-power; uninstall_lib; efi_mount; set_mode safe; efi_unmount;;
*) sed -n '2,18p' "$0"; exit 2;;
esac
