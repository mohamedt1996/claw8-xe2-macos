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
  echo "== kernel log, last 24 h (IntelXe, NMX, guard)"
  log show --last 24h --style compact --predicate 'eventMessage CONTAINS[c] "IntelXe" OR eventMessage CONTAINS[c] "NMX" OR eventMessage CONTAINS[c] "guard:"' 2>/dev/null | tail -400
  bt=$(sysctl -n kern.boottime 2>/dev/null | sed 's/.*sec = \([0-9]*\).*/\1/')
  echo "== this boot, first driver lines (IntelXe, NMX, guard)"
  [ -n "$bt" ] && log show --start "$(date -r "$bt" '+%Y-%m-%d %H:%M:%S')" --style compact --predicate 'eventMessage CONTAINS[c] "IntelXe" OR eventMessage CONTAINS[c] "NMX" OR eventMessage CONTAINS[c] "guard:"' 2>/dev/null | head -300
  echo "== WindowServer crash reports (newest 4): reason, Apple's crash note, crashed thread"
  for f in $(ls -t /Library/Logs/DiagnosticReports/WindowServer*.ips /Library/Logs/DiagnosticReports/Retired/WindowServer*.ips 2>/dev/null | head -4); do
    echo "-- $(basename "$f")"
    j=$(tr -d '\n' < "$f")
    for k in exception termination asi; do echo "$j" | grep -o "\"$k\" *: *{[^}]*}" | head -1 | cut -c1-1500; done
    echo "$j" | grep -o '"faultingThread" *: *[0-9]*' | head -1
    echo "$j" | grep -o '"symbol" *: *"[^"]*"' | head -40 | sed 's/"symbol" *: *//' | tr '\n' ' '; echo
  done
  echo "== WindowServer / Metal errors, last 24 h"
  log show --last 24h --style compact --predicate '(process == "WindowServer" OR eventMessage CONTAINS[c] "MTL") AND messageType == error' 2>/dev/null | tail -150
} > "$O" 2>&1
echo "Graphics report saved to $O"
echo "-- driver:"; kmutil showloaded 2>/dev/null | grep -i -e intelxe -e nmx | awk '{print $NF}' | head
echo "-- guard:"; grep -i "guard" "$O" | tail -6
echo "-- metal:"; system_profiler SPDisplaysDataType 2>/dev/null | grep -i -e "Chipset" -e "Metal" -e "Resolution" | head -4
echo "Send a photo of this screen."
