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

# The reader's settings block: upstream (like libfprint's goodixmoc) sends it with "write to flash" at every open,
# so it stays on the reader that Windows uses too. This build sends it session-only first (sub-command 0x00, not
# stored) and stores it only if the reader refuses that, logging which one happened.
t = open(g).read()
old = ('    std::vector<uint8_t> cfgBody;\n'
       '    if (!sendCommand(\n'
       '            kCmdUpdateConfig, kSubWriteConfigFlash, sensorCfg_, sizeof(sensorCfg_), cfgBody, false, 0, errorOut)) {\n'
       '        usb_.close();\n'
       '        return false;\n'
       '    }\n')
assert t.count(old) == 1, "config write not found: upstream changed, check the patch"
new = ('    std::vector<uint8_t> cfgBody;\n'
       '    std::string cfgErr;\n'
       '    // Claw build: the settings for this session only first (not stored on the reader); stored only if refused\n'
       '    if (sendCommand(kCmdUpdateConfig, 0x00U, sensorCfg_, sizeof(sensorCfg_), cfgBody, false, 0, &cfgErr) &&\n'
       '        !cfgBody.empty() && cfgBody[0] < kGxFailed) {\n'
       '        logMsg("Claw build: sensor settings for this session only (not stored on the reader)");\n'
       '    } else {\n'
       '        logMsg("Claw build: session-only settings refused (%s, 0x%02x): storing them on the reader",\n'
       '               cfgErr.c_str(), cfgBody.empty() ? 0xFFU : cfgBody[0]);\n'
       '        cfgBody.clear();\n'
       '        usb_.clearStalls();\n'
       '        if (!sendCommand(\n'
       '                kCmdUpdateConfig, kSubWriteConfigFlash, sensorCfg_, sizeof(sensorCfg_), cfgBody, false, 0, errorOut)) {\n'
       '            usb_.close();\n'
       '            return false;\n'
       '        }\n'
       '    }\n')
t = t.replace(old, new, 1)
open(g, "w").write(t)
print("patched config write", g)
