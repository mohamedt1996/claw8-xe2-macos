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

# A touch the Touch ID box ignored (his Claw, Dec 27): after an accepted match the daemon cancels the operation and
# cancelOperation() aborted whatever USB transfer was running, which by then is the power-button shield's write; the
# reader's unread replies stayed in the pipe, the next match read a stale ACK, set needsReinit, and every reinit sent
# the session-only settings, which this reader answers with nothing for the full 5 s. This build:
#  - clears the operation before reporting a match, so the cancel that follows aborts nothing;
#  - aborts transfers on a cancel only while the worker waits for a finger (the cancelable wait);
#  - drains stale replies before each match and, on an unexpected ACK, drains and sends the command once more;
#  - remembers for the life of ntidd that the settings were stored (session-only refused) and doesn't send them again;
#  - logs every reinit (reason, time taken) and the capture's first three bytes for every touch.
h = open(hp).read()
old = "    std::atomic<bool> needsReinit_ {false};\n"
assert h.count(old) == 1, "goodix needsReinit_ not found: upstream changed, check the patch"
h = h.replace(old, old + "    std::atomic<bool> clawInWait_ {false};   // Claw build: the worker waits for a finger (a cancel may abort)\n"
                         "    int clawDrain();                          // Claw build: stale replies read and dropped\n", 1)
open(hp, "w").write(h)
t = open(g).read()
old = ('''    if (!usb_.bulkWrite(pkg.data(), pkg.size(), kCmdTimeoutMs, errorOut))
        return false;

    uint8_t ackCmd0 = 0;
    uint8_t ackCmd1 = 0;
    std::vector<uint8_t> ackBody;
    if (!readPacket(kAckTimeoutMs, ackCmd0, ackCmd1, ackBody, nullptr, errorOut))
        return false;
''')
assert t.count(old) == 1, "goodix sendCommand write/ack not found: upstream changed, check the patch"
t = t.replace(old, '''    uint8_t ackCmd0 = 0;
    uint8_t ackCmd1 = 0;
    std::vector<uint8_t> ackBody;
    for (int clawTry = 0;; clawTry++) {   // Claw build: a stale reply before the ACK is drained and the command sent again once
        if (!usb_.bulkWrite(pkg.data(), pkg.size(), kCmdTimeoutMs, errorOut))
            return false;
        if (!readPacket(kAckTimeoutMs, ackCmd0, ackCmd1, ackBody, nullptr, errorOut))
            return false;
        if (clawTry == 0 && (ackCmd0 != kCmdRespAck || ackBody.size() < 2U || ackBody[1] != cmd0)) {
            const int drained = clawDrain();
            logMsg("Claw build: stale reply 0x%02x before command 0x%02x, %d more drained: sent again", ackCmd0, cmd0, drained);
            pkg.clear();
            if (!buildPacket(cmd0, cmd1, seq_++, payload, payloadLen, pkg))
                return false;
            continue;
        }
        break;
    }
''', 1)
old = "    for (;;) {\n        uint8_t dataCmd0 = 0;\n"
assert t.count(old) == 1, "goodix data loop not found: upstream changed, check the patch"
t = t.replace(old, '''    struct ClawWait { std::atomic<bool> &f; ClawWait(std::atomic<bool> &x, bool on) : f(x) { if (on) f.store(true); } ~ClawWait() { f.store(false); } }
        clawWait(clawInWait_, waitCancelable);
    // Claw build: a cancel that came just before the flag was set aborted nothing, so look once more now
    if (waitCancelable && opId != 0 && activeOpId_.load() != opId)
        return false;
''' + old, 1)
old = ('''void NTIDGoodixMocSensor::cancelOperation(uint64_t opId) {
    if (opId == 0 || activeOpId_.load() == opId) {
        activeOpId_.store(0);
        activeMode_.store(OpMode::Idle);
        usb_.abortTransfers();
''')
assert t.count(old) == 1, "goodix cancelOperation not found: upstream changed, check the patch"
t = t.replace(old, '''int NTIDGoodixMocSensor::clawDrain() {
    int n = 0;
    uint8_t c0 = 0, c1 = 0;
    std::vector<uint8_t> b;
    while (n < 8) {
        bool to = false;
        if (!readPacket(30U, c0, c1, b, &to, nullptr))
            break;
        n++;
    }
    return n;
}

void NTIDGoodixMocSensor::cancelOperation(uint64_t opId) {
    if (opId == 0 || activeOpId_.load() == opId) {
        activeOpId_.store(0);
        activeMode_.store(OpMode::Idle);
        if (clawInWait_.load())   // Claw build: only the wait for a finger is aborted, never a command in flight
            usb_.abortTransfers();
''', 1)
old = ('''void NTIDGoodixMocSensor::runMatch(uint64_t opId) {
    std::lock_guard<std::mutex> lock(usbMutex_);
''')
assert t.count(old) == 1, "goodix runMatch not found: upstream changed, check the patch"
t = t.replace(old, old + '''    if (const int drained = clawDrain())
        logMsg("Claw build: %d stale replies drained before the match", drained);
''', 1)
old = ('''    if (capBody.size() < 3U || capBody[0] >= kGxFailed) {
        disarmShield();
        if (callbacks_.onCaptureFeedback)
            callbacks_.onCaptureFeedback(opId, NTIDCaptureFeedback::PoorQuality);
        return;
    }
''')
assert t.count(old) >= 1, "goodix capture check not found: upstream changed, check the patch"
i = t.index('void NTIDGoodixMocSensor::runMatch(uint64_t opId) {')
j = t.index(old, i)
t = t[:j] + '''    logMsg("Claw build: match capture %02x %02x %02x (%zu bytes)", capBody.size() > 0 ? capBody[0] : 0xFFU,
           capBody.size() > 1 ? capBody[1] : 0xFFU, capBody.size() > 2 ? capBody[2] : 0xFFU, capBody.size());
''' + t[j:]
old = ('''                if (inGallery) {
                    matched = true;
                    if (callbacks_.onMatchResult)
                        callbacks_.onMatchResult(opId, matchedUid, matchedUuid, nullptr);
                }''')
assert t.count(old) == 1, "goodix match result not found: upstream changed, check the patch"
t = t.replace(old, '''                logMsg("Claw build: identify uid %u %s the gallery (%zu entries)", matchedUid, inGallery ? "in" : "not in", matchGallery_.size());
                if (inGallery) {
                    matched = true;
                    // Claw build: the operation ends here, so the cancel that follows the match aborts nothing;
                    // only this operation's id is cleared, never one that started just now
                    uint64_t clawOp = opId;
                    if (activeOpId_.compare_exchange_strong(clawOp, 0))
                        activeMode_.store(OpMode::Idle);
                    if (callbacks_.onMatchResult)
                        callbacks_.onMatchResult(opId, matchedUid, matchedUuid, nullptr);
                }''', 1)
old = ('''        if (needsReinit_.load() || !usb_.isOpen()) {
            std::string err;
            bool ok = false;
            {
                std::lock_guard<std::mutex> lock(usbMutex_);
                shutdownHardware();
                ok = initHardware(&err);
            }
            if (ok) {
                needsReinit_.store(false);''')
assert t.count(old) == 1, "goodix reinit not found: upstream changed, check the patch"
t = t.replace(old, '''        if (needsReinit_.load() || !usb_.isOpen()) {
            std::string err;
            bool ok = false;
            const bool clawWanted = needsReinit_.load();
            const auto clawT0 = std::chrono::steady_clock::now();
            {
                std::lock_guard<std::mutex> lock(usbMutex_);
                shutdownHardware();
                ok = initHardware(&err);
            }
            logMsg("Claw build: reader reinit (%s) %s in %lld ms", clawWanted ? "after an error" : "reader closed", ok ? "done" : "failed",
                   (long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - clawT0).count());
            if (ok) {
                needsReinit_.store(false);''', 1)
old = ('''    // Claw build: the settings for this session only first (not stored on the reader); stored only if refused
    if (sendCommand(kCmdUpdateConfig, 0x00U, sensorCfg_, sizeof(sensorCfg_), cfgBody, false, 0, &cfgErr) &&''')
assert t.count(old) == 1, "Claw settings step not found"
t = t.replace(old, '''    // Claw build: the settings for this session only first (not stored on the reader); stored only if refused, and once
    // stored in this run of ntidd, not sent again at a reinit (the reader keeps them; a refused session-only step costs 5 s)
    static int clawCfgStored = 0;
    if (clawCfgStored) {
        logMsg("Claw build: sensor settings stored on the reader earlier in this run: not sent again");
    } else if (sendCommand(kCmdUpdateConfig, 0x00U, sensorCfg_, sizeof(sensorCfg_), cfgBody, false, 0, &cfgErr) &&''', 1)
old = ('''        if (!sendCommand(
                kCmdUpdateConfig, kSubWriteConfigFlash, sensorCfg_, sizeof(sensorCfg_), cfgBody, false, 0, errorOut)) {
            usb_.close();
            return false;
        }
    }
''')
assert t.count(old) == 1, "Claw flash fallback not found"
t = t.replace(old, '''        if (!sendCommand(
                kCmdUpdateConfig, kSubWriteConfigFlash, sensorCfg_, sizeof(sensorCfg_), cfgBody, false, 0, errorOut)) {
            usb_.close();
            return false;
        }
        clawCfgStored = 1;
    }
''', 1)
open(g, "w").write(t)
print("patched match, cancel, drain, reinit and settings", g)

# Claw build: a timeline of each match. Every log line (ours and upstream's verbose ones: match armed with its flags
# and acmLen, match accepted with the grant's result) gets a time, and also goes to the unified log, where it sits
# between coreauthd's, coreautha's and biometrickitd's lines in one "log show". The sensor logs each match's start,
# every cancel (whether it aborted the wait for a finger) and each match's end with its reason and length.
EMIT = '''
#include <os/log.h>
#include <sys/time.h>
#include <time.h>
// Claw build: a time on every line, and the same line in the unified log
static void clawEmit(const char *line) {
    struct timeval tv;
    gettimeofday(&tv, nullptr);
    struct tm tmv;
    localtime_r(&tv.tv_sec, &tmv);
    char ts[32];
    strftime(ts, sizeof(ts), "%H:%M:%S", &tmv);
    fprintf(stderr, "%s.%03d %s\\n", ts, (int)(tv.tv_usec / 1000), line);
    os_log(OS_LOG_DEFAULT, "%{public}s", line);
}
'''
dm = os.path.join(sys.argv[1], "NativeTouchID", "daemon", "core", "ntid_daemon_main.cpp")
t = open(dm).read()
old = '#include "bm_wire.h"\n'
assert t.count(old) == 1, "daemon main includes not found: upstream changed, check the patch"
t = t.replace(old, old + EMIT, 1)
old = ('''            if (verbose)
                fprintf(stderr, "%s\\n", msg.c_str());''')
assert t.count(old) == 1, "daemon onLog not found: upstream changed, check the patch"
t = t.replace(old, '''            if (verbose)
                clawEmit(msg.c_str());''', 1)
open(dm, "w").write(t)
print("patched log times", dm)

br = os.path.join(sys.argv[1], "NativeTouchID", "daemon", "core", "ntid_bridge_responder.cpp")
t = open(br).read()
i = t.index('#include "ntid_bridge_responder.hpp"\n')
t = t[:i] + t[i:].replace('#include "ntid_bridge_responder.hpp"\n', '#include "ntid_bridge_responder.hpp"\n' + EMIT, 1)
for tag in ("ntid", "ntid:error"):
    old = '    fprintf(stderr, "[%s] %%s\\n", buf);\n' % tag
    assert t.count(old) == 1, "responder log line not found: upstream changed, check the patch"
    t = t.replace(old, '''    {
        char clawLine[540];
        snprintf(clawLine, sizeof(clawLine), "[%s] %%s", buf);
        clawEmit(clawLine);
    }
''' % tag, 1)
open(br, "w").write(t)
print("patched log times", br)

t = open(g).read()
old = ('''void NTIDGoodixMocSensor::cancelOperation(uint64_t opId) {
    if (opId == 0 || activeOpId_.load() == opId) {
        activeOpId_.store(0);
        activeMode_.store(OpMode::Idle);
        if (clawInWait_.load())   // Claw build: only the wait for a finger is aborted, never a command in flight
            usb_.abortTransfers();
''')
assert t.count(old) == 1, "Claw cancelOperation not found"
t = t.replace(old, '''void NTIDGoodixMocSensor::cancelOperation(uint64_t opId) {
    const uint64_t clawActive = activeOpId_.load();
    const bool clawWaiting = clawInWait_.load();
    logMsg("Claw build: cancel op %llu (active op %llu, waiting for a finger %d)%s", (unsigned long long)opId,
           (unsigned long long)clawActive, clawWaiting ? 1 : 0,
           (opId == 0 || clawActive == opId) ? (clawWaiting ? ": wait aborted" : ": ends at the next check") : ": not active, nothing done");
    if (opId == 0 || activeOpId_.load() == opId) {
        activeOpId_.store(0);
        activeMode_.store(OpMode::Idle);
        if (clawInWait_.load())   // Claw build: only the wait for a finger is aborted, never a command in flight
            usb_.abortTransfers();
''', 1)
old = '''        logMsg("Claw build: %d stale replies drained before the match", drained);
'''
assert t.count(old) == 1, "Claw drain line not found"
t = t.replace(old, old + '''    const char *clawWhy = "no match";
    struct ClawMatchEnd {
        const NTIDGoodixMocSensor *s; uint64_t op; const char *const &why; std::chrono::steady_clock::time_point t0;
        ~ClawMatchEnd() {
            s->logMsg("Claw build: match end op %llu after %lld ms: %s", (unsigned long long)op,
                      (long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count(), why);
        }
    } clawEnd {this, opId, clawWhy, std::chrono::steady_clock::now()};
    logMsg("Claw build: match start op %llu (gallery %zu)", (unsigned long long)opId, matchGallery_.size());
''', 1)
i = t.index('void NTIDGoodixMocSensor::runMatch(uint64_t opId) {')
k = t.index('\nvoid NTIDGoodixMocSensor::workerLoop() {', i)
body = t[i:k]
def sub(b, old, new):
    assert b.count(old) == 1, "runMatch step not found: " + old[:60]
    return b.replace(old, new, 1)
body = sub(body, '''            logMsg("match capture error: %s", err.c_str());
            needsReinit_.store(true);
        }
        return;''', '''            logMsg("match capture error: %s", err.c_str());
            needsReinit_.store(true);
            clawWhy = "capture error (reader restarts)";
        } else
            clawWhy = "cancelled or stopped while waiting for a finger";
        return;''')
body = sub(body, '''    if (activeOpId_.load() != opId) {
        disarmShield();
        return;
    }
    logMsg("Claw build: match capture''', '''    if (activeOpId_.load() != opId) {
        disarmShield();
        clawWhy = "cancelled after the capture";
        return;
    }
    logMsg("Claw build: match capture''')
body = sub(body, '''            callbacks_.onCaptureFeedback(opId, NTIDCaptureFeedback::PoorQuality);
        return;
    }''', '''            callbacks_.onCaptureFeedback(opId, NTIDCaptureFeedback::PoorQuality);
        clawWhy = "capture failed (first byte)";
        return;
    }''')
body = sub(body, '''        if (callbacks_.onFingerUp)
            callbacks_.onFingerUp();
        disarmShield();
        return;
    }

    const uint8_t nonce''', '''        if (callbacks_.onFingerUp)
            callbacks_.onFingerUp();
        disarmShield();
        clawWhy = capBody[1] == 0U ? "poor capture (second byte 0)" : "too little finger on the reader (third byte under 35)";
        return;
    }

    const uint8_t nonce''')
body = sub(body, '''            logMsg("identify error: %s", err.c_str());
            needsReinit_.store(true);
        }
        return;''', '''            logMsg("identify error: %s", err.c_str());
            needsReinit_.store(true);
            clawWhy = "identify error (reader restarts)";
        } else
            clawWhy = "cancelled during identify";
        return;''')
body = sub(body, '''        disarmShield();
        return;
    }

    bool matched = false;''', '''        disarmShield();
        clawWhy = "cancelled after identify";
        return;
    }

    bool matched = false;''')
body = sub(body, '''                if (inGallery) {
                    matched = true;''', '''                if (inGallery) {
                    matched = true;
                    clawWhy = "matched, result sent";''')
body = sub(body, '''    if (!matched && callbacks_.onNoMatch)''', '''    if (!matched && idBody[0] != kGxSuccess)
        clawWhy = "no match (reader found no enrolled finger)";
    if (!matched && callbacks_.onNoMatch)''')
t = t[:i] + body + t[k:]
open(g, "w").write(t)
print("patched match timeline", g)

# Claw build: macOS asks for every match with the "unlock" flag (flags 0x9 in his log, Dec 27), sudo too. Upstream
# answers "unlocked" only after opening the keybag with a secret cached from the login password, which this build
# leaves out, so each accepted match went back as "not unlocked" and the box asked again at once (7 matches in 7 s).
# In an open, unlocked desktop session of that user the keybag is already open, so the match is reported as unlocked
# there, with nothing cached or opened. At the login window, a locked screen, or with no session of that user, it is
# still "not unlocked", so the lock screen keeps asking for the password.
t = open(br).read()
old = 'void NTIDBridgeResponder::completeMatchForUID(uint32_t uid, const uint8_t identityUUID[16]) {\n'
assert t.count(old) == 1, "completeMatchForUID not found: upstream changed, check the patch"
t = t.replace(old, '''#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
// Claw build: is there a desktop session of this user on the console, with the screen not locked?
static bool clawSessionOpen(uint32_t uid) {
    bool open = false;
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    CFTypeRef users = root ? IORegistryEntryCreateCFProperty(root, CFSTR("IOConsoleUsers"), kCFAllocatorDefault, 0) : nullptr;
    if (users && CFGetTypeID(users) == CFArrayGetTypeID()) {
        for (CFIndex i = 0; i < CFArrayGetCount((CFArrayRef)users); i++) {
            CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex((CFArrayRef)users, i);
            if (!d || CFGetTypeID(d) != CFDictionaryGetTypeID()) continue;
            CFNumberRef u = (CFNumberRef)CFDictionaryGetValue(d, CFSTR("kCGSSessionUserIDKey"));
            int v = -1;
            if (!u || CFGetTypeID(u) != CFNumberGetTypeID() || !CFNumberGetValue(u, kCFNumberIntType, &v) || v != (int)uid) continue;
            CFBooleanRef on = (CFBooleanRef)CFDictionaryGetValue(d, CFSTR("kCGSSessionOnConsoleKey"));
            CFBooleanRef locked = (CFBooleanRef)CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked"));
            CFBooleanRef login = (CFBooleanRef)CFDictionaryGetValue(d, CFSTR("kCGSessionLoginDoneKey"));
            if (on && CFGetTypeID(on) == CFBooleanGetTypeID() && CFBooleanGetValue(on) &&
                !(locked && CFGetTypeID(locked) == CFBooleanGetTypeID() && CFBooleanGetValue(locked)) &&
                (!login || (CFGetTypeID(login) == CFBooleanGetTypeID() && CFBooleanGetValue(login))))
                open = true;
        }
    }
    if (users) CFRelease(users);
    if (root) IOObjectRelease(root);
    return open;
}

''' + old, 1)
old = '''    BMMatchResultV1 res {};
    res.userID = uid;
    memcpy(res.identityUUID, identityUUID, 16);'''
assert t.count(old) == 1, "match result not found: upstream changed, check the patch"
t = t.replace(old, '''    if (forUnlock && !keybagUnlocked && credAdded) {
        if (clawSessionOpen(uid)) {
            keybagUnlocked = true;
            logInfo("Claw build: unlock-flagged match in an open, unlocked session of uid %u: reported as unlocked (the keybag is already open; nothing cached or opened)", uid);
        } else
            logInfo("Claw build: unlock-flagged match with no open session of uid %u, or the screen locked: reported as not unlocked", uid);
    }
''' + old, 1)
open(br, "w").write(t)
print("patched unlock flag in an open session", br)
