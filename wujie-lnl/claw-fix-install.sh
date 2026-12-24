#!/bin/sh
# Installs macOS with no internet, from Apple's full installer that ClawMacSetup put on the MACINSTALL part.
# By touch in the macOS installer: Utilities > Terminal, Shell > Open..., CLAWMAC > "Install macOS.terminal" > Open.
# (With a keyboard: sh /Volumes/CLAWMAC/i.) Nothing to type. Safe to run again.
#  1. erases the empty MACOS part as APFS "Macintosh HD" (asks only if it holds files); a Macintosh HD that
#     exists is used as it is, never erased
#  2. unpacks "Install macOS ....app" onto it with Apple's installer
#  3. puts the package into the app as Contents/SharedSupport/SharedSupport.dmg, as the package's own postinstall
#     does (a plain copy across volumes; that step can fail in the installer, so it is done here)
#  4. opens Apple's installer window (works by touch)
PKG="${CLAW_PKG:-/Volumes/MACINSTALL/InstallAssistant.pkg}"
NAME="${CLAW_TARGET_NAME:-Macintosh HD}"      # tests use another name (a normal Mac has /Volumes/Macintosh HD)
T="${CLAW_TARGET:-/Volumes/$NAME}"
size_of() { ls -ln "$1" 2>/dev/null | awk '{print $5}'; }
copy_progress() {   # cp in the background, a progress line every few seconds; returns cp's own exit code
	src=$1; dst=$2; total=$3; every=${CLAW_PROGRESS_SECS:-5}
	used0=$(df -k "$T" | awk 'NR==2 {print $3}')
	cp "$src" "$dst" &
	pid=$!
	while kill -0 "$pid" 2>/dev/null; do
		sleep "$every"
		now=$(size_of "$dst"); now=${now:-0}
		if [ "$now" -ge "$total" ]; then   # size shown in full before the data is there: count the volume's used space
			now=$(( ( $(df -k "$T" | awk 'NR==2 {print $3}') - used0 ) * 1024 ))
			[ "$now" -lt 0 ] && now=0
		fi
		[ "$now" -gt "$total" ] && now=$total
		printf '\r  %3d%%   %d.%d of %d.%d GB copied ' $(( now * 100 / total )) $(( now / 1000000000 )) $(( now / 100000000 % 10 )) \
			$(( total / 1000000000 )) $(( total / 100000000 % 10 ))
	done
	wait "$pid"; rc=$?
	echo
	return $rc
}
stop() {
	echo; echo "STOPPED: $1"
	echo "---- last lines of /var/log/install.log about the package ----"
	grep -E 'InstallAssistant|postinstall|link_shared|SharedSupport|PKInstall|Error|error|failed' /var/log/install.log 2>/dev/null | tail -18 | cut -c1-200
	exit 1
}
[ -f "$PKG" ] || stop "No $PKG. Run 'Add offline macOS installer' in ClawMacSetup on Windows (it resumes a download)."
PSIZE=$(size_of "$PKG")
echo "Package: $PKG ($PSIZE bytes)"

if [ ! -d "$T" ] && diskutil info /Volumes/MACOS 2>/dev/null | grep -q 'APFS'; then T=/Volumes/MACOS; fi   # already erased as APFS
if [ ! -d "$T" ]; then
	whole=$(diskutil info /Volumes/CLAWMAC | awk -F': *' '/Part of Whole/ {print $2}')
	mac=$(diskutil list "$whole" | awk '/ MACOS / {print $NF}' | head -1)
	[ -n "$mac" ] || stop "No MACOS part on $whole and no $T."
	diskutil mount "$mac" >/dev/null 2>&1
	mp=$(diskutil info "$mac" | awk -F': *' '/Mount Point/ {print $2}')
	files=""
	# shellcheck disable=SC2010  # names are only shown and counted
	[ -n "$mp" ] && files=$(ls -A "$mp" 2>/dev/null | grep -v -E '^(\.fseventsd|\.Spotlight-V100|\.Trashes|\.TemporaryItems|\.DS_Store|System Volume Information|\._.*)$')
	if [ -n "$files" ]; then
		printf 'MACOS (%s) holds files:\n%s\nErase it as APFS "%s"? Type y and press Return: ' "$mac" "$files" "$NAME"
		read -r ans
		[ "$ans" = y ] || { echo "Nothing changed."; exit 1; }
	fi
	echo "Erasing the MACOS part ($mac) as APFS \"$NAME\" ..."
	diskutil eraseVolume APFS "$NAME" "$mac" || stop "diskutil could not erase $mac"
fi
echo "Target: $T"

APP=$(ls -d "$T"/Applications/Install\ macOS*.app 2>/dev/null | head -1)
if [ -z "$APP" ] || [ ! -x "$APP/Contents/MacOS/InstallAssistant" ]; then
	echo "Unpacking Apple's installer app onto $T ..."
	installer -pkg "$PKG" -target "$T"
	rc=$?
	APP=$(ls -d "$T"/Applications/Install\ macOS*.app 2>/dev/null | head -1)
	[ -n "$APP" ] && [ -x "$APP/Contents/MacOS/InstallAssistant" ] || stop "installer did not unpack the app (exit $rc)"
	[ $rc -eq 0 ] || echo "(installer reported an error in the package's last step; doing that step here)"
else
	echo "App already unpacked: $APP"
fi

SS="$APP/Contents/SharedSupport"
if [ "$(size_of "$SS/SharedSupport.dmg")" != "$PSIZE" ]; then
	free=$(df -k "$T" | awk 'NR==2 {print $4}')
	[ "$free" -gt $(( PSIZE / 1024 + 1048576 )) ] || stop "Not enough room on $T for the 18 GB copy ($free KB free)."
	echo "Copying the package into the app as SharedSupport.dmg (about 18 GB, 10 to 20 minutes) ..."
	mkdir -p "$SS" && chmod 0755 "$SS" || stop "cannot make $SS"
	rm -f "$SS/SharedSupport.dmg"
	copy_progress "$PKG" "$SS/SharedSupport.dmg" "$PSIZE" || stop "the copy failed"
	[ "$(size_of "$SS/SharedSupport.dmg")" = "$PSIZE" ] || stop "the copy is incomplete"
	chmod 0644 "$SS/SharedSupport.dmg"; chown root:wheel "$SS/SharedSupport.dmg" 2>/dev/null
	chflags -h norestricted "$SS/SharedSupport.dmg" 2>/dev/null
fi
echo "SharedSupport.dmg in place ($(size_of "$SS/SharedSupport.dmg") bytes)."
[ -n "$CLAW_NO_LAUNCH" ] && exit 0
echo "Opening $(basename "$APP"). Tap Continue, Agree, pick $(basename "$T"), Continue."
if [ -x "$APP/Contents/MacOS/InstallAssistant_springboard" ]; then
	"$APP/Contents/MacOS/InstallAssistant_springboard"
else
	"$APP/Contents/MacOS/InstallAssistant"
fi
