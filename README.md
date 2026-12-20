# WinIME

A small menu-bar app that brings Windows-style IME switching to the Mac.
It is for people who move between Mac and Windows and are bothered by the different keys for switching Japanese input.

| Key | Action |
|---|---|
| Hankaku/Zenkaku (半角/全角, Windows JIS keyboard) | Toggle Japanese input on/off |
| Muhenkan (無変換) | Japanese input off (Eisu / 英数) |
| Henkan (変換) | Japanese input on (Kana / かな) |
| Eisu / Kana (Mac built-in JIS) | Unchanged (macOS default) |

- Nothing happens when these keys are pressed together with Cmd, Ctrl or Option (Cmd+` window cycling and similar shortcuts keep working).
- Switching works by sending the standard macOS Eisu and Kana keys, so it works with both Kotoeri (the built-in macOS Japanese input) and Google Japanese Input.
- The menu bar shows the current state as a keycap icon: かな (Japanese on) or 英数 (off).

## Requirements

- macOS 13 or later (Apple Silicon)
- Xcode or the Command Line Tools (Swift compiler)

## Build and install

```sh
git clone https://github.com/Nakanokappei/WinIME.git
cd WinIME
./build.sh
open ~/Applications/WinIME.app
```

`build.sh` installs the app at `~/Applications/WinIME.app`. It signs with the first "Developer ID Application" or "Apple Development" certificate in your keychain, or with the identity named in `WINIME_SIGN_IDENTITY` (e.g. `WINIME_SIGN_IDENTITY="My Cert" ./build.sh`). Without one it falls back to ad-hoc signing.

## Permissions on first launch

In System Settings → Privacy & Security, allow WinIME the following two permissions.
The menu has items that open each settings pane.

- **Accessibility**: to intercept the Hankaku/Zenkaku key
- **Input Monitoring**: to read the Muhenkan and Henkan keys (on many Windows keyboards macOS does not treat these keys as ordinary keys, so WinIME reads them at the HID level)

Some keyboards send Muhenkan and Henkan as the standard Eisu and Kana keys instead. On those, macOS already switches input with them, with or without WinIME. Turn on キー確認モード (Key Inspect Mode) and press the key to see which your keyboard sends: `HID 0x8B` / `HID 0x8A` means WinIME handles it; キーコード 102 / 104 means macOS does.

Once allowed, WinIME becomes active within a few seconds and the menu shows 権限：OK (Permissions: OK).
With a certificate signature the permissions stay valid across rebuilds. With ad-hoc signing every rebuild invalidates them: remove WinIME from the Accessibility list with "−" and add it again (turning it off and on is not always enough).

To start WinIME automatically at login, turn on ログイン時に起動 (Launch at Login) in the menu.

## If the Hankaku/Zenkaku key does not work

Turn on キー確認モード (Key Inspect Mode) in the menu and press the Hankaku/Zenkaku key; its key code is shown.
The defaults are 50 and 10. If you see a different number, set it as follows and restart WinIME.

```sh
defaults write local.kappei.WinIME toggleKeyCodes -array 50 10 <the number shown>
```

## How it works

- A `CGEventTap` catches the Hankaku/Zenkaku key (by virtual key code), swallows the input and replaces it with a toggle.
- `IOHIDManager` reads Muhenkan (HID 0x8B) and Henkan (HID 0x8A) on keyboards that send them that way.
- Japanese input is considered on when the current input source cannot type ASCII; WinIME then sends the Eisu (102) or Kana (104) key.

## License

MIT
