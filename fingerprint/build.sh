#!/bin/bash
# Builds the Fingerprint (test) package: NativeTouchID (pinned) without the lock-screen keybag cache and without the
# reader's delete-all tool. Out: $1/ClawMac-fingerprint (kext, ntidd, ntidctl, daemon plist, licences, SHA256SUMS).
# macOS with Xcode (CI: macos-15-intel). Used by fingerprint.yml and wujie-lnl.yml.
set -euo pipefail
OUT=${1:?out dir}; W=${2:-$PWD/fp-work}
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/UPSTREAM"
rm -rf "$W"; mkdir -p "$W"; cd "$W"
git init -q ntid && git -C ntid fetch -q --depth 1 "$NTID_URL" "$NTID_COMMIT" && git -C ntid checkout -q FETCH_HEAD
git -C ntid submodule update --init --depth 1 || true
test "$(git -C ntid rev-parse HEAD)" = "$NTID_COMMIT"
curl -fsSL --retry 3 -o lilu.zip "$LILU_SDK_URL"; echo "$LILU_SDK_SHA256  lilu.zip" | shasum -a 256 -c
unzip -q lilu.zip -d lilu && cp -R lilu/Lilu.kext ntid/Lilu.kext
git init -q ntid/MacKernelSDK && git -C ntid/MacKernelSDK fetch -q --depth 1 "$MKSDK_URL" "$MKSDK_COMMIT" && git -C ntid/MacKernelSDK checkout -q FETCH_HEAD
python3 "$HERE/patch-no-keybag-cache.py" ntid
(cd ntid && xcodebuild -project NativeTouchID.xcodeproj -alltargets -configuration Release ARCHS=x86_64 \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO SYMROOT="$PWD/build" | tail -20)
R=ntid/build/Release; O=$OUT/ClawMac-fingerprint; rm -rf "$O"; mkdir -p "$O"
cp -R "$R/NativeTouchID/NativeTouchID.kext" "$O/"; cp "$R/ntidd/ntidd" "$R/ntidctl/ntidctl" "$O/"
cp ntid/NativeTouchID/daemon/com.lzhoang2801.ntidd.plist "$O/"
# ntidd logs to /var/log/ntidd.log (root's; the start job keeps it under 1 MB), with --verbose where ntidd has it
P="$O/com.lzhoang2801.ntidd.plist"
plutil -replace StandardOutPath -string /var/log/ntidd.log "$P"; plutil -replace StandardErrorPath -string /var/log/ntidd.log "$P"
if strings "$R/ntidd/ntidd" > "$O/.v.str" && grep -q -- '--verbose' "$O/.v.str"; then
	plutil -extract ProgramArguments json -o - "$P" | grep -q -- '--verbose' || plutil -insert ProgramArguments -string --verbose -append "$P"
	echo "ntidd: --verbose on"
else echo "ntidd: no --verbose option (log without it)"; fi
rm -f "$O/.v.str"; plutil -lint "$P"; plutil -p "$P"
cp ntid/LICENSE* "$O/" 2>/dev/null || true
K="$O/NativeTouchID.kext/Contents/MacOS/NativeTouchID"
file "$K" "$O/ntidd" "$O/ntidctl"
strings "$K" > "$O/.k.str"; strings "$O/ntidd" > "$O/.d.str"   # whole lists first: grep -q in a pipe cuts strings off (SIGPIPE)
grep -q 'lock-screen keybag cache left out' "$O/.k.str" || { echo "::error::keybag patch not in the kext"; exit 1; }
grep -q 'reset left out' "$O/.d.str" || { echo "::error::reader reset not refused in ntidd"; exit 1; }
grep -q 'reader checked: none left' "$O/.d.str" || { echo "::error::clear check not in ntidd"; exit 1; }
for k in 'match start op' 'match end op' 'cancel op' 'stale replies drained' 'not sent again' 'reported as unlocked'; do
	grep -q "$k" "$O/.d.str" || { echo "::error::match log line '$k' not in ntidd"; exit 1; }; done
rm -f "$O/.k.str" "$O/.d.str"
printf '%s\n' "NativeTouchID $NTID_URL $NTID_COMMIT (BSD-3-Clause): lock-screen keybag cache and the reader's delete-all tool left out" \
  "Lilu SDK $LILU_SDK_URL; built by ${GITHUB_REPOSITORY:-local} ${GITHUB_SHA:-}" > "$O/SOURCES.txt"
(cd "$O" && find . -type f ! -name SHA256SUMS | sort | xargs shasum -a 256 > SHA256SUMS)
echo "fingerprint package: $O"
