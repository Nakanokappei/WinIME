// WinIME — a resident menu-bar app that brings Windows-style IME switching to the Mac
//
//  - Hankaku/Zenkaku key → toggle Japanese input on/off
//  - Muhenkan key        → Japanese input off (Eisu)
//  - Henkan key          → Japanese input on (Kana)
//
// Switching works by synthesizing the standard macOS Eisu and Kana keys,
// so it works with both Kotoeri (the built-in Japanese input) and Google Japanese Input.

import Cocoa
import Carbon
import IOKit.hid
import ServiceManagement

// MARK: - Constants

private let kVK_Eisu: CGKeyCode = 102            // Eisu
private let kVK_Kana: CGKeyCode = 104            // Kana
private let kSyntheticMarker: Int64 = 0x5749_4D45 // "WIME": marks events we posted ourselves

// HID keyboard usages (Windows JIS keyboard)
private let kUsageHankakuZenkaku: UInt32 = 0x35  // Hankaku/Zenkaku (same position as ` on US layouts)
private let kUsageHenkan: UInt32 = 0x8A          // Henkan (International4)
private let kUsageMuhenkan: UInt32 = 0x8B        // Muhenkan (International5)

// Virtual key codes treated as Hankaku/Zenkaku (overridable via defaults)
private let kDefaultToggleKeyCodes: [Int] = [50, 10]

enum IMEAction { case toggle, on, off }

// MARK: - Input source switching

enum InputSwitcher {
    /// Whether Japanese (kana) input is currently on. An input source that cannot type ASCII counts as "Japanese on".
    static func isJapaneseOn() -> Bool {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsASCIICapable)
        else { return false }
        let ascii = Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue()
        return !CFBooleanGetValue(ascii)
    }

    static func perform(_ action: IMEAction) {
        switch action {
        case .on: postKey(kVK_Kana)
        case .off: postKey(kVK_Eisu)
        case .toggle: postKey(isJapaneseOn() ? kVK_Eisu : kVK_Kana)
        }
    }

    private static func postKey(_ code: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            e.flags = []
            e.setIntegerValueField(.eventSourceUserData, value: kSyntheticMarker)
            e.post(tap: .cghidEventTap)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var eventTap: CFMachPort?
    private var hidManager: IOHIDManager?
    private var retryTimer: Timer?

    private var enabled = true
    private var inspectMode = false
    private var lastSeen = "—"

    private let defaults = UserDefaults.standard
    private var toggleKeyCodes: Set<Int> {
        Set((defaults.array(forKey: "toggleKeyCodes") as? [Int]) ?? kDefaultToggleKeyCodes)
    }

    // Menu items
    private let stateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let permItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let enableItem = NSMenuItem(title: "有効", action: #selector(toggleEnabled), keyEquivalent: "")
    private let inspectItem = NSMenuItem(title: "キー確認モード", action: #selector(toggleInspect), keyEquivalent: "")
    private let lastKeyItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "ログイン時に起動", action: #selector(toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenu()

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(inputSourceChanged),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, suspensionBehavior: .deliverImmediately)

        // Show the permission prompts once
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }

        startHooks()
        // Retry in case permissions are granted later
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.startHooks()
        }
    }

    // MARK: Starting the hooks

    private func startHooks() {
        if eventTap == nil { startEventTap() }
        if hidManager == nil { startHID() }
        updateMenu()
        if eventTap != nil && hidManager != nil {
            retryTimer?.invalidate()
            retryTimer = nil
        }
    }

    private func startEventTap() {
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon in
                let me = Unmanaged<AppDelegate>.fromOpaque(refcon!).takeUnretainedValue()
                return me.handle(type: type, event: event)
            },
            userInfo: refcon)
        else { return } // Accessibility not granted

        let rl = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), rl, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
    }

    private func startHID() {
        guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else { return }
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
            kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Keyboard,
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(mgr, { ctx, _, _, value in
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            me.handleHID(value)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        guard IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return }
        hidManager = mgr
    }

    // MARK: Key handling (virtual key codes: Hankaku/Zenkaku)

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == kSyntheticMarker {
            return Unmanaged.passUnretained(event)
        }

        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        if inspectMode && type == .keyDown {
            DispatchQueue.main.async { self.lastSeen = "キーコード \(code)"; self.updateMenu() }
        }
        guard enabled, toggleKeyCodes.contains(code) else { return Unmanaged.passUnretained(event) }

        // Pass through when pressed with Cmd / Ctrl / Option (e.g. Cmd+` window cycling)
        let mods: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
        if !event.flags.intersection(mods).isEmpty { return Unmanaged.passUnretained(event) }

        if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            DispatchQueue.main.async { InputSwitcher.perform(.toggle) }
        }
        return nil // Do not let the character (` etc.) be typed
    }

    // MARK: Key handling (HID: Muhenkan / Henkan)
    // macOS does not treat the Muhenkan / Henkan keys on a Windows keyboard as ordinary keys, so read them at the HID level.

    private func handleHID(_ value: IOHIDValue) {
        let elem = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(elem) == UInt32(kHIDPage_KeyboardOrKeypad),
              IOHIDValueGetIntegerValue(value) != 0 else { return }
        let usage = IOHIDElementGetUsage(elem)
        guard usage >= 0x04 && usage <= 0xE7 else { return } // Ordinary key range only

        if inspectMode {
            lastSeen = String(format: "HID 0x%02X", usage)
            updateMenu()
        }
        guard enabled else { return }
        let mods = NSEvent.modifierFlags.intersection([.command, .control, .option, .shift])
        guard mods.isEmpty else { return }

        switch usage {
        case kUsageMuhenkan: InputSwitcher.perform(.off)
        case kUsageHenkan: InputSwitcher.perform(.on)
        default: break
        }
    }

    // MARK: Menu

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        stateItem.isEnabled = false
        permItem.isEnabled = false
        lastKeyItem.isEnabled = false
        for item in [enableItem, inspectItem, loginItem] { item.target = self }

        menu.addItem(stateItem)
        menu.addItem(permItem)
        menu.addItem(.separator())
        menu.addItem(enableItem)
        menu.addItem(inspectItem)
        menu.addItem(lastKeyItem)
        menu.addItem(.separator())
        let acc = NSMenuItem(title: "アクセシビリティ設定を開く…", action: #selector(openAccessibility), keyEquivalent: "")
        acc.target = self
        menu.addItem(acc)
        let mon = NSMenuItem(title: "入力監視設定を開く…", action: #selector(openInputMonitoring), keyEquivalent: "")
        mon.target = self
        menu.addItem(mon)
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "WinIMEを終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        updateMenu()
    }

    /// Menu-bar icons drawn like the Mac JIS 英数 (Eisu) / かな (Kana) keycaps,
    /// so the current mode reads as "the key you would press to get here".
    private let eisuKeyIcon = AppDelegate.keycapIcon(label: "英数")
    private let kanaKeyIcon = AppDelegate.keycapIcon(label: "かな")

    /// Draws a keycap: a rounded-rectangle outline with the key's label centred inside.
    /// It is a template image so macOS tints it for light / dark menu bars.
    private static func keycapIcon(label: String) -> NSImage {
        let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let heightPt: CGFloat = 16
        let size = NSSize(width: ceil(textSize.width) + 8, height: heightPt)
        let image = NSImage(size: size, flipped: false) { rect in
            let cap = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: 3, yRadius: 3)
            cap.lineWidth = 1.5
            NSColor.black.setStroke()
            cap.stroke()
            let origin = NSPoint(x: (rect.width - textSize.width) / 2,
                                 y: (rect.height - textSize.height) / 2)
            (label as NSString).draw(at: origin, withAttributes: attrs)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func updateMenu() {
        let on = InputSwitcher.isJapaneseOn()
        // While paused, show a plain dash instead of a keycap so the stopped state stands out.
        statusItem.button?.image = enabled ? (on ? kanaKeyIcon : eisuKeyIcon) : nil
        statusItem.button?.title = enabled ? "" : "—"
        statusItem.button?.toolTip = "WinIME"
        stateItem.title = enabled ? "現在：\(on ? "日本語入力 オン" : "日本語入力 オフ")" : "現在：一時停止中"

        var missing: [String] = []
        if eventTap == nil { missing.append("アクセシビリティ") }
        if hidManager == nil { missing.append("入力監視") }
        permItem.title = missing.isEmpty ? "権限：OK" : "未許可：" + missing.joined(separator: "・")

        enableItem.state = enabled ? .on : .off
        inspectItem.state = inspectMode ? .on : .off
        lastKeyItem.isHidden = !inspectMode
        lastKeyItem.title = "  最後に押したキー：\(lastSeen)"
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func inputSourceChanged() { DispatchQueue.main.async { self.updateMenu() } }
    @objc private func toggleEnabled() { enabled.toggle(); updateMenu() }
    @objc private func toggleInspect() { inspectMode.toggle(); lastSeen = "—"; updateMenu() }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSLog("WinIME login item error: \(error)")
        }
        updateMenu()
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openInputMonitoring() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }
}

// MARK: - Launch

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
