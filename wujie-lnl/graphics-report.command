#!/bin/sh
# Graphics report: what the Arc 140V driver did, including the last boots that tried Accel (Metal). Writes
# graphics-report.txt on CLAWMAC (or /tmp) and prints a short summary to photograph. No changes, no password.
O=${CLAW_REPORT_DIR:-/Volumes/CLAWMAC}/graphics-report.txt; touch "$O" 2>/dev/null || O=/tmp/graphics-report.txt
{
  echo "== $(date) $(sw_vers -productVersion) $(sw_vers -buildVersion)"
  echo "== boot-args: $(nvram boot-args 2>/dev/null | cut -f2-)"
  echo "== intelxe nvram"; nvram -p 2>/dev/null | grep -i -e intelxe -e nmx
  echo "== loaded kexts"; kmutil showloaded 2>/dev/null | grep -i -e intelxe -e nmx -e lilu
  echo "== IOKit"; ioreg -lw0 -c IntelXeFramebuffer 2>/dev/null | grep -i -e IOClass -e guard -e model -e "IOFB" | head -60
  echo "== sysctl"; sysctl -a 2>/dev/null | grep -i -e intelxe -e nmx | head -80
  echo "== System Profiler"; system_profiler SPDisplaysDataType 2>/dev/null
  echo "== brightness (clawbright info: PWM registers, DPCD backlight block, what the brightness helper did)"
  if [ -x /usr/local/bin/clawbright ]; then /usr/local/bin/clawbright info 2>&1 | head -30; else echo "clawbright not installed"; fi
  log show --last boot --style compact --predicate 'eventMessage CONTAINS "backlight"' 2>/dev/null | tail -20
  K=$(mktemp /tmp/claw-gfxlog.XXXXXX)
  log show --last 24h --style compact --predicate 'eventMessage CONTAINS[c] "IntelXe" OR eventMessage CONTAINS[c] "NMX" OR eventMessage CONTAINS[c] "guard:"' > "$K" 2>/dev/null
  echo "== kernel log, last 24 h (IntelXe, NMX, guard)"
  tail -400 "$K"
  bt=$(sysctl -n kern.boottime 2>/dev/null | sed 's/.*sec = \([0-9]*\).*/\1/')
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
  echo "== WindowServer asserts and faults, last 24 h"
  log show --last 24h --style compact --predicate 'process == "WindowServer" AND (eventMessage CONTAINS[c] "assert" OR messageType == fault)' 2>/dev/null | grep -v BSCompoundAssertion | tail -60
  echo "== Metal driver files: modes, and whether WindowServer's user (_windowserver) can read them"
  for f in /Library/GPUBundles/NVMTLDriverLib.bundle /Library/GPUBundles/NVMTLDriverLib.bundle/Contents /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/Info.plist \
           /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS /Library/GPUBundles/NVMTLDriverLib.bundle/Contents/MacOS/NVMTLDriver /Library/GPUBundles/nvmtl; do
    r=$(sudo -n -u _windowserver /bin/test -r "$f" 2>/dev/null && echo readable || echo NOT-readable)
    echo "  $(ls -ld "$f" 2>&1 | awk '{print $1, $3, $4}')  $r  $f"
  done
  echo "== Accel test (ladder)"; cat "$(dirname "$O")/accel-ladder.txt" 2>/dev/null | tail -40
  echo "== accelerator (IOAccelerator, NMXAccel)"; ioreg -lw0 -r -c IOAccelerator 2>/dev/null | grep -i -e '"IOClass"' -e nmx -e NVAccel -e '"PerformanceStatistics"' -e Metal | cut -c1-400 | head -60
  echo "== display pipe and framebuffer state"; ioreg -lw0 -c IntelXeFramebuffer 2>/dev/null | grep -e IntelXeFB -e IOFBCurrentPixel -e IOFBScalerInfo | cut -c1-300 | head -40
  up=$(( $(date +%s) - ${bt:-$(date +%s)} )); mins=$(( up / 60 + 1 )); [ $mins -gt 30 ] && mins=30
  echo "== WindowServer and display services, this start (first ${mins} min)"
  log show --last ${mins}m --style compact --predicate '(process == "WindowServer" AND (eventMessage CONTAINS[c] "display" OR eventMessage CONTAINS[c] "Presentment" OR eventMessage CONTAINS[c] "Metal" OR eventMessage CONTAINS[c] "framebuffer" OR eventMessage CONTAINS[c] "crash" OR eventMessage CONTAINS[c] "assert")) OR subsystem == "com.apple.iopresentment" OR subsystem == "com.apple.CoreDisplay"' 2>/dev/null | head -300
  echo "== WindowServer / Metal errors, last 24 h"
  log show --last 24h --style compact --predicate '(process == "WindowServer" OR eventMessage CONTAINS[c] "MTL") AND messageType == error' 2>/dev/null | tail -150
  echo "== protected video (TV app, Safari, Netflix and the like), last 24 h: copy protection or a missing pixel format?"
  log show --last 24h --style compact --predicate '(process == "TV" OR process CONTAINS "WebKit" OR process == "Safari" OR process == "VTDecoderXPCService" OR process == "mediaplaybackd" OR process == "coremediad" OR process == "fairplayd" OR process == "FairPlayHelper") AND (eventMessage CONTAINS[c] "FairPlay" OR eventMessage CONTAINS[c] "fpd" OR eventMessage CONTAINS[c] "DRM" OR eventMessage CONTAINS[c] "HDCP" OR eventMessage CONTAINS[c] "protected" OR eventMessage CONTAINS[c] "pixel format" OR eventMessage CONTAINS[c] "XR10" OR eventMessage CONTAINS[c] "BGRA10" OR eventMessage CONTAINS[c] "sandbox" OR eventMessage CONTAINS[c] "NVMTLDriverLib" OR messageType == fault)' 2>/dev/null | tail -150
} > "$O" 2>&1
echo "Graphics report saved to $O"
echo "-- driver:"; kmutil showloaded 2>/dev/null | grep -i -e intelxe -e nmx | awk '{print $NF}' | head
echo "-- guard:"; grep -i "guard" "$O" | tail -6
echo "-- metal:"; system_profiler SPDisplaysDataType 2>/dev/null | grep -i -e "Chipset" -e "Metal" -e "Resolution" | head -4
echo "Send a photo of this screen."
