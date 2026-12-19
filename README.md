# iphone-hid

Control your own iPhones from a Mac. Claude Code sees the screen, reads the text, taps, swipes, types and opens apps.
No jailbreak, no Developer Mode, no extra hardware.

To the iPhone, the Mac looks like an ordinary Bluetooth keyboard and mouse. The screen comes over the USB cable, and the Mac
reads the text on it locally.

## Install

Open Claude Code and paste:

> Install https://github.com/maksvibecodes/iphone-hid for me: clone it, read CLAUDE.md and docs/SETUP.md, and walk me through the setup to the end.

Claude does the work on the Mac. You do the steps only a person can:

1. **On the phone:** unlock it, tap Trust and enter its passcode.
2. **On the phone:** turn on AssistiveTouch (Settings > Accessibility > Touch > AssistiveTouch).
3. **On the Mac:** allow Bluetooth and Camera for "iPhone HID". Camera is how macOS labels the iPhone's screen over USB; the
   Mac's own camera is not used.
4. **On the phone:** pick this Mac once in Settings > Bluetooth.

Without Claude Code, follow [docs/SETUP.md](docs/SETUP.md) yourself.

## Requirements

- A Mac with macOS 15 or newer, [Homebrew](https://brew.sh) and the Command Line Tools (`xcode-select --install`).
- An iPhone and a USB cable that carries data. Tested on iOS 16 and 26. On iOS 18 the screen and keyboard work; taps are
  not confirmed yet.
- Several phones at once work too, tested with up to five. Give them different names (Settings > General > About > Name).

If your personal iPhone is ever plugged into the same Mac, tell Claude at the start. It goes on a deny list, and the tool
never touches it.

## Use

Ask Claude Code in this folder, for example: "open Settings on a1 and tell me the iOS version". Or use the terminal:

```bash
./iphone doctor                         # what works and what to do next
./iphone a1 connect                     # connect to the phone named a1
./iphone a1 ocr                         # text on the screen
./iphone a1 tap --text General          # tap a text
./iphone a1 do open:Settings "wait:General" "at:General"
./iphone help                           # every command
```

## Good to know

- **Your data stays on the Mac.** Phone names, screenshots and the log live in `~/Library/Application Support/iphone-hid`, not
  in this repo. The tool itself sends nothing to the internet, but what Claude reads from the screen becomes part of its
  conversation.
- **A connected phone does not auto-lock.** When you are done: `./iphone daemon stop`.
- **It relies on private macOS APIs** for Bluetooth, so a macOS update can break it.
- **App rules apply.** Many social networks forbid automation and may block an account for it.
