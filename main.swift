// WinIME — Windows風のIME切り替えをMacで再現する常駐アプリ
//
//  ・半角/全角キー        → 日本語入力のオン/オフをトグル
//  ・無変換キー           → 日本語入力オフ（英数）
//  ・変換キー             → 日本語入力オン（かな）
//
// 切り替えは macOS 標準の「英数」「かな」キーを合成して送るので、
// ことえり（macOS標準の日本語入力）でも Google日本語入力 でも動きます。

import Cocoa
import Carbon
import IOKit.hid
import ServiceManagement

// MARK: - 定数

private let kVK_Eisu: CGKeyCode = 102            // 英数
private let kVK_Kana: CGKeyCode = 104            // かな
private let kSyntheticMarker: Int64 = 0x5749_4D45 // "WIME" 自分が送ったイベントの目印

// HID Keyboard usage（Windows用JISキーボード）
private let kUsageHankakuZenkaku: UInt32 = 0x35  // 半角/全角（USの ` と同じ位置）
private let kUsageHenkan: UInt32 = 0x8A          // 変換 (International4)
private let kUsageMuhenkan: UInt32 = 0x8B        // 無変換 (International5)

// 半角/全角キーとして扱う仮想キーコード（defaults で変更可）
private let kDefaultToggleKeyCodes: [Int] = [50, 10]

enum IMEAction { case toggle, on, off }

// MARK: - 入力ソース操作

enum InputSwitcher {
    /// 現在、日本語（かな）入力中か。ASCII入力できない入力ソースを「日本語オン」とみなす。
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

// MARK: - アプリ本体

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

    // メニュー項目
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

        // 権限ダイアログを一度だけ出す
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }

        startHooks()
        // 権限が後から付与されたときのために再試行する
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.startHooks()
        }
    }

    // MARK: フック開始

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
        else { return } // アクセシビリティ未許可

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

    // MARK: キー処理（仮想キーコード：半角/全角）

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

        // Cmd / Ctrl / Option と一緒に押したときはそのまま通す（Cmd+` のウインドウ切替など）
        let mods: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
        if !event.flags.intersection(mods).isEmpty { return Unmanaged.passUnretained(event) }

        if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            DispatchQueue.main.async { InputSwitcher.perform(.toggle) }
        }
        return nil // 文字（` など）は入力させない
    }

    // MARK: キー処理（HID：無変換・変換）
    // macOS は Windows用キーボードの無変換・変換キーを通常のキーとして扱わないため、HIDレベルで拾う。

    private func handleHID(_ value: IOHIDValue) {
        let elem = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(elem) == UInt32(kHIDPage_KeyboardOrKeypad),
              IOHIDValueGetIntegerValue(value) != 0 else { return }
        let usage = IOHIDElementGetUsage(elem)
        guard usage >= 0x04 && usage <= 0xE7 else { return } // 通常キーの範囲のみ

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

    // MARK: メニュー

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

    private func updateMenu() {
        let on = InputSwitcher.isJapaneseOn()
        statusItem.button?.title = enabled ? (on ? "あ" : "A") : "—"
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

// MARK: - 起動

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
