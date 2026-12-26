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

# "ntidctl clear" (the switch's off) answered "ok" whatever the reader did: onAllIdentitiesCleared() returns nothing,
# stops quietly when the reader isn't open or its list can't be read, and ignores each delete. This build reads the
# reader's list again afterwards and answers "ok:" only when the reader is open and no NativeTouchID entry is left;
# otherwise "error: <reason>", so off keeps everything (unless forced) and says why.
hp = os.path.join(sys.argv[1], "NativeTouchID", "daemon", "sensors", "goodixmoc", "ntid_goodix_moc.hpp")
h = open(hp).read()
old = "    void onAllIdentitiesCleared() override;\n"
assert h.count(old) == 1, "goodix onAllIdentitiesCleared declaration not found: upstream changed, check the patch"
h = h.replace(old, old + "    bool handleControlCommand(const std::string &cmd, const std::string &arg, std::string &replyOut) override;\n", 1)
open(hp, "w").write(h)
t = open(g).read()
old = "void NTIDGoodixMocSensor::prepareForSleep() {\n"
assert t.count(old) == 1, "goodix prepareForSleep not found: upstream changed, check the patch"
t = t.replace(old, '''// Claw build: how many templates tagged by NativeTouchID are still on the reader ("left=N"), or "error: <reason>"
bool NTIDGoodixMocSensor::handleControlCommand(const std::string &cmd, const std::string &, std::string &replyOut) {
    if (cmd != "claw-ntid-left")
        return false;
    if (!opened_.load()) { replyOut = "error: the reader isn't open\\n"; return true; }
    std::lock_guard<std::mutex> lock(usbMutex_);
    if (!usb_.isOpen()) { replyOut = "error: the reader isn't open\\n"; return true; }
    std::vector<TemplateEntry> list;
    std::string err;
    if (!queryFingerList(list, &err)) { replyOut = "error: the reader's list could not be read (" + err + ")\\n"; return true; }
    unsigned left = 0;
    for (const auto &entry : list) {
        uint32_t uid = 0;
        uint8_t uuid[16] {};
        if (parseUserTag(entry.payload.data(), entry.payload.size(), uid, uuid))
            left++;
    }
    replyOut = "left=" + std::to_string(left) + "\\n";
    return true;
}

''' + old, 1)
open(g, "w").write(t)
rp = os.path.join(sys.argv[1], "NativeTouchID", "daemon", "core", "ntid_bridge_responder.cpp")
r = open(rp).read()
old = ('''    if (cmd == "clear") {
        store_->clearAll();
        if (sensor_)
            sensor_->onAllIdentitiesCleared();
        sendServiceStatus(BM_STATUS_REINIT_SENSOR, 1U, 0, nullptr, 0);
        return "ok: cleared all stored identities and templates\\n";
    }
''')
assert r.count(old) == 1, "clear command not found: upstream changed, check the patch"
r = r.replace(old, '''    if (cmd == "clear") {
        store_->clearAll();
        if (sensor_)
            sensor_->onAllIdentitiesCleared();
        sendServiceStatus(BM_STATUS_REINIT_SENSOR, 1U, 0, nullptr, 0);
        // Claw build: "ok" only when the reader's own list shows no NativeTouchID entry left
        if (!sensor_)
            return "error: no fingerprint reader is open, so nothing was deleted on the reader\\n";
        std::string left;
        if (!sensor_->handleControlCommand("claw-ntid-left", "", left))
            return "error: this reader's driver cannot check what is left on the reader\\n";
        if (left.rfind("left=0\\n", 0) == 0)
            return "ok: cleared all stored identities and templates (reader checked: none left)\\n";
        if (left.rfind("left=", 0) == 0)
            return "error: " + left.substr(5, left.size() - 6) + " fingers added in macOS are still on the reader\\n";
        return left;
    }
''', 1)
open(rp, "w").write(r)
print("patched clear check", rp)
