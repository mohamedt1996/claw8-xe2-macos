// ClawKeyboard: an on-screen keyboard for touchscreen Macs (MSI Claw). It floats above every app without taking focus,
// types into the focused app with synthesized key events, and shows itself when a text field gets focus (Accessibility
// API). Needs Accessibility permission (System Settings > Privacy & Security > Accessibility).
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import IOKit.hid
import IOKit.pwr_mgt
import IOKit.ps
import Darwin
import UniformTypeIdentifiers

// MARK: keys

enum Action {
    case text(String, String)          // normal, shifted
    case code(CGKeyCode, String)       // virtual key code, label
    case shift, layer(Int), hide
}

struct Key {
    let label: String
    let action: Action
    let weight: CGFloat
    init(_ label: String, _ action: Action, _ weight: CGFloat = 1) { self.label = label; self.action = action; self.weight = weight }
}

func chars(_ s: String) -> [Key] { s.map { Key(String($0), .text(String($0), String($0).uppercased())) } }

let kDelete: CGKeyCode = 51, kReturn: CGKeyCode = 36, kTab: CGKeyCode = 48, kSpace: CGKeyCode = 49, kEsc: CGKeyCode = 53
let kLeft: CGKeyCode = 123, kRight: CGKeyCode = 124, kDown: CGKeyCode = 125, kUp: CGKeyCode = 126

let layouts: [[[Key]]] = [
    [   // letters
        [Key("⎋", .code(kEsc, "esc"))] + chars("qwertyuiop") + [Key("⌫", .code(kDelete, "delete"), 1.5)],
        [Key("⇥", .code(kTab, "tab"), 1.25)] + chars("asdfghjkl") + [Key("⏎", .code(kReturn, "return"), 1.75)],
        [Key("⇧", .shift, 1.75)] + chars("zxcvbnm") + [Key(",", .text(",", "!")), Key(".", .text(".", "?")), Key("↑", .code(kUp, "up")), Key("⇧", .shift, 1.25)],
        [Key("123", .layer(1), 1.5), Key("@", .text("@", "@")), Key("space", .code(kSpace, "space"), 6), Key("←", .code(kLeft, "left")),
         Key("↓", .code(kDown, "down")), Key("→", .code(kRight, "right")), Key("⌨︎↓", .hide, 1.5)],
    ],
    [   // numbers and symbols
        [Key("⎋", .code(kEsc, "esc"))] + chars("1234567890") + [Key("⌫", .code(kDelete, "delete"), 1.5)],
        [Key("⇥", .code(kTab, "tab"), 1.25)] + chars("-/:;()$&\"") + [Key("⏎", .code(kReturn, "return"), 1.75)],
        [Key("#+=", .layer(2), 1.75)] + chars("_.,?!'") + [Key("@", .text("@", "@")), Key("~", .text("~", "~")), Key("↑", .code(kUp, "up")), Key("ABC", .layer(0), 1.25)],
        [Key("ABC", .layer(0), 1.5), Key("#", .text("#", "#")), Key("space", .code(kSpace, "space"), 6), Key("←", .code(kLeft, "left")),
         Key("↓", .code(kDown, "down")), Key("→", .code(kRight, "right")), Key("⌨︎↓", .hide, 1.5)],
    ],
    [   // more symbols
        [Key("⎋", .code(kEsc, "esc"))] + chars("[]{}#%^*+=") + [Key("⌫", .code(kDelete, "delete"), 1.5)],
        [Key("⇥", .code(kTab, "tab"), 1.25)] + chars("\\|<>€£¥•`") + [Key("⏎", .code(kReturn, "return"), 1.75)],
        [Key("123", .layer(1), 1.75)] + chars("…¿¡°§¶") + [Key("@", .text("@", "@")), Key("~", .text("~", "~")), Key("↑", .code(kUp, "up")), Key("ABC", .layer(0), 1.25)],
        [Key("ABC", .layer(0), 1.5), Key("&", .text("&", "&")), Key("space", .code(kSpace, "space"), 6), Key("←", .code(kLeft, "left")),
         Key("↓", .code(kDown, "down")), Key("→", .code(kRight, "right")), Key("⌨︎↓", .hide, 1.5)],
    ],
]

// MARK: typing

let source = CGEventSource(stateID: .hidSystemState)
let accessibilityPane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
var lastTrustNag = Date.distantPast

// MARK: log (~/Library/Logs/ClawKeyboard.log, read by usb-report.command)

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ClawKeyboard.log")
func clawLog(_ line: String) {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"   // milliseconds: lines up with ntidd's log
    let text = "\(f.string(from: Date())) \(line)\n"
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); try? h.close() }
    else { try? text.write(to: logURL, atomically: true, encoding: .utf8) }
}

// MARK: sign-in boxes (the fingerprint box of sudo and others)
// The processes that show macOS's own password and fingerprint boxes. ClawKeyboard never sets Accessibility
// attributes or observers on them, and logs each touch press and lift while one of their windows is on screen, with
// the front app (no position or key: the report leaves the Claw), so a box that stops listening can be lined up with ntidd's match log (times to the millisecond).
let signInBoxOwners: Set<String> = ["coreautha", "SecurityAgent", "LocalAuthenticationRemoteService",
                                    "LocalAuthenticationUIAgent", "AuthenticationServicesAgent", "authorizationhost"]
func signInBoxOwner() -> String? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    for w in list { if let o = w[kCGWindowOwnerName as String] as? String, signInBoxOwners.contains(o) { return o } }
    return nil
}
func frontAppName() -> String {
    guard let a = NSWorkspace.shared.frontmostApplication else { return "none" }
    return "\(a.bundleIdentifier ?? a.localizedName ?? "?") pid \(a.processIdentifier)"
}

// MARK: sound chip notice
// Some starts lost the sound chip (Dec 27): the HDA controller is there, its codec isn't, and nothing plays. Once per
// start, 90 s after login, a short notice says so, so it shows without a video test. Nothing is changed or restarted.
func ioCount(_ cls: String) -> Int {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { return -1 }
    var n = 0; var o = IOIteratorNext(it)
    while o != 0 { n += 1; IOObjectRelease(o); o = IOIteratorNext(it) }
    IOObjectRelease(it); return n
}
func soundChipCheck() {
    let ctl = ioCount("AppleHDAController"), codecs = ioCount("IOHDACodecDevice")
    var it: io_iterator_t = 0; var hdef = 0   // the sound controller itself, with or without a driver on it
    if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceNameMatching("HDEF"), &it) == KERN_SUCCESS {
        var o = IOIteratorNext(it); while o != 0 { hdef += 1; IOObjectRelease(o); o = IOIteratorNext(it) }; IOObjectRelease(it)
    }
    var size = 0; sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(size, 1)); sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0)
    let start = String(cString: buf)
    clawLog("sound chip check: HDEF \(hdef), HDA controllers \(ctl), codecs \(codecs)")
    guard ctl > 0 || hdef > 0, codecs == 0, UserDefaults.standard.string(forKey: "soundNoticeStart") != start else { return }
    UserDefaults.standard.set(start, forKey: "soundNoticeStart")
    let a = NSAlert()
    a.messageText = "The sound chip wasn't found at this start"
    a.informativeText = "There's no sound until a later start finds it. Pressing Save report in Claw Update now records this start, so the cause can be traced."
    a.addButton(withTitle: "OK")
    NSApp.activate(ignoringOtherApps: true); a.runModal()
}

// MARK: Wi-Fi country notice
// With the switch "Wi-Fi country (for AirDrop)" on (itlwm_cc=<country> in boot-args), Wi-Fi keeps to that country's
// channels, and a network on a channel it doesn't allow can't be seen. Once per start, 2 minutes after login, if Wi-Fi
// is on but not connected, a short notice names the switch. Nothing is changed.
func toolOutput(_ tool: String, _ args: [String]) -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
    do { try p.run() } catch { return "" }
    p.waitUntilExit()
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
}
func wifiCountryCheck() {
    var size = 0; sysctlbyname("kern.bootargs", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(size, 1)); sysctlbyname("kern.bootargs", &buf, &size, nil, 0)
    let words = String(cString: buf).split(separator: " ")
    guard let w = words.first(where: { $0.hasPrefix("itlwm_cc=") }) else { return }
    let cc = String(w.dropFirst(9))
    let power = toolOutput("/usr/sbin/networksetup", ["-getairportpower", "en0"]).contains(": On")
    let joined = toolOutput("/sbin/ifconfig", ["en0"]).contains("status: active")
    size = 0; sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
    var sb = [CChar](repeating: 0, count: max(size, 1)); sysctlbyname("kern.bootsessionuuid", &sb, &size, nil, 0)
    let start = String(cString: sb)
    clawLog("wifi country check: \(cc), Wi-Fi \(power ? "on" : "off"), \(joined ? "connected" : "not connected")")
    guard power, !joined, UserDefaults.standard.string(forKey: "wifiCountryNoticeStart") != start else { return }
    UserDefaults.standard.set(start, forKey: "wifiCountryNoticeStart")
    let a = NSAlert()
    a.messageText = "Wi-Fi isn't connected, and Wi-Fi country (for AirDrop) is on (\(cc))"
    a.informativeText = "That switch keeps Wi-Fi to the channels allowed in \(cc). If your network is on 5 GHz above channel 64, the Claw can't see it while the switch is on. To get it back, open Claw Update, turn off Wi-Fi country (for AirDrop), and restart."
    a.addButton(withTitle: "OK")
    NSApp.activate(ignoringOtherApps: true); a.runModal()
}

// MARK: controller as mouse
// The Claw's controller stays in gamepad mode (ClawPad.kext shows it as an Xbox 360 pad, 045e:028e) and this moves the
// pointer from it: left stick moves, A clicks, B right-clicks, right stick scrolls. The firmware's own desktop mode
// (clawpad desktop) moved nothing in macOS 26 on Dec 26, and this way games still get the gamepad when it is off.
// Needs the Accessibility permission the keyboard already has (synthesized mouse events).
final class StickMouse {
    private var manager: IOHIDManager?
    private var timer: Timer?
    private var lx = 0.0, ly = 0.0, rx = 0.0, ry = 0.0
    private var a = false, b = false, aDown = false, bDown = false
    private var seen = false
    private(set) var running = false
    var speed: Double { UserDefaults.standard.object(forKey: "stickSpeed") as? Double ?? 1400 }   // points per second, full tilt

    func start() {
        guard !running else { return }
        running = true; seen = false
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let pads: [[String: Any]] = [
            [kIOHIDVendorIDKey: 0x045e, kIOHIDProductIDKey: 0x028e],                                        // ClawPad
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_GamePad],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(m, pads as CFArray)
        IOHIDManagerRegisterDeviceMatchingCallback(m, { ctx, _, _, dev in
            let name = IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String ?? "?"
            let vid = IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int ?? 0
            let pid = IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int ?? 0
            clawLog(String(format: "controller as mouse: gamepad found: %@ %04x:%04x", name, vid, pid))
        }, nil)
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, value in
            Unmanaged<StickMouse>.fromOpaque(ctx!).takeUnretainedValue().input(value)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            let ok = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            clawLog("controller as mouse: Input Monitoring \(ok ? "granted" : "not granted (Privacy & Security > Input Monitoring)")")
        }
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        clawLog(String(format: "controller as mouse: on (HID open 0x%08x)", r))
        manager = m
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in self?.tick(1.0 / 120) }
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate(); timer = nil
        if let m = manager { IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone)) }
        manager = nil
        if aDown { button(.leftMouseUp, .left); aDown = false }
        if bDown { button(.rightMouseUp, .right); bDown = false }
        lx = 0; ly = 0; rx = 0; ry = 0
        clawLog("controller as mouse: off")
    }

    private func input(_ v: IOHIDValue) {
        let e = IOHIDValueGetElement(v)
        let page = IOHIDElementGetUsagePage(e), usage = IOHIDElementGetUsage(e)
        let raw = Double(IOHIDValueGetIntegerValue(v))
        if !seen { seen = true; clawLog("controller as mouse: first input from the gamepad") }
        if page == UInt32(kHIDPage_GenericDesktop) {
            let lo = Double(IOHIDElementGetLogicalMin(e)), hi = Double(IOHIDElementGetLogicalMax(e))
            guard hi > lo else { return }
            let n = (raw - lo) / (hi - lo) * 2 - 1          // -1 ... 1
            switch Int(usage) {
            case kHIDUsage_GD_X: lx = n
            case kHIDUsage_GD_Y: ly = n
            case kHIDUsage_GD_Rx: rx = n
            case kHIDUsage_GD_Ry: ry = n
            default: break
            }
        } else if page == UInt32(kHIDPage_Button) {
            if usage == 1 { a = raw != 0 } else if usage == 2 { b = raw != 0 }
        }
    }

    private func shaped(_ x: Double, _ y: Double) -> (Double, Double) {
        let m = (x * x + y * y).squareRoot(), dz = 0.15
        guard m > dz else { return (0, 0) }
        let k = pow(min((m - dz) / (1 - dz), 1), 2) / m
        return (x * k, y * k)
    }

    private func location() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func button(_ t: CGEventType, _ which: CGMouseButton) {
        CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: location(), mouseButton: which)?.post(tap: .cghidEventTap)
    }

    private func tick(_ dt: Double) {
        let (mx, my) = shaped(lx, ly)
        if mx != 0 || my != 0 {
            var p = location()
            p.x += CGFloat(mx * speed * dt); p.y += CGFloat(my * speed * dt)
            var all = CGRect.null
            var ids = [CGDirectDisplayID](repeating: 0, count: 8); var n: UInt32 = 0
            CGGetActiveDisplayList(8, &ids, &n)
            for i in 0..<Int(n) { all = all.union(CGDisplayBounds(ids[i])) }
            if !all.isNull { p.x = min(max(p.x, all.minX), all.maxX - 1); p.y = min(max(p.y, all.minY), all.maxY - 1) }
            let t: CGEventType = aDown ? .leftMouseDragged : (bDown ? .rightMouseDragged : .mouseMoved)
            CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: aDown ? .left : .right)?.post(tap: .cghidEventTap)
        }
        if a != aDown { aDown = a; button(a ? .leftMouseDown : .leftMouseUp, .left) }
        if b != bDown { bDown = b; button(b ? .rightMouseDown : .rightMouseUp, .right) }
        let (sx, sy) = shaped(rx, ry)
        if sx != 0 || sy != 0 {
            CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                    wheel1: Int32(-sy * 900 * dt), wheel2: Int32(-sx * 900 * dt), wheel3: 0)?.post(tap: .cghidEventTap)
        }
    }
}
let stickMouse = StickMouse()


// Without Accessibility permission macOS drops every synthesized key silently (Dec 26: the keyboard showed and typed
// nothing). Say so the moment a key is pressed: open the settings pane (at most every 20 s) and tell how to fix it.
func typingAllowed() -> Bool {
    if AXIsProcessTrusted() { return true }
    if Date().timeIntervalSince(lastTrustNag) > 20 {
        lastTrustNag = Date()
        NSWorkspace.shared.open(accessibilityPane)
        let a = NSAlert()
        a.messageText = "ClawKeyboard can't type yet"
        a.informativeText = "In Privacy & Security > Accessibility, turn ClawKeyboard on. If it already shows as on, select it, remove it with −, then add it again with + (Applications > ClawKeyboard)."
        a.runModal()
    }
    return false
}

func post(code: CGKeyCode) {
    guard typingAllowed() else { return }
    for down in [true, false] {
        CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
    }
}

func post(text: String) {
    guard typingAllowed() else { return }
    var u = Array(text.utf16)
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
        e.flags = []
        e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
        e.post(tap: .cghidEventTap)
    }
}

// MARK: views

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class KeyButton: NSButton {
    var key: Key!
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class KeyboardView: NSView {
    var layer_ = 0 { didSet { rebuild() } }
    var shift = false { didSet { refreshLabels() } }
    var caps = false { didSet { refreshLabels() } }
    var lastShiftTap = Date.distantPast
    var onHide: () -> Void = {}
    private var rows: [[KeyButton]] = []

    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; rebuild() }
    required init?(coder: NSCoder) { fatalError() }

    func rebuild() {
        subviews.forEach { $0.removeFromSuperview() }
        rows = layouts[layer_].map { row in
            row.map { k in
                let b = KeyButton(title: k.label, target: self, action: #selector(pressed(_:)))
                b.key = k
                b.bezelStyle = .smallSquare
                b.font = .systemFont(ofSize: 22, weight: .regular)
                b.focusRingType = .none
                b.refusesFirstResponder = true
                addSubview(b)
                return b
            }
        }
        refreshLabels()
        needsLayout = true
    }

    func refreshLabels() {
        let up = shift || caps
        for b in rows.joined() {
            switch b.key.action {
            case .text(let n, let s): b.title = up ? s : n
            case .shift: b.title = caps ? "⇪" : (shift ? "⬆︎" : "⇧")
            default: break
            }
        }
    }

    override func layout() {
        super.layout()
        let gap: CGFloat = 6, pad: CGFloat = 8
        let h = (bounds.height - 2 * pad - gap * CGFloat(rows.count - 1)) / CGFloat(max(rows.count, 1))
        for (i, row) in rows.enumerated() {
            let total = row.reduce(0) { $0 + $1.key.weight }
            let unit = (bounds.width - 2 * pad - gap * CGFloat(row.count - 1)) / total
            var x = pad
            let y = bounds.height - pad - CGFloat(i + 1) * h - CGFloat(i) * gap
            for b in row {
                let w = unit * b.key.weight
                b.frame = NSRect(x: x, y: y, width: w, height: h).integral
                x += w + gap
            }
        }
    }

    @objc func pressed(_ sender: KeyButton) {
        switch sender.key.action {
        case .text(let n, let s):
            post(text: (shift || caps) ? s : n)
            if shift { shift = false }
        case .code(let c, _): post(code: c)
        case .shift:
            let now = Date()
            if caps { caps = false; shift = false }
            else if now.timeIntervalSince(lastShiftTap) < 0.4 { caps = true; shift = false }
            else { shift.toggle() }
            lastShiftTap = now
        case .layer(let l): layer_ = l
        case .hide: onHide()
        }
    }
}

// MARK: app


// MARK: screen brightness
// The Claw's panel brightness: macOS's own level (DisplayServices, the same as the Displays slider), which the
// clawbright helper (LaunchDaemon com.claw.brightness) turns into the panel's PWM duty. Where the helper reports no
// PWM path (/Library/Application Support/Claw/brightness.txt says method=none), a dark layer over the screens dims
// instead; it never goes below 15%.
final class ScreenBrightness {
    typealias GetFn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias SetFn = @convention(c) (UInt32, Float) -> Int32
    private var getFn: GetFn?
    private var setFn: SetFn?
    private var layers: [NSWindow] = []
    private let defaults = UserDefaults.standard
    init() {
        if let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) {
            if let g = dlsym(h, "DisplayServicesGetBrightness") { getFn = unsafeBitCast(g, to: GetFn.self) }
            if let st = dlsym(h, "DisplayServicesSetBrightness") { setFn = unsafeBitCast(st, to: SetFn.self) }
        }
    }
    var level: Double {
        if let g = getFn { var f: Float = 0; if g(CGMainDisplayID(), &f) == 0 { return Double(f) } }
        return defaults.object(forKey: "screenLevel") as? Double ?? 1
    }
    func helperMethod() -> String {
        let t = (try? String(contentsOfFile: "/Library/Application Support/Claw/brightness.txt", encoding: .utf8)) ?? ""
        if t.contains("method=pwm") { return "pwm" }
        if t.contains("method=none") { return "none" }
        return FileManager.default.fileExists(atPath: "/usr/local/bin/clawbright") ? "starting" : "missing"
    }
    func set(_ v: Double) {
        let v = min(max(v, 0), 1)
        defaults.set(v, forKey: "screenLevel")
        let r = setFn?(CGMainDisplayID(), Float(v)) ?? -1
        clawLog("screen brightness \(Int(v * 100))%: DisplayServices \(r), helper \(helperMethod())")
        dimLayer(helperMethod() == "pwm" ? 1 : v)
    }
    /// software dimming when there is no hardware path: a click-through dark layer on every screen
    func dimLayer(_ v: Double) {
        let alpha = (1 - max(v, 0.15)) * 0.85
        if alpha < 0.01 { layers.forEach { $0.orderOut(nil) }; layers = []; return }
        if layers.count != NSScreen.screens.count {
            layers.forEach { $0.orderOut(nil) }
            layers = NSScreen.screens.map { sc in
                let w = NSWindow(contentRect: sc.frame, styleMask: .borderless, backing: .buffered, defer: false)
                w.backgroundColor = .black; w.isOpaque = false; w.ignoresMouseEvents = true; w.hasShadow = false
                w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) - 1)
                w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
                w.isReleasedWhenClosed = false
                return w
            }
        }
        for (w, sc) in zip(layers, NSScreen.screens) { w.setFrame(sc.frame, display: false); w.alphaValue = CGFloat(alpha); w.orderFrontRegardless() }
    }
    /// at login: the dark layer again where it is the only way
    func reapply() {
        guard let v = defaults.object(forKey: "screenLevel") as? Double else { return }
        if helperMethod() == "none" { dimLayer(v) }
    }
}
let screenBrightness = ScreenBrightness()

// MARK: battery
// What Windows shows and does, done the macOS way: the battery's state for the quick panel, separate power settings for
// plugged in and on battery (his own pick in the panel is kept for the power source it was made on), and three
// switches: 60 Hz on battery (test, off), a battery saver at 20 % (off) and a safe shutdown before the battery is empty
// (on: a visible minute to cancel or plug in, and only after three low readings a minute apart, on battery, not charging).
struct BatteryState {
    var present = false, onAC = true, charging = false, percent = -1, minutesLeft = -1
    var watts = 0.0, cycles = -1, maxmAh = -1, designmAh = -1, voltage = 0
    var text: String {
        guard present else { return "No battery reading" }
        var t = "\(percent) %"
        if onAC { t += charging ? ", charging" : ", plugged in" } else { t += ", on battery" }
        if abs(watts) >= 0.1 { t += String(format: ", %@ %.1f W", watts >= 0 ? "in" : "out", abs(watts)) }
        if minutesLeft > 0 { t += ", about \(minutesLeft / 60) h \(minutesLeft % 60) min " + (onAC ? "to full" : "left") }
        if maxmAh > 0 && designmAh > 0 { t += ". Health \(maxmAh * 100 / designmAh) % (\(maxmAh) of \(designmAh) mAh)" }
        if cycles >= 0 { t += ", \(cycles) cycles" }
        return t
    }
}
func readBattery() -> BatteryState {
    var b = BatteryState()
    if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
       let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            b.present = true
            let cur = d[kIOPSCurrentCapacityKey] as? Int ?? -1, mx = d[kIOPSMaxCapacityKey] as? Int ?? 100
            b.percent = mx > 0 && cur >= 0 ? cur * 100 / mx : -1
            b.onAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            b.charging = d[kIOPSIsChargingKey] as? Bool ?? false
            let tl = (b.onAC ? d[kIOPSTimeToFullChargeKey] : d[kIOPSTimeToEmptyKey]) as? Int ?? -1
            b.minutesLeft = tl
        }
    }
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    if svc != 0 {
        func num(_ k: String) -> Int? { (IORegistryEntryCreateCFProperty(svc, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue }
        let v = num("Voltage") ?? 0, a = num("InstantAmperage") ?? num("Amperage") ?? 0
        b.voltage = v
        let amp = a > 0x7FFFFFFF ? a - 0x100000000 : (a > 0x7FFF && a <= 0xFFFF ? a - 0x10000 : a)   // signed, however it's stored
        b.watts = Double(v) * Double(amp) / 1_000_000
        b.cycles = num("CycleCount") ?? -1
        b.maxmAh = num("AppleRawMaxCapacity") ?? num("NominalChargeCapacity") ?? -1
        b.designmAh = num("DesignCapacity") ?? -1
        if let ext = num("ExternalConnected") { b.onAC = b.onAC || ext != 0 }
        IOObjectRelease(svc)
    }
    return b
}

/// 60 Hz on battery, the highest rate plugged in: only the refresh rate changes, never the size he chose.
enum Refresh {
    static func modes(_ d: CGDirectDisplayID) -> [CGDisplayMode] {
        (CGDisplayCopyAllDisplayModes(d, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]) ?? []
    }
    static func same(_ a: CGDisplayMode, _ b: CGDisplayMode) -> Bool {
        a.width == b.width && a.height == b.height && a.pixelWidth == b.pixelWidth && a.pixelHeight == b.pixelHeight
    }
    /// the mode at this size with the rate wanted: 60, or the highest
    static func target(_ d: CGDirectDisplayID, low: Bool) -> CGDisplayMode? {
        guard let cur = CGDisplayCopyDisplayMode(d) else { return nil }
        let same = modes(d).filter { Self.same($0, cur) && $0.refreshRate > 0 }
        return low ? same.first { abs($0.refreshRate - 60) < 1 } : same.max { $0.refreshRate < $1.refreshRate }
    }
    static func available() -> Bool { target(CGMainDisplayID(), low: true) != nil && target(CGMainDisplayID(), low: false).map { $0.refreshRate > 61 } == true }
    @discardableResult static func set(low: Bool) -> String {
        let d = CGMainDisplayID()
        guard let cur = CGDisplayCopyDisplayMode(d), let m = target(d, low: low) else { return "no \(low ? "60 Hz" : "higher") mode at this size" }
        if abs(cur.refreshRate - m.refreshRate) < 1 { return "already \(Int(m.refreshRate.rounded())) Hz" }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return "display busy" }
        CGConfigureDisplayWithDisplayMode(cfg, d, m, nil)
        let r = CGCompleteDisplayConfiguration(cfg, .forSession)
        return r == .success ? "\(Int(m.refreshRate.rounded())) Hz" : "the display refused \(Int(m.refreshRate.rounded())) Hz (\(r.rawValue))"
    }
}

// MARK: controller and lights window (big touch targets)
// Lights: the rings around both sticks and the light under A B X Y, through `clawpad light` (the controller's working
// memory only; MSI's own setting comes back in Windows and at the next power-on). The choice is set again when
// ClawKeyboard starts (at login) and after sleep.
/// A minute on screen before the safe shutdown: Cancel, or plugging in, stops it.
final class ShutdownCountdown: NSObject {
    weak var app: App?
    private var panel: NSPanel!, label: NSTextField!, timer: Timer?, left = 60, forced: DispatchWorkItem?
    init(app: App) { self.app = app }
    func start() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 220), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Battery almost empty"; panel.level = .screenSaver; panel.isFloatingPanel = true
        label = NSTextField(wrappingLabelWithString: ""); label.font = .systemFont(ofSize: 20, weight: .medium)
        let b = NSButton(title: "Cancel, I'll plug in", target: self, action: #selector(cancelPressed)); b.font = .systemFont(ofSize: 18)
        let v = NSStackView(views: [label, b]); v.orientation = .vertical; v.spacing = 18; v.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        panel.contentView = v; panel.center(); panel.orderFrontRegardless()
        update()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.step() }
        clawLog("battery: safe shutdown countdown started")
    }
    private func update() { label.stringValue = "The battery is at \(app?.battery.percent ?? 0) %. The Claw shuts down safely in \(left) seconds, so the USB drive isn't cut off mid-write. Plug in or press Cancel to keep going." }
    private func step() {
        left -= 1; update()
        guard left <= 0 else { return }
        timer?.invalidate(); timer = nil
        label.stringValue = "Shutting down…"
        clawLog("battery: safe shutdown now")
        // macOS's own shutdown (apps can save); the helper's, after its own battery check, if that hasn't happened in a minute
        var err: NSDictionary?
        NSAppleScript(source: "tell application \"loginwindow\" to «event aevtshut»")?.executeAndReturnError(&err)
        if let e = err { clawLog("battery: loginwindow shutdown: \(e)") }
        let w = DispatchWorkItem { [weak self] in self?.app?.sendPower("shutdown=critical") }
        forced = w; DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: w)
    }
    @objc func cancelPressed() { cancel(reason: "cancelled") }
    func cancel(reason: String) {
        timer?.invalidate(); timer = nil; forced?.cancel(); panel?.orderOut(nil)
        clawLog("battery: safe shutdown \(reason)")
        app?.countdown = nil
    }
}

// MARK: fans (MSI Center M's "Advanced" fan speeds)
// The helper's status carries the firmware's six temperature points per fan, the speeds now, the firmware's own speeds
// and the floor (ClawFanRules.h in ClawPad: the lower of the firmware's speed and 0 % at 60 C rising to 100 % at 90 C).
struct FanInfo {
    var temps: [[Int]] = [[], []], speeds: [[Int]] = [[], []], factory: [[Int]] = [[], []], floor: [[Int]] = [[], []]
    var custom = false, known = false, rpm = [0, 0], cpu = -1, note = ""
    var ready: Bool { known && temps.allSatisfy { $0.count == 6 } && factory.allSatisfy { $0.count == 6 } && floor.allSatisfy { $0.count == 6 } }
}
/// Six dots per fan over the firmware's temperatures; drag a dot up or down. A dot stays between its neighbours (speeds
/// only rise), never below the floor, and the last one stays at 100 %; the reason shows under the curve.
final class FanCurveView: NSView {
    var temps: [Int] = [], floor: [Int] = [], speeds: [Int] = [], factory: [Int] = []
    var onChange: ((String) -> Void)?
    private var drag: Int? = nil
    override var isFlipped: Bool { false }
    private var plot: NSRect { bounds.insetBy(dx: 44, dy: 26).offsetBy(dx: 10, dy: 6) }
    private func x(_ t: Int) -> CGFloat {
        guard let lo = temps.first, let hi = temps.last, hi > lo else { return plot.minX }
        return plot.minX + CGFloat(t - lo) / CGFloat(hi - lo) * plot.width
    }
    private func y(_ v: Int) -> CGFloat { plot.minY + CGFloat(v) / 100 * plot.height }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.12, alpha: 1).setFill(); NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        guard temps.count == 6, speeds.count == 6 else {
            ("The fan tables aren't known yet" as NSString).draw(at: NSPoint(x: 20, y: bounds.midY), withAttributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 15)])
            return
        }
        let small: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 12)]
        for v in stride(from: 0, through: 100, by: 25) {
            NSColor(white: 1, alpha: 0.08).setStroke(); let g = NSBezierPath(); g.move(to: NSPoint(x: plot.minX, y: y(v))); g.line(to: NSPoint(x: plot.maxX, y: y(v))); g.stroke()
            ("\(v)%" as NSString).draw(at: NSPoint(x: 6, y: y(v) - 7), withAttributes: small)
        }
        for t in temps { ("\(t)°" as NSString).draw(at: NSPoint(x: x(t) - 10, y: 4), withAttributes: small) }
        if floor.count == 6 {   // the floor: no dot goes into this area
            let f = NSBezierPath(); f.move(to: NSPoint(x: x(temps[0]), y: plot.minY))
            for i in 0..<6 { f.line(to: NSPoint(x: x(temps[i]), y: y(floor[i]))) }
            f.line(to: NSPoint(x: x(temps[5]), y: plot.minY)); f.close()
            NSColor.systemRed.withAlphaComponent(0.18).setFill(); f.fill()
        }
        if factory.count == 6 {
            let o = NSBezierPath(); o.setLineDash([5, 4], count: 2, phase: 0); o.lineWidth = 1.5
            for i in 0..<6 { let p = NSPoint(x: x(temps[i]), y: y(factory[i])); i == 0 ? o.move(to: p) : o.line(to: p) }
            NSColor.secondaryLabelColor.setStroke(); o.stroke()
        }
        let c = NSBezierPath(); c.lineWidth = 3
        for i in 0..<6 { let p = NSPoint(x: x(temps[i]), y: y(speeds[i])); i == 0 ? c.move(to: p) : c.line(to: p) }
        NSColor.controlAccentColor.setStroke(); c.stroke()
        for i in 0..<6 {
            let r = NSRect(x: x(temps[i]) - 11, y: y(speeds[i]) - 11, width: 22, height: 22)
            (i == drag ? NSColor.white : NSColor.controlAccentColor).setFill(); NSBezierPath(ovalIn: r).fill()
            ("\(speeds[i])" as NSString).draw(at: NSPoint(x: r.minX - 2, y: r.maxY + 2), withAttributes: small)
        }
    }
    override func mouseDown(with e: NSEvent) {
        guard temps.count == 6, speeds.count == 6 else { return }
        let p = convert(e.locationInWindow, from: nil)
        drag = (0..<6).min { abs(x(temps[$0]) - p.x) < abs(x(temps[$1]) - p.x) }
        if let d = drag, abs(x(temps[d]) - p.x) > 40 { drag = nil }
        mouseDragged(with: e)
    }
    override func mouseDragged(with e: NSEvent) {
        guard let d = drag else { return }
        let p = convert(e.locationInWindow, from: nil)
        var v = Int(((p.y - plot.minY) / plot.height * 100).rounded()); v = max(0, min(100, v))
        let want = v
        var why = ""
        if d == 5 { v = 100; why = "The hottest point stays at 100 %, so the fan always reaches full speed." }
        else {
            let fl = floor.count == 6 ? floor[d] : 0
            if v < fl { v = fl; why = "Kept at \(fl) %: the lowest allowed at \(temps[d]) °C, so the Claw can't get too hot." }
            if d > 0 && v < speeds[d - 1] { v = speeds[d - 1]; why = "Kept at \(v) %: a hotter point can't be slower than the one before it." }
            if v > speeds[d + 1] { v = speeds[d + 1]; why = "Kept at \(v) %: it can't be faster than the next, hotter point. Raise that one first." }
        }
        speeds[d] = v
        onChange?(want == v ? "" : why)
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) { drag = nil; needsDisplay = true }
}

final class ControlsWindow: NSObject {
    let window: NSWindow
    weak var app: App?
    private var pending: DispatchWorkItem?
    private let defaults = UserDefaults.standard
    static let colors: [(String, String)] = [("Red", "FF0000"), ("Orange", "FF6000"), ("Yellow", "FFD000"), ("Green", "00FF00"),
        ("Cyan", "00FFFF"), ("Blue", "0030FF"), ("Purple", "8000FF"), ("Pink", "FF2080"), ("White", "FFFFFF")]
    static let effects: [(String, String)] = [("Off", "off"), ("Solid", "solid"), ("Breathe", "breathe"), ("Rainbow", "rainbow"),
        ("Color cycle", "chroma"), ("Frost and fire", "frostfire")]
    private var targetControl: NSSegmentedControl!
    private var effectControl: NSSegmentedControl!
    private var brightness: NSSlider!
    private var speed: NSSlider!
    private var status: NSTextField!
    private var mouseButton: NSButton!
    private var padButton: NSButton!
    private var screen: NSSlider!
    private var screenPending: DispatchWorkItem?
    private var tdpControl: NSSegmentedControl!
    private var modeControl: NSSegmentedControl!
    private var chargeControl: NSSegmentedControl!
    private var fanMode: NSSegmentedControl!, fanPick: NSSegmentedControl!, fanCurve: FanCurveView!, fanApply: NSButton!, fanOrig: NSButton!
    private var fanStatus: NSTextField!, fanWhy: NSTextField!, fanEdit: NSStackView!
    private var battText: NSTextField!, battChecks: [(NSButton, String, Bool)] = []
    private var edited: [[Int]] = [[], []]
    private var powerStatus: NSTextField!
    private var btStatus: NSTextField!

    var effect: String { get { defaults.string(forKey: "lightEffect") ?? "solid" } set { defaults.set(newValue, forKey: "lightEffect") } }
    var ring: String { get { defaults.string(forKey: "lightRings") ?? "FFFFFF" } set { defaults.set(newValue, forKey: "lightRings") } }
    var buttons: String { get { defaults.string(forKey: "lightButtons") ?? "FFFFFF" } set { defaults.set(newValue, forKey: "lightButtons") } }
    var bright: Int { get { defaults.object(forKey: "lightBrightness") as? Int ?? 80 } set { defaults.set(newValue, forKey: "lightBrightness") } }
    var spd: Int { get { defaults.object(forKey: "lightSpeed") as? Int ?? 10 } set { defaults.set(newValue, forKey: "lightSpeed") } }
    var chosen: Bool { get { defaults.bool(forKey: "lightChosen") } set { defaults.set(newValue, forKey: "lightChosen") } }

    init(app: App) {
        self.app = app
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 830), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Quick settings: screen, power, controller and lights"
        window.isReleasedWhenClosed = false
        window.level = .floating
        build()
    }

    private func big(_ title: String, _ action: Selector, tag: Int = 0) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .regularSquare
        b.font = .systemFont(ofSize: 18, weight: .medium)
        b.tag = tag
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 56).isActive = true
        return b
    }
    private func label(_ t: String) -> NSTextField {
        let l = NSTextField(labelWithString: t); l.font = .systemFont(ofSize: 17, weight: .semibold); return l
    }
    private func row(_ views: [NSView]) -> NSStackView {
        let r = NSStackView(views: views); r.orientation = .horizontal; r.distribution = .fillEqually; r.spacing = 10; return r
    }

    private func build() {
        let v = NSStackView(); v.orientation = .vertical; v.alignment = .leading; v.spacing = 12
        v.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        v.addArrangedSubview(label("Screen"))
        screen = NSSlider(value: screenBrightness.level * 100, minValue: 0, maxValue: 100, target: self, action: #selector(screenSlid))
        screen.isContinuous = true; screen.controlSize = .large
        v.addArrangedSubview(row([label("Screen brightness"), screen]))
        v.addArrangedSubview(label("Power limit (TDP) and speed"))
        tdpControl = NSSegmentedControl(labels: App.tdpSteps.map { $0 == "default" ? "Default" : "\($0) W" }, trackingMode: .selectOne,
                                        target: self, action: #selector(pickTdp))
        modeControl = NSSegmentedControl(labels: App.modes.map { $0.1 }, trackingMode: .selectOne, target: self, action: #selector(pickMode))
        chargeControl = NSSegmentedControl(labels: ["Charge to 60%", "Charge to 80%", "Charge to 100%"], trackingMode: .selectOne,
                                           target: self, action: #selector(pickCharge))
        for c in [tdpControl!, modeControl!, chargeControl!] { c.font = .systemFont(ofSize: 16); c.segmentDistribution = .fillEqually }
        v.addArrangedSubview(tdpControl); v.addArrangedSubview(modeControl); v.addArrangedSubview(chargeControl)
        powerStatus = NSTextField(labelWithString: ""); powerStatus.font = .systemFont(ofSize: 14); powerStatus.textColor = .secondaryLabelColor
        v.addArrangedSubview(powerStatus)
        v.addArrangedSubview(label("Fans"))
        fanMode = NSSegmentedControl(labels: ["Automatic", "Advanced"], trackingMode: .selectOne, target: self, action: #selector(pickFanMode))
        fanPick = NSSegmentedControl(labels: ["Fan 1", "Fan 2"], trackingMode: .selectOne, target: self, action: #selector(pickFan))
        for c in [fanMode!, fanPick!] { c.font = .systemFont(ofSize: 16); c.segmentDistribution = .fillEqually }
        fanMode.selectedSegment = 0; fanPick.selectedSegment = 0
        fanCurve = FanCurveView(); fanCurve.translatesAutoresizingMaskIntoConstraints = false
        fanCurve.heightAnchor.constraint(equalToConstant: 230).isActive = true
        fanCurve.onChange = { [weak self] why in
            guard let self = self else { return }
            self.edited[self.fanPick.selectedSegment] = self.fanCurve.speeds
            self.fanWhy.stringValue = why
        }
        fanApply = big("Apply", #selector(applyFans)); fanOrig = big("Original curve", #selector(originalFans))
        fanWhy = NSTextField(wrappingLabelWithString: ""); fanWhy.font = .systemFont(ofSize: 13); fanWhy.textColor = .systemOrange
        fanEdit = NSStackView(views: [fanPick, fanCurve, fanWhy, row([fanOrig, fanApply])]); fanEdit.orientation = .vertical; fanEdit.alignment = .leading; fanEdit.spacing = 8
        for x in [fanPick!, fanCurve!, fanWhy!] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; x.widthAnchor.constraint(equalTo: fanEdit.widthAnchor).isActive = true }
        fanStatus = NSTextField(wrappingLabelWithString: ""); fanStatus.font = .systemFont(ofSize: 14); fanStatus.textColor = .secondaryLabelColor
        v.addArrangedSubview(fanMode); v.addArrangedSubview(fanEdit); v.addArrangedSubview(fanStatus)
        v.addArrangedSubview(label("Battery"))
        battText = NSTextField(wrappingLabelWithString: ""); battText.font = .systemFont(ofSize: 15)
        v.addArrangedSubview(battText)
        for (title, key, def) in [("Switch by itself: Battery mode unplugged, Automatic plugged in (what you pick is kept for each)", "batteryProfiles", true),
                                  ("60 Hz on battery, full rate plugged in (test)", "refreshOnBattery", false),
                                  ("Battery saver at 20 %: Battery mode, 12 W, dimmer screen", "batterySaver", true),
                                  ("Shut down safely at 4 %, with a minute to cancel", "safeShutdown", true)] {
            let b = NSButton(checkboxWithTitle: title, target: self, action: #selector(battFlag(_:)))
            b.font = .systemFont(ofSize: 15); b.identifier = NSUserInterfaceItemIdentifier(key)
            battChecks.append((b, key, def)); v.addArrangedSubview(b)
        }
        fanEdit.isHidden = true
        v.addArrangedSubview(label("Bluetooth"))
        btStatus = NSTextField(wrappingLabelWithString: ""); btStatus.font = .systemFont(ofSize: 14); btStatus.textColor = .secondaryLabelColor
        v.addArrangedSubview(row([big("Restart Bluetooth", #selector(restartBluetooth))])); v.addArrangedSubview(btStatus)
        v.addArrangedSubview(label("Controller"))
        mouseButton = big("Mouse (left stick, A click, B right click)", #selector(mouseMode))
        padButton = big("Gamepad (games)", #selector(gamepadMode))
        let r0 = row([mouseButton, padButton]); v.addArrangedSubview(r0)
        v.addArrangedSubview(big("Buttons: View, Menu, MSI, quick settings, M1, M2…", #selector(openButtons)))
        v.addArrangedSubview(label("Game overlay"))
        overlayCheck = NSButton(checkboxWithTitle: "Show temperature, watts, fans and battery in a corner, over games too", target: self, action: #selector(overlayFlag))
        hudCheck = NSButton(checkboxWithTitle: "Show fps in Metal games (Apple's Metal HUD, for games opened after this)", target: self, action: #selector(hudFlag))
        for c in [overlayCheck!, hudCheck!] { c.font = .systemFont(ofSize: 15); v.addArrangedSubview(c) }
        v.addArrangedSubview(label("Lights"))
        targetControl = NSSegmentedControl(labels: ["Rings and buttons", "Rings only", "Buttons only"], trackingMode: .selectOne,
                                           target: nil, action: nil)
        targetControl.selectedSegment = 0
        targetControl.font = .systemFont(ofSize: 16)
        v.addArrangedSubview(targetControl)
        var swatches: [NSView] = []
        for (i, c) in ControlsWindow.colors.enumerated() {
            let b = big(c.0, #selector(pickColor(_:)), tag: i)
            b.wantsLayer = true
            b.contentTintColor = NSColor(hex: c.1)
            swatches.append(b)
        }
        v.addArrangedSubview(row(Array(swatches[0..<5])))
        v.addArrangedSubview(row(Array(swatches[5...])))
        effectControl = NSSegmentedControl(labels: ControlsWindow.effects.map { $0.0 }, trackingMode: .selectOne,
                                           target: self, action: #selector(pickEffect))
        effectControl.font = .systemFont(ofSize: 16)
        effectControl.selectedSegment = ControlsWindow.effects.firstIndex { $0.1 == effect } ?? 1
        v.addArrangedSubview(effectControl)
        brightness = NSSlider(value: Double(bright), minValue: 0, maxValue: 100, target: self, action: #selector(slid))
        speed = NSSlider(value: Double(spd), minValue: 0, maxValue: 20, target: self, action: #selector(slid))
        for sl in [brightness!, speed!] { sl.isContinuous = true; sl.controlSize = .large }
        v.addArrangedSubview(row([label("Brightness"), brightness]))
        v.addArrangedSubview(row([label("Effect speed"), speed]))
        status = NSTextField(labelWithString: ""); status.font = .systemFont(ofSize: 14); status.textColor = .secondaryLabelColor
        v.addArrangedSubview(status)
        for sub in v.arrangedSubviews where sub !== status && sub !== powerStatus {
            sub.translatesAutoresizingMaskIntoConstraints = false
            sub.widthAnchor.constraint(equalTo: v.widthAnchor, constant: -36).isActive = true
        }
        // in a scroll view: at 1280x800 (HiDPI) the whole panel is taller than the screen; show() fits the window to it
        let clip = FlippedClip(); clip.drawsBackground = false
        let sv = NSScrollView(); sv.contentView = clip; sv.hasVerticalScroller = true; sv.drawsBackground = false
        v.translatesAutoresizingMaskIntoConstraints = false
        sv.documentView = v
        v.leadingAnchor.constraint(equalTo: clip.leadingAnchor).isActive = true
        v.trailingAnchor.constraint(equalTo: clip.trailingAnchor).isActive = true
        v.topAnchor.constraint(equalTo: clip.topAnchor).isActive = true
        content = v
        window.contentView = sv
    }
    private var content: NSView!
    final class FlippedClip: NSClipView { override var isFlipped: Bool { true } }

    @objc func openButtons() { window.orderOut(nil); buttonsWindow.show() }
    private var overlayCheck: NSButton!, hudCheck: NSButton!
    @objc func overlayFlag() { gameOverlay.enabled = overlayCheck.state == .on; app?.overlayItem?.state = gameOverlay.enabled ? .on : .off }
    @objc func hudFlag() { gameOverlay.metalHUD = hudCheck.state == .on }
    func refreshOverlay() { overlayCheck?.state = gameOverlay.enabled ? .on : .off; hudCheck?.state = gameOverlay.metalHUD ? .on : .off }
    func refreshPower() {
        guard let a = app else { return }
        tdpControl.selectedSegment = App.tdpSteps.firstIndex(of: a.tdpChoice) ?? 0
        modeControl.selectedSegment = App.modes.firstIndex { $0.0 == a.modeChoice } ?? 0
        chargeControl.selectedSegment = App.charges.firstIndex(of: a.chargeChoice) ?? -1
        powerStatus.stringValue = a.tdpStatus?.title ?? ""
        refreshFans(); refreshBattery()
    }
    @objc func pickTdp() { guard let a = app, tdpControl.selectedSegment >= 0 else { return }; a.tdpChoice = App.tdpSteps[tdpControl.selectedSegment]; a.sendPower("pl1=\(a.tdpChoice)", user: true); refreshPower() }
    func refreshBattery() {
        guard let a = app else { return }
        var t = a.battery.text
        if a.saverActive { t += ". Battery saver is on." }
        battText.stringValue = t
        for (b, key, def) in battChecks { b.state = a.flag(key, def) ? .on : .off }
        if let r = battChecks.first(where: { $0.1 == "refreshOnBattery" })?.0 { r.isEnabled = Refresh.available() || a.flag("refreshOnBattery", false) }
    }
    @objc func battFlag(_ b: NSButton) {
        guard let key = b.identifier?.rawValue, let a = app else { return }
        UserDefaults.standard.set(b.state == .on, forKey: key)
        clawLog("battery: \(key) \(b.state == .on ? "on" : "off")")
        if key == "refreshOnBattery" { clawLog("refresh: " + Refresh.set(low: b.state == .on && !a.battery.onAC)) }
        a.batteryTick()
    }
    @objc func restartBluetooth() {
        guard let a = app else { return }
        a.btNote = ""
        a.sendPower("bt=retry")
        btStatus.stringValue = "Starting Bluetooth over: up to three tries, about 2 minutes at most."
    }
    func refreshFans() {
        guard let a = app else { return }
        if a.btRetry == "running" {   // the helper runs it in the background; another request only pauses it
            btStatus.stringValue = "Starting Bluetooth over: up to three tries, about 2 minutes at most."
        } else if btStatus.stringValue.hasPrefix("Starting") && !a.btNote.isEmpty && a.btNote != "Bluetooth: retry started" {
            btStatus.stringValue = a.btNote.replacingOccurrences(of: "Bluetooth: ", with: "Bluetooth ")   // the retry's own result
        } else if !btStatus.stringValue.hasPrefix("Starting") || a.btState == "on" {
            btStatus.stringValue = a.btState == "on" ? "Bluetooth is running." : a.btState == "failed" ? "Bluetooth's firmware didn't load at this start. Restart Bluetooth starts it over (nothing is written to the controller)." : a.btState == "missing" ? "No Intel Bluetooth device found on USB." : a.btState == "loading" ? "Bluetooth's firmware is loading." : ""
        }
        let f = a.fan
        var t = f.cpu >= 0 ? "CPU \(f.cpu) °C" : "Temperature not read"
        if f.rpm[0] > 0 || f.rpm[1] > 0 { t += ", fan 1 \(f.rpm[0]) rpm, fan 2 \(f.rpm[1]) rpm" }
        t += f.custom ? ". Your curve is on." : ". The firmware runs the fans."
        if !f.note.isEmpty && f.note != "your curve" && f.note != "automatic" { t += " " + f.note }
        fanStatus.stringValue = t
        fanMode.setEnabled(f.ready || f.custom, forSegment: 1)
        if !fanEdit.isHidden || f.custom { fanMode.selectedSegment = 1 } else { fanMode.selectedSegment = 0 }
        // start from what his Claw holds now, with 100 % at the top point (the rules ask for it; his firmware's is 75 %)
        if f.ready && edited[0].count != 6 { edited = [fanCurveTop100(f.speeds[0]), fanCurveTop100(f.speeds[1])] }
        if f.ready && fanCurve.temps.isEmpty { loadCurve() }
    }
    private func loadCurve() {
        guard let a = app, a.fan.ready else { return }
        let i = max(0, fanPick.selectedSegment)
        fanCurve.temps = a.fan.temps[i]; fanCurve.floor = a.fan.floor[i]; fanCurve.factory = a.fan.factory[i]
        fanCurve.speeds = edited[i].count == 6 ? edited[i] : fanCurveTop100(a.fan.speeds[i])
        fanCurve.needsDisplay = true
    }
    @objc func pickFanMode() {
        guard let a = app else { return }
        if fanMode.selectedSegment == 0 {
            fanEdit.isHidden = true; fanWhy.stringValue = ""
            if a.fan.custom { a.sendPower("fan=auto") }   // the firmware's curve, and its tables put back
        } else {
            guard a.fan.ready else { fanMode.selectedSegment = 0; return }
            fanEdit.isHidden = false; loadCurve()          // nothing is written until Apply
        }
        content.layoutSubtreeIfNeeded()
    }
    @objc func pickFan() { loadCurve(); fanWhy.stringValue = "" }
    @objc func originalFans() {
        guard let a = app, a.fan.ready else { return }
        edited = [a.fan.factory[0], a.fan.factory[1]]
        // the firmware's top point may be under 100 %; the rules ask for 100 there
        edited = edited.map(fanCurveTop100)
        loadCurve(); fanWhy.stringValue = "The firmware's curve (dashed). Apply to use it, or choose Automatic."
    }
    @objc func applyFans() {
        guard let a = app, edited.allSatisfy({ $0.count == 6 }) else { return }
        edited = edited.map(fanCurveTop100); loadCurve()
        let spec = edited.map { $0.map(String.init).joined(separator: ",") }.joined(separator: "/")
        a.sendPower("fancurve=" + spec)
        fanWhy.stringValue = "Sent. If the Claw reads back something else, it goes back to Automatic and says so here."
    }
    @objc func pickCharge() { guard let a = app, chargeControl.selectedSegment >= 0 else { return }; a.chargeChoice = App.charges[chargeControl.selectedSegment]; a.sendPower("charge=\(a.chargeChoice)"); refreshPower() }
    @objc func pickMode() { guard let a = app, modeControl.selectedSegment >= 0 else { return }; a.modeChoice = App.modes[modeControl.selectedSegment].0; a.sendPower("mode=\(a.modeChoice)", user: true); refreshPower() }
    func show() {
        refreshMode()
        refreshPower()
        refreshOverlay()
        screen.doubleValue = screenBrightness.level * 100
        content.layoutSubtreeIfNeeded()
        let vis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let want = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 760, height: content.fittingSize.height))
        let w = min(want.width, vis.width), h = min(want.height, vis.height)
        window.setFrame(NSRect(x: vis.midX - w / 2, y: vis.maxY - h, width: w, height: h), display: true)
        (window.contentView as? NSScrollView)?.documentView?.scroll(.zero)
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }
    func refreshMode() {
        let on = app?.stickMouseOn ?? false
        mouseButton.state = on ? .on : .off; padButton.state = on ? .off : .on
        mouseButton.setButtonType(.pushOnPushOff); padButton.setButtonType(.pushOnPushOff)
        mouseButton.state = on ? .on : .off; padButton.state = on ? .off : .on
    }
    @objc func screenSlid() {
        screenPending?.cancel()
        let v = screen.doubleValue / 100
        let w = DispatchWorkItem { [weak self] in
            screenBrightness.set(v)
            let m = screenBrightness.helperMethod()
            self?.status.stringValue = m == "pwm" ? "Screen \(Int(v * 100))%" : m == "none" ? "Screen \(Int(v * 100))% (dimmed by a dark layer: the panel took no hardware level)" : "Screen \(Int(v * 100))% (the brightness helper is not running yet: Claw Setup installs it)"
        }
        screenPending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: w)
    }
    func showStickStatus(_ t: String) { status?.stringValue = t }
    @objc func mouseMode() { app?.padDesktop(); refreshMode() }
    @objc func gamepadMode() { app?.padGamepad(); refreshMode() }
    @objc func pickColor(_ b: NSButton) {
        let hex = ControlsWindow.colors[b.tag].1
        switch targetControl.selectedSegment {
        case 1: ring = hex
        case 2: buttons = hex
        default: ring = hex; buttons = hex
        }
        if effect == "off" { effect = "solid"; effectControl.selectedSegment = 1 }
        apply(now: false)
    }
    @objc func pickEffect() { effect = ControlsWindow.effects[effectControl.selectedSegment].1; apply(now: false) }
    @objc func slid() { bright = Int(brightness.doubleValue.rounded()); spd = Int(speed.doubleValue.rounded()); apply(now: false) }

    // debounced: a slider sends many values; the controller takes one write at a time
    func apply(now: Bool) {
        chosen = true
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.send() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (now ? 0 : 0.35), execute: w)
    }
    func send() {
        let args = ["light", effect, "rings=\(ring)", "buttons=\(buttons)", "brightness=\(bright)", "speed=\(spd)"]
        DispatchQueue.global().async {
            let r = runClawpad(args)
            DispatchQueue.main.async { [weak self] in self?.status.stringValue = r.ok ? "Lights set" : "Lights not set: \(r.message)" }
        }
    }
    func reapply() { if chosen { send() } }
}

struct ClawpadResult { let ok: Bool; let message: String }
func runClawpad(_ args: [String]) -> ClawpadResult {
    let tool = "/usr/local/bin/clawpad"
    guard FileManager.default.isExecutableFile(atPath: tool) else {
        clawLog("clawpad \(args.joined(separator: " ")): not installed")
        return ClawpadResult(ok: false, message: "the controller tool is not installed (Claw Setup on CLAWMAC installs it)")
    }
    let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
    let err = Pipe(), out = Pipe(); p.standardError = err; p.standardOutput = out
    do { try p.run() } catch { clawLog("clawpad \(args.joined(separator: " ")): \(error)"); return ClawpadResult(ok: false, message: "\(error)") }
    p.waitUntilExit()
    let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    clawLog("clawpad \(args.joined(separator: " ")): exit \(p.terminationStatus); \(o.replacingOccurrences(of: "\n", with: " | "))\(e.replacingOccurrences(of: "\n", with: " | "))")
    return ClawpadResult(ok: p.terminationStatus == 0, message: e.isEmpty ? o : e)
}

extension NSColor {
    convenience init(hex: String) {
        let v = Int(hex, radix: 16) ?? 0xFFFFFF
        self.init(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
}

// MARK: touch: drag to scroll
// The touchscreen (VoodooI2C) moves the pointer to the finger, clicks on lift after a tap, sends a right click after a
// 0.5 s hold, and holds the left button once the finger leaves a small zone around where it landed (upstream
// VoodooI2CTouchscreenHIDEventDriver). Its events are digitizer points (mouse event subtype "tablet point"), unlike a
// mouse or ClawKeyboard's stick pointer. Here, with "Touch: drag to scroll" on:
//  - a finger that starts moving within 0.3 s of landing scrolls what is under it, and glides on after a flick;
//  - a finger held still 0.3 s or more, then moved, drags (scroll bars, sliders, windows, files, text), and the press
//    is made where the finger landed, not where the pointer had followed it to (his Dec 26 note: drag started beside
//    the file);
//  - after the 0.5 s right click, moving the finger closes that menu and drags from where the finger landed;
//  - taps, double taps, hold and lift (right click) and two-finger gestures pass unchanged, and so does anything
//    over ClawKeyboard's own windows. TouchLogic is the decision part, tested by `ClawKeyboard --test-touch` in CI.
enum TouchEv { case moved, leftDown, leftDragged, leftUp, rightDown, rightUp }
enum TouchAct: Equatable {
    case pass, swallow
    case passAt(CGPoint)                 // the event, moved to this point (and the pointer with it)
    case scroll(Double, Double, Int64)   // dx, dy, phase: 1 began, 2 changed, 4 ended
    case glide(Double, Double)           // flick speed, points per second
    case stopGlide
    case replayClick                     // the held press and this release, as they came (a tap)
    case replayPress                     // the held press, then this event, as they came (a drag)
    case left(Int, CGPoint)              // our own left button: 0 down, 1 dragged, 2 up
    case escape                          // closes the right-click menu
    case log(String)
}
struct TouchLogic {
    enum Mode { case idle, pending, scroll, drag, menu, menuDrag }
    var enabled = true
    var fingerDown = false
    var start = CGPoint.zero, last = CGPoint.zero, lastMove = CGPoint.zero
    var touchDown = 0.0, lastTouch = 0.0, lastT = 0.0
    var vx = 0.0, vy = 0.0
    var mode = Mode.idle
    var pressFirst = false   // the press came before any move: the driver pressed when the finger landed
    var firstMove: Double?   // when the finger first moved past the slop from where it landed
    var swipe = false        // it moved early: a scroll, whenever the driver's press comes
    var earlyMove: Bool { firstMove.map { $0 - touchDown < TouchLogic.scrollWithin } ?? false }
    static let scrollWithin = 0.30, slop = 4.0, menuMove = 12.0, stale = 10.0

    mutating func feed(_ ev: TouchEv, touch: Bool, at p: CGPoint, t: Double, overOwn: Bool = false) -> [TouchAct] {
        guard touch, enabled else { return [.pass] }
        if fingerDown && t - lastTouch > TouchLogic.stale { fingerDown = false; mode = .idle }
        defer { lastTouch = t }
        switch ev {
        case .moved:
            // after the right click no button is down, so a lift shows only as a long pause or a jump to a new place
            if mode == .menu && (t - lastTouch > 2.0 || hypot(p.x - lastMove.x, p.y - lastMove.y) > 80) { fingerDown = false; mode = .idle }
            lastMove = p
            if !fingerDown {
                fingerDown = true; start = p; touchDown = t; mode = .idle; firstMove = nil; swipe = false
                return [.stopGlide, .pass]
            }
            if firstMove == nil && hypot(p.x - start.x, p.y - start.y) > TouchLogic.slop { firstMove = t }
            if mode == .menu && hypot(p.x - start.x, p.y - start.y) > TouchLogic.menuMove {
                mode = .menuDrag
                return [.escape, .left(0, start), .left(1, p), .swallow, .log("touch: drag after the right click, from where the finger landed")]
            }
            if mode == .menuDrag { return [.left(1, p), .swallow] }
            if mode == .idle && earlyMove { return [.swallow] }   // a swipe before the driver's press: the pointer stays where the finger landed
            return [.pass]
        case .rightDown:
            if fingerDown && mode == .idle { mode = .menu }
            return [.pass]
        case .rightUp:
            return [.pass]
        case .leftDown:
            if mode == .menu || mode == .menuDrag { return [.swallow] }          // the driver's click on lift
            if overOwn { fingerDown = true; mode = .drag; return [.pass] }
            pressFirst = false
            if !fingerDown {   // a press with no move before it: the finger has just landed, the press is held back
                fingerDown = true; start = p; touchDown = t; lastMove = p; pressFirst = true; firstMove = nil; swipe = false
                mode = .pending; last = p; lastT = t; vx = 0; vy = 0
                return [.stopGlide, .swallow]
            }
            // moved early (past the slop within 0.3 s of landing) is a scroll, however late the driver's press comes
            if t - touchDown < TouchLogic.scrollWithin || earlyMove {
                mode = .pending; last = p; lastT = t; vx = 0; vy = 0; swipe = earlyMove
                return [.swallow] + (swipe ? [.log(String(format: "touch: moved %.2f s after landing, press at %.2f s: scroll", firstMove! - touchDown, t - touchDown))] : [])
            }
            mode = .drag
            let d = hypot(p.x - start.x, p.y - start.y)
            return [.passAt(start), .log(String(format: "touch: drag pressed where the finger landed, %.0f pt from the pointer", d))]
        case .leftDragged:
            switch mode {
            case .pending:
                if hypot(p.x - last.x, p.y - last.y) < TouchLogic.slop {
                    if pressFirst && t - touchDown >= TouchLogic.scrollWithin { mode = .drag; return [.replayPress, .swallow] }
                    return [.swallow]
                }
                if pressFirst && t - touchDown >= TouchLogic.scrollWithin {   // held still, then moved: a drag
                    mode = .drag
                    return [.replayPress, .swallow, .log("touch: held still, then moved: drag")]
                }
                mode = .scroll
                let dx = Double(p.x - last.x), dy = Double(p.y - last.y), dt = max(t - lastT, 0.001)
                vx = dx / dt; vy = dy / dt; last = p; lastT = t
                return [.scroll(0, 0, 1), .scroll(dx, dy, 2), .swallow]
            case .scroll:
                let dx = Double(p.x - last.x), dy = Double(p.y - last.y), dt = max(t - lastT, 0.001)
                vx = 0.6 * dx / dt + 0.4 * vx; vy = 0.6 * dy / dt + 0.4 * vy; last = p; lastT = t
                return [.scroll(dx, dy, 2), .swallow]
            case .menuDrag: return [.left(1, p), .swallow]
            default: return [.pass]
            }
        case .leftUp:
            let m = mode
            fingerDown = false; mode = .idle
            switch m {
            case .pending: return swipe ? [.swallow] : [.replayClick, .swallow]   // a short swipe is no tap
            case .scroll:
                var a: [TouchAct] = [.scroll(0, 0, 4), .swallow]
                if t - lastT < 0.08 && hypot(vx, vy) > 150 { a.insert(.glide(vx, vy), at: 1) }
                return a
            case .menu: return [.swallow]
            case .menuDrag: return [.left(2, p), .swallow]
            default: return [.pass]
            }
        }
    }
}

/// CI: the sequences his Claw produces, from the upstream driver's timing
func touchSelfTest() -> Int32 {
    var fails = 0
    func check(_ name: String, _ steps: [(TouchEv, Double, CGFloat, CGFloat)], enabled: Bool = true, touch: Bool = true, _ want: (Set<String>) -> Bool) {
        var l = TouchLogic(); l.enabled = enabled
        var seen = Set<String>()
        for (ev, t, x, y) in steps {
            for a in l.feed(ev, touch: touch, at: CGPoint(x: x, y: y), t: t) {
                switch a {
                case .pass: seen.insert("pass")
                case .swallow: seen.insert("swallow")
                case .passAt(let p): seen.insert("passAt \(Int(p.x)),\(Int(p.y))")
                case .scroll(_, let dy, let ph): seen.insert("scroll\(ph)"); if ph == 2 && dy > 0 { seen.insert("scrollDown") }
                case .glide: seen.insert("glide")
                case .stopGlide: break
                case .replayClick: seen.insert("click")
                case .replayPress: seen.insert("press")
                case .left(let k, let p): seen.insert("left\(k) \(Int(p.x)),\(Int(p.y))")
                case .escape: seen.insert("escape")
                case .log: break
                }
            }
        }
        let ok = want(seen)
        print((ok ? "ok    " : "FAIL  ") + name + ": " + seen.sorted().joined(separator: ", "))
        if !ok { fails += 1 }
    }
    // quick drag: lands at (100,100), moves down; the driver presses ~50 ms after leaving its zone
    check("quick drag scrolls (and glides)", [(.moved, 0, 100, 100), (.moved, 0.05, 100, 110), (.moved, 0.08, 100, 130),
        (.leftDown, 0.13, 100, 130), (.leftDragged, 0.15, 100, 160), (.leftDragged, 0.17, 100, 200), (.leftUp, 0.18, 100, 200)]) {
        $0.contains("scroll1") && $0.contains("scrollDown") && $0.contains("scroll4") && $0.contains("glide") && !$0.contains("click") }
    // silent hold: one event when the finger lands, nothing for 0.4 s, then it moves
    // his slow swipe in Safari (Dec 27): moved 38 pt before the driver's press came 0.31 s after landing
    check("slow swipe with a late press scrolls", [(.moved, 0, 100, 100), (.moved, 0.10, 100, 112), (.moved, 0.20, 100, 125), (.moved, 0.28, 100, 138),
        (.leftDown, 0.31, 100, 138), (.leftDragged, 0.35, 100, 160), (.leftDragged, 0.40, 100, 190), (.leftUp, 0.5, 100, 190)]) {
        $0.contains("scroll1") && $0.contains("scrollDown") && !$0.contains("passAt 100,100") && !$0.contains("click") && !$0.contains("press") }
    check("short slow swipe, lifted at once after the press, doesn't click", [(.moved, 0, 100, 100), (.moved, 0.12, 100, 115), (.moved, 0.25, 100, 138),
        (.leftDown, 0.31, 100, 138), (.leftUp, 0.33, 100, 138)]) { !$0.contains("click") && !$0.contains("passAt 100,100") }
    check("a still finger lifted at once still clicks", [(.moved, 0, 100, 100), (.leftDown, 0.1, 100, 101), (.leftUp, 0.15, 100, 101)]) { $0.contains("click") }
    check("silent hold then move drags from where it landed", [(.moved, 0, 300, 300), (.moved, 0.40, 300, 320), (.moved, 0.42, 300, 340),
        (.leftDown, 0.47, 300, 340), (.leftDragged, 0.50, 300, 380), (.leftUp, 0.60, 300, 380)]) {
        $0.contains("passAt 300,300") && !$0.contains("scroll1") }
    // 0.7 s hold: the driver's right click at 0.5 s, then a move only hovers, and it clicks on lift
    check("0.7 s hold then move drags", [(.moved, 0, 500, 500), (.rightDown, 0.5, 500, 500), (.rightUp, 0.52, 500, 500),
        (.moved, 0.7, 500, 520), (.moved, 0.75, 500, 560), (.leftDown, 0.9, 500, 560), (.leftUp, 0.91, 500, 560)]) {
        $0.contains("escape") && $0.contains("left0 500,500") && $0.contains("left1 500,560") && $0.contains("left2 500,560") }
    check("hold, right click, silent 1 s, then move drags", [(.moved, 0, 500, 500), (.rightDown, 0.5, 500, 500), (.rightUp, 0.52, 500, 500),
        (.moved, 1.5, 500, 520), (.moved, 1.55, 500, 560), (.leftDown, 1.7, 500, 560), (.leftUp, 1.71, 500, 560)]) {
        $0.contains("escape") && $0.contains("left0 500,500") && $0.contains("left2 500,560") }
    check("after a right click, a new touch elsewhere is a new touch", [(.moved, 0, 500, 500), (.rightDown, 0.5, 500, 500), (.rightUp, 0.52, 500, 500),
        (.moved, 1.0, 900, 100), (.leftDown, 1.13, 900, 100), (.leftUp, 1.14, 900, 100)]) { $0.contains("click") && !$0.contains("escape") }
    check("hold and lift is a right click", [(.moved, 0, 50, 50), (.rightDown, 0.5, 50, 50), (.rightUp, 0.52, 50, 50)]) {
        !$0.contains("escape") && !$0.contains("swallow") }
    // tap: lift after 0.08 s, the driver clicks 50 ms later (inside the 0.3 s window: held, then given back)
    check("tap clicks", [(.moved, 0, 10, 10), (.leftDown, 0.13, 10, 10), (.leftUp, 0.14, 10, 10)]) { $0.contains("click") && !$0.contains("scroll1") }
    check("double tap clicks twice", [(.moved, 0, 10, 10), (.leftDown, 0.13, 10, 10), (.leftUp, 0.14, 10, 10),
        (.moved, 0.25, 10, 10), (.leftDown, 0.33, 10, 10), (.leftUp, 0.34, 10, 10)]) { $0.contains("click") && !$0.contains("scroll1") }
    check("slow tap passes", [(.moved, 0, 10, 10), (.leftDown, 0.45, 10, 10), (.leftUp, 0.46, 10, 10)]) { $0.contains("passAt 10,10") && !$0.contains("click") }
    check("two fingers and mouse events pass", [(.moved, 0, 1, 1), (.leftDown, 0.1, 1, 1), (.leftDragged, 0.2, 1, 50), (.leftUp, 0.3, 1, 50)], touch: false) {
        $0 == ["pass"] }
    // a driver that presses when the finger lands (no move first)
    check("press on landing, then move: scrolls", [(.leftDown, 0, 200, 200), (.leftDragged, 0.05, 200, 220), (.leftDragged, 0.08, 200, 260),
        (.leftUp, 0.09, 200, 260)]) { $0.contains("scroll1") && $0.contains("scrollDown") && !$0.contains("click") && !$0.contains("press") }
    check("press on landing, lift: clicks", [(.leftDown, 0, 200, 200), (.leftUp, 0.1, 200, 200)]) { $0.contains("click") && !$0.contains("scroll1") }
    check("press on landing, hold still, then move: drags", [(.leftDown, 0, 200, 200), (.leftDragged, 0.4, 200, 230), (.leftDragged, 0.45, 200, 260),
        (.leftUp, 0.5, 200, 260)]) { $0.contains("press") && !$0.contains("scroll1") }
    check("off: today's behaviour", [(.moved, 0, 1, 1), (.leftDown, 0.1, 1, 1), (.leftDragged, 0.2, 1, 50), (.leftUp, 0.3, 1, 50)], enabled: false) {
        $0 == ["pass"] }
    fails += touchHandleSelfTest()
    fails += gestureSelfTest()
    fails += fanSelfTest()
    fails += buttonSelfTest()
    return fails == 0 ? 0 : 1
}

/// CI: whole events through TouchScroll.handle(), with plain mouse events (subtype 0) as macOS may deliver touches,
/// the touchscreen's finger state given by hand, and the made events caught instead of posted
func touchHandleSelfTest() -> Int {
    var fails = 0
    func run(_ name: String, finger: [(Double, Double)], subtype: Int64 = 0, _ steps: [(CGEventType, Double, CGFloat, CGFloat)],
             _ want: (_ held: Int, _ passed: Int, _ made: [CGEventType]) -> Bool) {
        let ts = TouchScroll()
        var clock = 0.0
        var made: [CGEventType] = []
        ts.now = { clock }
        ts.fingerOn = { t in finger.contains { t >= $0.0 && t < $0.1 } }
        ts.justLifted = { t in finger.contains { t >= $0.1 && t < $0.1 + 0.3 } }
        ts.post = { made.append($0.type) }
        ts.warp = { _ in }
        ts.ownPid = -1
        var held = 0, passed = 0
        for (ty, t, x, y) in steps {
            clock = t
            let btn: CGMouseButton = ty == .rightMouseDown || ty == .rightMouseUp ? .right : .left
            guard let e = CGEvent(mouseEventSource: nil, mouseType: ty, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: btn) else { continue }
            e.setIntegerValueField(.mouseEventSubtype, value: subtype)
            if ts.handle(ty, e) == nil { held += 1 } else { passed += 1 }
        }
        let ok = want(held, passed, made)
        print((ok ? "ok    " : "FAIL  ") + "handle: " + name + ": held \(held), passed \(passed), made " + made.map { TouchScroll.name($0) }.joined(separator: " "))
        if !ok { fails += 1 }
    }
    let scrollT = CGEventType.scrollWheel
    // a swipe as plain mouse events while the panel reports a finger: scrolls
    run("swipe, subtype 0, finger on the panel", finger: [(0, 0.18)], [(.mouseMoved, 0, 100, 100), (.mouseMoved, 0.05, 100, 120),
        (.leftMouseDown, 0.10, 100, 140), (.leftMouseDragged, 0.12, 100, 170), (.leftMouseDragged, 0.15, 100, 210), (.leftMouseUp, 0.20, 100, 210)]) {
        held, _, made in held >= 3 && made.contains(scrollT) && !made.contains(.leftMouseDown) }
    // the same events with no finger on the panel: a mouse, all passed, nothing made
    run("mouse drag, subtype 0, no finger", finger: [], [(.mouseMoved, 0, 100, 100), (.mouseMoved, 0.05, 100, 120),
        (.leftMouseDown, 0.10, 100, 140), (.leftMouseDragged, 0.12, 100, 170), (.leftMouseUp, 0.20, 100, 210)]) {
        held, _, made in held == 0 && made.isEmpty }
    // the stick or a mouse moving 1 s after a touch: passed
    run("mouse after a touch", finger: [(0, 0.1)], [(.mouseMoved, 1.0, 10, 10), (.leftMouseDown, 1.1, 10, 10), (.leftMouseUp, 1.15, 10, 10)]) {
        held, _, made in held == 0 && made.isEmpty }
    // tap: the driver's press and release just after the lift: held, then given back as a click
    run("tap, subtype 0", finger: [(0, 0.08)], [(.mouseMoved, 0, 50, 50), (.leftMouseDown, 0.12, 50, 50), (.leftMouseUp, 0.13, 50, 50)]) {
        _, _, made in made == [.leftMouseDown, .leftMouseUp] }
    // a driver that presses on landing: scrolls; and the tablet subtype alone still counts
    run("press on landing, subtype 0", finger: [(0, 0.2)], [(.leftMouseDown, 0, 300, 300), (.leftMouseDragged, 0.04, 300, 330),
        (.leftMouseDragged, 0.08, 300, 380), (.leftMouseUp, 0.21, 300, 380)]) { _, _, made in made.contains(scrollT) && !made.contains(.leftMouseDown) }
    run("swipe, tablet subtype, panel not readable", finger: [], subtype: 1, [(.mouseMoved, 0, 100, 100), (.leftMouseDown, 0.10, 100, 140),
        (.leftMouseDragged, 0.12, 100, 170), (.leftMouseDragged, 0.15, 100, 210), (.leftMouseUp, 0.20, 100, 210)]) { _, _, made in made.contains(scrollT) }
    // press on landing, held still 0.4 s, then moved: the press and the drag go through
    run("press on landing, hold, move: drags", finger: [(0, 0.6)], [(.leftMouseDown, 0, 300, 300), (.leftMouseDragged, 0.4, 300, 330),
        (.leftMouseDragged, 0.45, 300, 360), (.leftMouseUp, 0.61, 300, 360)]) { _, passed, made in made.first == .leftMouseDown && !made.contains(scrollT) && passed >= 2 }
    // locked: a tap (held and made again when unlocked) and a swipe come back unchanged and nothing is made; after the
    // unlock the same tap is held and given back as today
    do {
        let ts = TouchScroll()
        var clock = 0.0, made: [CGEventType] = []
        ts.now = { clock }; ts.fingerOn = { $0 < 0.08 || ($0 >= 0.45 && $0 < 0.65) || ($0 >= 1 && $0 < 1.2) }; ts.justLifted = { ($0 >= 0.08 && $0 < 0.4) || ($0 >= 1.2 && $0 < 1.5) }
        ts.post = { made.append($0.type) }; ts.warp = { _ in }; ts.ownPid = -1
        func feed(_ steps: [(CGEventType, Double, CGFloat, CGFloat)]) -> (Int, Int) {
            var held = 0, same = 0
            for (ty, t, x, y) in steps {
                clock = t
                guard let e = CGEvent(mouseEventSource: nil, mouseType: ty, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left) else { continue }
                if let r = ts.handle(ty, e) { if r.takeUnretainedValue() === e && e.location == CGPoint(x: x, y: y) { same += 1 } } else { held += 1 }
            }
            return (held, same)
        }
        ts.setLocked(true)
        let (h1, s1) = feed([(.mouseMoved, 0, 50, 50), (.leftMouseDown, 0.12, 50, 50), (.leftMouseUp, 0.13, 50, 50)])
        let (h2, s2) = feed([(.leftMouseDown, 0.5, 300, 300), (.leftMouseDragged, 0.54, 300, 330), (.leftMouseDragged, 0.58, 300, 380), (.leftMouseUp, 0.62, 300, 380)])
        let lockedOk = h1 == 0 && s1 == 3 && h2 == 0 && s2 == 4 && made.isEmpty
        print((lockedOk ? "ok    " : "FAIL  ") + "handle: locked, tap and swipe unchanged: held \(h1 + h2), unchanged \(s1 + s2) of 7, made " + made.map { TouchScroll.name($0) }.joined(separator: " "))
        if !lockedOk { fails += 1 }
        ts.setLocked(false)
        let (h3, _) = feed([(.mouseMoved, 1.0, 50, 50), (.leftMouseDown, 1.25, 50, 50), (.leftMouseUp, 1.26, 50, 50)])
        let backOk = h3 >= 1 && made == [.leftMouseDown, .leftMouseUp]
        print((backOk ? "ok    " : "FAIL  ") + "handle: unlocked, tap held and given back: held \(h3), made " + made.map { TouchScroll.name($0) }.joined(separator: " "))
        if !backOk { fails += 1 }
    }
    return fails
}

/// The touchscreen's own HID reports (Digitizer page, Touch Screen), read alongside the driver: macOS may deliver
/// VoodooI2C's touches as plain mouse events (subtype 0, the event driver keeps only x, y and buttons), so the subtype
/// alone can't tell a finger from a mouse. A finger counts while any contact's tip switch is down, and for a short
/// time after the lift, when the driver sends its click. Needs Input Monitoring; without it, only the subtype is used.
final class TouchPanel {
    private var manager: IOHIDManager?
    private var tips: [UInt32: Bool] = [:]
    private(set) var down = false
    private(set) var lastUp = -100.0, lastInput = -100.0, landed = -100.0
    private(set) var devices = 0
    private(set) var status = "not started"
    private var loggedValues = 0

    func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(m, [
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: kHIDUsage_Dig_TouchScreen],
            [kIOHIDPrimaryUsagePageKey: kHIDPage_Digitizer, kIOHIDPrimaryUsageKey: kHIDUsage_Dig_TouchScreen],
        ] as CFArray)
        IOHIDManagerRegisterDeviceMatchingCallback(m, { ctx, _, _, dev in
            let t = Unmanaged<TouchPanel>.fromOpaque(ctx!).takeUnretainedValue()
            t.devices += 1
            let name = IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String ?? "?"
            let tr = IOHIDDeviceGetProperty(dev, kIOHIDTransportKey as CFString) as? String ?? "?"
            clawLog("touch panel: found \(name) (\(tr))")
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, value in
            Unmanaged<TouchPanel>.fromOpaque(ctx!).takeUnretainedValue().input(value)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        status = r == kIOReturnSuccess ? "open" : String(format: "not readable (0x%08x, Input Monitoring?)", r)
        clawLog("touch panel: \(status)")
        manager = m
    }
    func input(_ v: IOHIDValue) {
        let el = IOHIDValueGetElement(v)
        let now = ProcessInfo.processInfo.systemUptime
        lastInput = now
        guard IOHIDElementGetUsagePage(el) == UInt32(kHIDPage_Digitizer), IOHIDElementGetUsage(el) == UInt32(kHIDUsage_Dig_TipSwitch) else { return }
        let was = down
        tips[IOHIDElementGetCookie(el)] = IOHIDValueGetIntegerValue(v) != 0
        down = tips.values.contains(true)
        if down && !was { landed = now }
        if !down && was { lastUp = now }
        if loggedValues < 8 && down != was { loggedValues += 1; clawLog("touch panel: finger \(down ? "down" : "up")") }
    }
    /// a finger is on the screen now (a held finger sends nothing for a while: 3 s without reports ends it)
    func fingerOn(_ now: Double) -> Bool { down && now - lastInput < 3.0 }
    /// just lifted: the driver's click on lift comes up to ~50 ms later
    func justLifted(_ now: Double) -> Bool { !down && now - lastUp < 0.3 }
}
let touchPanel = TouchPanel()

// MARK: touch gestures (test)
// The touchscreen reports each finger in its own collection (tip, X, Y); the pointer the driver makes follows one of them.
// With two fingers a pinch zooms (Command + or Command -, as Safari, Preview and most apps take it); with three a
// swipe up shows Mission Control, down App Exposé, left and right switch desktops (macOS's own Control-arrow shortcuts).
// While two or more fingers are on, the pointer's moves and drags are held back so the gesture doesn't also scroll.
enum Gesture: Equatable { case zoomIn, zoomOut, missionControl, appExpose, spaceLeft, spaceRight }
struct GestureLogic {
    struct F { var x: Double; var y: Double }   // 0...1 across the screen
    private var startDist: Double? = nil, startC: (Double, Double)? = nil, maxN = 0, fired3 = false
    /// fingers: the ones touching now; returns the gestures to do
    mutating func update(_ fingers: [F]) -> [Gesture] {
        let n = fingers.count
        if n < 2 { startDist = nil; startC = nil; maxN = 0; fired3 = false; return [] }
        if n > maxN { maxN = n; startDist = nil; startC = nil }   // a finger more: start over from here
        var out: [Gesture] = []
        if maxN == 2 && n == 2 {
            let d = hypot(fingers[0].x - fingers[1].x, fingers[0].y - fingers[1].y)
            if let s = startDist, s > 0.02 {
                if d / s > 1.25 { out.append(.zoomIn); startDist = d }
                else if d / s < 0.8 { out.append(.zoomOut); startDist = d }
            } else { startDist = d }
        } else if maxN >= 3 && n >= 3 && !fired3 {
            let cx = fingers.map { $0.x }.reduce(0, +) / Double(n), cy = fingers.map { $0.y }.reduce(0, +) / Double(n)
            if let c = startC {
                let dx = cx - c.0, dy = cy - c.1
                if max(abs(dx), abs(dy)) > 0.12 {
                    fired3 = true
                    out.append(abs(dy) >= abs(dx) ? (dy < 0 ? .missionControl : .appExpose) : (dx < 0 ? .spaceRight : .spaceLeft))
                }
            } else { startC = (cx, cy) }
        }
        return out
    }
}
/// CI: the button map's press, double press and hold, and today's behaviour as the default
func buttonSelfTest() -> Int {
    var fails = 0, got: [String] = [], mouse = false
    let oldMode = buttonMap.mouseMode, oldRun = buttonMap.run
    buttonMap.mouseMode = { mouse }; buttonMap.run = { a, b, g, _ in got.append("\(b.rawValue).\(g.rawValue)=\(a)") }
    buttonMap.resetAll()
    func spin(_ t: Double) { RunLoop.current.run(until: Date().addingTimeInterval(t)) }
    func check(_ name: String, _ want: [String]) {
        if got == want { print("ok    buttons: \(name)") } else { print("FAIL  buttons: \(name): got \(got), want \(want)"); fails += 1 }
        got = []
    }
    buttonMap.edge(.qs, true); spin(0.1); buttonMap.edge(.qs, false); spin(0.1)
    check("quick-settings press shows the keyboard", ["qs.press=keyboard"])
    buttonMap.edge(.qs, true); spin(0.7); buttonMap.edge(.qs, false); spin(0.1)
    check("quick-settings hold opens quick settings", ["qs.hold=quick"])
    buttonMap.edge(.m1, true); buttonMap.edge(.m1, false); spin(0.1); buttonMap.edge(.m1, true); buttonMap.edge(.m1, false); spin(0.5)
    check("M1 twice switches mouse / gamepad", ["m1.double=padmode"])
    buttonMap.edge(.m1, true); buttonMap.edge(.m1, false); spin(0.5)
    check("M1 once does nothing", [])
    buttonMap.edge(.m2, true); check("M2 shows the keyboard at once, on the press", ["m2.press=keyboard"]); buttonMap.edge(.m2, false)
    buttonMap.edge(.view, true); buttonMap.edge(.view, false); spin(0.5)
    check("View does nothing extra by default", [])
    buttonMap.set(.view, .press, mouse: false, "mute")
    buttonMap.edge(.view, true); check("View set to mute in gamepad mode fires at once", ["view.press=mute"]); buttonMap.edge(.view, false)
    mouse = true; buttonMap.edge(.view, true); buttonMap.edge(.view, false); spin(0.5)
    check("that choice stays out of mouse mode", [])
    mouse = false
    buttonMap.set(.view, .double, mouse: false, "screenshot")
    buttonMap.edge(.view, true); buttonMap.edge(.view, false); spin(0.5)
    check("with a double press set, a single press waits and then fires", ["view.press=mute"])
    buttonMap.edge(.view, true); buttonMap.edge(.view, false); spin(0.1); buttonMap.edge(.view, true); buttonMap.edge(.view, false); spin(0.5)
    check("double press", ["view.double=screenshot"])
    buttonMap.set(.qs, .press, mouse: false, "none"); buttonMap.set(.m2, .press, mouse: false, "none")
    if buttonMap.keyboardReachable(mouse: false) { print("FAIL  buttons: no keyboard button, not noticed"); fails += 1 } else { print("ok    buttons: the page warns when no button shows the keyboard") }
    buttonMap.resetAll()
    if !buttonMap.keyboardReachable(mouse: false) || !buttonMap.keyboardReachable(mouse: true) { print("FAIL  buttons: defaults lost the keyboard"); fails += 1 } else { print("ok    buttons: back to defaults") }
    buttonMap.mouseMode = oldMode; buttonMap.run = oldRun
    return fails
}
/// Advanced fans: the rules (ClawFanRules.h) ask for 100 % at the top point. The Claw's own curve ends at 75 %
/// (0,40,49,58,67,75 in his report), so every curve the page edits or sends has 100 % there, for both fans.
func fanCurveTop100(_ s: [Int]) -> [Int] { var c = s; if c.count == 6 { c[5] = 100 }; return c }
func fanSelfTest() -> Int {
    var fails = 0
    func ok(_ c: Bool, _ name: String) { if !c { fails += 1 }; print((c ? "ok    " : "FAIL  ") + "fans: " + name) }
    let his = [0, 40, 49, 58, 67, 75]
    var e = [fanCurveTop100(his), fanCurveTop100(his)]   // as the page fills it from his Claw
    ok(e[0] == [0, 40, 49, 58, 67, 100] && e[1] == e[0], "his curve opens with 100 % at the top point on both fans")
    e[0][2] = 55                                          // one dot moved on fan 1, fan 2 untouched
    let sent = e.map(fanCurveTop100)
    ok(sent[0] == [0, 40, 55, 58, 67, 100] && sent[1] == [0, 40, 49, 58, 67, 100], "one dot moved: both fans sent with 100 % at the top point")
    ok(fanCurveTop100([1, 2]) == [1, 2], "a curve of another size is left as it is")
    return fails
}
func gestureSelfTest() -> Int {
    var fails = 0
    func run(_ name: String, _ frames: [[(Double, Double)]], _ want: [Gesture]) {
        var g = GestureLogic(); var got: [Gesture] = []
        for f in frames { got += g.update(f.map { GestureLogic.F(x: $0.0, y: $0.1) }) }
        let ok = got == want; if !ok { fails += 1 }
        print("gesture \(ok ? "ok" : "FAIL"): \(name) \(got)")
    }
    run("pinch out", [[(0.4, 0.5), (0.6, 0.5)], [(0.35, 0.5), (0.65, 0.5)], [(0.3, 0.5), (0.7, 0.5)]], [.zoomIn, .zoomIn])   // keeps zooming as the fingers spread
    run("pinch in", [[(0.3, 0.5), (0.7, 0.5)], [(0.4, 0.5), (0.6, 0.5)]], [.zoomOut])
    run("two fingers still", [[(0.4, 0.5), (0.6, 0.5)], [(0.41, 0.5), (0.6, 0.5)]], [])
    run("three up once", [[(0.4, 0.8), (0.5, 0.8), (0.6, 0.8)], [(0.4, 0.6), (0.5, 0.6), (0.6, 0.6)], [(0.4, 0.3), (0.5, 0.3), (0.6, 0.3)]], [.missionControl])
    run("three left", [[(0.6, 0.5), (0.7, 0.5), (0.8, 0.5)], [(0.3, 0.5), (0.4, 0.5), (0.5, 0.5)]], [.spaceRight])
    run("one finger nothing", [[(0.1, 0.1)], [(0.9, 0.9)]], [])
    return fails
}
final class TouchGestures {
    private var manager: IOHIDManager?
    private var logic = GestureLogic()
    private struct C { var tip = false; var x = 0.0; var y = 0.0 }
    private var contacts: [UInt32: C] = [:]
    private(set) var lastMulti = -100.0
    private var logged = 0
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "touchGestures") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "touchGestures"); if newValue { start() } }
    }
    /// two or more fingers are on (or were, under 0.3 s ago)
    func multi(_ now: Double) -> Bool { enabled && now - lastMulti < 0.3 }
    func start() {
        guard manager == nil, enabled else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(m, [
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: kHIDUsage_Dig_TouchScreen],
            [kIOHIDPrimaryUsagePageKey: kHIDPage_Digitizer, kIOHIDPrimaryUsageKey: kHIDUsage_Dig_TouchScreen],
        ] as CFArray)
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, v in
            Unmanaged<TouchGestures>.fromOpaque(ctx!).takeUnretainedValue().input(v)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        clawLog(String(format: "touch gestures: on (HID open 0x%08x)", r))
        manager = m
    }
    func input(_ v: IOHIDValue) {
        guard enabled, !touchScroll.locked else { return }
        let el = IOHIDValueGetElement(v)
        guard let parent = IOHIDElementGetParent(el) else { return }
        let key = UInt32(IOHIDElementGetCookie(parent))
        let page = IOHIDElementGetUsagePage(el), usage = IOHIDElementGetUsage(el)
        var c = contacts[key] ?? C()
        if page == UInt32(kHIDPage_Digitizer) && usage == UInt32(kHIDUsage_Dig_TipSwitch) { c.tip = IOHIDValueGetIntegerValue(v) != 0 }
        else if page == UInt32(kHIDPage_GenericDesktop) && (usage == UInt32(kHIDUsage_GD_X) || usage == UInt32(kHIDUsage_GD_Y)) {
            let lo = Double(IOHIDElementGetLogicalMin(el)), hi = Double(IOHIDElementGetLogicalMax(el))
            let f = hi > lo ? (Double(IOHIDValueGetIntegerValue(v)) - lo) / (hi - lo) : 0
            if usage == UInt32(kHIDUsage_GD_X) { c.x = f } else { c.y = f }
        } else { return }
        contacts[key] = c
        let on = contacts.values.filter { $0.tip }
        if on.count >= 2 { lastMulti = ProcessInfo.processInfo.systemUptime }
        if logged < 6 && on.count >= 2 { logged += 1; clawLog("touch gestures: \(on.count) fingers") }
        for g in logic.update(on.map { GestureLogic.F(x: $0.x, y: $0.y) }) { perform(g) }
    }
    private func perform(_ g: Gesture) {
        clawLog("touch gestures: \(g)")
        let (code, flags): (CGKeyCode, CGEventFlags) = {
            switch g {
            case .zoomIn: return (24, .maskCommand)          // =
            case .zoomOut: return (27, .maskCommand)         // -
            case .missionControl: return (126, .maskControl) // up
            case .appExpose: return (125, .maskControl)      // down
            case .spaceLeft: return (123, .maskControl)
            case .spaceRight: return (124, .maskControl)
            }
        }()
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags; e?.post(tap: .cghidEventTap)
        }
    }
}
let touchGestures = TouchGestures()

/// The MSI button: in XInput mode the controller sends it as the Xbox Guide button (button 11 of ClawPad's gamepad).
/// A press opens or closes the quick settings, as MSI's overlay does in Windows; games still see the button too.
final class GuideButton {
    private var manager: IOHIDManager?
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "msiButtonQuickSettings") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "msiButtonQuickSettings") }
    }
    func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: 0x045e, kIOHIDProductIDKey: 0x028e] as CFDictionary)
        IOHIDManagerRegisterInputValueCallback(m, { _, _, _, v in
            let e = IOHIDValueGetElement(v)
            guard IOHIDElementGetUsagePage(e) == UInt32(kHIDPage_Button) else { return }
            // the Xbox 360 report's buttons (X360Descriptor.h): 9 Start (Menu), 10 Back (View), 11 Guide (the MSI button)
            let b: ClawButton
            switch IOHIDElementGetUsage(e) { case 9: b = .menu; case 10: b = .view; case 11: b = .msi; default: return }
            let down = IOHIDValueGetIntegerValue(v) != 0
            DispatchQueue.main.async { buttonMap.edge(b, down) }
        }, nil)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        clawLog(String(format: "front buttons (View, Menu, MSI): watching (HID open 0x%08x)", r))
        manager = m
    }
}
let guideButton = GuideButton()

/// M1 and M2, the back buttons. They send nothing until the controller has a mapping for them, so "Set up M1 and M2"
/// first (on his press, after saying so) writes one into the controller's working memory with clawpad (F23 and
/// Insert, no SYNC_TO_ROM: a power-off restores MSI's), then waits for a press of each and keeps what arrives: a HID
/// input, or a report on the controller's keyboard interface that ClawPad.kext passes on. Then a double press of M1
/// switches between mouse and gamepad, and one press of M2 shows or hides the keyboard, in either controller mode.
final class BackButtons {
    struct Key: Equatable { let page: UInt32; let usage: UInt32
        var text: String { String(format: "%04x:%04x", page, usage) }
        init(page: UInt32, usage: UInt32) { self.page = page; self.usage = usage }
        init?(_ t: String?) { let p = (t ?? "").split(separator: ":"); guard p.count == 2, let a = UInt32(p[0], radix: 16), let b = UInt32(p[1], radix: 16) else { return nil }; page = a; usage = b }
    }
    private var manager: IOHIDManager?
    var m1: Key? { get { Key(UserDefaults.standard.string(forKey: "m1Key")) } set { UserDefaults.standard.set(newValue?.text, forKey: "m1Key") } }
    var m2: Key? { get { Key(UserDefaults.standard.string(forKey: "m2Key")) } set { UserDefaults.standard.set(newValue?.text, forKey: "m2Key") } }
    var learning: ((Key) -> Void)?
    private var logged = Set<String>()
    // the stick and trigger axes and the face buttons the pad already has never count as M1 or M2
    static func ordinary(_ k: Key) -> Bool {
        if k.page == 0xFFA0 { return true }   // the configuration channel's answers (the lights, the mode): never a button
        if k.page == UInt32(kHIDPage_GenericDesktop) && (0x30...0x39).contains(Int(k.usage)) { return true }
        if k.page == UInt32(kHIDPage_Button) && k.usage <= 11 { return true }
        return false
    }
    func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(m, [[kIOHIDVendorIDKey: 0x045e, kIOHIDProductIDKey: 0x028e],
                                                  [kIOHIDVendorIDKey: 0x0db0]] as CFArray)   // ClawPad, and MSI's own interfaces
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, v in
            let e = IOHIDValueGetElement(v)
            let k = BackButtons.Key(page: IOHIDElementGetUsagePage(e), usage: IOHIDElementGetUsage(e))
            guard k.usage != 0, k.usage != 0xFFFFFFFF, !BackButtons.ordinary(k) else { return }
            let down = IOHIDValueGetIntegerValue(v) != 0
            let me = Unmanaged<BackButtons>.fromOpaque(ctx!).takeUnretainedValue()
            DispatchQueue.main.async { me.edge(k, down) }
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        clawLog(String(format: "back buttons: watching (HID open 0x%08x), M1 %@, M2 %@", r, m1?.text ?? "not set", m2?.text ?? "not set"))
        manager = m
        watchAux()
    }
    // The controller's keyboard interface (where M1 and M2 arrive once mapped) is held by ClawPad.kext's ClawPadAux,
    // which publishes each new report as ClawPadAuxReport: a report with a key in it is a press, an empty one a release.
    private var auxPort: IONotificationPortRef?
    private var auxIter: io_iterator_t = 0
    private var auxNotes: [io_object_t] = []
    private var auxDown: Key?
    private func watchAux() {
        guard auxPort == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)
        auxPort = port
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("ClawPadAux"), { ctx, it in
            Unmanaged<BackButtons>.fromOpaque(ctx!).takeUnretainedValue().attachAux(it)
        }, me, &auxIter)
        attachAux(auxIter)
    }
    private func attachAux(_ it: io_iterator_t) {
        while case let s = IOIteratorNext(it), s != 0 {
            var n: io_object_t = 0
            IOServiceAddInterestNotification(auxPort, s, kIOGeneralInterest, { ctx, svc, _, _ in
                Unmanaged<BackButtons>.fromOpaque(ctx!).takeUnretainedValue().auxReport(svc)
            }, Unmanaged.passUnretained(self).toOpaque(), &n)
            if n != 0 { auxNotes.append(n) }
            clawLog("back buttons: listening to the controller's keyboard interface")
            IOObjectRelease(s)
        }
    }
    private func auxReport(_ svc: io_service_t) {
        guard let d = IORegistryEntryCreateCFProperty(svc, "ClawPadAuxReport" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data else { return }
        let b = [UInt8](d)
        // a report with only zeros after its first byte (an ID or modifiers) holds no key: a release
        let pressed = b.dropFirst().contains { $0 != 0 }
        if !pressed { if let k = auxDown { auxDown = nil; edge(k, false) }; return }
        var h: UInt32 = 2166136261; for x in b { h = (h ^ UInt32(x)) &* 16777619 }   // the report's own pattern names the key
        let k = Key(page: 0xC1A0, usage: h & 0xFFFFFF)
        if let p = auxDown, p != k { edge(p, false) }
        if auxDown != k { auxDown = k; if logged.count < 40, logged.insert("aux " + b.map { String(format: "%02x", $0) }.joined()).inserted { clawLog("back buttons: keyboard interface report " + b.map { String(format: "%02x", $0) }.joined()) }; edge(k, true) }
    }
    func edge(_ k: Key, _ down: Bool) {
        if down, logged.count < 40, logged.insert(k.text).inserted { clawLog("back buttons: input \(k.text)") }   // for the USB report
        if down, let l = learning { learning = nil; l(k); return }
        if k == m1 { buttonMap.edge(.m1, down) } else if k == m2 { buttonMap.edge(.m2, down) }
    }
}
let backButtons = BackButtons()

// MARK: game overlay
/// A small corner display over games (full-screen ones too) that never takes touches or focus: CPU temperature,
/// package and GPU watts (HybridPM's RAPL counters), fan speeds (the EC, through clawpower), battery, and the GPU's
/// clock and load where the graphics driver reports them (debug.intelxe.sensors_raw). Off by default. It reads once a
/// second; what it costs itself is measured and logged. Frames per second come only from Apple's own Metal HUD (a
/// separate switch, for Metal games opened after it), never estimated here.
final class GameOverlay {
    private var panel: NSPanel?
    private var label: NSTextField!
    private var timer: Timer?
    private var lastPkg: (UInt64, UInt64, Double)?   // pkg energy, gt energy, time
    private var lastEng: (UInt64, UInt64)?
    private var cpuUsed = 0.0, ticks = 0, since = Date()
    weak var app: App?
    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "overlayOn") }
        set { UserDefaults.standard.set(newValue, forKey: "overlayOn"); newValue ? show() : hide() }
    }
    var metalHUD: Bool {
        get { UserDefaults.standard.bool(forKey: "metalHUD") }
        set {
            UserDefaults.standard.set(newValue, forKey: "metalHUD")
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = newValue ? ["setenv", "MTL_HUD_ENABLED", "1"] : ["unsetenv", "MTL_HUD_ENABLED"]; try? p.run()
            clawLog("Metal HUD (fps in Metal games opened from now): \(newValue ? "on" : "off")")
        }
    }
    func startIfOn() { if enabled { show() }; if metalHUD { metalHUD = true } }
    func toggle() { enabled.toggle() }
    private func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 112), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .screenSaver; p.ignoresMouseEvents = true; p.hasShadow = false; p.isOpaque = false
            p.backgroundColor = NSColor.black.withAlphaComponent(0.55); p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            label = NSTextField(labelWithString: "…"); label.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
            label.textColor = .white; label.maximumNumberOfLines = 6
            label.frame = NSRect(x: 10, y: 6, width: 312, height: 100); p.contentView?.addSubview(label)
            panel = p
        }
        if let f = NSScreen.main?.frame { panel?.setFrameOrigin(NSPoint(x: f.minX + 8, y: f.maxY - 120)) }
        panel?.orderFrontRegardless()
        lastPkg = nil; lastEng = nil; cpuUsed = 0; ticks = 0; since = Date()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        tick(); clawLog("game overlay: on")
    }
    private func hide() { timer?.invalidate(); timer = nil; panel?.orderOut(nil); clawLog("game overlay: off") }
    private func cpuSeconds() -> Double {
        var r = rusage(); getrusage(RUSAGE_SELF, &r)
        return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6
    }
    private func tick() {
        let c0 = cpuSeconds()
        var lines: [String] = []
        // HybridPM's debug.hybridpm.state (version 1): u32 version, ncpu, tjmax, pkgTemp; u64 tsc, pkgEnergy, iaEnergy, gtEnergy, raplUnit
        var buf = [UInt8](repeating: 0, count: 4096); var n = buf.count
        var cpuLine = "CPU"
        if sysctlbyname("debug.hybridpm.state", &buf, &n, nil, 0) == 0, n >= 56 {
            let u32 = { (o: Int) -> UInt32 in buf.withUnsafeBytes { $0.load(fromByteOffset: o, as: UInt32.self) } }
            let u64 = { (o: Int) -> UInt64 in buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) } }
            if u32(0) == 1 {
                cpuLine += " \(u32(12))°C"
                let pkg = u64(24) & 0xffffffff, gt = u64(40) & 0xffffffff, unit = pow(0.5, Double((u64(48) >> 8) & 0x1f)), now = ProcessInfo.processInfo.systemUptime
                if let lp = lastPkg, now > lp.2 {
                    let (p0, g0, t0) = lp
                    let dp = Double(UInt32(truncatingIfNeeded: pkg &- p0)) * unit / (now - t0), dg = Double(UInt32(truncatingIfNeeded: gt &- g0)) * unit / (now - t0)
                    cpuLine += String(format: "  %.1f W package, GPU %.1f W", dp, dg)
                }
                lastPkg = (pkg, gt, now)
            }
        } else if let t = app?.fan.cpu, t > 0 { cpuLine += " \(t)°C" }
        lines.append(cpuLine)
        // the graphics driver's own sensors, where it has them
        var sb = [UInt8](repeating: 0, count: 512); var sn = sb.count
        if sysctlbyname("debug.intelxe.sensors_raw", &sb, &sn, nil, 0) == 0, sn >= 48 {
            let v = { (o: Int) -> UInt32 in sb.withUnsafeBytes { $0.load(fromByteOffset: o, as: UInt32.self) } }
            if v(8) == 0, v(12) & 1 != 0 {
                var g = "GPU \(v(24)) MHz"
                if v(0) >= 2, v(12) & (1 << 8) != 0, sn >= 136 + 32 {   // engine 0's busy ticks over its total ticks
                    let act = sb.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 136 + 16, as: UInt64.self) }
                    let tot = sb.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 136 + 24, as: UInt64.self) }
                    if let le = lastEng, tot > le.1 { g += String(format: ", busy %.0f %%", Double(act &- le.0) * 100 / Double(tot - le.1)) }
                    lastEng = (act, tot)
                }
                lines.append(g)
            }
        }
        if let f = app?.fan, f.rpm[0] > 0 || f.rpm[1] > 0 { lines.append("Fans \(f.rpm[0]) / \(f.rpm[1]) rpm") }
        let b = readBattery()
        if b.present { lines.append("Battery \(b.percent) %" + (abs(b.watts) >= 0.1 ? String(format: ", %@ %.1f W", b.watts >= 0 ? "in" : "out", abs(b.watts)) : "")) }
        label.stringValue = lines.joined(separator: "\n")
        cpuUsed += cpuSeconds() - c0; ticks += 1
        if Date().timeIntervalSince(since) >= 60 {
            clawLog(String(format: "game overlay: its own cost %.2f ms of CPU a second (%d readings)", cpuUsed * 1000 / Double(ticks), ticks))
            cpuUsed = 0; ticks = 0; since = Date()
        }
    }
}
let gameOverlay = GameOverlay()

// MARK: front and back buttons
/// The buttons that can be given actions: View and the MSI button (left), Menu and the quick-settings button (right),
/// M1 and M2 (back). Each has a press, a double press and a hold, set apart for mouse mode and gamepad mode. Nothing is
/// written to the controller here (only "Set up M1 and M2" does, in its working memory); the actions run here, and in gamepad mode games still see View, Menu and the MSI button
/// as their own buttons (this app only listens, it can't take a press away from a game).
enum ClawButton: String, CaseIterable { case view, msi, menu, qs, m1, m2
    var title: String {
        switch self { case .view: return "View (left, top)"; case .msi: return "MSI button (left, bottom)"; case .menu: return "Menu (right, top)"
        case .qs: return "Quick-settings button (right, bottom)"; case .m1: return "M1 (back, left)"; case .m2: return "M2 (back, right)" }
    }
}
enum ClawGesture: String, CaseIterable { case press, double, hold
    var title: String { switch self { case .press: return "Press"; case .double: return "Double press"; case .hold: return "Hold" } }
}
final class ButtonMap {
    static let actions: [(String, String)] = [
        ("default", "Its usual job"), ("none", "Nothing"), ("keyboard", "Show or hide the keyboard"), ("quick", "Quick settings"),
        ("padmode", "Switch mouse / gamepad"), ("screenshot", "Screenshot (to the Desktop)"), ("volup", "Volume up"),
        ("voldown", "Volume down"), ("mute", "Mute"), ("brightup", "Brightness up"), ("brightdown", "Brightness down"),
        ("mission", "Mission Control"), ("desktop", "Show desktop"), ("appswitch", "Switch to the last app"),
        ("playpause", "Play / pause"), ("screenoff", "Screen off"), ("overlay", "Game overlay on / off"), ("key:esc", "Key: Escape"), ("key:return", "Key: Return"),
        ("key:space", "Key: Space"), ("key:tab", "Key: Tab"), ("key:cmdq", "Shortcut: quit app (⌘Q)"), ("key:cmdw", "Shortcut: close window (⌘W)"),
        ("key:fullscreen", "Shortcut: full screen (⌃⌘F)"), ("key:spotlight", "Shortcut: Spotlight (⌘Space)"), ("app", "Open an app…"),
    ]
    /// what "its usual job" is: today's behaviour, so nothing changes until he picks something
    static func usual(_ b: ClawButton, _ g: ClawGesture) -> String {
        switch (b, g) {
        case (.msi, .press): return guideButton.enabled ? "quick" : "none"
        case (.qs, .press): return "keyboard"
        case (.qs, .hold): return "quick"
        case (.m1, .double): return "padmode"
        case (.m2, .press): return "keyboard"
        default: return "none"
        }
    }
    weak var app: App?
    private let d = UserDefaults.standard
    private func key(_ b: ClawButton, _ g: ClawGesture, _ mouse: Bool) -> String { "button.\(b.rawValue).\(mouse ? "mouse" : "pad").\(g.rawValue)" }
    func stored(_ b: ClawButton, _ g: ClawGesture, mouse: Bool) -> String { d.string(forKey: key(b, g, mouse)) ?? "default" }
    func set(_ b: ClawButton, _ g: ClawGesture, mouse: Bool, _ a: String) { d.set(a, forKey: key(b, g, mouse)) }
    func appPath(_ b: ClawButton, _ g: ClawGesture, mouse: Bool) -> String? { d.string(forKey: key(b, g, mouse) + ".app") }
    func setApp(_ b: ClawButton, _ g: ClawGesture, mouse: Bool, _ path: String) { d.set(path, forKey: key(b, g, mouse) + ".app") }
    func action(_ b: ClawButton, _ g: ClawGesture, mouse: Bool) -> String {
        let a = stored(b, g, mouse: mouse); return a == "default" ? ButtonMap.usual(b, g) : a
    }
    func resetAll() { for k in d.dictionaryRepresentation().keys where k.hasPrefix("button.") { d.removeObject(forKey: k) } }
    /// false when no button in that mode shows the keyboard any more (the ⌨ menu still does)
    func keyboardReachable(mouse: Bool) -> Bool {
        ClawButton.allCases.contains { b in ClawGesture.allCases.contains { action(b, $0, mouse: mouse) == "keyboard" } }
    }

    // press, double press, hold: a press with no double or hold action fires at once; otherwise it waits to tell them apart
    private struct St { var down = false; var held = false; var holdWork: DispatchWorkItem?; var single: DispatchWorkItem?; var t = 0.0 }
    private var st: [ClawButton: St] = [:]
    static let holdTime = 0.5, doubleTime = 0.35
    var mouseMode: () -> Bool = { false }
    var run: (String, ClawButton, ClawGesture, Bool) -> Void = { _, _, _, _ in }
    func edge(_ b: ClawButton, _ down: Bool) {
        let mouse = mouseMode()
        let pa = action(b, .press, mouse: mouse), da = action(b, .double, mouse: mouse), ha = action(b, .hold, mouse: mouse)
        var s = st[b] ?? St()
        if down {
            guard !s.down else { return }
            s.down = true; s.held = false
            if ha != "none" {
                let w = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.st[b]?.held = true; self.st[b]?.single?.cancel(); self.st[b]?.single = nil
                    self.fire(ha, b, .hold, mouse)
                }
                s.holdWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + ButtonMap.holdTime, execute: w)
            }
            if ha == "none" && da == "none" { st[b] = s; fire(pa, b, .press, mouse); return }   // no waiting
        } else {
            guard s.down else { return }
            s.down = false; s.holdWork?.cancel(); s.holdWork = nil
            if s.held || (ha == "none" && da == "none") { st[b] = s; return }
            if da != "none" {
                if let p = s.single { p.cancel(); s.single = nil; st[b] = s; fire(da, b, .double, mouse); return }
                let w = DispatchWorkItem { [weak self] in self?.st[b]?.single = nil; self?.fire(pa, b, .press, mouse) }
                s.single = w; DispatchQueue.main.asyncAfter(deadline: .now() + ButtonMap.doubleTime, execute: w)
            } else { st[b] = s; fire(pa, b, .press, mouse); return }
        }
        st[b] = s
    }
    private func fire(_ a: String, _ b: ClawButton, _ g: ClawGesture, _ mouse: Bool) {
        guard a != "none" else { return }
        clawLog("button \(b.rawValue) \(g.rawValue) (\(mouse ? "mouse" : "gamepad") mode): \(a)")
        run(a, b, g, mouse)
    }
}
let buttonMap = ButtonMap()

/// The keys and system keys the actions send
enum SysKey {
    static func media(_ k: Int32) {   // NX_KEYTYPE_*: 0 sound up, 1 sound down, 2 brightness up, 3 brightness down, 7 mute, 16 play
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                               subtype: 8, data1: Int((k << 16) | ((down ? 0xa : 0xb) << 8)), data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
    static func combo(_ code: CGKeyCode, _ flags: CGEventFlags) {
        guard typingAllowed() else { return }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down); e?.flags = flags; e?.post(tap: .cghidEventTap)
        }
    }
}

/// "Set up buttons": a touch-sized page with a pop-up per button and gesture, for mouse mode and gamepad mode
final class ButtonsWindow: NSObject {
    let window: NSWindow
    private var modePick: NSSegmentedControl!
    private var pops: [(NSPopUpButton, ClawButton, ClawGesture)] = []
    private var warn: NSTextField!
    var mouse: Bool { modePick.selectedSegment == 0 }
    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 720), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Buttons"; window.isReleasedWhenClosed = false; window.level = .floating
        let v = NSStackView(); v.orientation = .vertical; v.alignment = .leading; v.spacing = 12
        v.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        modePick = NSSegmentedControl(labels: ["In mouse mode", "In gamepad mode"], trackingMode: .selectOne, target: self, action: #selector(modeChanged))
        modePick.font = .systemFont(ofSize: 17); modePick.segmentDistribution = .fillEqually; modePick.selectedSegment = 0
        v.addArrangedSubview(modePick)
        let note = NSTextField(wrappingLabelWithString: "Each button can do something on a press, a double press and a hold. In gamepad mode games still see View, Menu and the MSI button as their own buttons, so an action you pick here happens as well. A button with only a press reacts at once; a double press or hold makes its press wait a moment.")
        note.font = .systemFont(ofSize: 14); note.textColor = .secondaryLabelColor
        v.addArrangedSubview(note)
        let head = NSStackView(views: ([NSTextField(labelWithString: "")] as [NSView]) + ClawGesture.allCases.map { g -> NSView in
            let l = NSTextField(labelWithString: g.title); l.font = .systemFont(ofSize: 15, weight: .semibold); return l })
        head.distribution = .fillEqually; v.addArrangedSubview(head)
        for b in ClawButton.allCases {
            let l = NSTextField(wrappingLabelWithString: b.title); l.font = .systemFont(ofSize: 16, weight: .medium)
            var cells: [NSView] = [l]
            for g in ClawGesture.allCases {
                let p = NSPopUpButton(frame: .zero, pullsDown: false); p.font = .systemFont(ofSize: 15); p.controlSize = .large
                for a in ButtonMap.actions { p.addItem(withTitle: a.1); p.lastItem?.representedObject = a.0 }
                p.target = self; p.action = #selector(picked(_:))
                pops.append((p, b, g)); cells.append(p)
            }
            let r = NSStackView(views: cells); r.distribution = .fillEqually; r.spacing = 8
            r.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            v.addArrangedSubview(r)
        }
        warn = NSTextField(wrappingLabelWithString: ""); warn.font = .systemFont(ofSize: 15, weight: .medium); warn.textColor = .systemOrange
        v.addArrangedSubview(warn)
        let reset = NSButton(title: "Back to defaults", target: self, action: #selector(resetAll))
        reset.bezelStyle = .regularSquare; reset.font = .systemFont(ofSize: 17, weight: .medium)
        reset.heightAnchor.constraint(equalToConstant: 52).isActive = true
        v.addArrangedSubview(reset)
        for sub in v.arrangedSubviews { sub.translatesAutoresizingMaskIntoConstraints = false; sub.widthAnchor.constraint(equalTo: v.widthAnchor, constant: -36).isActive = true }
        let sv = NSScrollView(); let clip = ControlsWindow.FlippedClip(); clip.drawsBackground = false
        sv.contentView = clip; sv.hasVerticalScroller = true; sv.drawsBackground = false
        v.translatesAutoresizingMaskIntoConstraints = false; sv.documentView = v
        v.leadingAnchor.constraint(equalTo: clip.leadingAnchor).isActive = true
        v.trailingAnchor.constraint(equalTo: clip.trailingAnchor).isActive = true
        v.topAnchor.constraint(equalTo: clip.topAnchor).isActive = true
        window.contentView = sv
    }
    func show() {
        modePick.selectedSegment = (buttonMap.app?.stickMouseOn ?? false) ? 0 : 1
        refresh()
        if let f = NSScreen.main?.visibleFrame {
            window.setFrame(NSRect(x: f.minX, y: f.minY, width: min(900, f.width), height: min(720, f.height)), display: true); window.center()
        }
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func refresh() {
        for (p, b, g) in pops {
            let a = buttonMap.stored(b, g, mouse: mouse)
            if let i = p.itemArray.firstIndex(where: { ($0.representedObject as? String) == a }) { p.selectItem(at: i) }
            if a == "app", let path = buttonMap.appPath(b, g, mouse: mouse) { p.selectedItem?.title = "Open " + ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
            p.itemArray.first?.title = "Its usual job (\(ButtonMap.actions.first { $0.0 == ButtonMap.usual(b, g) }?.1.lowercased() ?? "nothing"))"
        }
        warn.stringValue = buttonMap.keyboardReachable(mouse: mouse) ? "" :
            "No button shows the keyboard in this mode any more. The ⌨ menu at the top of the screen still does, and so does Back to defaults."
    }
    @objc func modeChanged() { refresh() }
    @objc func picked(_ p: NSPopUpButton) {
        guard let e = pops.first(where: { $0.0 === p }), let a = p.selectedItem?.representedObject as? String else { return }
        if a == "app" {
            let o = NSOpenPanel(); o.directoryURL = URL(fileURLWithPath: "/Applications"); o.allowedContentTypes = [.application]
            o.level = .floating + 1
            guard o.runModal() == .OK, let u = o.url else { refresh(); return }
            buttonMap.setApp(e.1, e.2, mouse: mouse, u.path)
        }
        buttonMap.set(e.1, e.2, mouse: mouse, a)
        clawLog("buttons: \(e.1.rawValue) \(e.2.rawValue) in \(mouse ? "mouse" : "gamepad") mode -> \(a)")
        refresh()
    }
    @objc func resetAll() { buttonMap.resetAll(); clawLog("buttons: back to defaults"); refresh() }
}
private var buttonsWindowStore: ButtonsWindow?
var buttonsWindow: ButtonsWindow { if let w = buttonsWindowStore { return w }; let w = ButtonsWindow(); buttonsWindowStore = w; return w }   // made after NSApp exists

final class TouchScroll {
    private var tap: CFMachPort?
    private var retry: Timer?
    // hooks for the CI test of handle(): the clock, the panel's finger state, and where made events go
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var fingerOn: (Double) -> Bool = { touchPanel.fingerOn($0) }
    var justLifted: (Double) -> Bool = { touchPanel.justLifted($0) }
    var post: (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }
    var warp: (CGPoint) -> Void = { CGWarpMouseCursorPosition($0) }
    var ownPid = Int64(getpid())
    private(set) var tapOn = false
    private var logged: [String: Int] = [:]
    private var boxLogged = 0
    private var logic = TouchLogic()
    private var heldDown: CGEvent?
    private var glideTimer: Timer?
    private var gx = 0.0, gy = 0.0, lastLoc = CGPoint.zero
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "touchScroll") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "touchScroll"); logic.enabled = newValue }
    }
    // While the screen is locked every event passes as it came: no press held back, no scroll, glide, gesture or
    // made click, so taps reach Apple's keyboard on the lock screen exactly as the driver sends them (macOS may not
    // take clicks an app makes there). Set from the lock notifications, whatever the lock-screen keyboard switch says.
    private(set) var locked = false
    private var lockWatch = false
    func setLocked(_ l: Bool) {
        guard l != locked else { return }
        locked = l
        heldDown = nil
        glideTimer?.invalidate(); glideTimer = nil
        logic = TouchLogic(); logic.enabled = enabled
        clawLog("touch scroll: \(l ? "screen locked, touches passed as they are" : "screen unlocked, touch scroll back")")
    }
    func watchLock() {
        guard !lockWatch else { return }
        lockWatch = true
        let c = DistributedNotificationCenter.default()
        c.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.setLocked(true) }
        c.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.setLocked(false) }
        setLocked(LockKeyboard.locked())
    }
    static let phaseField = CGEventField(rawValue: 99)!      // kCGScrollWheelEventScrollPhase
    static let momentumField = CGEventField(rawValue: 123)!  // kCGScrollWheelEventMomentumPhase

    func start() {
        guard tap == nil else { return }
        watchLock()
        logic.enabled = enabled
        touchPanel.start()
        var mask: CGEventMask = 0
        for ty in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseUp] { mask |= 1 << ty.rawValue }
        let me = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                callback: { _, type, event, info in
                                    let t = Unmanaged<TouchScroll>.fromOpaque(info!).takeUnretainedValue()
                                    return t.handle(type, event)
                                }, userInfo: me)
        guard let tap = tap else {
            // no permission yet: try again every 5 s, so turning Accessibility on needs no restart of the app
            if retry == nil {
                clawLog("touch scroll: no event tap (Accessibility permission off?); trying again every 5 s")
                retry = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.start() }
            }
            return
        }
        retry?.invalidate(); retry = nil
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        tapOn = true
        clawLog("touch scroll: event tap on")
    }

    private func overOwnWindow(_ p: CGPoint) -> Bool {
        guard NSApp != nil else { return false }
        let h = NSScreen.screens.first?.frame.height ?? 0
        let q = NSPoint(x: p.x, y: h - p.y)
        // only a window of ours that can be seen and pressed: not the menu bar item's, not a faded or click-through one
        let w = NSApp.windows.first { $0.isVisible && !$0.ignoresMouseEvents && $0.alphaValue > 0.05 && $0.frame.contains(q)
            && !String(describing: type(of: $0)).contains("StatusBar") && $0.frame.width > 2 && $0.frame.height > 2 }
        if let w = w, ownLogged.insert(String(describing: type(of: w)) + w.title).inserted {
            clawLog("touch scroll: press over our own window \(type(of: w)) \"\(w.title)\" \(Int(w.frame.width))x\(Int(w.frame.height)): passed as it is")
        }
        return w != nil
    }
    private var ownLogged = Set<String>()

    func handle(_ type: CGEventType, _ e: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(e)
        }
        if locked { return Unmanaged.passUnretained(e) }
        let pid = e.getIntegerValueField(.eventSourceUnixProcessID)
        if pid == ownPid { return Unmanaged.passUnretained(e) }
        if (type == .mouseMoved || type == .leftMouseDragged) && touchGestures.multi(now()) { return nil }   // a gesture, not a scroll
        let sub = e.getIntegerValueField(.mouseEventSubtype)
        let ev: TouchEv
        switch type {
        case .mouseMoved: ev = .moved
        case .leftMouseDown: ev = .leftDown
        case .leftMouseDragged: ev = .leftDragged
        case .leftMouseUp: ev = .leftUp
        case .rightMouseDown: ev = .rightDown
        case .rightMouseUp: ev = .rightUp
        default: return Unmanaged.passUnretained(e)
        }
        // touch: the digitizer subtype, or the touchscreen's own report says a finger is on it (moves), or was just
        // lifted (the driver's press and release follow the lift); a mouse, the stick and other apps' events otherwise
        let t = now()
        let tablet = sub == Int64(CGEventMouseSubtype.tabletPoint.rawValue)
        let finger = fingerOn(t), lifted = justLifted(t)
        let touch = tablet || finger || (ev != .moved && lifted)
        let p = e.location
        let own = (ev == .leftDown) && touch && overOwnWindow(p)
        var out: Unmanaged<CGEvent>? = Unmanaged.passUnretained(e)
        var did: [String] = []
        for a in logic.feed(ev, touch: touch, at: p, t: t, overOwn: own) {
            switch a {
            case .pass: break
            case .swallow: out = nil; did.append("held")
            case .passAt(let q): warp(q); e.location = q; did.append("moved to landing")
            case .scroll(let dx, let dy, let ph): lastLoc = p; postScroll(dx, dy, phase: ph, momentum: 0); did.append("scroll")
            case .glide(let x, let y): startGlide(x, y); did.append("glide")
            case .stopGlide: stopGlide()
            case .replayClick:
                if let d = heldDown { post(d) }
                if let c = e.copy() { post(c) }
                did.append("click")
            case .replayPress:
                if let d = heldDown { post(d) }
                if let c = e.copy() { post(c) }
                did.append("drag")
            case .left(let k, let q):
                let ty: CGEventType = k == 0 ? .leftMouseDown : k == 1 ? .leftMouseDragged : .leftMouseUp
                if k == 0 { warp(q) }
                if let m = CGEvent(mouseEventSource: nil, mouseType: ty, mouseCursorPosition: q, mouseButton: .left) { post(m) }
                did.append("left\(k)")
            case .escape:
                for down in [true, false] { if let k = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down) { post(k) } }
            case .log(let s): clawLog(s)
            }
        }
        // the first events of each sender and kind, with the decision (the stick can't use up a touch's lines)
        if touch && (ev == .leftDown || ev == .leftUp) && boxLogged < 200, let owner = signInBoxOwner() {
            boxLogged += 1
            clawLog("touch while a sign-in box (\(owner)) is up: \(ev == .leftDown ? "press" : "lift"), front app \(frontAppName()) -> \(did.isEmpty ? "passed" : did.joined(separator: ", "))")
        }
        let key = "pid \(pid) subtype \(sub) \(touch ? "touch" : "not touch") \(type.rawValue)"
        let n = logged[key, default: 0]
        if n < 3 && logged.count < 60 {
            logged[key] = n + 1
            clawLog("touch scroll: \(TouchScroll.name(type)) from pid \(pid) subtype \(sub), panel finger \(finger ? "on" : lifted ? "just lifted" : "off") -> \(touch ? "touch" : "not touch")\(did.isEmpty ? ", passed" : ": " + did.joined(separator: ", "))")
        }
        if ev == .leftDown { heldDown = out == nil ? e.copy() : nil }
        return out
    }

    static func name(_ t: CGEventType) -> String {
        switch t {
        case .mouseMoved: return "move"
        case .leftMouseDown: return "press"
        case .leftMouseDragged: return "drag event"
        case .leftMouseUp: return "release"
        case .rightMouseDown: return "right press"
        case .rightMouseUp: return "right release"
        default: return "event \(t.rawValue)"
        }
    }
    private func postScroll(_ dx: Double, _ dy: Double, phase: Int64, momentum: Int64) {
        guard let s = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                              wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) else { return }
        s.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        s.setIntegerValueField(TouchScroll.phaseField, value: phase)
        s.setIntegerValueField(TouchScroll.momentumField, value: momentum)
        s.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
        s.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx)
        s.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy.rounded()))
        s.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx.rounded()))
        s.location = lastLoc
        post(s)
    }
    // glide after a flick: the speed falls off by 5% a frame at 60 Hz, as a phone's list does
    private func startGlide(_ x: Double, _ y: Double) {
        stopGlide()
        gx = x; gy = y
        var first = true
        glideTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            self.gx *= 0.95; self.gy *= 0.95
            if hypot(self.gx, self.gy) < 25 { self.postScroll(0, 0, phase: 0, momentum: 3); t.invalidate(); self.glideTimer = nil; return }
            self.postScroll(self.gx / 60, self.gy / 60, phase: 0, momentum: first ? 1 : 2); first = false
        }
    }
    private func stopGlide() {
        if let g = glideTimer { g.invalidate(); glideTimer = nil; postScroll(0, 0, phase: 0, momentum: 3) }
    }
}
let touchScroll = TouchScroll()

// MARK: keyboard on the lock screen
// macOS draws the lock screen over every app, ClawKeyboard's panel included, so after sleep there was no keyboard for
// the password. Its own Accessibility Keyboard (AssistiveControl) is shown there. When the screen locks this turns that
// keyboard on, as the switch in Accessibility > Keyboard does (UniversalAccessCore's UAVirtualKeyboardSetEnabled), and
// when it unlocks it puts his own setting back; a start after a crash puts it back too. Nothing is typed, read or kept:
// he types the password on Apple's keyboard. The same way as erhai-osk in yzddmr6/onepluspad-2pro-macos
// (BSD-2-Clause-Patent). Menu: "Keyboard on the lock screen".
final class LockKeyboard {
    typealias GetFn = @convention(c) () -> Bool
    typealias SetFn = @convention(c) (Bool, Bool, Bool, Bool) -> Void
    private var isOn: GetFn?, setOn: SetFn?, running: GetFn?
    private let d = UserDefaults.standard
    private let priorKey = "lockKeyboardPrior"   // his Accessibility Keyboard setting before the lock, until the unlock
    var enabled: Bool { get { d.object(forKey: "lockKeyboard") as? Bool ?? true } set { d.set(newValue, forKey: "lockKeyboard") } }
    private var retry: DispatchWorkItem?

    func load() -> Bool {
        if setOn != nil { return true }
        for p in ["/System/Library/PrivateFrameworks/UniversalAccess.framework/Frameworks/UniversalAccessCore.framework/UniversalAccessCore",
                  "/System/Library/PrivateFrameworks/UniversalAccess.framework/UniversalAccess", "/usr/lib/libUniversalAccess.dylib"] {
            guard let h = dlopen(p, RTLD_LAZY | RTLD_LOCAL), let a = dlsym(h, "UAVirtualKeyboardIsEnabled"),
                  let b = dlsym(h, "UAVirtualKeyboardSetEnabled"), let c = dlsym(h, "_UniversalAccessAssistiveControlIsRunning") else { continue }
            isOn = unsafeBitCast(a, to: GetFn.self); setOn = unsafeBitCast(b, to: SetFn.self); running = unsafeBitCast(c, to: GetFn.self)
            return true
        }
        clawLog("lock-screen keyboard: UniversalAccessCore not found, nothing done"); return false
    }
    static func locked() -> Bool { ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false }
    func state() -> String {
        guard load() else { return "unavailable" }
        return "Accessibility Keyboard \(isOn!() ? "on" : "off"), \(running!() ? "running" : "not running"); locked \(LockKeyboard.locked()); saved setting \(d.object(forKey: priorKey).map { "\($0)" } ?? "none"); lock-screen keyboard \(enabled ? "on" : "off")"
    }

    func start() {
        let c = DistributedNotificationCenter.default()
        c.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.didLock() }
        c.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.didUnlock() }
        if LockKeyboard.locked() { didLock() } else if d.object(forKey: priorKey) != nil { didUnlock() }   // ended while locked
    }
    func didLock() {
        guard enabled, load() else { return }
        if d.object(forKey: priorKey) == nil { d.set(isOn!(), forKey: priorKey); d.synchronize() }
        setOn!(true, false, true, true)
        clawLog("lock-screen keyboard: locked, Accessibility Keyboard on (his setting was \((d.object(forKey: priorKey) as? Bool ?? false) ? "on" : "off"))")
        retry?.cancel()
        let w = DispatchWorkItem { [weak self] in    // it sometimes doesn't start: once more
            guard let self = self, LockKeyboard.locked(), !self.running!() else { return }
            self.setOn!(true, false, true, true); clawLog("lock-screen keyboard: not running after 3 s, started again")
        }
        retry = w; DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }
    func didUnlock() {
        retry?.cancel()
        guard let prior = d.object(forKey: priorKey) as? Bool, load() else { return }
        if !prior { setOn!(false, false, true, true) }
        d.removeObject(forKey: priorKey); d.synchronize()
        clawLog("lock-screen keyboard: unlocked, his Accessibility Keyboard setting back (\(prior ? "on" : "off"))")
    }
}
let lockKeyboard = LockKeyboard()


// MARK: power button: screen off and on, as a Mac's short press
// One press puts the screen to sleep (backlight fully off: the brightness helper sets the panel's PWM to 0 while the
// display sleeps) and the next press, or a touch, wakes it. The Claw itself keeps running: real sleep is not
// switched on (it is not known to wake on this hardware). Works only where macOS passes the power button to apps as
// the system-defined power key (NX_POWER_KEY); ClawKeyboard.log says whether it saw one. Menu: off switch.
final class PowerKey {
    private var tap: CFMachPort?
    private var logged = 0
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "powerKeyScreen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "powerKeyScreen") }
    }
    func start() {
        guard tap == nil else { return }
        let mask: CGEventMask = 1 << 14     // NX_SYSDEFINED
        let me = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                callback: { _, type, event, info in
                                    Unmanaged<PowerKey>.fromOpaque(info!).takeUnretainedValue().handle(type, event)
                                }, userInfo: me)
        guard let tap = tap else { clawLog("power key: no event tap"); return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }
    static func displayAsleep() -> Bool {
        let w = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IODisplayWrangler"))
        guard w != 0 else { return false }
        defer { IOObjectRelease(w) }
        let pm = IORegistryEntryCreateCFProperty(w, "IOPowerManagement" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
        return ((pm?["CurrentPowerState"] as? Int) ?? 4) <= 2
    }
    func handle(_ type: CGEventType, _ e: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(e)
        }
        guard let ns = NSEvent(cgEvent: e), ns.subtype.rawValue == 8 else { return Unmanaged.passUnretained(e) }
        let code = (ns.data1 & 0xFFFF0000) >> 16, down = ((ns.data1 & 0xFF00) >> 8) == 0x0A
        guard code == 6 else { return Unmanaged.passUnretained(e) }       // NX_POWER_KEY
        if logged < 4 { logged += 1; clawLog("power key: seen (\(down ? "down" : "up")), \(enabled ? "screen on/off" : "passed on")") }
        guard enabled else { return Unmanaged.passUnretained(e) }
        if down {
            if PowerKey.displayAsleep() {
                var id: IOPMAssertionID = 0
                IOPMAssertionDeclareUserActivity("ClawKeyboard power button" as CFString, kIOPMUserActiveLocal, &id)
                if id != 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { IOPMAssertionRelease(id) } }
            } else {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["displaysleepnow"]
                try? p.run()
            }
        }
        return nil                                                        // no shut-down dialog
    }
}
let powerKey = PowerKey()

final class App: NSObject, NSApplicationDelegate {
    var panel: KeyPanel!
    var keyboard: KeyboardView!
    var status: NSStatusItem!
    var autoItem: NSMenuItem!
    var mouseItem: NSMenuItem!
    var padItem: NSMenuItem!
    var powerItem: NSMenuItem!
    var msiItem: NSMenuItem!
    var gestItem: NSMenuItem!
    var lockItem: NSMenuItem!
    @objc func toggleLockKeyboard() { lockKeyboard.enabled.toggle(); lockItem.state = lockKeyboard.enabled ? .on : .off; clawLog("lock-screen keyboard: \(lockKeyboard.enabled ? "on" : "off")") }
    @objc func toggleGestures() { touchGestures.enabled.toggle(); gestItem.state = touchGestures.enabled ? .on : .off; clawLog("touch gestures: \(touchGestures.enabled ? "on" : "off")") }
    @objc func learnBackButtons() {
        let q = NSAlert(); q.messageText = "Set up M1 and M2?"
        q.informativeText = "M1 and M2 send nothing until the controller has a setting for them. Setting them up writes that setting into the controller's working memory, as MSI Center and Linux do: M1 becomes F23 and M2 Insert, which only this app receives. Nothing is saved on the controller: a full power-off (hold the power button 10 seconds) gives MSI's own setting back. Then press M1 and M2 when asked."
        q.addButton(withTitle: "Set up"); q.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard q.runModal() == .alertFirstButtonReturn else { return }
        let r = runClawpad(["mkeys", "set"])
        if !r.ok { alert("M1 and M2", "The controller didn't take the setting (\(r.message)). Nothing else was changed."); return }
        let a = NSAlert(); a.messageText = "Press M1 (left back button) now"
        a.informativeText = "Waiting 10 seconds."
        a.addButton(withTitle: "Cancel")
        var got: [BackButtons.Key] = []
        func finish(_ text: String) { NSApp.abortModal(); a.window.orderOut(nil); alert("M1 and M2", text) }
        func waitFor(_ name: String) {
            backButtons.learning = { k in
                if got.contains(k) { return }
                got.append(k)
                if got.count == 1 { a.messageText = "Now press M2 (right back button)"; waitFor("M2") }
                else {
                    backButtons.m1 = got[0]; backButtons.m2 = got[1]
                    clawLog("back buttons: M1 = \(got[0].text), M2 = \(got[1].text)")
                    finish("Done. Press M1 twice to switch between mouse and gamepad, and M2 once to show or hide the keyboard.")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                guard got.count < (name == "M1" ? 1 : 2), backButtons.learning != nil else { return }
                backButtons.learning = nil
                clawLog("back buttons: nothing from \(name) in 10 s")
                finish("Nothing arrived from \(name) after the controller got its setting. The setting stays in its working memory until the next full power-off; the report says more.")
            }
        }
        waitFor("M1")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { backButtons.learning = nil }
    }
    @objc func toggleMsiButton() {
        guideButton.enabled.toggle(); msiItem.state = guideButton.enabled ? .on : .off
        for m in [true, false] { buttonMap.set(.msi, .press, mouse: m, "default") }   // its usual job follows this switch
    }
    var touchItem: NSMenuItem!
    @objc func toggleTouchScroll() { touchScroll.enabled.toggle(); touchItem.state = touchScroll.enabled ? .on : .off; clawLog("touch scroll: \(touchScroll.enabled ? "on" : "off")") }
    // MARK: power limit (TDP) and speed mode: requests to the root helper clawpower (com.claw.power), which asks
    // HybridPM inside MSI's range and writes what really applies to /var/run/claw/power.status. Cleared at restart.
    var tdpItems: [NSMenuItem] = [], modeItems: [NSMenuItem] = [], chargeItems: [NSMenuItem] = []
    var chargeChoice = ""
    var fan = FanInfo()
    static let charges = ["60", "80", "100"]
    var tdpStatus: NSMenuItem!
    var tdpChoice = "default", modeChoice = "auto"
    static let tdpSteps = ["default", "8", "12", "15", "17", "20", "25", "28"]
    static let modes = [("auto", "Automatic (macOS)"), ("speed", "Speed"), ("balanced", "Balanced"), ("battery", "Battery")]
    func buildPowerMenu(_ m: NSMenu) {
        let tdp = NSMenu(), mode = NSMenu()
        tdpStatus = tdp.addItem(withTitle: "Power limit now: reading…", action: nil, keyEquivalent: ""); tdpStatus.isEnabled = false
        tdp.addItem(.separator())
        for v in App.tdpSteps {
            let it = tdp.addItem(withTitle: v == "default" ? "Firmware default" : "\(v) W", action: #selector(pickTdp(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = v; tdpItems.append(it)
        }
        for (k, t) in App.modes {
            let it = mode.addItem(withTitle: t, action: #selector(pickMode(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = k; modeItems.append(it)
        }
        let charge = NSMenu()
        for v in App.charges {
            let it = charge.addItem(withTitle: v == "100" ? "Full (100%)" : "Stop at \(v)% (kinder to the battery)", action: #selector(pickCharge(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = v; chargeItems.append(it)
        }
        let a = m.addItem(withTitle: "Power limit (TDP)", action: nil, keyEquivalent: ""); m.setSubmenu(tdp, for: a)
        let c = m.addItem(withTitle: "Battery charge limit", action: nil, keyEquivalent: ""); m.setSubmenu(charge, for: c)
        let b = m.addItem(withTitle: "Speed mode", action: nil, keyEquivalent: ""); m.setSubmenu(mode, for: b)
        markPower()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.readPowerStatus() }
        readPowerStatus()
        startBattery()
    }
    func markPower() {
        for it in tdpItems { it.state = (it.representedObject as? String) == tdpChoice ? .on : .off }
        for it in modeItems { it.state = (it.representedObject as? String) == modeChoice ? .on : .off }
        for it in chargeItems { it.state = (it.representedObject as? String) == chargeChoice ? .on : .off }
    }
    @objc func pickTdp(_ it: NSMenuItem) { tdpChoice = it.representedObject as? String ?? "default"; sendPower("pl1=\(tdpChoice)", user: true) }
    @objc func pickCharge(_ it: NSMenuItem) { chargeChoice = it.representedObject as? String ?? "100"; sendPower("charge=\(chargeChoice)") }
    @objc func pickMode(_ it: NSMenuItem) { modeChoice = it.representedObject as? String ?? "auto"; sendPower("mode=\(modeChoice)", user: true) }
    /// only the value that changed: the helper keeps the other one (and says what it holds in its status)
    // MARK: battery (App)
    var battery = BatteryState()
    var lastOnAC: Bool? = nil
    var saverActive = false, saverPrior: (String, String, Double)? = nil
    var lowReadings = 0, lastLowAt = Date.distantPast, shutdownArmed = true
    var countdown: ShutdownCountdown?
    var psSource: CFRunLoopSource?
    func flag(_ k: String, _ def: Bool) -> Bool { UserDefaults.standard.object(forKey: k) as? Bool ?? def }
    func startBattery() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ c in
            DispatchQueue.main.async { Unmanaged<App>.fromOpaque(c!).takeUnretainedValue().batteryTick() }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode); psSource = src
        }
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.batteryTick() }
        batteryTick()
    }
    func profileKey(_ what: String) -> String { "profile.\(battery.onAC ? "ac" : "bat").\(what)" }
    func batteryTick() {
        battery = readBattery()
        guard battery.present else { return }
        if lastOnAC != battery.onAC {
            let first = lastOnAC == nil
            lastOnAC = battery.onAC
            clawLog("battery: \(battery.onAC ? "plugged in" : "on battery"), \(battery.percent) %")
            if flag("batteryProfiles", true) {     // the settings he picked for this power source, if any
                // the power limit only on a change of source: after a restart the firmware's limit stays until he picks
                if !first, let t = UserDefaults.standard.string(forKey: profileKey("pl1")), t != tdpChoice { tdpChoice = t; sendPower("pl1=\(t)", user: false) }
                // without a pick of his own for this source: Battery mode when unplugged, Automatic when plugged in
                let m = UserDefaults.standard.string(forKey: profileKey("mode")) ?? (battery.onAC ? "auto" : "battery")
                if m != modeChoice { modeChoice = m; sendPower("mode=\(m)", user: false) }
            }
            if flag("refreshOnBattery", false) { clawLog("refresh: " + Refresh.set(low: !battery.onAC)) }
            if battery.onAC { countdown?.cancel(reason: "plugged in"); shutdownArmed = true; lowReadings = 0 }
        }
        // battery saver: Battery mode, at most 12 W, the screen at most 40 %; back as it was when plugged in or at 25 %
        if flag("batterySaver", true) && !battery.onAC && battery.percent >= 0 && battery.percent <= 20 && !saverActive {
            saverActive = true; saverPrior = (tdpChoice, modeChoice, screenBrightness.level)
            clawLog("battery saver: on at \(battery.percent) %")
            sendPower("mode=battery", user: false)
            if tdpChoice == "default" || (Int(tdpChoice) ?? 99) > 12 { sendPower("pl1=12", user: false) }
            if screenBrightness.level > 0.4 { screenBrightness.set(0.4) }
        } else if saverActive && (battery.onAC || battery.percent >= 25 || !flag("batterySaver", true)) {
            saverActive = false
            if let p = saverPrior { sendPower("pl1=\(p.0)", user: false); sendPower("mode=\(p.1)", user: false); if screenBrightness.level < p.2 { screenBrightness.set(p.2) } }
            clawLog("battery saver: off")
        }
        // safe shutdown: three readings at 4 % or less, a minute apart, on battery and not charging, with a voltage read
        let low = flag("safeShutdown", true) && !battery.onAC && !battery.charging && battery.percent >= 0 && battery.percent <= 4 && battery.voltage > 0
        if !low { lowReadings = 0; if battery.percent > 6 { shutdownArmed = true } }
        else if Date().timeIntervalSince(lastLowAt) >= 55 { lowReadings += 1; lastLowAt = Date(); clawLog("battery: low reading \(lowReadings) (\(battery.percent) %, \(battery.voltage) mV)") }
        if low && lowReadings >= 3 && shutdownArmed && countdown == nil {
            shutdownArmed = false
            countdown = ShutdownCountdown(app: self); countdown?.start()
        }
        if let c = controls, c.window.isVisible { c.refreshBattery() }
    }
    func sendPower(_ line: String, user: Bool) {
        if user && flag("batteryProfiles", true) {
            if line.hasPrefix("pl1=") { UserDefaults.standard.set(String(line.dropFirst(4)), forKey: profileKey("pl1")) }
            if line.hasPrefix("mode=") { UserDefaults.standard.set(String(line.dropFirst(5)), forKey: profileKey("mode")) }
        }
        sendPower(line)
    }
    var powerQueue: [String] = [], powerQueueAt = Date.distantPast
    var btState = "", btNote = "", btRetry = ""
    func sendPower(_ line: String) {
        markPower()
        // lines sent close together go in one file (the helper reads the whole file once per change)
        if Date().timeIntervalSince(powerQueueAt) > 3 { powerQueue = [] }
        let key = line.split(separator: "=").first.map(String.init) ?? line
        powerQueue.removeAll { $0.hasPrefix(key + "=") }; powerQueue.append(line); powerQueueAt = Date()
        let req = powerQueue.joined(separator: "\n") + "\n"
        do { try req.write(toFile: "/var/run/claw/power.req", atomically: true, encoding: .utf8); clawLog("power: asked \(line)") }
        catch { tdpStatus.title = "Power limit: the helper isn't running (run Claw Setup or Claw Update)"; clawLog("power: \(error)") }
    }
    func readPowerStatus() {
        guard let s = try? String(contentsOfFile: "/var/run/claw-power/power.status", encoding: .utf8) else {
            tdpStatus.title = "Power limit: the helper isn't running"; return
        }
        var kv: [String: String] = [:]
        for l in s.split(separator: "\n") {
            if l.hasPrefix("unavailable:") { tdpStatus.title = "Power limit " + l; return }
            for w in l.split(separator: " ") { let p = w.split(separator: "=", maxSplits: 1); if p.count == 2 { kv[String(p[0])] = String(p[1]) } }
            if l.hasPrefix("note=") { kv["note"] = String(l.dropFirst(5)) }
            if l.hasPrefix("fan_note=") { kv["fan_note"] = String(l.dropFirst(9)) }
        }
        // what the helper holds (after a restart of this app, the menu shows the helper's choice, not its own default)
        if let c = kv["chosen_pl1"], App.tdpSteps.contains(c), c != tdpChoice { tdpChoice = c; markPower() }
        if let c = kv["chosen_mode"], App.modes.contains(where: { $0.0 == c }), c != modeChoice { modeChoice = c; markPower() }
        if let c = kv["charge"], c != chargeChoice { chargeChoice = c; markPower() }
        func list(_ k: String) -> [Int] { (kv[k] ?? "").split(separator: ",").compactMap { Int($0) } }
        var f = FanInfo()
        for i in 0..<2 { f.temps[i] = list("fan\(i + 1)_temps"); f.speeds[i] = list("fan\(i + 1)_speeds"); f.factory[i] = list("fan\(i + 1)_factory"); f.floor[i] = list("fan\(i + 1)_floor") }
        f.custom = kv["fan_custom"] == "1"; f.known = kv["fan_known"] == "1"
        f.rpm = [Int(kv["fan1_rpm"] ?? "") ?? 0, Int(kv["fan2_rpm"] ?? "") ?? 0]; f.cpu = Int(kv["cpu_temp"] ?? "") ?? -1
        f.note = kv["fan_note"] ?? ""
        fan = f
        btState = kv["bt"] ?? ""; btRetry = kv["bt_retry"] ?? ""
        if let n = kv["note"], n.hasPrefix("Bluetooth:") { btNote = n }
        var t = "Power limit now: " + (kv["pl1_now"].map { "\($0) W" } ?? "?")
        if let b = kv["pl2_now"], b != kv["pl1_now"] { t += ", short bursts up to \(b) W" }
        if kv["msr_lock"] == "1" { t += " (locked by the firmware)" }
        if let n = kv["note"] { t += ", " + n }
        if tdpStatus.title != t { tdpStatus.title = t; if let c = controls, c.window.isVisible { c.refreshPower() } }
        else if let c = controls, c.window.isVisible { c.refreshFans() }
    }
    @objc func togglePowerKey() { powerKey.enabled.toggle(); powerItem.state = powerKey.enabled ? .on : .off }
    var observer: AXObserver?
    var observedPid: pid_t = 0
    var hideWork: DispatchWorkItem?
    var hiddenByUser = false
    let defaults = UserDefaults.standard
    var autoShow: Bool {
        get { defaults.object(forKey: "autoShow") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoShow") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        keyboard = KeyboardView(frame: .zero)
        keyboard.onHide = { [weak self] in self?.hiddenByUser = true; self?.hide() }
        panel = KeyPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.96)
        panel.hasShadow = true
        panel.contentView = keyboard
        place()
        NotificationCenter.default.addObserver(self, selector: #selector(place), name: NSApplication.didChangeScreenParametersNotification, object: nil)

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.title = "⌨︎"
        let m = NSMenu()
        m.addItem(withTitle: "Show keyboard", action: #selector(showFromMenu), keyEquivalent: "").target = self
        m.addItem(withTitle: "Hide keyboard", action: #selector(hideFromMenu), keyEquivalent: "").target = self
        autoItem = m.addItem(withTitle: "Show automatically in text fields", action: #selector(toggleAuto), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = autoShow ? .on : .off
        if hotKeyCode >= 0 { m.addItem(withTitle: "Quick-settings button: press for the keyboard, hold for quick settings", action: nil, keyEquivalent: "").isEnabled = false }
        m.addItem(.separator())
        mouseItem = m.addItem(withTitle: "Controller: mouse and keyboard", action: #selector(padDesktop), keyEquivalent: "")
        mouseItem.target = self
        padItem = m.addItem(withTitle: "Controller: gamepad (for games)", action: #selector(padGamepad), keyEquivalent: "")
        padItem.target = self
        m.addItem(withTitle: "Controller: MSI desktop mode (firmware)", action: #selector(padFirmwareDesktop), keyEquivalent: "").target = self
        touchItem = m.addItem(withTitle: "Touch: drag to scroll (hold still first to drag)", action: #selector(toggleTouchScroll), keyEquivalent: "")
        touchItem.target = self; touchItem.state = touchScroll.enabled ? .on : .off
        touchScroll.start()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in   // says when the permission is missing
            guard let item = self?.touchItem else { return }
            let t = touchScroll.tapOn ? "Touch: drag to scroll (hold still first to drag)" : "Touch: drag to scroll (needs Accessibility for ClawKeyboard)"
            if item.title != t { item.title = t }
        }
        powerItem = m.addItem(withTitle: "Power button turns the screen off and on", action: #selector(togglePowerKey), keyEquivalent: "")
        powerItem.target = self; powerItem.state = powerKey.enabled ? .on : .off
        powerKey.start()
        m.addItem(withTitle: "Quick settings: screen, power, controller and lights…", action: #selector(showControls), keyEquivalent: "").target = self
        buildPowerMenu(m)
        msiItem = m.addItem(withTitle: "MSI button opens quick settings", action: #selector(toggleMsiButton), keyEquivalent: "")
        msiItem.target = self; msiItem.state = guideButton.enabled ? .on : .off
        gameOverlay.app = self
        overlayItem = m.addItem(withTitle: "Game overlay (temperature, watts, fans, battery)", action: #selector(toggleOverlay), keyEquivalent: "")
        overlayItem.target = self; overlayItem.state = gameOverlay.enabled ? .on : .off
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { gameOverlay.startIfOn() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { soundChipCheck() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { wifiCountryCheck() }
        buttonMap.app = self
        buttonMap.mouseMode = { [weak self] in self?.stickMouseOn ?? false }
        buttonMap.run = { [weak self] a, b, g, mouse in self?.runButtonAction(a, b, g, mouse) }
        guideButton.start()
        m.addItem(withTitle: "Set up buttons (View, Menu, MSI, quick settings, M1, M2)…", action: #selector(showButtons), keyEquivalent: "").target = self
        m.addItem(withTitle: "Set up M1 and M2 (back buttons)…", action: #selector(learnBackButtons), keyEquivalent: "").target = self
        backButtons.start()
        gestItem = m.addItem(withTitle: "Touch gestures (test): pinch to zoom, three fingers for Mission Control", action: #selector(toggleGestures), keyEquivalent: "")
        gestItem.target = self; gestItem.state = touchGestures.enabled ? .on : .off
        touchGestures.start()
        lockItem = m.addItem(withTitle: "Keyboard on the lock screen (Apple's Accessibility Keyboard while locked)", action: #selector(toggleLockKeyboard), keyEquivalent: "")
        lockItem.target = self; lockItem.state = lockKeyboard.enabled ? .on : .off
        lockKeyboard.start()
        m.addItem(.separator())
        m.addItem(withTitle: "Typing permission (Accessibility)…", action: #selector(openAccessibility), keyEquivalent: "").target = self
        m.addItem(withTitle: "Quit ClawKeyboard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        status.menu = m
        markPad()
        if stickMouseOn {
            if defaults.object(forKey: "pointerStarting") != nil {   // the last start with pointer mode did not get 30 s in
                defaults.removeObject(forKey: "pointerStarting")
                stickMouseOn = false
                clawLog("controller as mouse: not started (the last start with it on ended within 30 s); choose it again in the menu")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.startPointer(atLogin: true) }
            }
        }
        controls = ControlsWindow(app: self)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.controls.reapply(); screenBrightness.reapply() }   // at login
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.controls.reapply() }
        }

        let hk = registerHotKey()
        if CommandLine.arguments.contains("--test-touch") { exit(touchSelfTest()) }   // CI: touch decisions
        if CommandLine.arguments.contains("--check-hotkey") {     // CI: the hot key registers on this macOS
            print("hot key \(hotKeyCode): \(hk == noErr ? "registered" : "error \(hk)")"); exit(hk == noErr ? 0 : 1)
        }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) { waitForTrust() } else { startWatching() }
    }

    // The Claw's quick-settings button: F16 on its built-in PS/2 keyboard (as InputPlumber and hhd read it on
    // Linux). Pressing it shows or hides the keyboard. Change it with
    //   defaults write com.claw.keyboard toggleKeyCode -int <virtual key code>   (-1: off; 106 = F16)
    //   defaults write com.claw.keyboard toggleKeyModifiers -int <Carbon modifiers, e.g. 256 = command>
    var hotKeyRef: EventHotKeyRef?
    var hotKeyCode: Int { defaults.object(forKey: "toggleKeyCode") as? Int ?? kVK_F16 }
    @discardableResult func registerHotKey() -> OSStatus {
        guard hotKeyCode >= 0 else { return noErr }
        // a short press shows or hides the keyboard (on release); held 0.6 s it opens the quick settings
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        var st = InstallEventHandler(GetApplicationEventTarget(), { _, ev, data in
            let me = Unmanaged<App>.fromOpaque(data!).takeUnretainedValue()
            let pressed = GetEventKind(ev) == UInt32(kEventHotKeyPressed)
            DispatchQueue.main.async { pressed ? me.hotKeyDown() : me.hotKeyUp() }
            return noErr
        }, 2, &specs, Unmanaged.passUnretained(self).toOpaque(), nil)
        guard st == noErr else { return st }
        let mods = UInt32(defaults.object(forKey: "toggleKeyModifiers") as? Int ?? 0)
        st = RegisterEventHotKey(UInt32(hotKeyCode), mods, EventHotKeyID(signature: OSType(0x436C4B62), id: 1),
                                 GetApplicationEventTarget(), 0, &hotKeyRef)
        return st
    }
    // the quick-settings button goes through the button map: by default a press shows or hides the keyboard, a hold
    // opens the quick settings
    func hotKeyDown() { buttonMap.edge(.qs, true) }
    func hotKeyUp() { buttonMap.edge(.qs, false) }
    @objc func showButtons() { buttonsWindow.show() }
    var overlayItem: NSMenuItem!
    @objc func toggleOverlay() { gameOverlay.toggle(); overlayItem.state = gameOverlay.enabled ? .on : .off; controls?.refreshOverlay() }
    func runButtonAction(_ a: String, _ b: ClawButton, _ g: ClawGesture, _ mouse: Bool) {
        switch a {
        case "keyboard": toggleFromKey()
        case "overlay": gameOverlay.toggle(); controls?.refreshOverlay()
        case "quick": if controls.window.isVisible { controls.window.orderOut(nil) } else { showControls() }
        case "padmode": if stickMouseOn { padGamepad() } else { padDesktop() }
        case "screenshot": SysKey.combo(CGKeyCode(kVK_ANSI_3), [.maskCommand, .maskShift])
        case "volup": SysKey.media(0)
        case "voldown": SysKey.media(1)
        case "mute": SysKey.media(7)
        case "brightup": SysKey.media(2)
        case "brightdown": SysKey.media(3)
        case "playpause": SysKey.media(16)
        case "mission": SysKey.combo(CGKeyCode(kVK_UpArrow), [.maskControl])
        case "desktop": SysKey.combo(CGKeyCode(kVK_F3), [.maskCommand])
        case "appswitch": SysKey.combo(CGKeyCode(kVK_Tab), [.maskCommand])
        case "screenoff": let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["displaysleepnow"]; try? p.run()
        case "key:esc": SysKey.combo(CGKeyCode(kVK_Escape), [])
        case "key:return": SysKey.combo(CGKeyCode(kVK_Return), [])
        case "key:space": SysKey.combo(CGKeyCode(kVK_Space), [])
        case "key:tab": SysKey.combo(CGKeyCode(kVK_Tab), [])
        case "key:cmdq": SysKey.combo(CGKeyCode(kVK_ANSI_Q), [.maskCommand])
        case "key:cmdw": SysKey.combo(CGKeyCode(kVK_ANSI_W), [.maskCommand])
        case "key:fullscreen": SysKey.combo(CGKeyCode(kVK_ANSI_F), [.maskCommand, .maskControl])
        case "key:spotlight": SysKey.combo(CGKeyCode(kVK_Space), [.maskCommand])
        case "app":
            if let path = buttonMap.appPath(b, g, mouse: mouse) { NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init()) }
        default: break
        }
    }
    func toggleFromKey() {
        if panel.isVisible { hiddenByUser = true; hide() } else { hiddenByUser = false; show() }
    }

    func waitForTrust() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            if AXIsProcessTrusted() { self?.startWatching() } else { self?.waitForTrust() }
        }
    }

    func startWatching() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        if let a = NSWorkspace.shared.frontmostApplication { watch(a) }
    }

    @objc func place() {
        guard let s = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        // the whole width of the screen, at the bottom of the visible area (above the Dock when it shows); called
        // again when the screen size changes (didChangeScreenParametersNotification) and at every show
        let h = min(max(s.height * 0.40, 220), 360)
        panel.setFrame(NSRect(x: s.minX, y: s.minY, width: s.width, height: h), display: true)
    }

    func show() { hideWork?.cancel(); place(); panel.orderFrontRegardless() }
    func hide() { hideWork?.cancel(); panel.orderOut(nil); keyboard.layer_ = 0; keyboard.shift = false }
    @objc func showFromMenu() { hiddenByUser = false; show() }
    @objc func hideFromMenu() { hiddenByUser = true; hide() }
    @objc func openAccessibility() { NSWorkspace.shared.open(accessibilityPane) }
    // Mouse and keyboard: the pad stays in gamepad mode and the sticks move the pointer (StickMouse); kept across starts.
    var stickMouseOn: Bool {
        get { defaults.object(forKey: "stickMouse") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "stickMouse") }
    }
    // Mouse: ClawPad.kext's pointer mode first (a mouse made in the kernel: no permission, also in other apps'
    // full-screen windows); ClawKeyboard's own stick reader only when the kext can't (older ClawPad).
    var stickStatus = ""
    @objc func padDesktop() {
        clawpad("xinput", quiet: true)
        stickMouseOn = true; markPad()
        startPointer(atLogin: false)
    }
    func startPointer(atLogin: Bool) {
        let r = runClawpad(["pointer", "on"])
        if r.ok {
            stickMouse.stop()
            stickStatus = "Sticks move the pointer (controller driver). Left stick moves, A clicks, B right-clicks, right stick scrolls."
            clawLog("controller as mouse: ClawPad pointer mode on")
        } else {
            stickMouse.start()
            stickStatus = "The controller driver has no pointer mode (\(r.message.trimmingCharacters(in: .whitespacesAndNewlines))); ClawKeyboard reads the sticks instead."
        }
        controls?.showStickStatus(stickStatus)
        // a pointer mode that brought the Claw down must not come back by itself at the next login
        if atLogin { defaults.set(Date().timeIntervalSince1970, forKey: "pointerStarting") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.defaults.removeObject(forKey: "pointerStarting") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.checkPointerInput() }
    }
    /// says in the window why nothing moves: no driver, no packets from the pad, or packets but no stick data
    func checkPointerInput() {
        let r = runClawpad(["status"])
        let t = r.message
        func num(_ key: String) -> Int? {
            guard let range = t.range(of: key + ": ") else { return nil }
            return Int(t[range.upperBound...].prefix { $0.isNumber })
        }
        if !r.ok { stickStatus = "The controller driver is not running: the pad is not in XInput mode. Choose Gamepad, then Mouse again." }
        else if (num("ClawPadReads") ?? 0) == 0 { stickStatus = "The controller driver runs but the pad sends nothing yet. Move a stick; if this stays, send the USB report." }
        else if (num("ClawPadInputReports") ?? 0) == 0 { stickStatus = "The pad sends packets, but none with stick data (see the USB report)." }
        controls?.showStickStatus(stickStatus)
        clawLog("controller status: " + t.replacingOccurrences(of: "\n", with: " | "))
    }
    @objc func padGamepad() {
        stickMouseOn = false; stickMouse.stop(); markPad()
        _ = runClawpad(["pointer", "off"])
        clawpad("xinput", quiet: false)
        controls?.showStickStatus("Gamepad: the controller is for games.")
    }
    var controls: ControlsWindow!
    @objc func showControls() { controls.show() }
    @objc func padFirmwareDesktop() {
        stickMouseOn = false; stickMouse.stop(); markPad()
        _ = runClawpad(["pointer", "off"])
        clawpad("desktop", quiet: false)
    }
    func markPad() { mouseItem.state = stickMouseOn ? .on : .off; padItem.state = stickMouseOn ? .off : .on }
    func clawpad(_ mode: String, quiet: Bool) {
        let r = runClawpad([mode])
        if !r.ok && !quiet {
            alert("Could not switch the controller", r.message.isEmpty ? "System Settings > Privacy & Security > Input Monitoring: turn on ClawKeyboard, then try again." : r.message)
        }
    }
    func alert(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; NSApp.activate(ignoringOtherApps: true); a.runModal()
    }
    @objc func toggleAuto() { autoShow.toggle(); autoItem.state = autoShow ? .on : .off }

    @objc func appActivated(_ n: Notification) {
        if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            if frontLogged < 300 { frontLogged += 1; clawLog("front app: \(a.bundleIdentifier ?? a.localizedName ?? "?") pid \(a.processIdentifier)") }
            watch(a)
        }
    }
    var frontLogged = 0

    func watch(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != getpid(), pid != observedPid else { return }
        if let n = app.executableURL?.lastPathComponent, signInBoxOwners.contains(n) {
            clawLog("keyboard: \(n) (a sign-in box) is in front: not watched, nothing set on it"); return
        }
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode) }
        observer = nil; observedPid = pid
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)   // Electron apps
        var o: AXObserver?
        let cb: AXObserverCallback = { _, element, _, refcon in
            guard let refcon = refcon else { return }
            Unmanaged<App>.fromOpaque(refcon).takeUnretainedValue().focused(element)
        }
        guard AXObserverCreate(pid, cb, &o) == .success, let ob = o else { return }
        AXObserverAddNotification(ob, el, kAXFocusedUIElementChangedNotification as CFString, Unmanaged.passUnretained(self).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(ob), .defaultMode)
        observer = ob
        var f: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f = f {
            focused(f as! AXUIElement)
        } else { focused(nil) }
    }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    func isText(_ e: AXUIElement) -> Bool {
        var r: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r) == .success, let role = r as? String else { return false }
        if App.textRoles.contains(role) { return true }
        var settable = DarwinBoolean(false)
        if role == "AXWebArea" || role == "AXGroup",
           AXUIElementIsAttributeSettable(e, "AXSelectedTextRange" as CFString, &settable) == .success, settable.boolValue {
            return true          // contenteditable
        }
        return false
    }

    func focused(_ e: AXUIElement?) {
        guard autoShow else { return }
        if let e = e, isText(e) {
            if !hiddenByUser { show() }
        } else {
            hiddenByUser = false
            hideWork?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.panel.orderOut(nil) }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
        }
    }
}

if CommandLine.arguments.contains("--lock-keyboard-state") { print(lockKeyboard.state()); exit(0) }   // CI and the report
if CommandLine.arguments.contains("--lock-keyboard-only") {   // CI: only the lock-screen part, without the panel and the controller
    lockKeyboard.start(); print("watching: \(lockKeyboard.state())"); fflush(stdout); RunLoop.main.run()
}
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
