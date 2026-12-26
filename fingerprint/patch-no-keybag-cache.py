#!/usr/bin/env python3
"""NativeTouchID without the lock-screen keybag cache: the AppleKeyStore hook is never installed, so no secret made
from the login password is ever captured or kept. Touch ID still grants sudo, saved passwords and passkeys (the
AppleCredentialManager part); at the lock screen a match reports "not unlocked" and macOS asks for the password."""
import sys, os
src = os.path.join(sys.argv[1], "NativeTouchID", "kext", "kern_aks.cpp")
s = open(src).read()
head = "void NativeTouchIDAKS::attachToService(IOService *aks) {\n"
assert s.count(head) == 1, "attachToService not found: upstream changed, check the patch"
s = s.replace(head, head + '    // Claw build: lock-screen keybag cache left out (no AppleKeyStore hook, no secret captured)\n'
                     '    SYSLOG("aks", "Claw build: lock-screen keybag cache left out");\n'
                     '    if (aks) return;\n', 1)
open(src, "w").write(s)
# the hook function must still exist only as dead code: nothing else may install it
assert s.count("&NativeTouchIDAKS::deliverMsgHook") == 1
print("patched", src)

# Windows Hello's prints stay: the Goodix driver's standalone "reset" tool deletes every template on the reader
# (Windows' too); this build refuses it. "ntidctl clear" (used by the Claw switch's off) deletes only the templates
# tagged by NativeTouchID itself.
g = os.path.join(sys.argv[1], "NativeTouchID", "daemon", "sensors", "goodixmoc", "ntid_goodix_moc.cpp")
t = open(g).read()
old = '    if (tool == "reset") {\n'
assert t.count(old) == 1, "goodix reset tool not found: upstream changed, check the patch"
t = t.replace(old, '    if (tool == "reset") {\n'
                   '        if (errorOut) *errorOut = "Claw build: reset left out (it would delete Windows Hello prints too)";\n'
                   '        return false;\n'
                   '    }\n'
                   '    if (false) {   // the original reset, unreachable\n', 1)
open(g, "w").write(t)
print("patched", g)
