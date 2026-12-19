# How real phones behave

Learned on an iPhone X (iOS 16), XR (iOS 18) and 11 Pro (iOS 26). Read before writing a new flow.

## Screen
- The first screenshot after a pause takes 1-5 s: capture starts on demand. Text takes 0.1-0.7 s; the first OCR after a
  macOS update up to 45 s.
- A locked or sleeping phone gives no frame. A linked phone stays awake: the daemon presses Control every 20 s.
- While the Mac reads the screen, iOS shows 9:41 in the status bar and apps can tell that the screen is being recorded.
- OCR reads English by default. Other languages: `./iphone a1 ocr --langs en-US,uk-UA`; for `do`, set
  `IPHONE_HID_LANGS=en-US,uk-UA`.
- OCR merges neighbours on one line ("Following For You") and misses icons without text. For icons use `shot` and a position.
- Several phones with the same name: `./iphone a1 bindcap` finds the right screen by opening and closing Spotlight on it.
  Before anything that matters, check on the screen itself which phone or account this is.
- If reading stops with "OCR hung" or "OCR failed", run `./iphone daemon restart`. When the GPU cannot load the model, the
  daemon moves to the CPU by itself (`./iphone doctor` shows which one it uses).

## Keyboard
- The most reliable input. `open:App` goes through Spotlight and checks that the app is the top hit.
- Only characters of a US keyboard; everything else is skipped and reported in `skipped`. For other alphabets or emoji,
  put the text on the clipboard (a note or page opened on the phone), then `key:cmd+a`, `key:cmd+c`, `key:cmd+v`.
- iOS autocorrect changes words. Read the field back after typing, and turn autocorrect off if the owner agrees.
- Long texts typed at once can lose characters. Type in pieces and check.
- `cmd+h` Home, `cmd+space` Spotlight, `cmd+l` address bar in Safari, `space` scrolls a page.

## Pointer
- iOS 26 takes absolute positions: a tap is one quick move. iOS 16 and older need `calibrate`, and a tap takes 1.5-4 s.
- iOS 18: keyboard and screen work, but taps were not confirmed. If they miss there, try `./iphone a1 calibrate` (it
  switches the phone to relative moves), or `./iphone a1 pointer abs` to go back.
- Still screens: `at:Text` or `xt:x,y` (looks at the cursor, corrects, then clicks). Over video the cursor cannot be seen:
  use `mv`, look at a screenshot, correct with `rl`, then `clk`.
- If `move` lands short or long by the same share every time, put `sc:1.02,1.15` (x, y) first in the chain.
- If swipes go sideways, the phone was turned: `pointer-check` on the Home screen. If it finds nothing (dark wallpaper), try
  `do rot:0 mv:0.5,0.3 shot:r`, then 90, 180, 270, and keep the one that lands.
- After a pause the first click may only wake the pointer. Move a little before clicking.
- On iOS 16 alert buttons sometimes ignore a click but take a short slide across the button (`sw:`).
- Two clicks on a video within a second are a double tap, which is a like in most feeds.
- If the pointer rests in one place, AssistiveTouch Dwell Control can click by itself. Keep Dwell off.

## Links
- The Mac reconnects a paired phone in 1-3 s: `./iphone a1 connect`.
- Connecting to a phone that is off or far away can drop the links of the others. Connect one by one, and leave out the
  ones that do not answer.
- A phone that stays half-connected: `./iphone daemon restart`, then connect them one by one.
- Five phones at once worked; more was not tested.

## Files
- The newest file in the camera roll, over USB: `afcclient -u UDID ls /DCIM`, then `ls` and `info` on the folder and file.
  `st_size` shows whether the file you sent is the one that arrived.
- `afcclient` with no command waits for input for ever. Always pass one.
