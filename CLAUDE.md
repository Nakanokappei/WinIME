# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

WinIME is a macOS menu-bar app (no Dock icon, `LSUIElement`) that reproduces Windows-style IME switching on a Mac with a Windows JIS keyboard:

| Key | Action |
|---|---|
| 半角/全角 (Hankaku/Zenkaku) | Toggle Japanese input on/off |
| 無変換 (Muhenkan) | Japanese input off (英数 / Eisu) |
| 変換 (Henkan) | Japanese input on (かな / Kana) |

Keys pressed together with Cmd / Ctrl / Option pass through untouched (so Cmd+` window cycling still works).

## Build and run

There is no Xcode project, Swift package, test suite or linter. The whole app is `main.swift`, compiled directly with `swiftc`.

```bash
dot_clean .        # the repo lives on a shared SSD that collects AppleDouble ._ files; they break code signing
./build.sh         # builds build/WinIME.app, signs it, kills the running copy, installs to ~/Applications
open ~/Applications/WinIME.app
```

- Target is fixed to `arm64-apple-macos13` in `build.sh`; `LSMinimumSystemVersion` in `Info.plist` must stay in step with it.
- `build.sh` signs with `$WINIME_SIGN_IDENTITY`, else the first "Developer ID Application" / "Apple Development" identity in the keychain, else ad-hoc. A certificate signature keeps the designated requirement (certificate + identifier) the same across builds, so the Accessibility / Input Monitoring grants survive rebuilds. An ad-hoc signature's requirement is its cdhash, which changes every build: macOS then silently stops honouring the grants, and on 2026-12-20 toggling WinIME off and on was not enough — it had to be removed with "−" and added again. Switching from ad-hoc to a certificate also needs this one re-grant. `codesign -d -r- ~/Applications/WinIME.app` shows which requirement a build carries.
- Verification is manual: run the app, press the keys, and watch the menu-bar icon (a かな keycap when Japanese input is on, an 英数 keycap when off, — while paused). The menu's キー確認モード (key inspect mode) shows the last virtual key code or HID usage seen.

## Architecture

Two independent input paths, both feeding `InputSwitcher.perform(_:)`:

1. **CGEventTap (virtual key codes)** — catches 半角/全角. On Windows JIS keyboards macOS reports it as key code 50 (the US ` key) or 10; the set is read from `UserDefaults` key `toggleKeyCodes` (domain `local.kappei.WinIME`) and defaults to `[50, 10]`. The tap swallows the event (returns `nil`) so no ` character is typed. Needs **Accessibility** permission.
2. **IOHIDManager (HID usages)** — catches 無変換 (0x8B) and 変換 (0x8A). macOS does not turn these keys on a Windows keyboard into ordinary key events, so they never reach the event tap and must be read at the HID level. This path only observes; it cannot swallow. Needs **Input Monitoring** permission.

Switching never calls input-source APIs directly. `InputSwitcher` synthesises the Mac JIS 英数 (102) / かな (104) keys, which is why it works with both Kotoeri and Google Japanese Input. Synthetic events are tagged with `eventSourceUserData = kSyntheticMarker` ("WIME") so the event tap lets its own output through instead of re-processing it.

"Japanese on" is defined as "the current keyboard input source is not ASCII-capable" (`kTISPropertyInputSourceIsASCIICapable`). The menu-bar title is refreshed from the distributed notification `kTISNotifySelectedKeyboardInputSourceChanged`.

Permissions may be granted after launch, so `startHooks()` retries every 2 seconds until both the tap and the HID manager exist. The tap is re-enabled when macOS disables it (`tapDisabledByTimeout` / `tapDisabledByUserInput`).

Launch at login uses `SMAppService.mainApp`.

Not every Windows JIS keyboard sends Muhenkan / Henkan as HID 0x8B / 0x8A. On the keyboard tested on 2026-12-20 (via a USB receiver), they arrived as ordinary virtual key codes 102 (Eisu) and 104 (Kana), so macOS handled them natively and the HID path never fired. Use the menu's キー確認モード (Key Inspect Mode) to tell which a keyboard sends.

## Mac App Store feasibility (sandbox prototype, 2026-12-20)

The app is not sandboxed today. A prototype built from `main.swift` with `com.apple.security.app-sandbox` (ad-hoc signed, macOS 26.6) showed:

| Feature | In the sandbox |
|---|---|
| Swallowing 半角/全角 with a `.defaultTap` event tap (Accessibility) | Works |
| Posting Eisu / Kana with `CGEvent.post` | Works |
| `IOHIDManagerOpen` on keyboards (Input Monitoring) | Fails with `0xE00002E2` (not permitted) unless `com.apple.security.device.usb` and `com.apple.security.device.bluetooth` are also set; with them it opens |
| Receiving HID 0x8B / 0x8A values | Unverified: the test keyboard does not send them |

Still open: whether App Review accepts an app that uses Accessibility to intercept keys, and HID value delivery on a keyboard that really sends 0x8B / 0x8A. Store distribution would also need an Apple Distribution signature and a reverse-DNS bundle identifier in place of `local.kappei.WinIME`.

Testing notes: every re-sign of an ad-hoc build invalidates its Accessibility / Input Monitoring grants. `tccutil reset <service> <bundle id>` (services `Accessibility`, `ListenEvent`, `PostEvent`) only works once Launch Services knows the bundle, so launch it from `~/Applications` first; apps under `/private/tmp` could not be dragged into the System Settings lists. A sandboxed app's `NSHomeDirectory()` is its container (`~/Library/Containers/<bundle id>/Data`), and macOS refuses to move that container from the command line.

## Repository conventions

- This is a **public** GitHub repository: code comments, docs and commit messages committed here should be in English (`Area: what changed`; Japanese UI labels may be added in parentheses). The menu labels in `main.swift` stay Japanese because they are UI text for Japanese users.
- Bundle identifier `local.kappei.WinIME` appears in `Info.plist`, `build.sh` (codesign `--identifier`) and the README's `defaults write` example; change all three together.
- Menu item labels are Japanese UI strings; when renaming an action, keep handler names aligned with the UI wording.
