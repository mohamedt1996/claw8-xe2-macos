// ClawKeyboard: an on-screen keyboard for touchscreen Macs (MSI Claw). It floats above every app without taking focus,
// types into the focused app with synthesized key events, and shows itself when a text field gets focus (Accessibility
// API). Needs Accessibility permission (System Settings > Privacy & Security > Accessibility).
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import IOKit.hid
import IOKit.pwr_mgt
import Darwin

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
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let text = "\(f.string(from: Date())) \(line)\n"
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); try? h.close() }
    else { try? text.write(to: logURL, atomically: true, encoding: .utf8) }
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

// MARK: controller and lights window (big touch targets)
// Lights: the rings around both sticks and the light under A B X Y, through `clawpad light` (the controller's working
// memory only; MSI's own setting comes back in Windows and at the next power-on). The choice is set again when
// ClawKeyboard starts (at login) and after sleep.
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

    var effect: String { get { defaults.string(forKey: "lightEffect") ?? "solid" } set { defaults.set(newValue, forKey: "lightEffect") } }
    var ring: String { get { defaults.string(forKey: "lightRings") ?? "FFFFFF" } set { defaults.set(newValue, forKey: "lightRings") } }
    var buttons: String { get { defaults.string(forKey: "lightButtons") ?? "FFFFFF" } set { defaults.set(newValue, forKey: "lightButtons") } }
    var bright: Int { get { defaults.object(forKey: "lightBrightness") as? Int ?? 80 } set { defaults.set(newValue, forKey: "lightBrightness") } }
    var spd: Int { get { defaults.object(forKey: "lightSpeed") as? Int ?? 10 } set { defaults.set(newValue, forKey: "lightSpeed") } }
    var chosen: Bool { get { defaults.bool(forKey: "lightChosen") } set { defaults.set(newValue, forKey: "lightChosen") } }

    init(app: App) {
        self.app = app
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 650), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Screen, controller and lights"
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
        v.addArrangedSubview(label("Controller"))
        mouseButton = big("Mouse (left stick, A click, B right click)", #selector(mouseMode))
        padButton = big("Gamepad (games)", #selector(gamepadMode))
        let r0 = row([mouseButton, padButton]); v.addArrangedSubview(r0)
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
        for sub in v.arrangedSubviews where sub !== status {
            sub.translatesAutoresizingMaskIntoConstraints = false
            sub.widthAnchor.constraint(equalTo: v.widthAnchor, constant: -36).isActive = true
        }
        window.contentView = v
    }

    func show() {
        refreshMode()
        screen.doubleValue = screenBrightness.level * 100
        window.center(); NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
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
        if hotKeyCode >= 0 { m.addItem(withTitle: "Quick-settings button shows or hides it", action: nil, keyEquivalent: "").isEnabled = false }
        m.addItem(.separator())
        mouseItem = m.addItem(withTitle: "Controller: mouse and keyboard", action: #selector(padDesktop), keyEquivalent: "")
        mouseItem.target = self
        padItem = m.addItem(withTitle: "Controller: gamepad (for games)", action: #selector(padGamepad), keyEquivalent: "")
        padItem.target = self
        m.addItem(withTitle: "Controller: MSI desktop mode (firmware)", action: #selector(padFirmwareDesktop), keyEquivalent: "").target = self
        powerItem = m.addItem(withTitle: "Power button turns the screen off and on", action: #selector(togglePowerKey), keyEquivalent: "")
        powerItem.target = self; powerItem.state = powerKey.enabled ? .on : .off
        powerKey.start()
        m.addItem(withTitle: "Screen brightness, controller and lights…", action: #selector(showControls), keyEquivalent: "").target = self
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
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var st = InstallEventHandler(GetApplicationEventTarget(), { _, _, data in
            let me = Unmanaged<App>.fromOpaque(data!).takeUnretainedValue()
            DispatchQueue.main.async { me.toggleFromKey() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        guard st == noErr else { return st }
        let mods = UInt32(defaults.object(forKey: "toggleKeyModifiers") as? Int ?? 0)
        st = RegisterEventHotKey(UInt32(hotKeyCode), mods, EventHotKeyID(signature: OSType(0x436C4B62), id: 1),
                                 GetApplicationEventTarget(), 0, &hotKeyRef)
        return st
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
        if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { watch(a) }
    }

    func watch(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != getpid(), pid != observedPid else { return }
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

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
