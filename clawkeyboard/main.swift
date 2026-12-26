// ClawKeyboard: an on-screen keyboard for touchscreen Macs (MSI Claw). It floats above every app without taking focus,
// types into the focused app with synthesized key events, and shows itself when a text field gets focus (Accessibility
// API). Needs Accessibility permission (System Settings > Privacy & Security > Accessibility).
import AppKit
import ApplicationServices
import Carbon.HIToolbox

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

final class App: NSObject, NSApplicationDelegate {
    var panel: KeyPanel!
    var keyboard: KeyboardView!
    var status: NSStatusItem!
    var autoItem: NSMenuItem!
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
        m.addItem(withTitle: "Controller: mouse and keyboard", action: #selector(padDesktop), keyEquivalent: "").target = self
        m.addItem(withTitle: "Controller: gamepad (for games)", action: #selector(padGamepad), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Typing permission (Accessibility)…", action: #selector(openAccessibility), keyEquivalent: "").target = self
        m.addItem(withTitle: "Quit ClawKeyboard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        status.menu = m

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
        let w = min(s.width, 1180), h = min(max(s.height * 0.40, 220), 360)
        panel.setFrame(NSRect(x: s.midX - w / 2, y: s.minY, width: w, height: h), display: true)
    }

    func show() { hideWork?.cancel(); place(); panel.orderFrontRegardless() }
    func hide() { hideWork?.cancel(); panel.orderOut(nil); keyboard.layer_ = 0; keyboard.shift = false }
    @objc func showFromMenu() { hiddenByUser = false; show() }
    @objc func hideFromMenu() { hiddenByUser = true; hide() }
    // The controller's firmware mode, through /usr/local/bin/clawpad (claw-wujie-gfx.sh installs it). The first switch
    // asks for Input Monitoring for ClawKeyboard; the controller reconnects after each switch.
    @objc func openAccessibility() { NSWorkspace.shared.open(accessibilityPane) }
    @objc func padDesktop() { clawpad("desktop") }
    @objc func padGamepad() { clawpad("xinput") }
    func clawpad(_ mode: String) {
        let tool = "/usr/local/bin/clawpad"
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            alert("clawpad is not installed", "Double-click \"Claw Setup\" on CLAWMAC once; it installs the controller tool."); return
        }
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = [mode]
        let err = Pipe(); p.standardError = err; p.standardOutput = Pipe()
        do { try p.run() } catch { alert("Could not switch the controller", "\(error)"); return }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            alert("Could not switch the controller", msg.isEmpty ? "System Settings > Privacy & Security > Input Monitoring: turn on ClawKeyboard, then try again." : msg)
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
