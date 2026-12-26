#!/bin/bash
# Double-click this in macOS (Finder, on the CLAWMAC drive). First time: installs the Claw's graphics driver, the
# controller tool (clawpad) and the on-screen keyboard (ClawKeyboard) from claw-gfx/, and switches the drive's EFI to
# display mode. After that: checks the drivers (touch, Wi-Fi, controller, keyboard, audio, graphics). When Accel has
# not been tried with the Accel test yet, it offers to start it (the Claw then restarts by itself a few times).
cd "$(dirname "$0")" || exit 1
G=./claw-gfx/claw-wujie-gfx.sh
mkdir -p reports 2>/dev/null && exec > >(tee -a reports/claw-setup.log) 2>&1   # in ClawMacSetup's hardware report
echo "== $(date '+%Y-%m-%d %H:%M:%S') Claw Setup, drive files from build $(cat claw-build.txt 2>/dev/null || echo unknown)"
echo "Claw setup: macOS asks for your Mac password (the one you made in the installer)."
echo
restart_needed=no
if [ -d /Library/Extensions/IntelXeFB.kext ] && ! bash "$G" gfx-current; then
	echo "The drive has a newer Claw graphics driver: installing it."
	sudo bash "$G" install --keep-mode && restart_needed=yes
elif [ -d /Library/Extensions/IntelXeFB.kext ]; then
	sudo bash "$G" status
	[ -f /Library/LaunchDaemons/com.claw.reports.plist ] || sudo bash "$G" reports
	sudo bash "$G" tools
	echo
	read -r -p "Reinstall the Claw drivers? [y/N] " a
	case $a in [yY]*) sudo bash "$G" install --keep-mode && restart_needed=yes;; esac
else
	sudo bash "$G" install && restart_needed=yes
fi
echo
state=$(sudo bash "$G" ladder state 2>/dev/null | sed -n 's/^ladder: //p')
# empty also for a "failed" from an earlier build's fixes and for a test start that never finished (ladder state)
if [ -d /Library/Extensions/IntelXeFB.kext ] && [ -z "$state" ]; then
	echo "Accel test (Metal): the Claw tries several Accel settings by itself. It restarts a few times, about"
	echo "4 minutes each, and ends on a setting that works or back in Display mode. Leave it alone until it stops"
	echo "restarting. To stop it at any time: ClawMacSetup in Windows, Display, Apply to drive."
	if read -r -t 30 -p "Press Enter to start it now, or type n and Enter to skip (starts by itself in 30 s): " a; then :; else echo; a=""; fi
	case $a in [nN]*) echo "Accel test not started.";;
	*) sudo bash "$G" reports >/dev/null   # the start job that runs the test must be this build's
	   if sudo env CLAW_LADDER_LOG="$PWD/reports/accel-ladder.txt" bash "$G" ladder start; then
		echo "Restarting now..."; sleep 3; [ -n "${CLAW_NO_REBOOT:-}" ] && { echo "(restart skipped: CLAW_NO_REBOOT)"; exit 0; }
		sudo shutdown -r now; exit 0
	   fi;; esac
elif [ "${state%%:*}" = done ]; then echo "Accel test: done, Accel works with setting ${state#done:}."
elif [ "$state" = failed ]; then echo "Accel test: no setting worked yet; the drive is in Display mode. Send graphics-report.txt from CLAWMAC/reports."
elif [ "${state%%:*}" = running ]; then echo "Accel test: running (setting ${state#running:})."
fi
[ $restart_needed = yes ] && echo "Restart the Claw to use the new driver, then double-click 'Claw Setup' again to check it."
echo
read -n 1 -r -s -p "Press any key to close this window."
echo
