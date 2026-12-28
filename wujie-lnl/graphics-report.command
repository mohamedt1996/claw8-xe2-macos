#!/bin/sh
# Graphics report: what the Arc 140V driver did, including the last boots that tried Accel (Metal). Writes
# graphics-report.txt on CLAWMAC (or /tmp) and prints a short summary to photograph. No changes, no password.
O=${CLAW_REPORT_DIR:-/Volumes/CLAWMAC}/graphics-report.txt; touch "$O" 2>/dev/null || O=/tmp/graphics-report.txt
tmo() { s=$1; shift; "$@" & p=$!; ( sleep "$s"; kill $p 2>/dev/null ) & k=$!; wait $p; r=$?; kill $k 2>/dev/null; return $r; }
{
  echo "== $(date) $(sw_vers -productVersion) $(sw_vers -buildVersion)"
  echo "== boot-args: $(nvram boot-args 2>/dev/null | cut -f2-)"
  CM=""; for c in "${CLAW_CLAWMAC:-}" /Volumes/CLAWMAC; do [ -n "$c" ] && [ -d "$c/claw-gfx" ] && { CM=$c; break; }; done
  echo "== build on the drive: $(cat "$CM/claw-build.txt" 2>/dev/null || echo unknown)   start: $(sysctl -n kern.bootsessionuuid 2>/dev/null)"
  echo "== switches (ClawModes.txt on the EFI is the source; boot-args above show what this start had)"
  BA=" $(nvram boot-args 2>/dev/null | cut -f2-) "
  case $BA in *" -itlawdl "*) echo "  AirDrop: on";; *) echo "  AirDrop: off";; esac
  # no case inside $( ): macOS's sh (bash 3.2) can't parse it, and the whole report printed nothing (Dec 27 15:39)
  TS=""; case $BA in *" clawscreen2=1 "*) TS=" (trial start)";; esac
  case $BA in *" -intelxefb_pipeb "*) echo "  USB-C screen: on$TS";; *) echo "  USB-C screen: off";; esac
  case $BA in *" -v "*) echo "  Boot messages: on";; *) echo "  Boot messages: off";; esac
  kmutil showloaded 2>/dev/null | grep -q RealtekCardReader && echo "  microSD: on" || echo "  microSD: off"
  ls /Users/*/Library/LaunchAgents/com.claw.tvtest.plist >/dev/null 2>&1 && echo "  Apple TV test: on" || echo "  Apple TV test: off"
  [ -f /usr/local/share/claw/fingerprint-on ] && echo "  Fingerprint: on" || echo "  Fingerprint: off"
  grep -q pam_tid /etc/pam.d/sudo_local 2>/dev/null && echo "  Touch ID for sudo: on" || echo "  Touch ID for sudo: off"
  echo "== desktop sessions this start (a new WindowServer means the desktop was replaced: a logout or a WindowServer end)"
  log show --last boot --style compact --predicate 'process == "loginwindow" AND (eventMessage CONTAINS[c] "logout" OR eventMessage CONTAINS[c] "log out" OR eventMessage CONTAINS[c] "WindowServer" OR eventMessage CONTAINS[c] "restart")' 2>/dev/null | tail -12
  log show --last boot --style compact --predicate 'process == "WindowServer" AND eventMessage CONTAINS[c] "Server is starting up"' 2>/dev/null | tail -6
  echo "== newest crash reports (system and user): process, when, why"
  ls -t /Library/Logs/DiagnosticReports/*.ips /Users/*/Library/Logs/DiagnosticReports/*.ips 2>/dev/null | head -12 | while IFS= read -r f; do
    j=$(head -c 6000 "$f" | tr -d '\n'); echo "  $(basename "$f" .ips)  $(echo "$j" | grep -o '"exception" *: *{[^}]*}' | head -1 | cut -c1-200) $(echo "$j" | grep -o '"termination" *: *{[^}]*}' | head -1 | cut -c1-160)"
  done
  echo "== protected video (TV app, Safari, Netflix and the like), last 6 h: copy protection or a missing pixel format?"
  log show --last 6h --style compact --predicate '(process == "TV" OR process CONTAINS "WebKit" OR process == "Safari" OR process == "VTDecoderXPCService" OR process == "mediaplaybackd" OR process == "coremediad" OR process == "fairplayd" OR process == "FairPlayHelper") AND (eventMessage CONTAINS[c] "FairPlay" OR eventMessage CONTAINS[c] "fpd" OR eventMessage CONTAINS[c] "DRM" OR eventMessage CONTAINS[c] "HDCP" OR eventMessage CONTAINS[c] "protected" OR eventMessage CONTAINS[c] "pixel format" OR eventMessage CONTAINS[c] "XR10" OR eventMessage CONTAINS[c] "BGRA10" OR eventMessage CONTAINS[c] "sandbox" OR eventMessage CONTAINS[c] "NVMTLDriverLib" OR messageType == fault)' 2>/dev/null | tail -150
  echo "== Apple TV app playback, last 6 h: decoder, render pipeline and content-key lines (titles, accounts and links left out)"
  # TV plays through mediaplaybackd and VTDecoderXPCService; -12906 no decoder, -12167 no render pipeline, -19152 content key
  log show --last 6h --style compact --predicate '(process == "TV" OR process == "mediaplaybackd" OR process == "VTDecoderXPCService" OR process == "coremediad" OR process == "fairplayd" OR process == "FairPlayHelper" OR process == "AppleTVAppPlaybackService" OR subsystem BEGINSWITH "com.apple.coremedia" OR subsystem BEGINSWITH "com.apple.avfoundation" OR subsystem BEGINSWITH "com.apple.videotoolbox") AND (eventMessage CONTAINS[c] "decompression session" OR eventMessage CONTAINS[c] "render pipeline" OR eventMessage CONTAINS[c] "signalled err" OR eventMessage CONTAINS[c] "FailedToPlayToEnd" OR eventMessage CONTAINS[c] "CoreMediaErrorDomain" OR eventMessage CONTAINS[c] "content key" OR eventMessage CONTAINS[c] "contentkey" OR eventMessage CONTAINS[c] "AppleGVA" OR eventMessage CONTAINS[c] "intelxedec" OR eventMessage CONTAINS[c] "intelxeav1" OR eventMessage CONTAINS[c] "-129" OR eventMessage CONTAINS[c] "-121" OR eventMessage CONTAINS[c] "-191" OR eventMessage CONTAINS[c] "-158" OR eventMessage CONTAINS[c] "codec" OR eventMessage CONTAINS[c] "hvc1" OR eventMessage CONTAINS[c] "avc1" OR eventMessage CONTAINS[c] "dvh1" OR eventMessage CONTAINS[c] "HDR" OR eventMessage CONTAINS[c] "DolbyVision" OR eventMessage CONTAINS[c] "RESOLUTION" OR eventMessage CONTAINS[c] "variant" OR eventMessage CONTAINS[c] "VTIsHardwareDecodeSupported" OR eventMessage CONTAINS[c] "protected")' 2>/dev/null \
    | sed -E 's#[a-z]+://[^ "<>]+#<link>#g; s#[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}#<account>#g; s#(title|name|show|episode|movie|account|dsid|adamId|playable|umc\.[a-z]+)([=:]) *"?[^,;"]*"?#\1\2<left out>#Ig; s#umc\.[A-Za-z0-9.]+#<id>#g' | tail -250
  echo "== NVRAM check: a harmless variable of ours, written at each start (by the report job), read back at the next"
  # shows whether a value written in macOS reaches the firmware and survives a restart on this machine (before any graphics trial relies on it)
  NV=3C1A7D52-9B4E-4F6A-8D2E-C1A5E0F7B913:ClawNvramCheck; prev=$(nvram "$NV" 2>/dev/null | awk '{print $2}'); BS=$(sysctl -n kern.bootsessionuuid 2>/dev/null | tr -d ' \r\n')
  echo "  found: ${prev:-none} (boot-<id> names the start that wrote it)"; echo "  this start: boot-${BS:-unknown}"
  if [ "$(id -u)" = 0 ]; then nvram "$NV=boot-${BS:-unknown}-written-$(date +%s)" && echo "  written: $(nvram "$NV" | awk '{print $2}')"; else echo "  (not written: run by the report job as root)"; fi
  echo "== video: what VideoToolbox offers here, and unprotected test streams (H.264, HEVC SDR, HEVC HDR10, a variant switch)"
  VT=""; for c in "${CLAW_CLAWMAC:-}" /Volumes/CLAWMAC; do [ -n "$c" ] && [ -x "$c/claw-gfx/clawvt" ] && [ -d "$c/claw-gfx/vt-streams" ] && { VT=$c/claw-gfx; break; }; done
  if [ -n "$VT" ]; then tmo 200 "$VT/clawvt" "$VT/vt-streams" --apple 2>&1 | head -150
    echo "== the playback stack's own lines while clawvt played (errors, and what it said about HEVC, codecs and variants)"
    log show --style compact --last 5m --predicate 'process == "clawvt" AND (messageType IN {16, 17} OR eventMessage CONTAINS[c] "hevc" OR eventMessage CONTAINS[c] "hvc1" OR eventMessage CONTAINS[c] "variant" OR eventMessage CONTAINS[c] "codec" OR eventMessage CONTAINS "16170")' 2>/dev/null | cut -c1-260 | tail -80
  else echo "  (clawvt or its streams not on CLAWMAC)"; fi
  echo "== our video decoders: test switch (Claw Update, TV test) and where they registered"
  ls /Users/*/Library/LaunchAgents/com.claw.tvtest.plist >/dev/null 2>&1 && echo "  TV test: on (our decoders kept out for that user)" || echo "  TV test: off"
  log show --last 6h --style compact --predicate 'eventMessage CONTAINS "intelxedec:"' 2>/dev/null | grep -v WebKit | tail -20
  echo "== intelxe nvram"; nvram -p 2>/dev/null | grep -i -e intelxe -e nmx
  echo "== loaded kexts"; kmutil showloaded 2>/dev/null | grep -i -e intelxe -e nmx -e lilu
  echo "== IOKit"; ioreg -lw0 -c IntelXeFramebuffer 2>/dev/null | grep -i -e IOClass -e guard -e model -e "IOFB" | head -60
  echo "== sysctl"; sysctl -a 2>/dev/null | grep -i -e intelxe -e nmx | head -80
  echo "== System Profiler"; system_profiler SPDisplaysDataType 2>/dev/null
  echo "== brightness (clawbright info: PWM registers, DPCD backlight block, what the brightness helper did)"
  if [ -x /usr/local/bin/clawbright ]; then /usr/local/bin/clawbright info 2>&1 | head -30; else echo "clawbright not installed"; fi
  log show --last boot --style compact --predicate 'eventMessage CONTAINS "backlight"' 2>/dev/null | tail -20
  K=$(mktemp /tmp/claw-gfxlog.XXXXXX)
  log show --last 8h --style compact --predicate 'eventMessage CONTAINS[c] "IntelXe" OR eventMessage CONTAINS[c] "NMX" OR eventMessage CONTAINS[c] "guard:"' > "$K" 2>/dev/null
  echo "== kernel log, last 8 h (IntelXe, NMX, guard)"
  tail -400 "$K"
  bt=$(sysctl -n kern.boottime 2>/dev/null | sed 's/.*{ sec = \([0-9]*\).*/\1/')
  echo "== this boot, first driver lines (IntelXe, NMX, guard)"
  [ -n "$bt" ] && awk -v b="$(date -r "$bt" '+%Y-%m-%d %H:%M:%S')" 'substr($0, 1, 19) >= b' "$K" | head -300
  rm -f "$K"
  # this start's crash reports first (not in the list the start job saved), then the rest by date: the Claw's clock
  # can be months off until Wi-Fi sets it, so dates alone can put this start's crashes behind older ones
  ws_ips() {
    snap=/var/tmp/claw-ips-at-boot.txt; all=$(ls -t /Library/Logs/DiagnosticReports/WindowServer*.ips /Library/Logs/DiagnosticReports/Retired/WindowServer*.ips 2>/dev/null)
    if [ -f "$snap" ] && [ "$(head -1 "$snap")" = "$(sysctl -n kern.bootsessionuuid 2>/dev/null)" ]; then
      echo "$all" | grep -vxF -f "$snap"; echo "$all" | grep -xF -f "$snap"
    else echo "$all"; fi | sed '/^$/d'
  }
  echo "== WindowServer crash reports (newest 4): reason, Apple's crash note, crashed thread"
  for f in $(ws_ips | head -4); do
    echo "-- $(basename "$f")"
    j=$(tr -d '\n' < "$f")
    for k in exception termination asi; do echo "$j" | grep -o "\"$k\" *: *{[^}]*}" | head -1 | cut -c1-1500; done
    echo "$j" | grep -o '"faultingThread" *: *[0-9]*' | head -1
    echo "$j" | grep -o '"symbol" *: *"[^"]*"' | head -40 | sed 's/"symbol" *: *//' | tr '\n' ' '; echo
  done
  # whole crash reports beside the report (the crash note can be longer than a line), and WindowServer's own log
  # lines for the 3 seconds before the newest crashes: CoreDisplay's assert text and what it read just before
  C="$(dirname "$O")/crash"; mkdir -p "$C" 2>/dev/null && for f in $(ws_ips | head -4); do cp -f "$f" "$C/" 2>/dev/null; done
  for f in $(ws_ips | head -2); do
    ts=$(basename "$f" | sed -n 's/.*-\([0-9]\{4\}-[0-9][0-9]-[0-9][0-9]\)-\([0-9][0-9]\)\([0-9][0-9]\)\([0-9][0-9]\).*/\1 \2:\3:\4/p')
    [ -n "$ts" ] || continue
    e=$(date -j -f '%Y-%m-%d %H:%M:%S' "$ts" +%s 2>/dev/null) || continue
    echo "== WindowServer log, 4 s before the crash at $ts"
    log show --start "$(date -r $((e - 4)) '+%Y-%m-%d %H:%M:%S')" --end "$(date -r $((e + 1)) '+%Y-%m-%d %H:%M:%S')" --style compact \
      --predicate 'process == "WindowServer" OR process == "ReportCrash" OR subsystem == "com.apple.CoreDisplay" OR subsystem == "com.apple.iopresentment"' 2>/dev/null \
      | grep -v -e BackBoard -e bluetooth -e BoardServices | head -250
  done
  echo "== WindowServer asserts and faults, last 3 h"
  log show --last 3h --style compact --predicate 'process == "WindowServer" AND (eventMessage CONTAINS[c] "assert" OR messageType == fault)' 2>/dev/null | grep -v BSCompoundAssertion | tail -60
  echo "== Metal driver files: modes, and whether WindowServer's user (_windowserver) can read them"
  for f in /Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/NVMTLDriverLib.bundle/Contents /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/Info.plist \
           /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS/NVMTLDriver /Library/GPUBundles/nvmtl; do
    r=$(sudo -n -u _windowserver /bin/test -r "$f" 2>/dev/null && echo readable || echo NOT-readable)
    echo "  $(ls -ld "$f" 2>&1 | awk '{print $1, $3, $4}')  $r  $f"
  done
  echo "== Safari's graphics process sandbox on this macOS: where it may map code (read only)"
  for sb in /System/Cryptexes/App/System/Library/StagedFrameworks/Safari/WebKit.framework/Versions/A/Resources/com.apple.WebKit.GPUProcess.sb \
            /System/Cryptexes/App/System/Library/Frameworks/WebKit.framework/Versions/A/Resources/com.apple.WebKit.GPUProcess.sb \
            /System/Library/Frameworks/WebKit.framework/Versions/A/Resources/com.apple.WebKit.GPUProcess.sb; do
    [ -f "$sb" ] || continue; echo "-- $sb"
    awk '/\(allow file-map-executable/ {on=1} on {print NR": "$0} on && /\)\)[ \t]*$/ {on=0}' "$sb" | head -60
    grep -n -i 'GPUBundles' "$sb" | head -10
  done
  echo "== Safari graphics (safari-wk: the Preview test, the switch, the mounts; read only)"
  W=/usr/local/libexec/claw-safari-wk; [ -f "$W" ] || W=$(dirname "$O")/../claw-gfx/safari-wk.sh
  [ -f "$W" ] && bash "$W" status 2>&1 | head -20
  mount | grep -i -e ClawWK -e "WebKit.framework" | head
  tail -20 /usr/local/share/claw/safari/safari-wk.log 2>/dev/null
  echo "-- graphics process: sandbox and library refusals, last 6 h"
  log show --last 6h --style compact --predicate 'process BEGINSWITH "com.apple.WebKit.GPU" AND (eventMessage CONTAINS[c] "deny" OR eventMessage CONTAINS[c] "sandbox" OR eventMessage CONTAINS[c] "library validation" OR eventMessage CONTAINS[c] "NVMTL" OR eventMessage CONTAINS[c] "not valid for use")' 2>/dev/null | tail -60
  ls -lt /Library/Logs/DiagnosticReports/com.apple.WebKit.GPU* /Users/*/Library/Logs/DiagnosticReports/com.apple.WebKit.GPU* 2>/dev/null | head -5
  echo "-- system volume (read only)"
  diskutil info / 2>/dev/null | grep -i -e sealed -e "APFS Snapshot Name"
  csrutil authenticated-root status 2>&1
  diskutil apfs listSnapshots / 2>&1 | grep -E "Name:|XID:|Purgeable"
  echo "== Accel test (ladder)"; cat "$(dirname "$O")/accel-ladder.txt" 2>/dev/null | tail -40
  echo "== accelerator (IOAccelerator, NMXAccel)"; ioreg -lw0 -r -c IOAccelerator 2>/dev/null | grep -i -e '"IOClass"' -e nmx -e NVAccel -e '"PerformanceStatistics"' -e Metal | cut -c1-400 | head -60
  echo "== display pipe and framebuffer state"; ioreg -lw0 -c IntelXeFramebuffer 2>/dev/null | grep -e IntelXeFB -e IOFBCurrentPixel -e IOFBScalerInfo | cut -c1-300 | head -40
  up=$(( $(date +%s) - ${bt:-$(date +%s)} )); mins=$(( up / 60 + 1 )); [ $mins -gt 30 ] && mins=30
  echo "== WindowServer and display services, this start (first ${mins} min)"
  log show --last ${mins}m --style compact --predicate '(process == "WindowServer" AND (eventMessage CONTAINS[c] "display" OR eventMessage CONTAINS[c] "Presentment" OR eventMessage CONTAINS[c] "Metal" OR eventMessage CONTAINS[c] "framebuffer" OR eventMessage CONTAINS[c] "crash" OR eventMessage CONTAINS[c] "assert")) OR subsystem == "com.apple.iopresentment" OR subsystem == "com.apple.CoreDisplay"' 2>/dev/null | head -300
  echo "== WindowServer / Metal errors, last 3 h"
  log show --last 3h --style compact --predicate '(process == "WindowServer" OR eventMessage CONTAINS[c] "MTL") AND messageType == error' 2>/dev/null | tail -150
  echo "== report complete"
} > "$O" 2>&1
echo "Graphics report saved to $O"
echo "-- driver:"; kmutil showloaded 2>/dev/null | grep -i -e intelxe -e nmx | awk '{print $NF}' | head
echo "-- guard:"; grep -i "guard" "$O" | tail -6
echo "-- metal:"; system_profiler SPDisplaysDataType 2>/dev/null | grep -i -e "Chipset" -e "Metal" -e "Resolution" | head -4
echo "Send a photo of this screen."
