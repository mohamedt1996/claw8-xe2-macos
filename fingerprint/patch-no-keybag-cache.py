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
