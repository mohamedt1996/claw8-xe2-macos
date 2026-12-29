#!/bin/bash
# safari-wk.sh: Safari's fast graphics without changing macOS. WebKit's graphics process reads its sandbox rules at
# run time from com.apple.WebKit.GPUProcess.sb in its WebKit framework's Resources (WebKit GPUProcessMac.mm), and
# Apple's rules let it load code only from macOS's own folders, so it can't load the Metal driver in /Library/GPUBundles
# (his Dec 28 report: "file system sandbox blocked mmap()"). Here a copy of that Resources folder, identical file for
# file except one added rule, is mounted read-only over the original while it's switched on. Nothing on disk in macOS
# or in the app changes, and a restart or an unmount gives Apple's rules back.
# The added rule allows only our two driver folders, and only while they are root's and nobody else can write them:
#   (allow file-map-executable (subpath "/Library/GPUBundles/NVMTLDriverLib.bundle") (subpath "/Library/GPUBundles/nvmtl"))
# Measured on GitHub's macOS 26.7.3 Intel machine (Dec 28): Safari Technology Preview and Safari both read the rule
# file through the mount; their graphics processes then allow those two folders and still refuse everything else.
#
#   test    stage 1, Safari Technology Preview (he downloads it from Apple; never changed on disk): the mount over the
#           Preview's own WebKit Resources, a test page (canvas, WebGL, a video) in the Preview, and checks: the
#           driver is loaded in its graphics process, the page draws, no graphics process crash. Pass or fail is saved
#           with the macOS build and the driver; the Preview gets Apple's rules back once he quits it.
#   on      stage 2, Safari: only after a stage 1 pass for this macOS build and this driver. Mounted after login by the
#           com.claw.safariwk daemon (never while Safari or anything using its WebKit runs: he quits Safari), then the
#           same test page in Safari. Off by itself after a start that didn't finish, a graphics process crash,
#           a failed check, or a new macOS or driver.
#   off     the switch off; unmounted now, or as soon as Safari is closed (a restart does it too). Turn it off before
#           a macOS update (a new macOS turns it off by itself and needs both checks again).
#   status  read only
#   daemon  run by launchd (com.claw.safariwk) at every start
# Tests (GitHub's machine): CLAW_WK_STATE (state folder), CLAW_WK_SAFARI_RES / CLAW_WK_STP_APP (targets),
# CLAW_WK_LIB (instead of /Library/GPUBundles), CLAW_WK_TEST=1 (the driver need not be loaded: no Arc GPU there),
# CLAW_WK_GOOD_SECS (seconds after the mount until the start counts as finished), CLAW_WK_VIDEO (test video).
PATH=/usr/bin:/bin:/usr/sbin:/sbin
CL=${CLAW_CLAWMAC:-/Volumes/CLAWMAC}
ST=${CLAW_WK_STATE:-/usr/local/share/claw/safari}
LIB=${CLAW_WK_LIB:-/Library/GPUBundles}
STP=${CLAW_WK_STP_APP:-/Applications/Safari Technology Preview.app}
SAFARI_WK=/System/Cryptexes/App/System/Library/StagedFrameworks/Safari/WebKit.framework
RULE="(allow file-map-executable (subpath \"$LIB/NVMTLDriverLib.bundle\") (subpath \"$LIB/nvmtl\"))"
SB=com.apple.WebKit.GPUProcess.sb
VOL=ClawWK
GOOD_SECS=${CLAW_WK_GOOD_SECS:-600}
DRIVER=$LIB/NVMTLDriverLib.bundle/Contents/MacOS/NVMTLDriver
LOG=$ST/safari-wk.log
say() { printf '%s\n' "$*"; }
ok() { printf '  ok    %s\n' "$*"; }
note() { mkdir -p "$ST" 2>/dev/null; printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null; }
die() { printf '\nNOT DONE: %s\n' "$*"; note "not done: $*"; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || die "run with sudo"; }
kv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1; }
boot_id() { sysctl -n kern.bootsessionuuid 2>/dev/null; }
os_build() { sw_vers -buildVersion 2>/dev/null; }
drv_sum() { shasum -a 256 "$DRIVER" 2>/dev/null | cut -c1-16; }

# the WebKit framework of a target: its Resources folder, the processes that use it, and the app that owns it
fw_of() { case $1 in safari) echo "${CLAW_WK_SAFARI_FW:-$SAFARI_WK}";; stp) echo "$STP/Contents/Frameworks/WebKit.framework";; esac; }
res_of() {   # the real path (a mount over a symlinked path would land elsewhere)
	local f; f=$(fw_of "$1")
	if [ "$1" = safari ] && [ -n "${CLAW_WK_SAFARI_RES:-}" ]; then echo "$CLAW_WK_SAFARI_RES"; return; fi
	[ -d "$f/Versions/A/Resources" ] && (cd "$f/Versions/A/Resources" && pwd -P)
}
app_name() { case $1 in safari) echo Safari;; stp) echo "Safari Technology Preview";; esac; }
mounted() { local r; r=$(res_of "$1"); [ -n "$r" ] && mount | grep -qF " on $r (" ; }
# a live mount that is ours: its rule file is exactly the one we built (Apple's text then our rule)
ours() { local r; r=$(res_of "$1"); mounted "$1" && [ -f "$ST/wk-$1.sbsum" ] && [ "$(shasum -a 256 "$r/$SB" 2>/dev/null | cut -d' ' -f1)" = "$(cat "$ST/wk-$1.sbsum")" ]; }
alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }
# a job (Preview test, or Safari's first check) that is running now in this start: <mark file>
job_alive() { [ -f "$1" ] && [ "$(kv "$1" boot)" = "$(boot_id)" ] && alive "$(kv "$1" pid)"; }
# the app and its WebKit processes (graphics, web content, networking: the XPC services inside this WebKit, which
# read the rule file when they start). Helpers that only link WebKit and stay running after the app quits (the
# Preview's SafariSyncService, measured) read no sandbox rules from it and don't hold the mount.
users_of() {
	local f r p; f=$(fw_of "$1"); r=$(cd "$f" 2>/dev/null && pwd -P)
	{ pgrep -x "$(app_name "$1")"
	  [ -n "$r" ] && pgrep -f "$r/Versions/A/XPCServices/"
	  [ -n "$f" ] && pgrep -f "$f/Versions/A/XPCServices/"
	} | sort -u | while read -r p; do [ -n "$p" ] && [ "$p" != $$ ] && echo "$p"; done
}
users_text() { local p; for p in $(users_of "$1"); do ps -o comm= -p "$p" 2>/dev/null; done | sed 's|.*/||' | sort -u | tr '\n' ',' | sed 's/,$//'; }

# rule 1: our two folders are root's and nobody else can write them or what's in them (else someone could put
# their code where the added rule lets it load)
lib_safe() {
	local d bad
	[ "$(stat -f %u "$LIB" 2>/dev/null)" = 0 ] || { say "$LIB is not owned by root"; return 1; }
	[ -z "$(find "$LIB" -maxdepth 0 -perm +022 2>/dev/null)" ] || { say "$LIB can be written by others"; return 1; }
	for d in "$LIB/NVMTLDriverLib.bundle" "$LIB/nvmtl"; do
		[ -d "$d" ] && [ ! -L "$d" ] || { say "$d is missing"; return 1; }
		bad=$(find "$d" \( ! -user root -o -perm +022 -o -type l \) -print 2>/dev/null | head -3)
		[ -z "$bad" ] || { say "not root's alone (or a link): $bad"; return 1; }
	done
	[ -f "$DRIVER" ] || { say "no Metal driver in $LIB"; return 1; }
}

# rule 2: Apple's rule file in the form we expect: (version 1 or 3) first, Apple's deny-by-default, file-map-executable
# rules, balanced parentheses outside strings and comments, and nothing about /Library/GPUBundles yet
sb_expected() {   # <rule file>
	local f=$1
	[ -f "$f" ] && [ ! -L "$f" ] || { say "no $SB"; return 1; }
	# (version 1) or (version 3) (WebKit's common.sb: version 3 where the OS has it), first after the comments
	case $(awk '!/^[[:space:]]*;/ && !/^[[:space:]]*$/ {gsub(/[[:space:]]/, ""); print; exit}' "$f") in
	"(version1)"|"(version3)") ;; *) say "$SB does not start with (version 1) or (version 3)"; return 1;; esac
	grep -q '(deny default' "$f" || { say "$SB has no (deny default)"; return 1; }
	grep -q 'file-map-executable' "$f" || { say "$SB has no file-map-executable rules"; return 1; }
	# Apple's own rules already let it read /Library/GPUBundles (no code loading); ours or anyone's code rule there stops it
	grep -q -e 'ClawMac (safari-wk.sh)' -e 'file-map-executable.*GPUBundles' "$f" && { say "$SB already has a code rule for GPUBundles (changed by someone else?)"; return 1; }
	grep -qF "$RULE" "$f" && { say "$SB already has the added rule"; return 1; }
	awk 'BEGIN{d=0} {s=$0; out=""; ins=0; for(i=1;i<=length(s);i++){c=substr(s,i,1); if(ins){ if(c=="\\"){i++;continue} if(c=="\"")ins=0; continue } if(c==";")break; if(c=="\""){ins=1;continue} if(c=="(")d++; if(c==")"){d--; if(d<0){print "neg"; exit 1}} } } END{ if(d!=0){print "unbalanced " d; exit 1} }' "$f" >/dev/null ||
		{ say "$SB has unbalanced parentheses"; return 1; }
}

# the copy: every file and folder of Resources as it is now, the rule file with our one rule at the end; checked
# file for file before it is mounted
build_image() {   # <target> -> $IMG
	local t=$1 R W n
	R=$(res_of "$t"); [ -n "$R" ] || die "no WebKit Resources for $(app_name "$t")"
	mounted "$t" && die "already mounted over $R"
	sb_expected "$R/$SB" || die "Apple's rule file isn't in the form this expects: nothing done"
	W=$ST/work-$t; rm -rf "$W"; mkdir -p "$W" || die "no work folder"
	cp -R "$R" "$W/Resources" 2>/dev/null; chflags -R nouchg,norestricted "$W" 2>/dev/null; chmod -R u+w "$W"
	[ -f "$W/Resources/$SB" ] || die "the copy of $R failed"
	printf '\n;; ClawMac (safari-wk.sh): the Metal driver in %s may load here, nothing else\n%s\n' "$LIB" "$RULE" >> "$W/Resources/$SB"
	# file for file: the same names, types and links, the same bytes except the rule file (Apple's text, then ours)
	(cd "$R" && find . | LC_ALL=C sort) > "$W/a.txt"; (cd "$W/Resources" && find . | LC_ALL=C sort) > "$W/b.txt"
	cmp -s "$W/a.txt" "$W/b.txt" || die "the copy has other files than $R: nothing mounted"
	n=0
	while IFS= read -r p; do
		[ "$p" = "./$SB" ] && continue
		if [ -L "$R/$p" ]; then [ "$(readlink "$R/$p")" = "$(readlink "$W/Resources/$p")" ] || die "link $p differs"
		elif [ -f "$R/$p" ]; then cmp -s "$R/$p" "$W/Resources/$p" || die "$p differs in the copy"; n=$((n + 1)); fi
	done < "$W/a.txt"
	head -c "$(stat -f %z "$R/$SB")" "$W/Resources/$SB" | cmp -s - "$R/$SB" || die "the copied rule file doesn't start with Apple's"
	[ "$(tail -1 "$W/Resources/$SB")" = "$RULE" ] || die "the added rule isn't the last line"
	shasum -a 256 "$W/Resources/$SB" | cut -d' ' -f1 > "$ST/wk-$t.sbsum"
	IMG=$ST/wk-$t.dmg; rm -f "$IMG"
	hdiutil create -quiet -srcfolder "$W/Resources" -format UDRO -fs HFS+ -volname "$VOL" "$IMG" || die "could not make the image"
	chmod 600 "$IMG"; rm -rf "$W"
	ok "copy of $(app_name "$t")'s WebKit Resources: $n files the same, one rule added to $SB"
}

do_mount() {   # <target>: the image over Resources, read only, checked through the mount
	local t=$1 R u
	R=$(res_of "$t")
	u=$(users_text "$t"); [ -z "$u" ] || die "$(app_name "$t") or something using its WebKit is open ($u): quit it (in its menu: Quit), then try again"
	build_image "$t"
	hdiutil attach -quiet -nobrowse -readonly -noverify -mountpoint "$R" "$IMG" ||
		die "macOS did not allow the mount over $R (nothing changed; with this Mac's protection settings the switch can't work)"
	if [ "$(tail -1 "$R/$SB" 2>/dev/null)" != "$RULE" ]; then hdiutil detach -quiet "$R" 2>/dev/null; die "the mount did not show the changed rule: undone"; fi
	echo "$t" > "$ST/mounted-$t"; note "mounted over $R"
	ok "mounted over $R"
}
do_unmount() {   # <target> [wait]: never closes the app; with wait, until he has quit it
	local t=$1 R i=0 u
	R=$(res_of "$t")
	mounted "$t" || { rm -f "$ST/mounted-$t"; return 0; }
	while :; do
		u=$(users_text "$t")
		[ -z "$u" ] && break
		[ "${2:-}" = wait ] || { say "  ($(app_name "$t") is open: Apple's rules come back once it is closed, or at the next restart)"; return 2; }
		[ $((i % 6)) = 0 ] && say "Quit $(app_name "$t") now (in its menu: $(app_name "$t") > Quit): its Apple rules come back then. Still open: $u"
		i=$((i + 1)); sleep 10
		[ $i -lt 90 ] || { say "  still open after 15 minutes: Apple's rules come back at the next restart"; return 2; }
	done
	# the helper may unmount it at the same moment (switched off, Safari closed): gone either way is fine
	if ! hdiutil detach -quiet "$R" 2>/dev/null; then
		sleep 2
		if mounted "$t" && ! hdiutil detach -quiet "$R" 2>/dev/null && mounted "$t"; then
			say "  could not unmount $R yet: a restart does it"; return 2
		fi
	fi
	rm -f "$ST/mounted-$t"; note "unmounted $R"; ok "Apple's rules back for $(app_name "$t")"
}

gpu_pid() {   # the graphics process of a target's WebKit
	local f r; f=$(fw_of "$1"); r=$(cd "$f" 2>/dev/null && pwd -P)
	{ pgrep -f "$f/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc"; [ -n "$r" ] && pgrep -f "$r/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc"; } | sort -un | tail -1
}
gpu_crashes() {   # graphics process crash reports newer than <file>
	find /Library/Logs/DiagnosticReports /Users/*/Library/Logs/DiagnosticReports -maxdepth 1 -name 'com.apple.WebKit.GPU*' -newer "$1" 2>/dev/null
}
console_user() { stat -f %Su /dev/console 2>/dev/null; }

# the test page: canvas 2D, WebGL and a video frame, each read back by the page; the result comes back as one
# request to a listener on 127.0.0.1 (nc), the only way a page tells us anything
write_page() {
	local P=$ST/page
	rm -rf "$P"; mkdir -p "$P"
	V=${CLAW_WK_VIDEO:-$CL/claw-gfx/vt-streams/h264_sdr_1080p30.mp4}
	[ -f "$V" ] && cp "$V" "$P/v.mp4"
	cat > "$P/test.html" <<HTML
<!doctype html><meta charset=utf-8><title>Claw Safari graphics test</title>
<body style="background:#111;color:#eee;font:20px -apple-system">
<h2>Claw Safari graphics test</h2><p id=s>running…</p>
<canvas id=c width=64 height=64></canvas> <canvas id=g width=64 height=64></canvas> <canvas id=w width=64 height=36></canvas>
<video id=v src="v.mp4" muted playsinline autoplay width=320></video>
<script>
var r = {};
try { var x = document.getElementById('c').getContext('2d'); x.fillStyle = 'rgb(255,0,0)'; x.fillRect(0, 0, 64, 64);
  var d = x.getImageData(32, 32, 1, 1).data; r.canvas = (d[0] > 200 && d[1] < 40 && d[2] < 40) ? 'ok' : 'bad'; } catch (e) { r.canvas = 'error'; }
try { var gl = document.getElementById('g').getContext('webgl');
  if (!gl) r.webgl = 'none'; else {
    var sh = function (t, s) { var o = gl.createShader(t); gl.shaderSource(o, s); gl.compileShader(o); return o; };
    var p = gl.createProgram(); gl.attachShader(p, sh(gl.VERTEX_SHADER, 'attribute vec2 a;void main(){gl_Position=vec4(a,0.,1.);}'));
    gl.attachShader(p, sh(gl.FRAGMENT_SHADER, 'precision mediump float;void main(){gl_FragColor=vec4(0.,1.,0.,1.);}'));
    gl.bindAttribLocation(p, 0, 'a'); gl.linkProgram(p); gl.useProgram(p); var b = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, b);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1,-1, 3,-1, -1,3]), gl.STATIC_DRAW);
    gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
    gl.clearColor(0, 0, 1, 1); gl.clear(gl.COLOR_BUFFER_BIT); gl.drawArrays(gl.TRIANGLES, 0, 3);
    var px = new Uint8Array(4); gl.readPixels(32, 32, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, px);
    r.webgl = gl.isContextLost() ? 'lost' : (px[1] > 200 && px[0] < 40 && px[2] < 40) ? 'ok' : 'bad:' + px.join('.');
    var dbg = gl.getExtension('WEBGL_debug_renderer_info'); r.renderer = dbg ? gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL) : gl.getParameter(gl.RENDERER); } } catch (e) { r.webgl = 'error'; }
function send() { document.getElementById('s').textContent = JSON.stringify(r);
  var q = Object.keys(r).map(function (k) { return k + '=' + encodeURIComponent(r[k]); }).join('&');
  new Image().src = 'http://127.0.0.1:PORT/claw-result?' + q; }
var v = document.getElementById('v'), done = false;
function frame() { if (done) return; done = true;
  try { var w = document.getElementById('w').getContext('2d'); w.drawImage(v, 0, 0, 64, 36);
    var d = w.getImageData(0, 0, 64, 36).data, s = 0; for (var i = 0; i < d.length; i += 4) s += d[i] + d[i + 1] + d[i + 2];
    r.video = (s / (d.length / 4) > 30) ? 'ok' : 'black'; } catch (e) { r.video = 'error'; } send(); }
v.addEventListener('timeupdate', function () { if (v.currentTime > 0.5) frame(); });
v.addEventListener('error', function () { if (!done) { done = true; r.video = 'error'; send(); } });
setTimeout(function () { if (!done) { done = true; r.video = 'timeout'; send(); } }, 20000);
</script>
HTML
	chmod -R a+rX "$P"
}

# open the page in <target>'s app as the logged-in user and wait for its result and the driver
run_page() {   # <target> <result file>
	local t=$1 out=$2 port u uid t0 i got pid drv=no crash line
	port=$((20000 + $$ % 20000)); write_page; sed -i '' "s/PORT/$port/" "$ST/page/test.html"
	u=$(console_user); uid=$(id -u "$u" 2>/dev/null)
	[ -n "$uid" ] && [ "$u" != root ] || die "nobody is logged in"
	t0=$ST/t0; : > "$t0"; rm -f "$ST/nc.out"
	( nc -l 127.0.0.1 "$port" > "$ST/nc.out" 2>/dev/null ) & local ncp=$!
	sleep 1
	launchctl asuser "$uid" sudo -u "$u" open -a "$(app_name "$t")" "file://$ST/page/test.html" || { kill $ncp 2>/dev/null; die "could not open $(app_name "$t")"; }
	say "  the test page is open in $(app_name "$t"); waiting up to 90 s"
	got=""
	for i in $(seq 1 45); do
		sleep 2
		pid=$(gpu_pid "$t")
		[ -n "$pid" ] && lsof -p "$pid" 2>/dev/null | grep -q "NVMTLDriverLib.bundle/Contents/MacOS/NVMTLDriver" && drv=yes
		line=$(grep -m1 'claw-result' "$ST/nc.out" 2>/dev/null)
		[ -n "$line" ] && { got=$line; [ "$drv" = yes ] && break; [ $i -ge 10 ] && break; }
	done
	kill $ncp 2>/dev/null; wait $ncp 2>/dev/null
	crash=$(gpu_crashes "$t0" | head -3)
	local q canvas webgl video res=pass why=""
	q=$(echo "$got" | sed -n 's/.*claw-result?\([^ ]*\).*/\1/p')
	canvas=$(echo "$q" | tr '&' '\n' | sed -n 's/^canvas=//p'); webgl=$(echo "$q" | tr '&' '\n' | sed -n 's/^webgl=//p'); video=$(echo "$q" | tr '&' '\n' | sed -n 's/^video=//p')
	[ -n "$got" ] || { res=fail; why="$why no result from the page;"; }
	[ "$canvas" = ok ] || { res=fail; why="$why canvas ${canvas:-none};"; }
	# GitHub's machine has no GPU for WebGL (its context is lost there, measured); on the Claw "lost" is a fail
	[ "$webgl" = ok ] || { [ "${CLAW_WK_TEST:-}" = 1 ] && [ "$webgl" = lost ]; } || { res=fail; why="$why WebGL ${webgl:-none};"; }
	[ "$video" = ok ] || { res=fail; why="$why video ${video:-none};"; }
	if [ "$drv" != yes ]; then
		if [ "${CLAW_WK_TEST:-}" = 1 ]; then drv=not-checked-test; else res=fail; why="$why the driver is not loaded in the graphics process;"; fi
	fi
	[ -z "$crash" ] || { res=fail; why="$why graphics process crash ($(basename "$(echo "$crash" | head -1)"));"; }
	{
		echo "result=$res"; echo "why=${why# }"; echo "date=$(date '+%Y-%m-%d %H:%M:%S')"; echo "target=$t"
		echo "build=$(os_build)"; echo "driver=$(drv_sum)"; echo "canvas=$canvas"; echo "webgl=$webgl"; echo "video=$video"; echo "driver_loaded=$drv"
		echo "renderer=$(echo "$q" | tr '&' '\n' | sed -n 's/^renderer=//p')"
		[ "$t" = stp ] && echo "preview=$(plutil -extract CFBundleShortVersionString raw "$STP/Contents/Info.plist" 2>/dev/null) ($(plutil -extract CFBundleVersion raw "$STP/Contents/Info.plist" 2>/dev/null))"
		echo "webkit=$(plutil -extract CFBundleVersion raw "$(res_of "$t")/Info.plist" 2>/dev/null)"
	} > "$out.tmp" && mv -f "$out.tmp" "$out"
	note "$t test: $res ${why}"
	say "  canvas ${canvas:-?}, WebGL ${webgl:-?}, video ${video:-?}, driver in the graphics process: $drv"
	[ $res = pass ]
}

# ---- stage 1: Safari Technology Preview
stage1() {
	need_root
	[ -d "$STP" ] || die "Safari Technology Preview isn't installed: download it from Apple (developer.apple.com/safari/download), install it, then run this again"
	local m; m=$(plutil -extract LSMinimumSystemVersion raw "$STP/Contents/Info.plist" 2>/dev/null)
	say "== Safari graphics, stage 1: Safari Technology Preview $(plutil -extract CFBundleShortVersionString raw "$STP/Contents/Info.plist" 2>/dev/null), macOS $(sw_vers -productVersion) ($(os_build))"
	lib_safe || die "the driver folders aren't safe to allow (above): nothing done"
	ok "the driver folders are root's alone"
	mkdir -p "$ST"; chmod 755 "$ST"
	{ echo "boot=$(boot_id)"; echo "pid=$$"; } > "$ST/testing"
	# the helper removes this mount once the Preview is closed if this job ends without doing it (Claw Update closed):
	# started after the mount (before it, a helper with the switch off saw nothing mounted and ended at once), and it
	# stays while this job runs
	do_mount stp
	launchctl kickstart system/com.claw.safariwk >/dev/null 2>&1
	if run_page stp "$ST/stage1.txt"; then say ""; say "PASS: the Preview drew everything with the Claw's driver. Safari's switch can be turned on now."
	else say ""; say "FAIL: $(kv "$ST/stage1.txt" why). Safari stays as it is."; fi
	do_unmount stp wait
	rm -f "$ST/testing"; launchctl kickstart system/com.claw.safariwk >/dev/null 2>&1
	[ "$(kv "$ST/stage1.txt" result)" = pass ]
}

# ---- stage 2: Safari
stage1_ok() {   # a pass for this macOS build and this driver
	[ "$(kv "$ST/stage1.txt" result)" = pass ] || { say "the Preview test (stage 1) hasn't passed"; return 1; }
	[ "$(kv "$ST/stage1.txt" build)" = "$(os_build)" ] || { say "the Preview test passed on macOS build $(kv "$ST/stage1.txt" build), this is $(os_build): run it again"; return 1; }
	[ "$(kv "$ST/stage1.txt" driver)" = "$(drv_sum)" ] || { say "the Preview test passed with another graphics driver: run it again"; return 1; }
}
switch_off() {   # <reason>
	rm -f "$ST/on"; echo "off=$(date '+%Y-%m-%d %H:%M:%S') $*" > "$ST/off.txt"; note "switch off: $*"
	say "Safari graphics switched off: $*"
}
stage2_ok() {   # Safari's own check passed for this macOS build and this driver
	[ "$(kv "$ST/stage2.txt" result)" = pass ] && [ "$(kv "$ST/stage2.txt" build)" = "$(os_build)" ] && [ "$(kv "$ST/stage2.txt" driver)" = "$(drv_sum)" ]
}
stage2_on() {
	need_root
	say "== Safari graphics, stage 2: Safari"
	stage1_ok || die "locked until the Preview test passes for this macOS and driver"
	lib_safe || die "the driver folders aren't safe to allow (above): nothing done"
	ours safari || sb_expected "$(res_of safari)/$SB" || die "Safari's rule file isn't in the form this expects: nothing done"
	mkdir -p "$ST"; rm -f "$ST/off.txt" "$ST/stage2.txt" "$ST/boot.txt"
	# the first mount is allowed only while this job runs (this start, this process); later starts need stage2.txt
	{ echo "boot=$(boot_id)"; echo "pid=$$"; } > "$ST/checking"
	echo "on=$(date '+%Y-%m-%d %H:%M:%S')" > "$ST/on"
	note "switch on (Safari's check running)"
	launchctl kickstart -k system/com.claw.safariwk >/dev/null 2>&1 || { [ -n "${CLAW_WK_NODAEMON:-}" ] || { rm -f "$ST/on" "$ST/checking"; die "the Safari graphics helper (com.claw.safariwk) isn't installed: run Claw Setup"; }; }
	local i u n=$(( ${CLAW_WK_WAIT_SECS:-180} / 3 ))
	for i in $(seq 1 $n); do ours safari && break; [ -f "$ST/on" ] || { rm -f "$ST/checking"; die "switched off again: $(cat "$ST/off.txt" 2>/dev/null)"; }
		u=$(users_text safari); [ $((i % 10)) = 1 ] && [ -n "$u" ] && say "Quit Safari now (Safari > Quit) so its rules can be swapped. Open: $u"; sleep 3; done
	if ! ours safari; then
		local w=$(( n * 3 )); [ $w -ge 60 ] && w="$((w / 60)) minutes" || w="$w seconds"
		switch_off "Safari wasn't closed within $w, so its check couldn't run"; rm -f "$ST/checking"
		say "Quit Safari, then turn it on again."; return 1
	fi
	if run_page safari "$ST/stage2.txt"; then rm -f "$ST/checking"; say ""; say "PASS: Safari draws with the Claw's driver. It stays on after a restart."
	else rm -f "$ST/checking"; switch_off "the Safari check failed: $(kv "$ST/stage2.txt" why)"; say "Quit Safari: Apple's rules come back then."; do_unmount safari wait; return 1; fi
}
stage2_off() {
	need_root
	switch_off "turned off"
	do_unmount safari wait; return 0
}

# ---- launchd daemon (every start): checks the last start, then mounts after login while Safari is closed
on_term() { [ -f "$ST/boot.txt" ] && [ "$(kv "$ST/boot.txt" boot)" = "$(boot_id)" ] && echo "state=shut-down" >> "$ST/boot.txt"; sync; exit 0; }
sleepw() { sleep "$1" & wait $!; }
set_now() { echo "$1" > "$ST/now"; }   # what Safari uses at this moment: waiting (Apple's rules, Safari open), mounted, off
daemon() {
	need_root; mkdir -p "$ST"
	local b t u s=0 since=$ST/mount-time; b=$(boot_id)
	trap on_term TERM INT
	# the last start: a mount that didn't end in a normal shutdown or restart (launchd's TERM writes shut-down) means a
	# freeze, a crash or a forced power-off with our rules in place: off. "good" (10 minutes without trouble) is only
	# a note in the report; it doesn't keep the switch on after such an end.
	if [ -f "$ST/boot.txt" ] && [ "$(kv "$ST/boot.txt" boot)" != "$b" ]; then
		case $(kv "$ST/boot.txt" state) in
		mounting|mounted|good) [ -f "$ST/on" ] && switch_off "the start of $(kv "$ST/boot.txt" date) ended without a normal shutdown after the mount (state $(kv "$ST/boot.txt" state))";;
		esac
	fi
	for t in safari stp; do mounted "$t" || rm -f "$ST/mounted-$t"; done
	while :; do
		# the Preview: a mount left by a test job that ended (Claw Update closed) goes once the Preview is closed
		if mounted stp && ! job_alive "$ST/testing" && [ -z "$(users_text stp)" ]; then do_unmount stp >> "$LOG" 2>&1; fi
		if [ ! -f "$ST/on" ]; then
			set_now off
			# switched off with our rules still mounted: removed as soon as Safari is closed (never closes it)
			if mounted safari; then [ -z "$(users_text safari)" ] && do_unmount safari >> "$LOG" 2>&1
			elif ! mounted stp && ! job_alive "$ST/testing"; then exit 0; fi
			sleepw 10; continue
		fi
		# on: Safari's first check runs (or ran in this start), or it passed for this macOS build and driver
		if ! stage2_ok; then
			if job_alive "$ST/checking"; then :
			else switch_off "Safari's own check $( [ -f "$ST/checking" ] && echo "didn't finish (Claw Update closed or stopped)" || echo "hasn't passed for this macOS and driver")"; rm -f "$ST/checking"; continue; fi
		fi
		stage1_ok >/dev/null || { switch_off "macOS or the graphics driver changed since the Preview test: run it again"; continue; }
		lib_safe >/dev/null || { switch_off "the driver folders are no longer root's alone"; continue; }
		u=$(console_user); if [ -z "$u" ] || [ "$u" = root ] || [ "$u" = _mbsetupuser ]; then sleepw 5; continue; fi   # after login only
		if mounted safari && ! ours safari; then   # not ours (or an older build of ours): fresh once Safari is closed
			[ -z "$(users_text safari)" ] && do_unmount safari >> "$LOG" 2>&1; set_now waiting; sleepw 10; continue
		fi
		if ! mounted safari; then
			if [ -n "$(users_text safari)" ]; then set_now waiting; sleepw 10; continue; fi
			{ echo "boot=$b"; echo "date=$(date '+%Y-%m-%d %H:%M:%S')"; echo "state=mounting"; } > "$ST/boot.txt"; sync
			if ! (do_mount safari) >> "$LOG" 2>&1; then switch_off "the mount failed (see $LOG)"; echo "state=failed" >> "$ST/boot.txt"; continue; fi
			echo "state=mounted" >> "$ST/boot.txt"; sync; : > "$since"; s=0
		elif [ "$(kv "$ST/boot.txt" boot)" != "$b" ] || [ "$(kv "$ST/boot.txt" state)" = shut-down ]; then
			# ours, mounted already in this start (the helper was restarted, e.g. by an update): kept
			{ echo "boot=$b"; echo "date=$(date '+%Y-%m-%d %H:%M:%S')"; echo "state=mounted"; } > "$ST/boot.txt"; sync
			[ -f "$since" ] || : > "$since"; note "our mount kept after the helper restarted"
		fi
		set_now mounted
		if [ -n "$(gpu_crashes "$since")" ]; then
			switch_off "Safari's graphics process crashed ($(basename "$(gpu_crashes "$since" | head -1)"))"
			echo "state=crashed" >> "$ST/boot.txt"; continue
		fi
		[ $s -ge "$GOOD_SECS" ] && [ "$(kv "$ST/boot.txt" state)" = mounted ] && { echo "state=good" >> "$ST/boot.txt"; note "this start counts as finished"; }
		sleepw 30; s=$((s + 30))
	done
}

status() {
	local sw=off; [ -f "$ST/on" ] && { sw=on; mounted safari || sw="on, waiting for Safari to be closed (Safari uses Apple's rules until then)"; }
	say "Safari graphics: $sw"
	[ -f "$ST/now" ] && say "  helper: $(cat "$ST/now")"
	[ -f "$ST/off.txt" ] && say "  last off: $(cat "$ST/off.txt")"
	for t in stp safari; do r=$(res_of "$t"); [ -n "$r" ] && { mounted "$t" && say "  $(app_name "$t"): our rules mounted over $r" || say "  $(app_name "$t"): Apple's rules"; }; done
	[ -f "$ST/stage1.txt" ] && say "  Preview test: $(tr '\n' ' ' < "$ST/stage1.txt")" || say "  Preview test: not run"
	[ -f "$ST/stage2.txt" ] && say "  Safari check: $(tr '\n' ' ' < "$ST/stage2.txt")"
	[ -f "$ST/boot.txt" ] && say "  this or the last start: $(tr '\n' ' ' < "$ST/boot.txt")"
	say "  now: macOS $(os_build), driver $(drv_sum)"
}

case ${1:-status} in
	test) stage1;; on) stage2_on;; off) stage2_off;; status) status;; daemon) daemon;;
	*) say "usage: safari-wk.sh test|on|off|status|daemon"; exit 2;;
esac
