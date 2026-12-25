#!/bin/sh
# Finish setup: for when macOS setup hangs on one of its last screens (e.g. "Update Mac automatically") after the
# user account was made. Run from Recovery's Terminal (Shell > Open > CLAWMAC > Finish setup.terminal). It marks
# setup as done on Macintosh HD, so the next start goes to the login screen. It refuses if no user account exists.
DATA=${CLAW_DATA:-}
if [ -z "$DATA" ]; then
  for v in "/Volumes/Macintosh HD - Data" "/Volumes/Data"; do [ -d "$v/private/var/db" ] && DATA=$v && break; done
fi
if [ -z "$DATA" ]; then        # not mounted yet: mount the Data volume next to "Macintosh HD"
  dev=$(diskutil apfs list 2>/dev/null | awk '/APFS Volume Disk \(Role\):/ {d=$NF} /Name:/ && /Macintosh HD - Data/ {print d; exit}' | tr -d '()')
  [ -z "$dev" ] && dev=$(diskutil list 2>/dev/null | awk '/Macintosh HD - Data/ {print $NF; exit}')
  [ -n "$dev" ] && diskutil mount "$dev" >/dev/null 2>&1
  for v in "/Volumes/Macintosh HD - Data" "/Volumes/Data"; do [ -d "$v/private/var/db" ] && DATA=$v && break; done
fi
[ -n "$DATA" ] || { echo "STOPPED: Macintosh HD - Data not found. Nothing changed."; exit 1; }
users=""     # accounts made by setup: a local user record with an id of 501 or more (as Setup Assistant makes)
for f in "$DATA"/private/var/db/dslocal/nodes/Default/users/*.plist; do
  [ -f "$f" ] || continue
  id=$(plutil -extract uid.0 raw "$f" 2>/dev/null) || continue
  [ "$id" -ge 501 ] 2>/dev/null && users="$users$(basename "$f" .plist) "
done
[ -n "$users" ] || { echo "STOPPED: no user account on $DATA yet, so setup has to finish normally. Nothing changed."; exit 1; }
touch "$DATA/private/var/db/.AppleSetupDone" || { echo "STOPPED: could not write to $DATA. Nothing changed."; exit 1; }
echo "Setup marked as done on $DATA (account: $users)."
echo "Restart (Apple menu > Restart) and start macOS from the Lexar: it goes to the login screen."
