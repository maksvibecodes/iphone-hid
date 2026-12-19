# Setup, step by step (for Claude Code)

You do everything on the Mac; the owner does what only a person can (marked **Owner**). Give the owner one step at a time,
in their language, and wait for their answer. After each step run `./iphone doctor`: its last line names the next thing to
do. Every step is safe to repeat.

## 1. Ask first
- Which phones should be driven, and what to call each one (short names: `a1`, `test`).
- Will a personal iPhone ever be plugged into this Mac? If yes, do step 3's `deny` for it before registering anything.

## 2. Install
Clone into a permanent folder (not Downloads or a temp folder: the daemon runs from there), then:

```bash
./setup.sh
```

If it stops, it says what is missing. `xcode-select --install` opens a window the **Owner** has to confirm. Homebrew's
installer needs the owner's password, so the **Owner** runs it.

## 3. Register the phones
**Owner:** plug one phone in by USB, unlock it, tap **Trust**, enter the passcode on the phone.

```bash
./iphone phones                 # what is on USB
./iphone deny UDID personal     # only for a personal phone, first
./iphone add a1                 # a1 = the name; add the UDID when several new phones are plugged in
```

Repeat for each phone. If several phones have the same name in `./iphone phones`, ask the owner to rename them
(Settings > General > About > Name): macOS matches screens to phones by that name.

## 4. Start the daemon
Tell the owner first: macOS will ask twice, for **Bluetooth** and for **Camera**, in the name of "iPhone HID". Camera is how
macOS labels the iPhone's screen over USB; the Mac's own camera is not used.

```bash
./iphone daemon start
```

**Owner:** Allow both. If one was refused: System Settings > Privacy & Security > Bluetooth (or Camera) > iPhone HID on,
then `./iphone daemon restart`.

Check the screen: `./iphone a1 ocr` must print the text on the phone (unlocked, screen on).

## 5. Pair over Bluetooth, once per phone
**Owner:** on the phone, Settings > Accessibility > Touch > AssistiveTouch > on. Without it iOS shows no pointer and
ignores clicks.

```bash
./iphone discoverable on
```

**Owner:** on the phone, Settings > Bluetooth, wait for this Mac under "Other Devices", tap it, confirm.

```bash
./iphone discoverable off
./iphone doctor                 # "a1 Bluetooth link" must be ✓
```

- The Mac is not in the list: turn Bluetooth off and on on the phone, keep that screen open, wait 30 s.
- The Mac is in the list as "Not Connected": run `./iphone a1 connect`, or tap it again on the phone.
- The phone is already paired with this Mac and the link does not come up: Forget This Device on the phone, pair again.

## 6. Pointer (iOS 16 and older only)
These versions ignore absolute pointer positions, so the pointer has to be measured once. The phone stays still, upright
or flat, with the Home screen showing.

```bash
./iphone a1 home
./iphone a1 calibrate           # ~2 minutes; check_error_pt in the answer should be within about 7
```

After the phone was turned or moved: `./iphone a1 pointer-check`.

## 7. Prove it works
```bash
./iphone a1 do connect open:Settings "wait:General@8" "at:General" "wait:About@8" shot:proof
```

Look at the screenshot it names and show the owner the result. If a tap misses, see "Pointer" in `NOTES.md`.
For more phones: `.venv/bin/python smoke.py --rounds 1` runs a harmless job on all of them at once.

## 8. Optional: start at login
Ask the owner. `./iphone daemon install` (undo: `./iphone daemon uninstall`). Phones are still linked only by `connect`.

## Remove everything
`./iphone daemon uninstall`, `./iphone daemon stop`, delete this folder and
`~/Library/Application Support/iphone-hid`. **Owner:** forget the Mac in each phone's Bluetooth settings, AssistiveTouch off.
