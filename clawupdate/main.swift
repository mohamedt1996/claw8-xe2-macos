// Claw Update: updates the MSI Claw's macOS drive (EFI and CLAWMAC files) from macOS, by touch.
// Reads ClawMac-update.json from this repository's wujie-lnl-latest release (https only), downloads ClawMac-update.zip,
// checks its size and SHA-256 against the feed and every file against the zip's SHA256SUMS, then runs the drive
// script's apply-update (EFI backed up, update staged in EFI/OC.new and checked, then swapped in; serials, mode,
// boot-args and the Accel result kept) and installs the new tools. Undo puts the newest EFI backup back.
// Administrator rights: the password is typed in this window (its own keypad, or ClawKeyboard) and passed to sudo
// through a pipe; it is never written to disk or to the log.
import AppKit
import CryptoKit
import Foundation

let releaseBase = "https://github.com/Mohamedt1996/claw8-xe2-macos/releases/download/wujie-lnl-latest/"
let feedURL = URL(string: releaseBase + "ClawMac-update.json")!
let allowedHosts: Set<String> = ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"]
let env = ProcessInfo.processInfo.environment
let clawmac: String = { if let v = env["CLAW_CLAWMAC"], !v.isEmpty { return v }; return "/Volumes/CLAWMAC" }()

struct Feed {
    let build: String
    let zip: String
    let sha256: String
    let size: Int64
    let pins: [String]
    let notes: String
}

enum UpdateError: Error, CustomStringConvertible {
    case msg(String)
    var description: String { switch self { case .msg(let s): return s } }
}

func matches(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }

func parseFeed(_ data: Data) throws -> Feed {
    guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UpdateError.msg("The update list could not be read.") }
    let build = o["build"] as? String ?? ""
    let zip = o["zip"] as? String ?? ""
    let sha = (o["sha256"] as? String ?? "").lowercased()
    let size = (o["size"] as? NSNumber)?.int64Value ?? 0
    guard matches(build, "^[0-9a-f]{7,40}$"), matches(zip, "^[A-Za-z0-9._-]+\\.zip$"), matches(sha, "^[0-9a-f]{64}$"), size > 0 else {
        throw UpdateError.msg("The update list is incomplete.")
    }
    return Feed(build: build, zip: zip, sha256: sha, size: size, pins: o["pins"] as? [String] ?? [], notes: o["notes"] as? String ?? "")
}

func readText(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
func installedBuild() -> String? {
    readText(clawmac + "/claw-build.txt")?.trimmingCharacters(in: .whitespacesAndNewlines).filter { $0.isLetter || $0.isNumber || $0 == "." }
}
func clawmacPresent() -> Bool { FileManager.default.fileExists(atPath: clawmac + "/claw-gfx/claw-wujie-gfx.sh") }
/// A build whose graphics driver differs from the drive's can only be applied from Windows (ClawMacSetup).
func needsWindows(_ f: Feed) -> Bool {
    let src = readText(clawmac + "/claw-gfx/SOURCES.txt") ?? ""
    return f.pins.contains { !$0.isEmpty && !src.contains($0) }
}

func sha256(of path: String) throws -> String {
    guard let h = FileHandle(forReadingAtPath: path) else { throw UpdateError.msg("The download could not be opened.") }
    defer { h.closeFile() }
    var hasher = SHA256()
    while true {
        let chunk = h.readData(ofLength: 1 << 20)
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

let logLock = NSLock()
func appendLog(_ line: String) {
    logLock.lock(); defer { logLock.unlock() }
    let dir = clawmac + "/reports"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = dir + "/claw-update.log"
    if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
    if let h = FileHandle(forWritingAtPath: path), let d = (line + "\n").data(using: .utf8) { h.seekToEndOfFile(); h.write(d); h.closeFile() }
}

/// Runs a program; output lines go to onLine (and the caller's log). stdin, when given, is written then closed.
@discardableResult
func run(_ exe: String, _ args: [String], cwd: String? = nil, stdin: Data? = nil, onLine: ((String) -> Void)? = nil) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    if let c = cwd { p.currentDirectoryURL = URL(fileURLWithPath: c) }
    let out = Pipe(); p.standardOutput = out; p.standardError = out
    let inp = Pipe(); p.standardInput = inp
    var all = Data(), pending = Data()
    let lock = NSLock()
    out.fileHandleForReading.readabilityHandler = { fh in
        let d = fh.availableData
        if d.isEmpty { return }
        lock.lock(); all.append(d); pending.append(d)
        var lines: [String] = []
        while let r = pending.firstIndex(of: 10) {
            lines.append(String(decoding: pending[pending.startIndex..<r], as: UTF8.self))
            pending.removeSubrange(pending.startIndex...r)
        }
        lock.unlock()
        for l in lines { onLine?(l) }
    }
    do { try p.run() } catch { return (127, "could not start \(exe): \(error)") }
    if let s = stdin { inp.fileHandleForWriting.write(s) }
    inp.fileHandleForWriting.closeFile()
    p.waitUntilExit()
    out.fileHandleForReading.readabilityHandler = nil
    let rest = out.fileHandleForReading.readDataToEndOfFile()
    lock.lock(); all.append(rest); pending.append(rest); let tail = String(decoding: pending, as: UTF8.self); lock.unlock()
    if !tail.isEmpty { onLine?(tail) }
    return (p.terminationStatus, String(decoding: all, as: UTF8.self))
}

/// sudo with the password on its standard input; the environment the drive script needs goes through env.
func sudoArgs(_ script: String, _ args: [String]) -> [String] {
    var a = ["-S", "-k", "-p", "", "/usr/bin/env", "CLAW_CLAWMAC=" + clawmac]
    for k in ["CLAW_EFI_DIR", "CLAW_DSDT", "CLAW_NO_TOOLS", "CLAW_WIFICC_TZ", "CLAW_WIFICC_CHANNEL"] { if let v = env[k], !v.isEmpty { a.append(k + "=" + v) } }
    return a + ["/bin/bash", "-c", script, "claw-update"] + args
}
func passwordWorks(_ pw: String) -> Bool {
    run("/usr/bin/sudo", ["-S", "-k", "-p", "", "/usr/bin/true"], stdin: (pw + "\n").data(using: .utf8)).0 == 0
}

let efiDoneMark = "CLAW-UPDATE: drive updated"
let updateScript = """
set -e
bash "$1/wujie-lnl/claw-wujie-gfx.sh" apply-update "$1"
echo "\(efiDoneMark)"
[ -n "${CLAW_NO_TOOLS:-}" ] || bash "$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh" tools
"""
/// what the CLAWMAC drive's state means for the app: there, missing, or not readable for lack of macOS's permission
enum DriveState { case ok, missing, noPermission, notClaw }
func driveState() -> DriveState {
    if clawmacPresent() { return .ok }
    var dir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: clawmac, isDirectory: &dir), dir.boolValue else { return .missing }
    do { _ = try FileManager.default.contentsOfDirectory(atPath: clawmac) } catch {
        let e = error as NSError
        if e.code == NSFileReadNoPermissionError || (e.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(EPERM) { return .noPermission }
    }
    return FileManager.default.isReadableFile(atPath: clawmac + "/claw-build.txt") || FileManager.default.fileExists(atPath: clawmac + "/claw-gfx") ? .noPermission : .notClaw
}
let undoScript = "bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" efi-restore"

/// Checks a downloaded update against the feed and unpacks it; returns the ClawMac-update folder.
func verifyAndUnpack(zip: String, feed: Feed, log: (String) -> Void) throws -> String {
    let size = ((try? FileManager.default.attributesOfItem(atPath: zip))?[.size] as? NSNumber)?.int64Value ?? -1
    guard size == feed.size else { throw UpdateError.msg("The download is incomplete (\(size) of \(feed.size) bytes). Nothing was changed.") }
    let sum = try sha256(of: zip)
    guard sum == feed.sha256 else { throw UpdateError.msg("The download does not match the published checksum. Nothing was changed.") }
    log("ok    download checked: SHA-256 \(sum.prefix(16))…")
    let dir = NSTemporaryDirectory() + "ClawUpdate-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let (rc, out) = run("/usr/bin/ditto", ["-x", "-k", zip, dir])
    guard rc == 0 else { throw UpdateError.msg("The update could not be unpacked: \(out)") }
    let p = dir + "/ClawMac-update"
    guard readText(p + "/claw-build.txt")?.trimmingCharacters(in: .whitespacesAndNewlines) == feed.build else {
        throw UpdateError.msg("The update's build does not match the update list. Nothing was changed.")
    }
    let (rc2, out2) = run("/usr/bin/shasum", ["-a", "256", "-c", "--quiet", "SHA256SUMS"], cwd: p)
    guard rc2 == 0 else { throw UpdateError.msg("Files in the update are damaged: \(out2.prefix(300)). Nothing was changed.") }
    run("/usr/bin/xattr", ["-cr", p])
    log("ok    every file of build \(feed.build) checked")
    return p
}

func installPayload(_ p: String, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs(updateScript, [p]), stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
func undoLast(password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs(undoScript, []), stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// AirDrop (experimental in the Wi-Fi driver): only the drive's extra boot-args change (-itlawdl); takes effect after a restart.
func airdropRunning() -> Bool {
    let out = run("/usr/sbin/nvram", ["boot-args"]).1
    return out.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).contains("-itlawdl")
}
func setAirdrop(_ on: Bool, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" airdrop \"$1\"", [on ? "on" : "off"]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// Wi-Fi country (for AirDrop): itlwm_cc=<the time zone's country> in the drive's extra boot-args, its own switch, off
/// by default; the script refuses while the joined network is on 5 GHz above channel 48. Takes effect after a restart.
func wifiCountryRunning() -> String? {
    let out = run("/usr/sbin/nvram", ["boot-args"]).1
    return out.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).first(where: { $0.hasPrefix("itlwm_cc=") }).map { String($0.dropFirst(9)) }
}
func wifiCountryPreview() -> (country: String, channel: String) {
    var e = ["CLAW_CLAWMAC=" + clawmac]
    for k in ["CLAW_WIFICC_TZ", "CLAW_WIFICC_CHANNEL"] { if let v = env[k], !v.isEmpty { e.append(k + "=" + v) } }
    let out = run("/usr/bin/env", e + ["/bin/bash", clawmac + "/claw-gfx/claw-wujie-gfx.sh", "wificc", "preview"]).1
    var c = "none", ch = "?"
    for l in out.split(separator: "\n") {
        if l.hasPrefix("country: ") { c = String(l.dropFirst(9)) }
        if l.hasPrefix("network channel now: ") { ch = String(l.dropFirst(21)) }
    }
    return (c, ch)
}
func setWifiCountry(_ on: Bool, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" wificc \"$1\"", [on ? "on" : "off"]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// Safari graphics (test, off by default): a copy of Safari's WebKit rules with one added rule, mounted over the
/// original while on (safari-wk.sh). Stage 1 runs in Safari Technology Preview (he downloads it from Apple); the switch
/// for Safari stays locked until that test passed for this macOS build and driver.
let wkState = "/usr/local/share/claw/safari"
func wkKV(_ file: String) -> [String: String] {
    var d: [String: String] = [:]
    for l in (readText(wkState + "/" + file) ?? "").split(separator: "\n") { let kv = l.split(separator: "=", maxSplits: 1); if kv.count == 2 { d[String(kv[0])] = String(kv[1]) } }
    return d
}
func wkOn() -> Bool { FileManager.default.fileExists(atPath: wkState + "/on") }
/// our rules are mounted over Safari's now (else Safari still uses Apple's, e.g. it reopened by itself at login)
func wkMounted() -> Bool { FileManager.default.fileExists(atPath: wkState + "/mounted-safari") }
func previewInstalled() -> Bool { FileManager.default.fileExists(atPath: "/Applications/Safari Technology Preview.app") }
func wkStage1Passed() -> Bool {
    let d = wkKV("stage1.txt")
    return d["result"] == "pass" && d["build"] == run("/usr/bin/sw_vers", ["-buildVersion"]).1.trimmingCharacters(in: .whitespacesAndNewlines)
}
func runSafariWK(_ cmd: String, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" safari-wk \"$1\"", [cmd]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// microSD reader (beta driver): its ClawModes.txt line on for display and accel; loaded after a restart.
func sdcardRunning() -> Bool { run("/usr/sbin/kextstat", []).1.contains("RealtekCardReader") }
func setSdcard(_ on: Bool, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" sdcard \"$1\"", [on ? "on" : "off"]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// One-tap backup of the setup to a folder he picks: EFI (with his serials), graphics driver, tools; never uploaded.
func backupSetup(to dir: String, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" backup \"$1\"", [dir]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// Boot messages: -v (and itlwm_log=1) in the boot-args; read from the running boot.
func bootlogRunning() -> Bool {
    run("/usr/sbin/sysctl", ["-n", "kern.bootargs"]).1.split(whereSeparator: { $0 == " " || $0 == "\n" }).contains("-v")
}
func setBootlog(_ on: Bool, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" bootlog \"$1\"", [on ? "on" : "off"]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// The installer's space back for macOS: "reclaim status" needs no password (it only reads and mounts MACINSTALL read-only)
func reclaimStatus() -> (Int32, String) {
    run("/bin/bash", [clawmac + "/claw-gfx/claw-wujie-gfx.sh", "reclaim", "status"])
}
func reclaimRun(password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" reclaim run", []),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// Fingerprint (test): NativeTouchID with ntidd, from claw-gfx/fingerprint; the stamps are what claw-wujie-gfx.sh writes
func fingerprintOn() -> Bool { FileManager.default.fileExists(atPath: "/usr/local/share/claw/fingerprint-on") }
func fingerprintSudoOn() -> Bool { FileManager.default.fileExists(atPath: "/usr/local/share/claw/fingerprint-sudo-local") }
/// the graphics trial's start file comes only with builds that offer the graphics update; without it the button stays hidden
func gfxTrialFile() -> Bool { FileManager.default.fileExists(atPath: clawmac + "/claw-gfx/ClawTrial.efi") }
func fingerprintFiles() -> Bool { FileManager.default.fileExists(atPath: clawmac + "/claw-gfx/fingerprint/NativeTouchID.kext") }
func setFingerprint(_ what: String, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" fingerprint \"$1\"", [what]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// USB-C screen (test): the second framebuffer in accel mode; the first start with it is a trial the Claw checks itself.
func screen2Running() -> Bool {
    run("/usr/sbin/sysctl", ["-n", "kern.bootargs"]).1.split(whereSeparator: { $0 == " " || $0 == "\n" }).contains("-intelxefb_pipeb")
}
func setScreen2(_ on: Bool, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" screen2 \"$1\"", [on ? "on" : "off"]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
// MARK: graphics update (test): ClawMac-gfx-next from the gfx-next-latest release, one start that undoes itself
let gfxBase = "https://github.com/Mohamedt1996/claw8-xe2-macos/releases/download/gfx-next-latest/"
struct GfxFeed { let build: String; let zip: String; let sha256: String; let size: Int64; let versions: String }
func parseGfxFeed(_ data: Data) throws -> GfxFeed {
    guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UpdateError.msg("The graphics update list could not be read.") }
    let build = o["build"] as? String ?? "", zip = o["zip"] as? String ?? "", sha = (o["sha256"] as? String ?? "").lowercased()
    let size = (o["size"] as? NSNumber)?.int64Value ?? 0
    guard matches(build, "^[0-9a-f]{7,40}$"), matches(zip, "^[A-Za-z0-9._-]+\\.zip$"), matches(sha, "^[0-9a-f]{64}$"), size > 0 else {
        throw UpdateError.msg("The graphics update list is incomplete.")
    }
    return GfxFeed(build: build, zip: zip, sha256: sha, size: size, versions: (o["versions"] as? String ?? "").filter { $0.isLetter || $0.isNumber || " .,:()-".contains($0) })
}
/// "gfx-next status" (no password): trial note and whether an update is installed
func gfxState() -> (trial: String, installed: Bool) {
    let out = run("/bin/bash", [clawmac + "/claw-gfx/claw-wujie-gfx.sh", "gfx-next", "status"]).1
    var t = "none", i = false
    for l in out.split(separator: "\n") {
        if l.hasPrefix("trial: ") { t = String(l.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        if l.hasPrefix("installed: ") { i = !l.hasSuffix(" no") }
    }
    return (t, i)
}
func gfxTrialPending(_ t: String) -> Bool { ["armed", "started", "failed"].contains(t) }
func gfxVerifyAndUnpack(zip: String, feed: GfxFeed, log: (String) -> Void) throws -> String {
    let size = ((try? FileManager.default.attributesOfItem(atPath: zip))?[.size] as? NSNumber)?.int64Value ?? -1
    guard size == feed.size else { throw UpdateError.msg("The download is incomplete. Nothing was changed.") }
    guard try sha256(of: zip) == feed.sha256 else { throw UpdateError.msg("The download does not match the published checksum. Nothing was changed.") }
    let dir = NSTemporaryDirectory() + "ClawGfx-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    guard run("/usr/bin/ditto", ["-x", "-k", zip, dir]).0 == 0 else { throw UpdateError.msg("The graphics update could not be unpacked. Nothing was changed.") }
    let p = dir + "/ClawMac-gfx-next"
    let (rc, out) = run("/usr/bin/shasum", ["-a", "256", "-c", "--quiet", "SHA256SUMS"], cwd: p)
    guard rc == 0 else { throw UpdateError.msg("Files in the graphics update are damaged: \(out.prefix(300)). Nothing was changed.") }
    run("/usr/bin/xattr", ["-cr", p])
    log("ok    graphics update \(feed.build) checked")
    return p
}
func gfxInstall(_ p: String, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" gfx-next install \"$1\"", [p]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
func gfxUndo(password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" gfx-next undo", []),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
let gfxWindowsLine = "If macOS doesn't start at all, you'll have to go into Windows once and turn Secure Boot on and off again."

/// TV test: our video decoders (registered in-process by the Metal plugin) kept out of this user's apps and their decoder
/// services, so the Apple TV app gets only Apple's own decoders. Off by default; no password (this user only).
let tvAgent = NSHomeDirectory() + "/Library/LaunchAgents/com.claw.tvtest.plist"
func tvTestOn() -> Bool { FileManager.default.fileExists(atPath: tvAgent) }
func setTvTest(_ on: Bool, log: (String) -> Void) -> Int32 {
    if on {
        let plist: [String: Any] = ["Label": "com.claw.tvtest", "RunAtLoad": true,
                                    "ProgramArguments": ["/bin/launchctl", "setenv", "NVMTL_NO_INTELXEDEC", "1"]]
        try? FileManager.default.createDirectory(atPath: (tvAgent as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard (plist as NSDictionary).write(toFile: tvAgent, atomically: true) else { log("could not write \(tvAgent)"); return 1 }
        _ = run("/bin/launchctl", ["setenv", "NVMTL_NO_INTELXEDEC", "1"])
    } else {
        try? FileManager.default.removeItem(atPath: tvAgent)
        _ = run("/bin/launchctl", ["unsetenv", "NVMTL_NO_INTELXEDEC"])
    }
    _ = run("/usr/bin/killall", ["VTDecoderXPCService"])   // decoder services start again on demand, with the new setting
    log("ok    TV test \(on ? "on: our video decoders kept out of apps opened from now" : "off: our video decoders back for apps opened from now")")
    return 0
}
// MARK: Dock icons: Apple TV, Netflix and Disney+ in Chrome's app windows (our own plain icons, not their logos)
let webApps: [(name: String, url: String, color: NSColor)] = [
    ("Apple TV", "https://tv.apple.com", NSColor(calibratedWhite: 0.12, alpha: 1)),
    ("Netflix", "https://www.netflix.com", NSColor(calibratedRed: 0.55, green: 0.05, blue: 0.08, alpha: 1)),
    ("Disney+", "https://www.disneyplus.com", NSColor(calibratedRed: 0.05, green: 0.15, blue: 0.45, alpha: 1)),
]
let webAppsDir = NSHomeDirectory() + "/Applications/Claw web apps"
func chromePath() -> String? {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome").map { $0.path + "/Contents/MacOS/Google Chrome" }
}
func webAppsOn() -> Bool { FileManager.default.fileExists(atPath: webAppsDir) }
func webIcon(_ name: String, _ color: NSColor) -> NSImage {
    let img = NSImage(size: NSSize(width: 512, height: 512))
    img.lockFocus()
    color.setFill(); NSBezierPath(roundedRect: NSRect(x: 40, y: 40, width: 432, height: 432), xRadius: 96, yRadius: 96).fill()
    let st = NSMutableParagraphStyle(); st.alignment = .center
    let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: name.count > 6 ? 78 : 96, weight: .bold), .foregroundColor: NSColor.white, .paragraphStyle: st]
    (name as NSString).draw(in: NSRect(x: 50, y: 200, width: 412, height: 120), withAttributes: a)
    img.unlockFocus()
    return img
}
/// the Dock's own list: our entries are the ones whose path is in webAppsDir
func dockApps(_ change: ([[String: Any]]) -> [[String: Any]]) {
    let list = (CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]]) ?? []
    CFPreferencesSetAppValue("persistent-apps" as CFString, change(list) as CFArray, "com.apple.dock" as CFString)
    CFPreferencesAppSynchronize("com.apple.dock" as CFString)
    if env["CLAW_NO_DOCK_RESTART"] == nil { _ = run("/usr/bin/killall", ["Dock"]) }
}
func isOurs(_ tile: [String: Any]) -> Bool {
    let u = ((tile["tile-data"] as? [String: Any])?["file-data"] as? [String: Any])?["_CFURLString"] as? String ?? ""
    return (URL(string: u)?.path ?? u).hasPrefix(webAppsDir)
}
func setWebApps(_ on: Bool, log: (String) -> Void) -> Int32 {
    let fm = FileManager.default
    if !on {
        dockApps { $0.filter { !isOurs($0) } }
        try? fm.removeItem(atPath: webAppsDir)
        log("ok    Apple TV, Netflix and Disney+ taken out of the Dock and removed"); return 0
    }
    guard let chrome = chromePath() else { log("Google Chrome isn't installed: get it from google.com/chrome first, then try again"); return 3 }
    var tiles: [[String: Any]] = []
    for w in webApps {
        let app = webAppsDir + "/\(w.name).app", mac = app + "/Contents/MacOS"
        try? fm.removeItem(atPath: app)
        do { try fm.createDirectory(atPath: mac, withIntermediateDirectories: true) } catch { log("could not make \(app): \(error)"); return 1 }
        let exe = mac + "/open-in-chrome"
        let script = "#!/bin/sh\n# opens \(w.url) in Google Chrome's own app window (made by Claw Update)\nexec \"\(chrome)\" --app=\(w.url)\n"
        let info: [String: Any] = ["CFBundleName": w.name, "CFBundleDisplayName": w.name, "CFBundleExecutable": "open-in-chrome",
                                   "CFBundleIdentifier": "io.github.mohamedt1996.clawweb." + w.name.lowercased().filter { $0.isLetter },
                                   "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0", "LSUIElement": true]
        guard (try? script.write(toFile: exe, atomically: true, encoding: .utf8)) != nil,
              (info as NSDictionary).write(toFile: app + "/Contents/Info.plist", atomically: true) else { log("could not write \(app)"); return 1 }
        chmod(exe, 0o755)
        NSWorkspace.shared.setIcon(webIcon(w.name, w.color), forFile: app, options: [])
        tiles.append(["tile-data": ["file-data": ["_CFURLString": URL(fileURLWithPath: app).absoluteString, "_CFURLStringType": 15],
                                    "file-label": w.name], "tile-type": "file-tile"])
    }
    dockApps { $0.filter { !isOurs($0) } + tiles }
    log("ok    Apple TV, Netflix and Disney+ are in the Dock; they open in Chrome's app windows")
    return 0
}

/// Record an AirDrop try: 3 minutes of the AirDrop daemons' and the driver's lines, then the report zip with it in it
func recordAirdrop(to dir: String, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" airdrop-record \"$1\"", [dir]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
/// Save report: both reports made now plus the saved ones, one zip on the Desktop, private details left out
func saveReport(to dir: String, password: String, log: @escaping (String) -> Void) -> Int32 {
    run("/usr/bin/sudo", sudoArgs("bash \"$CLAW_CLAWMAC/claw-gfx/claw-wujie-gfx.sh\" reports-zip \"$1\"", [dir]),
        stdin: (password + "\n").data(using: .utf8), onLine: log).0
}
func restartNow() { _ = run("/usr/bin/osascript", ["-e", "tell application \"loginwindow\" to «event aevtrrst»"]) }

// MARK: command line (tests): --cli-check FEED.json | --cli-update FEED.json ZIP | --cli-undo; password on stdin
func cli(_ a: [String]) -> Int32 {
    let pw = readLine() ?? ""
    let say: (String) -> Void = { print($0); appendLog($0) }
    do {
        switch a.first ?? "" {
        case "--cli-check", "--cli-update":
            guard a.count >= 2, let d = FileManager.default.contents(atPath: a[1]) else { print("usage"); return 2 }
            let f = try parseFeed(d)
            print("installed: \(installedBuild() ?? "unknown")  latest: \(f.build)  needs Windows: \(needsWindows(f) ? "yes" : "no")")
            if a[0] == "--cli-check" { return 0 }
            guard a.count >= 3 else { return 2 }
            if needsWindows(f) { print("this build changes the graphics driver: ClawMacSetup in Windows"); return 3 }
            let p = try verifyAndUnpack(zip: a[2], feed: f, log: say)
            return installPayload(p, password: pw, log: say)
        case "--cli-undo":
            return undoLast(password: pw, log: say)
        case "--cli-gfx-install":
            guard a.count >= 3, let d = FileManager.default.contents(atPath: a[1]) else { print("usage: --cli-gfx-install FEED ZIP"); return 2 }
            let f = try parseGfxFeed(d)
            return gfxInstall(try gfxVerifyAndUnpack(zip: a[2], feed: f, log: say), password: pw, log: say)
        case "--cli-gfx-undo":
            return gfxUndo(password: pw, log: say)
        case "--cli-webapps":
            guard a.count >= 2, a[1] == "add" || a[1] == "remove" else { print("usage: --cli-webapps add|remove"); return 2 }
            return setWebApps(a[1] == "add", log: say)
        case "--cli-report":
            guard a.count >= 2 else { print("usage: --cli-report FOLDER"); return 2 }
            return saveReport(to: a[1], password: pw, log: say)
        case "--cli-tvtest":
            guard a.count >= 2, a[1] == "on" || a[1] == "off" else { print("usage: --cli-tvtest on|off"); return 2 }
            return setTvTest(a[1] == "on", log: say)
        case "--cli-reclaim":
            return reclaimRun(password: pw, log: say)
        case "--cli-fingerprint":
            guard a.count >= 2, ["on", "off", "sudo-on", "sudo-off"].contains(a[1]) else { print("usage: --cli-fingerprint on|off|sudo-on|sudo-off"); return 2 }
            return setFingerprint(a[1], password: pw, log: say)
        case "--cli-screen2":
            guard a.count >= 2, a[1] == "on" || a[1] == "off" else { print("usage: --cli-screen2 on|off"); return 2 }
            return setScreen2(a[1] == "on", password: pw, log: say)
        case "--cli-bootlog":
            guard a.count >= 2, a[1] == "on" || a[1] == "off" else { print("usage: --cli-bootlog on|off"); return 2 }
            return setBootlog(a[1] == "on", password: pw, log: say)
        case "--cli-backup":
            guard a.count >= 2 else { print("usage: --cli-backup FOLDER"); return 2 }
            return backupSetup(to: a[1], password: pw, log: say)
        case "--cli-sdcard":
            guard a.count >= 2, a[1] == "on" || a[1] == "off" else { print("usage: --cli-sdcard on|off"); return 2 }
            return setSdcard(a[1] == "on", password: pw, log: say)
        case "--cli-wificc":
            guard a.count >= 2, ["on", "off", "preview"].contains(a[1]) else { print("usage: --cli-wificc on|off|preview"); return 2 }
            if a[1] == "preview" { let p = wifiCountryPreview(); print("country: \(p.country)"); print("network channel now: \(p.channel)"); return 0 }
            return setWifiCountry(a[1] == "on", password: pw, log: say)
        case "--cli-safari":
            guard a.count >= 2, ["test", "on", "off"].contains(a[1]) else { print("usage: --cli-safari test|on|off"); return 2 }
            return runSafariWK(a[1], password: pw, log: say)
        case "--cli-airdrop":
            guard a.count >= 2, a[1] == "on" || a[1] == "off" else { print("usage: --cli-airdrop on|off"); return 2 }
            return setAirdrop(a[1] == "on", password: pw, log: say)
        default:
            print("usage: ClawUpdate --cli-check FEED | --cli-update FEED ZIP | --cli-undo | --cli-airdrop on|off | --cli-safari test|on|off | --cli-wificc on|off|preview | --cli-sdcard on|off | --cli-backup FOLDER | --cli-bootlog on|off | --cli-screen2 on|off | --cli-reclaim | --cli-tvtest on|off | --cli-fingerprint on|off|sudo-on|sudo-off | --cli-gfx-install FEED ZIP | --cli-gfx-undo | --cli-report FOLDER | --cli-webapps add|remove (password on stdin)"); return 2
        }
    } catch {
        print("NOT UPDATED: \(error)"); return 1
    }
}

// MARK: window
final class Downloader: NSObject, URLSessionDownloadDelegate {
    var progress: (Double) -> Void = { _ in }
    var done: (Result<String, Error>) -> Void = { _ in }
    var dest = ""
    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite e: Int64) {
        if e > 0 { progress(Double(w) / Double(e)) }
    }
    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo loc: URL) {
        let final = t.currentRequest?.url ?? t.response?.url
        guard let u = final, u.scheme == "https", let h = u.host, allowedHosts.contains(h),
              let http = t.response as? HTTPURLResponse, http.statusCode == 200 else {
            done(.failure(UpdateError.msg("The download did not come from GitHub's release files. Nothing was changed."))); return
        }
        try? FileManager.default.removeItem(atPath: dest)
        do { try FileManager.default.moveItem(at: loc, to: URL(fileURLWithPath: dest)); done(.success(dest)) } catch { done(.failure(error)) }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        if let e = e { done(.failure(UpdateError.msg("The download stopped: \(e.localizedDescription). Nothing was changed."))) }
    }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }
func bigButton(_ title: String, _ target: AnyObject, _ action: Selector, primary: Bool = false) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.bezelStyle = .regularSquare
    b.isBordered = true
    b.font = NSFont.systemFont(ofSize: primary ? 24 : 18, weight: primary ? .semibold : .regular)
    b.translatesAutoresizingMaskIntoConstraints = false
    // a long title wraps onto a second line instead of widening its row past the window
    b.cell?.lineBreakMode = .byWordWrapping; b.cell?.wraps = true
    b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    b.heightAnchor.constraint(equalToConstant: primary ? 72 : 60).isActive = true
    if primary { b.bezelColor = NSColor.systemBlue; b.keyEquivalent = "\r" }
    return b
}
func label(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(wrappingLabelWithString: s)
    l.font = NSFont.systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    let title = label("Claw Update", size: 34, weight: .bold)
    let versions = label("", size: 20)
    let status = label("Checking for updates…", size: 18, color: .secondaryLabelColor)
    let bar = NSProgressIndicator()
    let logView = NSTextView()
    var updateBtn: NSButton!, undoBtn: NSButton!, checkBtn: NSButton!, restartBtn: NSButton!, laterBtn: NSButton!, airdropBtn: NSButton!, wccBtn: NSButton!, sdBtn: NSButton!, backupBtn: NSButton!, logBtn: NSButton!, screenBtn: NSButton!, reclaimBtn: NSButton!, tvBtn: NSButton!, fpBtn: NSButton!, fpSudoBtn: NSButton!, reportBtn: NSButton!, recordBtn: NSButton!, gfxBtn: NSButton!, webBtn: NSButton!, safariBtn: NSButton!
    var wccWanted: String??   // the country set in this session ("" for off), the drive's state until the next restart
    var airdropWanted: Bool?, sdWanted: Bool?, logWanted: Bool?, screenWanted: Bool?, fpWanted: Bool?, fpSudoWanted: Bool?   // set by the switch in this session: the drive's state until the next restart
    var mainStack: NSStackView!, restartRow: NSStackView!
    var pwPanel: NSView!
    let pwField = NSSecureTextField()
    let pwNote = label("", size: 16, color: .systemOrange)
    var pwDone: ((String?) -> Void)?
    var keyButtons: [NSButton] = []
    var shift = false, symbols = false
    var feed: Feed?
    var busy = false
    let downloader = Downloader()
    var session: URLSession?

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        // as tall as the screen allows; the buttons scroll (touch drag scrolls too) when they don't all fit
        let vis = layoutTest ?? NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(920, vis.width - 20), height: min(1000, vis.height - 40)),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.contentMinSize = NSSize(width: 600, height: 480)
        window.title = "Claw Update"
        window.delegate = self
        let root = NSView(); window.contentView = root
        updateBtn = bigButton("Update", self, #selector(update), primary: true)
        undoBtn = bigButton("Undo last update", self, #selector(undo))
        checkBtn = bigButton("Check again", self, #selector(check))
        reportBtn = bigButton("Save report", self, #selector(saveReportTapped))
        recordBtn = bigButton("Record an AirDrop try", self, #selector(recordAirdropTapped))
        restartBtn = bigButton("Restart now", self, #selector(restart), primary: true)
        laterBtn = bigButton("Later", self, #selector(later))
        airdropBtn = bigButton("AirDrop (test): off", self, #selector(toggleAirdrop))
        wccBtn = bigButton("Wi-Fi country (for AirDrop): off", self, #selector(toggleWifiCountry))
        sdBtn = bigButton("microSD reader (test): off", self, #selector(toggleSdcard))
        backupBtn = bigButton("Back up my setup…", self, #selector(backup))
        logBtn = bigButton("Boot messages: on", self, #selector(toggleBootlog))
        screenBtn = bigButton("USB-C screen (test): off", self, #selector(toggleScreen2))
        reclaimBtn = bigButton("Give the installer's space to macOS…", self, #selector(reclaim))
        tvBtn = bigButton("Apple TV test: off", self, #selector(toggleTvTest))
        gfxBtn = bigButton("Graphics update (test)…", self, #selector(gfxUpdate))
        webBtn = bigButton("TV apps in the Dock…", self, #selector(toggleWebApps))
        let row = NSStackView(views: [undoBtn, checkBtn, reportBtn, recordBtn]); row.distribution = .fillEqually; row.spacing = 16
        // two or three to a row; the window scrolls when the rows don't all fit
        func pair(_ a: NSView, _ b: NSView) -> NSStackView { let r = NSStackView(views: [a, b]); r.distribution = .fillEqually; r.spacing = 16; return r }
        let sw0 = pair(backupBtn, reclaimBtn), sw1 = pair(airdropBtn, wccBtn), sw2 = pair(screenBtn, logBtn)
        let sw3 = NSStackView(views: [gfxBtn, tvBtn, webBtn]); sw3.distribution = .fillEqually; sw3.spacing = 16
        fpBtn = bigButton("Fingerprint (test): off", self, #selector(toggleFingerprint))
        fpSudoBtn = bigButton("Touch ID for sudo: off", self, #selector(toggleFpSudo))
        safariBtn = bigButton("Safari graphics (test): off", self, #selector(safariTapped))
        let sw4 = pair(fpBtn, fpSudoBtn), sw5 = pair(sdBtn, safariBtn)
        restartRow = NSStackView(views: [restartBtn, laterBtn]); restartRow.distribution = .fillEqually; restartRow.spacing = 16; restartRow.isHidden = true
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.style = .bar; bar.isHidden = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = logView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        logView.isEditable = false; logView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.autoresizingMask = [.width]; logView.textColor = .secondaryLabelColor; logView.backgroundColor = NSColor(white: 0.08, alpha: 1)
        mainStack = NSStackView(views: [title, versions, status, bar, updateBtn, row, sw0, sw1, sw5, sw2, sw3, sw4, restartRow, scroll])
        mainStack.orientation = .vertical; mainStack.alignment = .leading; mainStack.spacing = 18
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        // everything in a scroll view: on a scaled screen the rows can be taller than the window
        let outer = NSScrollView(); outer.hasVerticalScroller = true; outer.drawsBackground = false
        outer.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView(); doc.translatesAutoresizingMaskIntoConstraints = false
        outer.documentView = doc
        root.addSubview(outer)
        doc.addSubview(mainStack)
        for v in [updateBtn!, row, sw0, sw1, sw5, sw2, sw3, sw4, restartRow!, bar, scroll, status, versions] as [NSView] { v.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: root.leadingAnchor), outer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            outer.topAnchor.constraint(equalTo: root.topAnchor), outer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            doc.leadingAnchor.constraint(equalTo: outer.contentView.leadingAnchor), doc.topAnchor.constraint(equalTo: outer.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: outer.contentView.widthAnchor),
            mainStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 36),
            mainStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -36),
            mainStack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 28),
            mainStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -28),
            scroll.heightAnchor.constraint(equalToConstant: 160),
        ])
        buildPasswordPanel(root)
        if layoutTest != nil { DispatchQueue.main.async { exit(self.layoutReport(doc: doc, outer: outer)) }; return }
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        updateBtn.isEnabled = false
        check()
    }
    /// --layout-check WxH (CI): every button inside the window's width with its whole title, the rest reachable by scrolling
    func layoutReport(doc: NSView, outer: NSScrollView) -> Int32 {
        window.layoutIfNeeded(); doc.layoutSubtreeIfNeeded()
        // the longest titles each button can show
        safariBtn.title = "Safari graphics (test): on, waiting for Safari to be closed"
        wccBtn.title = "Wi-Fi country (for AirDrop): EG, tap to turn off"
        airdropBtn.title = "AirDrop (test): off, tap to turn on"
        window.layoutIfNeeded(); doc.layoutSubtreeIfNeeded()
        var bad = 0
        func walk(_ v: NSView) {
            if let b = v as? NSButton, !b.isHiddenOrHasHiddenAncestor {
                let f = b.convert(b.bounds, to: doc)
                let need = b.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: f.width, height: 10000)).height ?? 0
                let ok = f.minX >= 0 && f.maxX <= doc.bounds.width + 0.5 && need <= f.height + 0.5
                print("\(ok ? "ok  " : "BAD ") \(Int(f.minX))..\(Int(f.maxX)) of \(Int(doc.bounds.width)), title needs \(Int(need)) of \(Int(f.height)): \(b.title)")
                if !ok { bad += 1 }
            }
            v.subviews.forEach(walk)
        }
        walk(doc)
        let content = outer.contentView.bounds.height
        print("window \(Int(window.frame.width))x\(Int(window.frame.height)), content \(Int(doc.bounds.height)) tall, \(doc.bounds.height > content ? "scrolls" : "fits") in \(Int(content))")
        return bad == 0 && window.frame.height <= (layoutTest?.height ?? 0) + 0.5 ? 0 : 1
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
    func windowShouldClose(_ s: NSWindow) -> Bool {
        if busy { status.stringValue = "Please wait: the update is being written. Closing now could leave it half done."; return false }
        return true
    }

    func log(_ s: String) {
        appendLog(s)
        DispatchQueue.main.async {
            self.logView.textStorage?.append(NSAttributedString(string: s + "\n", attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]))
            self.logView.scrollToEndOfDocument(nil)
        }
    }
    func setStatus(_ s: String, _ c: NSColor = .secondaryLabelColor) { DispatchQueue.main.async { self.status.stringValue = s; self.status.textColor = c } }
    func setBusy(_ b: Bool) {
        DispatchQueue.main.async {
            self.busy = b
            for x in [self.updateBtn, self.undoBtn, self.checkBtn, self.airdropBtn, self.wccBtn, self.sdBtn, self.backupBtn, self.logBtn, self.screenBtn, self.reclaimBtn, self.tvBtn, self.fpBtn, self.fpSudoBtn, self.reportBtn, self.recordBtn, self.gfxBtn, self.webBtn, self.safariBtn] { x?.isEnabled = !b }
            if !b { self.refreshButtons() }
        }
    }
    func refreshButtons() {
        undoBtn.isEnabled = !busy && hasBackup()
        let on = airdropWanted ?? airdropRunning()
        airdropBtn.title = on ? "AirDrop (test): on, tap to turn off" : "AirDrop (test): off, tap to turn on"
        airdropBtn.isEnabled = !busy && clawmacPresent()
        let wc: String? = wccWanted ?? wifiCountryRunning()
        wccBtn.title = (wc.map { !$0.isEmpty } ?? false) ? "Wi-Fi country (for AirDrop): \(wc!), tap to turn off" : "Wi-Fi country (for AirDrop): off, tap to turn on"
        wccBtn.isEnabled = !busy && clawmacPresent()
        safariBtn.title = wkOn() ? (wkMounted() ? "Safari graphics (test): on, tap to turn off" : "Safari graphics (test): on, waiting for Safari to be closed")
            : wkStage1Passed() ? "Safari graphics (test): off, Preview test passed" : "Safari graphics (test): off, tap for the Preview test"
        safariBtn.isEnabled = !busy && clawmacPresent()
        let sd = sdWanted ?? sdcardRunning()
        sdBtn.title = sd ? "microSD reader (test): on, tap to turn off" : "microSD reader (test): off, tap to turn on"
        sdBtn.isEnabled = !busy && clawmacPresent()
        backupBtn.isEnabled = !busy && clawmacPresent()
        let lg = logWanted ?? bootlogRunning()
        logBtn.title = lg ? "Boot messages: on (scrolling text at start), tap to turn off" : "Boot messages: off, tap to turn on"
        logBtn.isEnabled = !busy && clawmacPresent()
        let sc = screenWanted ?? screen2Running()
        screenBtn.title = sc ? "USB-C screen (test): on, tap to turn off" : "USB-C screen (test): off, tap to turn on"
        screenBtn.isEnabled = !busy && clawmacPresent()
        tvBtn.title = tvTestOn() ? "Apple TV test: on" : "Apple TV test: off"
        tvBtn.isEnabled = !busy
        reportBtn.isEnabled = !busy && clawmacPresent()
        let fp = fpWanted ?? fingerprintOn(), fs = fpSudoWanted ?? fingerprintSudoOn()
        fpBtn.title = fp ? "Fingerprint (test): on, tap to turn off" : "Fingerprint (test): off, tap to turn on"
        fpSudoBtn.title = fs ? "Touch ID for sudo: on, tap to turn off" : "Touch ID for sudo: off"
        fpBtn.isEnabled = !busy && clawmacPresent() && fingerprintFiles()
        fpSudoBtn.isEnabled = !busy && (fp || fs)
        webBtn.title = webAppsOn() ? "TV apps in the Dock: on" : "TV apps in the Dock…"
        webBtn.isEnabled = !busy
        if clawmacPresent() {
            let g = gfxState()
            gfxBtn.title = gfxTrialPending(g.trial) ? "Graphics update: trial pending"
                : g.installed ? "Graphics update: on, go back…" : "Graphics update (test)…"
            gfxBtn.isEnabled = !busy && !gfxTrialPending(g.trial)
            gfxBtn.isHidden = !gfxTrialFile() && !g.installed && !gfxTrialPending(g.trial)
        } else { gfxBtn.isEnabled = false; gfxBtn.isHidden = true }
        guard let f = feed else { updateBtn.isEnabled = false; return }
        updateBtn.isEnabled = !busy && clawmacPresent() && !needsWindows(f)
        updateBtn.title = installedBuild() == f.build ? "Install build \(f.build) again" : "Update to build \(f.build)"
    }
    func hasBackup() -> Bool { ((try? FileManager.default.contentsOfDirectory(atPath: clawmac + "/efi-backups")) ?? []).contains { !$0.hasPrefix(".") } }

    @objc func check() {
        restartRow.isHidden = true
        versions.stringValue = "On this drive: build \(installedBuild() ?? "unknown")"
        switch driveState() {
        case .ok: break
        case .noPermission:
            setStatus("Claw Update needs your OK to read the CLAWMAC drive. If macOS asked, tap Allow. Otherwise: System Settings > Privacy & Security > Files and Folders > Claw Update, turn on Removable Volumes, then tap Check again.", .systemOrange)
            refreshButtons(); return
        case .notClaw:
            setStatus("The drive called CLAWMAC has no Claw files (claw-gfx), so there is nothing to update here.", .systemOrange); refreshButtons(); return
        case .missing:
            setStatus("The CLAWMAC drive is not mounted, so there is nothing to update. Start the Claw from its macOS drive.", .systemOrange); refreshButtons(); return
        }
        setStatus("Checking for updates…")
        var req = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        req.setValue("ClawUpdate", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                guard err == nil, let d = data, (resp as? HTTPURLResponse)?.statusCode == 200, let f = try? parseFeed(d) else {
                    self.setStatus("Could not reach the update list. Check Wi-Fi, then tap Check again.", .systemOrange); self.refreshButtons(); return
                }
                self.feed = f
                let have = installedBuild()
                self.versions.stringValue = "On this drive: build \(have ?? "unknown")     Newest: build \(f.build)"
                if needsWindows(f) {
                    self.setStatus("Build \(f.build) changes the graphics driver, which only ClawMacSetup in Windows can install. Nothing to do here.", .systemOrange)
                } else if have == f.build {
                    self.setStatus("This drive has the newest build.", .systemGreen)
                } else {
                    self.setStatus("A newer build is ready. Your Metal setting, serial number and EFI backup are kept. \(f.notes)", .labelColor)
                }
                self.refreshButtons()
            }
        }.resume()
    }

    @objc func update() {
        guard let f = feed, !busy else { return }
        askPassword("Your Mac password, to write the update to the drive") { pw in
            guard let pw = pw else { return }
            self.setBusy(true)
            self.bar.isHidden = false; self.bar.doubleValue = 0
            self.setStatus("Downloading build \(f.build)…", .labelColor)
            self.log("== \(Date()) Claw Update app: build \(installedBuild() ?? "unknown") to \(f.build)")
            let cache = NSHomeDirectory() + "/Library/Caches/ClawUpdate"
            try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
            self.downloader.dest = cache + "/" + f.zip
            self.downloader.progress = { v in DispatchQueue.main.async { self.bar.doubleValue = v * 0.6 } }
            self.downloader.done = { r in
                DispatchQueue.global().async {
                    switch r {
                    case .failure(let e): self.fail("\(e)")
                    case .success(let zip):
                        do {
                            DispatchQueue.main.async { self.bar.doubleValue = 0.65 }
                            self.setStatus("Checking the download…", .labelColor)
                            let p = try verifyAndUnpack(zip: zip, feed: f, log: self.log)
                            DispatchQueue.main.async { self.bar.doubleValue = 0.75 }
                            self.setStatus("Writing the update (the EFI is backed up first). Keep the Claw on power and don't close this window.", .labelColor)
                            var driveDone = false
                            let rc = installPayload(p, password: pw, log: { l in if l.contains(efiDoneMark) { driveDone = true }; self.log(l) })
                            try? FileManager.default.removeItem(atPath: (p as NSString).deletingLastPathComponent)
                            if rc != 0 && !driveDone { self.fail("The update stopped (the reason is in the list below). The drive starts as before."); return }
                            if rc != 0 {
                                // the EFI and CLAWMAC files are new; only the apps in macOS (ClawKeyboard, Claw Update, brightness helper) are not
                                self.log("NOT FINISHED: drive updated, apps in macOS not installed")
                                DispatchQueue.main.async {
                                    self.bar.doubleValue = 1
                                    self.versions.stringValue = "On this drive: build \(installedBuild() ?? "unknown")"
                                    self.status.stringValue = "The drive is updated to build \(f.build), but installing its apps in macOS did not finish (reason below). Open 'Claw Setup' on CLAWMAC to install them, or allow Claw Update under System Settings > Privacy & Security > App Management and tap Update again. Restarting now is safe."
                                    self.status.textColor = .systemOrange
                                    self.restartRow.isHidden = false
                                }
                                self.setBusy(false); return
                            }
                            DispatchQueue.main.async {
                                self.bar.doubleValue = 1
                                self.versions.stringValue = "On this drive: build \(installedBuild() ?? "unknown")"
                                self.status.stringValue = "Build \(f.build) is installed. Restart the Claw to use it."
                                self.status.textColor = .systemGreen
                                self.restartRow.isHidden = false
                            }
                            self.setBusy(false)
                        } catch { self.fail("\(error)") }
                    }
                }
            }
            let s = URLSession(configuration: .ephemeral, delegate: self.downloader, delegateQueue: nil)
            self.session = s
            var req = URLRequest(url: URL(string: releaseBase + f.zip)!)
            req.setValue("ClawUpdate", forHTTPHeaderField: "User-Agent")
            s.downloadTask(with: req).resume()
        }
    }
    func fail(_ s: String) {
        log("NOT UPDATED: " + s)
        setStatus(s, .systemRed)
        DispatchQueue.main.async { self.bar.isHidden = true }
        setBusy(false)
    }

    @objc func undo() {
        guard !busy else { return }
        let a = NSAlert()
        a.messageText = "Put the drive's EFI back as it was before the last update?"
        a.informativeText = "The newest backup in CLAWMAC/efi-backups goes back in place. The files on CLAWMAC stay as they are."
        a.addButton(withTitle: "Undo"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        askPassword("Your Mac password, to put the EFI backup back") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus("Putting the backup back…", .labelColor)
            DispatchQueue.global().async {
                let rc = undoLast(password: pw, log: self.log)
                if rc != 0 { self.fail("Undo did not finish (the reason is below). The drive starts as before."); return }
                self.setStatus("The EFI is back as it was before the last update. Restart the Claw to use it.", .systemGreen)
                DispatchQueue.main.async { self.restartRow.isHidden = false }
                self.setBusy(false)
            }
        }
    }
    @objc func toggleAirdrop() {
        guard !busy else { return }
        let on = !(airdropWanted ?? airdropRunning())
        let a = NSAlert()
        a.messageText = on ? "Turn on AirDrop (test)?" : "Turn off AirDrop (test)?"
        a.informativeText = on
            ? "AirDrop on this Wi-Fi card is an experiment and may not work. Wi-Fi stays connected but can slow down while a file is sent. If Wi-Fi drops after a transfer, turn Wi-Fi off and on in Control Center. Only one boot option changes; graphics, the Accel result and your serials stay. The EFI is backed up first. It takes effect after a restart. If Wi-Fi stops working, open Claw Update again and turn it off: that needs no internet."
            : "Wi-Fi goes back to normal after a restart. Only one boot option changes."
        a.addButton(withTitle: on ? "Turn on" : "Turn off"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        askPassword("Your Mac password, to change the boot option") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus(on ? "Turning AirDrop on…" : "Turning AirDrop off…", .labelColor)
            DispatchQueue.global().async {
                let rc = setAirdrop(on, password: pw, log: self.log)
                if rc != 0 {
                    self.log("NOT CHANGED: see the reason above")
                    self.setStatus("AirDrop was not changed (the reason is below). The drive starts as before.", .systemRed)
                    self.setBusy(false); return
                }
                DispatchQueue.main.async { self.airdropWanted = on; self.restartRow.isHidden = false }
                self.setStatus(on ? "AirDrop is on from the next restart. Turn on Bluetooth and Wi-Fi, then look for AirDrop in the Finder." : "AirDrop is off from the next restart.", .systemGreen)
                self.setBusy(false)
            }
        }
    }
    func safariJob(_ cmd: String, _ working: String, _ done: String, _ fail: String) {
        askPassword("Your Mac password, for Safari graphics") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus(working, .labelColor)
            DispatchQueue.global().async {
                let rc = runSafariWK(cmd, password: pw, log: self.log)
                self.setStatus(rc == 0 ? done : fail, rc == 0 ? .systemGreen : .systemRed)
                self.setBusy(false)
            }
        }
    }
    @objc func safariTapped() {
        guard !busy else { return }
        let a = NSAlert()
        if wkOn() {
            a.messageText = "Turn Safari graphics off?"
            a.informativeText = (wkMounted() ? "" : "Right now Safari still uses Apple's own rules: the change happens when Safari is closed.\n\n") + "Safari gets Apple's own rules back as soon as it is closed (or at the next restart). Nothing else changes. Turn this off before a macOS update."
            a.addButton(withTitle: "Turn off"); a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
            safariJob("off", "Turning Safari graphics off…", "Safari graphics is off.", "See the lines below.")
            return
        }
        if !previewInstalled() {
            a.messageText = "First, a test in Safari Technology Preview"
            a.informativeText = "Safari graphics is tested first in Safari Technology Preview, Apple's free second Safari, so your normal Safari isn't touched until the test passes.\n\n1. Tap Open Apple's page, download Safari Technology Preview for macOS 26 and install it.\n2. Open Claw Update again and tap this button."
            a.addButton(withTitle: "Open Apple's page"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "https://developer.apple.com/safari/download/")!) }
            return
        }
        let passed = wkStage1Passed()
        a.messageText = passed ? "Safari graphics (test)" : "Run the Safari graphics test?"
        a.informativeText = (passed ? "The Preview test passed for this macOS and driver.\n\nTurn on for Safari: after each login, while Safari is closed, Safari gets a copy of its own rules with one added rule that lets it load the Claw's Metal driver, and nothing else. macOS itself isn't changed; a restart or Turn off gives Apple's rules back. It turns itself off after a start that doesn't finish, a crash of Safari's graphics part, or a macOS or driver update; turn it off yourself before a macOS update. Quit Safari first: a test page then opens in it.\n\n" : "")
            + "The test: Safari Technology Preview opens a test page (a drawing, WebGL and a video) with the added rule. It passes when the Claw's driver draws all three without a crash. Quit the Preview first; quit it again when the test asks, and it gets Apple's rules back."
        if passed { a.addButton(withTitle: "Turn on for Safari") }
        a.addButton(withTitle: passed ? "Run the test again" : "Run the test"); a.addButton(withTitle: "Cancel")
        let r = a.runModal()
        if passed && r == .alertFirstButtonReturn {
            safariJob("on", "Turning Safari graphics on (quit Safari if asked)…", "Safari graphics is on.", "Safari graphics is off (the reason is below).")
        } else if (passed && r == .alertSecondButtonReturn) || (!passed && r == .alertFirstButtonReturn) {
            safariJob("test", "Testing in Safari Technology Preview…", "The Preview test passed.", "The Preview test didn't pass (the reason is below). Safari is unchanged.")
        }
    }
    @objc func toggleWifiCountry() {
        guard !busy else { return }
        let cur: String? = wccWanted ?? wifiCountryRunning()
        let on = !(cur.map { !$0.isEmpty } ?? false)
        let p = on ? wifiCountryPreview() : (country: cur ?? "", channel: "")
        let cc = String(p.country.prefix(2))
        let a = NSAlert()
        a.messageText = on ? "Set the Wi-Fi country to \(cc)?" : "Turn off Wi-Fi country (for AirDrop)?"
        a.informativeText = on
            ? "For AirDrop: the Claw's Wi-Fi uses the channels of \(cc), the country of this Mac's time zone (\(p.country)), instead of the one its Wi-Fi chip picks from nearby networks. AirDrop's channel follows the country, so a phone and the Claw can meet on the same one. A 5 GHz network on a high channel may disappear while this is on; it isn't turned on while yours is on 5 GHz above channel 48 (yours now: \(p.channel)). If Wi-Fi can't find your network after a restart, a notice says so: turn this off again here. Some Intel Wi-Fi chips take a set country only in a timed test mode, which can drop Wi-Fi after about 2 hours until it comes back about 15 minutes later (seen on another Intel card, not known yet for the Claw's): if that happens, turn this off here. Only one boot option changes; graphics, the Accel result and your serials stay. The EFI is backed up first. It takes effect after a restart."
            : "The Wi-Fi chip chooses its country again, as before. Only one boot option changes. It takes effect after a restart."
        a.addButton(withTitle: on ? "Set \(cc)" : "Turn off"); a.addButton(withTitle: "Cancel")
        if on && !(p.country.count >= 2 && p.country.prefix(2).allSatisfy({ $0.isUppercase })) {
            let b = NSAlert(); b.messageText = "No country from this Mac's time zone"
            b.informativeText = "Set the time zone in System Settings > General > Date & Time, then try again. (\(p.country))"
            b.runModal(); return
        }
        guard a.runModal() == .alertFirstButtonReturn else { return }
        askPassword("Your Mac password, to change the boot option") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus(on ? "Setting the Wi-Fi country…" : "Turning the Wi-Fi country off…", .labelColor)
            DispatchQueue.global().async {
                let rc = setWifiCountry(on, password: pw, log: self.log)
                if rc != 0 {
                    self.log("NOT CHANGED: see the reason above")
                    self.setStatus("The Wi-Fi country was not changed (the reason is below). The drive starts as before.", .systemRed)
                    self.setBusy(false); return
                }
                DispatchQueue.main.async { self.wccWanted = .some(on ? cc : ""); self.restartRow.isHidden = false }
                self.setStatus(on ? "Wi-Fi country \(cc) from the next restart. Try AirDrop after it." : "The Wi-Fi chip chooses its country again from the next restart.", .systemGreen)
                self.setBusy(false)
            }
        }
    }
    @objc func toggleFingerprint() {
        guard !busy else { return }
        let on = !(fpWanted ?? fingerprintOn())
        let a = NSAlert()
        a.messageText = on ? "Turn on the fingerprint reader (test)?" : "Turn the fingerprint reader off?"
        a.informativeText = on
            ? "After a restart, add a finger in System Settings > Touch ID & Password. It's for saved passwords, passkeys and apps; sudo in Terminal takes it only with the box below (or the Touch ID for sudo switch). The lock screen still asks for your Mac password, and nothing made from your password is kept.\n\nThe reader is the one Windows Hello uses. Nothing here deletes Windows Hello's fingerprints, and they never match in macOS. The reader gets its settings for each session; if it refuses that, the settings are stored on it, and how that affects Windows Hello hasn't been tested on this Claw.\n\nThe EFI is backed up first. If macOS doesn't start: in Windows, ClawMacSetup > Safe > Apply starts without it; then turn this off here. Turning it off removes everything it added, including the fingers you add in macOS."
            : "Removes the fingers added in macOS from the reader (only those), then the driver, its helper and Touch ID for sudo if it's on. Your password works as before. Restart afterwards."
        a.addButton(withTitle: on ? "Turn on" : "Turn off"); a.addButton(withTitle: "Cancel")
        let sudoBox = NSButton(checkboxWithTitle: "Also use it for sudo in Terminal", target: nil, action: nil)
        sudoBox.state = .off
        if on && !fingerprintSudoOn() { a.accessoryView = sudoBox }
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let alsoSudo = on && a.accessoryView != nil && sudoBox.state == .on
        askPassword("Your Mac password, to install or remove the fingerprint driver") { pw in
            guard let pw = pw else { return }
            self.setBusy(true)
            DispatchQueue.global().async {
                var rc = setFingerprint(on ? "on" : "off", password: pw, log: self.log)
                if rc == 0 && alsoSudo { rc = setFingerprint("sudo-on", password: pw, log: self.log); if rc == 0 { DispatchQueue.main.async { self.fpSudoWanted = true } } }
                if rc == 0 { DispatchQueue.main.async { self.fpWanted = on; if !on { self.fpSudoWanted = false }; self.restartRow.isHidden = false } }
                self.setStatus(rc == 0 ? (on ? "Restart, then add a finger in System Settings > Touch ID & Password." : "Off. Restart to unload the driver.") : "Not changed (the reason is below).",
                               rc == 0 ? .systemGreen : .systemRed)
                self.setBusy(false)
            }
        }
    }
    @objc func toggleFpSudo() {
        guard !busy else { return }
        let on = !(fpSudoWanted ?? fingerprintSudoOn())
        let a = NSAlert()
        a.messageText = on ? "Use your fingerprint for sudo in Terminal?" : "Stop using the fingerprint for sudo?"
        a.informativeText = on
            ? "sudo then accepts a finger, and your password still works. Only a sudo_local file this app made is touched; if you already have your own, nothing is changed. While it's on, macOS may also show its fingerprint box during this app's own steps (not yet tried on the Claw)."
            : "sudo asks for your password only, as before."
        a.addButton(withTitle: on ? "Turn on" : "Turn off"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        askPassword("Your Mac password, to change sudo's settings") { pw in
            guard let pw = pw else { return }
            self.setBusy(true)
            DispatchQueue.global().async {
                let rc = setFingerprint(on ? "sudo-on" : "sudo-off", password: pw, log: self.log)
                if rc == 0 { DispatchQueue.main.async { self.fpSudoWanted = on } }
                self.setStatus(rc == 0 ? (on ? "sudo takes your fingerprint now." : "sudo asks for your password only.") : "Not changed (the reason is below).",
                               rc == 0 ? .systemGreen : .systemRed)
                self.setBusy(false)
            }
        }
    }
    @objc func toggleScreen2() {
        guard !busy else { return }
        let on = !(screenWanted ?? screen2Running())
        let a = NSAlert()
        a.messageText = on ? "Try a screen on the USB-C port (test)?" : "Turn the USB-C screen off?"
        a.informativeText = on
            ? "This lets the graphics driver use a second screen. On Dec 25 this setting made the desktop restart in a loop, so the next start is a trial: about 3 minutes in, the Claw checks the desktop, keeps the setting if it's steady, and otherwise turns it off and restarts by itself. The EFI is backed up first; your graphics settings, the Accel result and your serials stay."
            : "The second screen setting comes out at the next restart."
        a.addButton(withTitle: on ? "Try it" : "Turn off"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        askPassword("Your Mac password, to change the drive's settings") { pw in
            guard let pw = pw else { return }
            self.setBusy(true)
            DispatchQueue.global().async {
                let rc = setScreen2(on, password: pw, log: self.log)
                if rc == 0 { DispatchQueue.main.async { self.screenWanted = on; self.restartRow.isHidden = false } }
                self.setStatus(rc == 0 ? (on ? "Restart to try it. Plug the screen in before or after the start." : "Off from the next restart.") : "Not changed (the reason is below).",
                               rc == 0 ? .systemGreen : .systemRed)
                self.setBusy(false)
            }
        }
    }
    @objc func toggleBootlog() {
        guard !busy else { return }
        let on = !(logWanted ?? bootlogRunning())
        let a = NSAlert()
        a.messageText = on ? "Show the boot messages again?" : "Start without the boot messages?"
        a.informativeText = on ? "The scrolling text comes back at start, which helps when something goes wrong." : "The Claw starts with the Apple logo instead of scrolling text, and the Wi-Fi driver's extra log is turned off. Turn it back on here if something needs looking into."
        a.addButton(withTitle: on ? "Turn on" : "Turn off"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        askPassword("Your Mac password, to change the drive's settings") { pw in
            guard let pw = pw else { return }
            self.setBusy(true)
            DispatchQueue.global().async {
                let rc = setBootlog(on, password: pw, log: self.log)
                if rc == 0 { DispatchQueue.main.async { self.logWanted = on; self.restartRow.isHidden = false } }
                self.setStatus(rc == 0 ? "Done: it takes effect at the next restart." : "Not changed (the reason is below).", rc == 0 ? .systemGreen : .systemRed)
                self.setBusy(false)
            }
        }
    }
    @objc func reclaim() {
        guard !busy else { return }
        let (rc, out) = reclaimStatus()
        let lines = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard rc == 0, lines.contains(where: { $0.contains("MACINSTALL") || $0.contains("free space after macOS") }) else {
            let a = NSAlert(); a.messageText = "Nothing to give back"
            a.informativeText = lines.joined(separator: "\n").replacingOccurrences(of: "ok    ", with: "").replacingOccurrences(of: "note  ", with: "")
            a.runModal(); return
        }
        let blocked = lines.contains { $0.contains("other files") }
        let a = NSAlert()
        a.messageText = blocked ? "MACINSTALL holds other files" : "Give the installer's space to macOS?"
        a.informativeText = lines.map { $0.replacingOccurrences(of: "ok    ", with: "").replacingOccurrences(of: "warn  ", with: "")
                                         .replacingOccurrences(of: "note  ", with: "") }.joined(separator: "\n")
            + (blocked ? "\n\nMove those files off it first; nothing was changed."
               : "\n\nThis removes MACINSTALL, the part with Apple's macOS installer, and adds its space to Macintosh HD. It is also your offline way to reinstall macOS: after this, a reinstall needs the download again. EFI, CLAWMAC and Macintosh HD stay as they are. Plug the Claw in first; it takes a few minutes.")
        if !blocked { a.addButton(withTitle: "Give it to macOS") }
        a.addButton(withTitle: blocked ? "OK" : "Cancel")
        guard !blocked, a.runModal() == .alertFirstButtonReturn else { if blocked { a.runModal() }; return }
        askPassword("Your Mac password, to change the drive's parts") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus("Giving the installer's space to macOS…", .labelColor)
            DispatchQueue.global().async {
                let rc = reclaimRun(password: pw, log: self.log)
                self.setStatus(rc == 0 ? "Done: Macintosh HD has the installer's space." : "Not finished: the line below says what state the drive is in.",
                               rc == 0 ? .systemGreen : .systemRed)
                self.setBusy(false)
            }
        }
    }
    @objc func backup() {
        guard !busy else { return }
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.message = "Pick where the backup goes, best a USB stick or another disk. Nothing is erased or uploaded."
        p.prompt = "Back up here"
        guard p.runModal() == .OK, let dir = p.url?.path else { return }
        let a = NSAlert()
        a.messageText = "Back up the Claw's setup to \(dir)?"
        a.informativeText = "It copies the drive's EFI folder (with your Mac serial numbers, so keep the backup private), the graphics driver and the Claw tools into a new folder there, with RESTORE.txt on how to put them back. Nothing on the Claw changes."
        a.addButton(withTitle: "Back up"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        askPassword("Your Mac password, to read the EFI") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus("Backing up…", .labelColor)
            DispatchQueue.global().async {
                let rc = backupSetup(to: dir, password: pw, log: self.log)
                self.setStatus(rc == 0 ? "Backup done. RESTORE.txt in the new folder says how to put it back." : "The backup did not finish (the reason is below).",
                               rc == 0 ? .systemGreen : .systemRed)
                self.setBusy(false)
            }
        }
    }
    @objc func toggleSdcard() {
        guard !busy else { return }
        let on = !(sdWanted ?? sdcardRunning())
        let a = NSAlert()
        a.messageText = on ? "Turn on the microSD reader (test)?" : "Turn off the microSD reader?"
        a.informativeText = on
            ? "This uses a beta driver for the Claw's Realtek card reader. Only that driver is switched on; graphics, the Accel result and your serials stay. The EFI is backed up first. It takes effect after a restart. If macOS doesn't start, choose Safe in ClawMacSetup in Windows, press Apply, then turn this off again here."
            : "The card reader's driver is switched off after a restart."
        a.addButton(withTitle: on ? "Turn on" : "Turn off"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        askPassword("Your Mac password, to change the drive's settings") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus(on ? "Turning the microSD reader on…" : "Turning the microSD reader off…", .labelColor)
            DispatchQueue.global().async {
                let rc = setSdcard(on, password: pw, log: self.log)
                if rc != 0 {
                    self.setStatus("The microSD reader was not changed (the reason is below). The drive starts as before.", .systemRed)
                    self.setBusy(false); return
                }
                DispatchQueue.main.async { self.sdWanted = on; self.restartRow.isHidden = false }
                self.setStatus(on ? "The microSD reader is on from the next restart." : "The microSD reader is off from the next restart.", .systemGreen)
                self.setBusy(false)
            }
        }
    }
    @objc func gfxUpdate() {
        guard !busy, clawmacPresent() else { return }
        let g = gfxState()
        if gfxTrialPending(g.trial) { return }
        if !g.installed && !gfxTrialFile() { return }
        if g.installed {
            let a = NSAlert()
            a.messageText = "Go back to the earlier graphics driver?"
            a.informativeText = "The driver you had before the graphics update comes back at the next restart."
            a.addButton(withTitle: "Go back"); a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
            askPassword("Your Mac password, to put the earlier graphics driver back") { pw in
                guard let pw = pw else { return }
                self.setBusy(true); self.setStatus("Putting the earlier graphics driver back…", .labelColor)
                DispatchQueue.global().async {
                    let rc = gfxUndo(password: pw, log: self.log)
                    DispatchQueue.main.async {
                        if rc == 0 { self.status.stringValue = "The earlier graphics driver is back. Restart to use it."; self.status.textColor = .systemGreen; self.restartRow.isHidden = false }
                        else { self.status.stringValue = "Going back didn't finish (reason in the list below)."; self.status.textColor = .systemRed }
                    }
                    self.setBusy(false)
                }
            }
            return
        }
        setStatus("Checking for a graphics update…")
        var req = URLRequest(url: URL(string: gfxBase + "ClawMac-gfx-next.json")!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        req.setValue("ClawUpdate", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                guard err == nil, let d = data, (resp as? HTTPURLResponse)?.statusCode == 200, let f = try? parseGfxFeed(d) else {
                    self.setStatus("Could not reach the graphics update list. Check Wi-Fi and try again.", .systemOrange); return
                }
                let a = NSAlert()
                a.messageText = "Try the newer graphics driver (test)?"
                a.informativeText = "\(f.versions.isEmpty ? "" : f.versions + ". ")Today's driver is kept. After the restart, the first start with the new driver is a trial: leave the Claw on for 5 minutes. If that start doesn't finish or the desktop isn't steady, the Claw puts today's driver back by itself and restarts. No speed gain is promised.\n\n\(gfxWindowsLine)"
                a.addButton(withTitle: "Install and restart later"); a.addButton(withTitle: "Cancel")
                guard a.runModal() == .alertFirstButtonReturn else { self.setStatus(""); return }
                self.gfxDownload(f)
            }
        }.resume()
    }
    func gfxDownload(_ f: GfxFeed) {
        askPassword("Your Mac password, to install the graphics update") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.bar.isHidden = false; self.bar.doubleValue = 0
            self.setStatus("Downloading the graphics update…", .labelColor)
            self.log("== \(Date()) graphics update \(f.build)")
            let cache = NSHomeDirectory() + "/Library/Caches/ClawUpdate"
            try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
            self.downloader.dest = cache + "/" + f.zip
            self.downloader.progress = { v in DispatchQueue.main.async { self.bar.doubleValue = v * 0.7 } }
            self.downloader.done = { r in
                DispatchQueue.global().async {
                    switch r {
                    case .failure(let e): self.fail("\(e)")
                    case .success(let zip):
                        do {
                            let p = try gfxVerifyAndUnpack(zip: zip, feed: f, log: self.log)
                            self.setStatus("Installing the graphics update (today's driver is kept). Keep the Claw on power.", .labelColor)
                            let rc = gfxInstall(p, password: pw, log: self.log)
                            try? FileManager.default.removeItem(atPath: (p as NSString).deletingLastPathComponent)
                            if rc != 0 { self.fail("The graphics update wasn't installed (reason in the list below). Today's driver stays."); return }
                            DispatchQueue.main.async {
                                self.bar.doubleValue = 1
                                self.status.stringValue = "Ready. Restart, then leave the Claw on for 5 minutes: it keeps the new driver only if that start is steady."
                                self.status.textColor = .systemGreen
                                self.restartRow.isHidden = false
                            }
                            self.setBusy(false)
                        } catch { self.fail("\(error)") }
                    }
                }
            }
            let s = URLSession(configuration: .ephemeral, delegate: self.downloader, delegateQueue: nil)
            self.session = s
            var req = URLRequest(url: URL(string: gfxBase + f.zip)!)
            req.setValue("ClawUpdate", forHTTPHeaderField: "User-Agent")
            s.downloadTask(with: req).resume()
        }
    }
    @objc func toggleWebApps() {
        guard !busy else { return }
        let on = !webAppsOn()
        let a = NSAlert()
        a.messageText = on ? "Put Apple TV, Netflix and Disney+ in the Dock?" : "Take Apple TV, Netflix and Disney+ out of the Dock?"
        a.informativeText = on ? "Each opens the service's website in its own Google Chrome window, where your account and its copy protection work. The icons are plain ones with the name, not the services' logos. Tap again to take them away."
                               : "The three icons go from the Dock and their small apps are removed. Chrome and your accounts aren't touched."
        a.addButton(withTitle: on ? "Add to the Dock" : "Remove"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let rc = setWebApps(on, log: log)
        setStatus(rc == 0 ? (on ? "Apple TV, Netflix and Disney+ are in the Dock." : "Taken out of the Dock.") :
                  rc == 3 ? "Google Chrome isn't installed. Get it from google.com/chrome first, then tap again." : "Not changed (reason in the list below).",
                  rc == 0 ? .systemGreen : .systemOrange)
        refreshButtons()
    }
    @objc func saveReportTapped() {
        guard !busy, clawmacPresent() else { return }
        let desk = NSHomeDirectory() + "/Desktop"
        askPassword("Your Mac password, to make the USB and graphics reports") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus("Making the reports (up to 5 minutes)…", .labelColor)
            DispatchQueue.global().async {
                let rc = saveReport(to: desk, password: pw, log: self.log)
                self.setStatus(rc == 0 ? "Report saved on your Desktop as ClawMac-report-….zip. Your serial number, names, addresses and device names are left out." : "The report wasn't saved (reason in the list below).",
                               rc == 0 ? .systemGreen : .systemRed)
                if rc == 0 { DispatchQueue.main.async { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: desk) } }
                self.setBusy(false)
            }
        }
    }
    @objc func recordAirdropTapped() {
        guard !busy, clawmacPresent() else { return }
        // the start's own boot-args: the drive's switch may be on and not yet restarted into
        let on = run("/usr/sbin/sysctl", ["-n", "kern.bootargs"]).1.split(whereSeparator: { $0 == " " || $0 == "\n" }).contains("-itlawdl")
        if !on {
            let b = NSAlert(); b.messageText = "AirDrop is off in this start"
            b.informativeText = "Turn on AirDrop (test) here, restart the Claw, then record the try."
            b.addButton(withTitle: "OK"); b.runModal(); return
        }
        let a = NSAlert()
        a.messageText = "Record an AirDrop try?"
        a.informativeText = "For 3 minutes the Claw records what AirDrop and the Wi-Fi driver do (no file contents). Start, then send a photo from your iPhone to the Claw. If the iPhone asks for a code, click Get AirDrop Code in the notification on the Claw (or in Notification Center, under the clock) and type that code on the iPhone. Afterwards a report is saved on your Desktop, with your serial number, names, addresses and device names left out."
        a.addButton(withTitle: "Start"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let desk = NSHomeDirectory() + "/Desktop"
        askPassword("Your Mac password, to record the AirDrop try") { pw in
            guard let pw = pw else { return }
            self.setBusy(true); self.setStatus("Recording for 3 minutes: send from your iPhone now. Then the report is made (up to 5 minutes)…", .labelColor)
            DispatchQueue.global().async {
                let rc = recordAirdrop(to: desk, password: pw, log: self.log)
                self.setStatus(rc == 0 ? "Recorded. Report saved on your Desktop as ClawMac-report-….zip." : "The recording wasn't saved (reason in the list below).",
                               rc == 0 ? .systemGreen : .systemRed)
                if rc == 0 { DispatchQueue.main.async { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: desk) } }
                self.setBusy(false)
            }
        }
    }
    @objc func toggleTvTest() {
        guard !busy else { return }
        let on = !tvTestOn()
        let a = NSAlert()
        if on {
            a.messageText = "Turn on the Apple TV test?"
            a.informativeText = "Apps you open from now use only Apple's own video decoders, not the Claw's graphics chip, so the Apple TV app can be tried without them. Other videos may use more battery while it's on. Quit the TV app now, then open it again and play an episode for a minute. Nothing is installed; tap again to turn it off."
        } else {
            a.messageText = "Turn off the Apple TV test?"
            a.informativeText = "Apps you open from now use the Claw's graphics chip for video again."
        }
        a.addButton(withTitle: on ? "Turn on" : "Turn off"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        _ = setTvTest(on, log: log)
        setStatus(on ? "Apple TV test is on. Quit the TV app, open it again and play an episode for a minute." : "Apple TV test is off.", .labelColor)
        refreshButtons()
    }
    @objc func restart() { restartNow() }
    @objc func later() { restartRow.isHidden = true; setStatus("The update is used at the next restart.", .secondaryLabelColor) }

    // MARK: password panel with its own keypad (touch, no keyboard needed)
    func buildPasswordPanel(_ root: NSView) {
        let p = NSVisualEffectView(); p.material = .hudWindow; p.blendingMode = .withinWindow; p.state = .active
        p.translatesAutoresizingMaskIntoConstraints = false; p.isHidden = true
        root.addSubview(p)
        NSLayoutConstraint.activate([p.leadingAnchor.constraint(equalTo: root.leadingAnchor), p.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                                     p.topAnchor.constraint(equalTo: root.topAnchor), p.bottomAnchor.constraint(equalTo: root.bottomAnchor)])
        let head = label("Your Mac password", size: 24, weight: .semibold)
        head.identifier = NSUserInterfaceItemIdentifier("pwhead")
        pwField.font = NSFont.systemFont(ofSize: 26); pwField.translatesAutoresizingMaskIntoConstraints = false
        pwField.target = self; pwField.action = #selector(pwOK)
        let rows = ["1234567890", "qwertyuiop", "asdfghjkl", "zxcvbnm"]
        var stacks: [NSView] = [head, pwField, pwNote]
        for r in rows {
            let s = NSStackView(); s.spacing = 8; s.distribution = .fillEqually
            for ch in r { let b = keyButton(String(ch)); s.addArrangedSubview(b) }
            stacks.append(s)
        }
        let shiftB = keyButton("⇧", #selector(toggleShift)), symB = keyButton("#+=", #selector(toggleSymbols))
        let space = keyButton("space", #selector(spaceKey)), back = keyButton("⌫", #selector(backKey))
        let bottom = NSStackView(views: [shiftB, symB, space, back]); bottom.spacing = 8; bottom.distribution = .fillEqually
        let cancel = bigButton("Cancel", self, #selector(pwCancel)), ok = bigButton("OK", self, #selector(pwOK), primary: true)
        let act = NSStackView(views: [cancel, ok]); act.spacing = 16; act.distribution = .fillEqually
        stacks += [bottom, act]
        let v = NSStackView(views: stacks); v.orientation = .vertical; v.alignment = .leading; v.spacing = 10
        v.translatesAutoresizingMaskIntoConstraints = false
        p.addSubview(v)
        for x in stacks where x !== head && x !== pwNote { x.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: p.leadingAnchor, constant: 36), v.trailingAnchor.constraint(equalTo: p.trailingAnchor, constant: -36),
                                     v.centerYAnchor.constraint(equalTo: p.centerYAnchor)])
        pwPanel = p
    }
    func keyButton(_ t: String, _ action: Selector = #selector(Controller.charKey(_:))) -> NSButton {
        let b = NSButton(title: t, target: self, action: action)
        b.bezelStyle = .regularSquare; b.font = NSFont.systemFont(ofSize: 22)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 52).isActive = true
        if action == #selector(Controller.charKey(_:)) { keyButtons.append(b) }
        return b
    }
    let symbolMap: [Character: String] = ["1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
        "q": "-", "w": "_", "e": "=", "r": "+", "t": "[", "y": "]", "u": "{", "i": "}", "o": ";", "p": ":",
        "a": "'", "s": "\"", "d": ",", "f": ".", "g": "/", "h": "?", "j": "<", "k": ">", "l": "\\", "z": "|", "x": "~", "c": "`", "v": "€", "b": "£", "n": "§", "m": "°"]
    var baseKeys: [String] = []
    func relabel() {
        if baseKeys.isEmpty { baseKeys = keyButtons.map { $0.title } }
        for (b, k) in zip(keyButtons, baseKeys) {
            if symbols, let c = k.first, let s = symbolMap[c] { b.title = s } else { b.title = shift ? k.uppercased() : k }
        }
    }
    @objc func charKey(_ b: NSButton) { pwField.stringValue += b.title; if shift { shift = false; relabel() } }
    @objc func toggleShift() { shift.toggle(); relabel() }
    @objc func toggleSymbols() { symbols.toggle(); relabel() }
    @objc func spaceKey() { pwField.stringValue += " " }
    @objc func backKey() { var s = pwField.stringValue; if !s.isEmpty { s.removeLast() }; pwField.stringValue = s }
    func askPassword(_ why: String, _ done: @escaping (String?) -> Void) {
        pwDone = done; pwField.stringValue = ""; pwNote.stringValue = why; pwNote.textColor = .secondaryLabelColor
        shift = false; symbols = false; relabel()
        pwPanel.isHidden = false; window.makeFirstResponder(pwField)
    }
    @objc func pwCancel() { pwPanel.isHidden = true; pwField.stringValue = ""; let d = pwDone; pwDone = nil; d?(nil) }
    @objc func pwOK() {
        let pw = pwField.stringValue
        guard !pw.isEmpty else { return }
        pwNote.stringValue = "Checking…"
        DispatchQueue.global().async {
            let good = passwordWorks(pw)
            DispatchQueue.main.async {
                if !good { self.pwField.stringValue = ""; self.pwNote.stringValue = "That password didn't work. Try again."; self.pwNote.textColor = .systemOrange; return }
                self.pwPanel.isHidden = true; self.pwField.stringValue = ""
                let d = self.pwDone; self.pwDone = nil; d?(pw)
            }
        }
    }
}

signal(SIGPIPE, SIG_IGN)   // sudo may not read the password (no password needed): writing it must not end the app
let args = Array(CommandLine.arguments.dropFirst())
if let a = args.first, a.hasPrefix("--cli-") { exit(cli(args)) }
/// --layout-check WxH: lay the window out for a screen of that size (points), report, quit
let layoutTest: NSSize? = {
    guard args.first == "--layout-check", args.count >= 2 else { return nil }
    let p = args[1].split(separator: "x").compactMap { Double($0) }
    return p.count == 2 ? NSSize(width: p[0], height: p[1]) : nil
}()
let app = NSApplication.shared
let controller = Controller()
app.delegate = controller
app.setActivationPolicy(.regular)
app.run()
