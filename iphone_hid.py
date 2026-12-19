#!/usr/bin/env python3
"""iphone-hid: drive your own iPhones from this Mac (Bluetooth keyboard + mouse, USB screen, OCR). Run it as ./iphone

Set up
  iphone doctor                          what works, what is missing, what to do next
  iphone phones                          iPhones on USB: registered, denied or new
  iphone add NAME [UDID]                 register a phone (UDID only when several new ones are plugged in)
  iphone remove NAME                     forget a phone
  iphone deny UDID [NOTE]                never touch this phone (your personal one): beats everything else
  iphone discoverable on|off             show the Mac in the phone's Bluetooth list; needed for the first pairing only

Daemon (build first: ./setup.sh)
  iphone daemon start|stop|restart|status|log [iphonehidd flags]
  iphone daemon install|uninstall        start at login and come back after a crash (LaunchAgent)
  iphone status                          phones, links, capture as JSON
  The screen is captured on demand and released after 60 idle seconds (--capture-idle 60).

One phone (PHONE = registered name, UDID, Bluetooth address, or "-" for the only one)
  iphone PHONE connect                   open the Bluetooth link from the Mac (after the first pairing)
  iphone PHONE shot [--out f.png] [--max 900]
  iphone PHONE ocr [--json] [--langs en-US,es-ES]    text lines: center x, center y (0..1 from the top left), text
  iphone PHONE tap X Y                   tap a screen fraction
  iphone PHONE tap --text Next [--exact] [--nth N] [--expect TEXT] [--verify change|gone|none]
  iphone PHONE find TEXT | wait TEXT [--gone] [--timeout S]
  iphone PHONE swipe X1 Y1 X2 Y2 [MS]  |  scroll up|down
  iphone PHONE type TEXT | key cmd+space | home | open APP
  iphone PHONE do STEP [STEP ...]        a chain of steps that stops at the first failure: iphone PHONE do help
  iphone PHONE calibrate                 iOS 16 and older: measure the pointer once, on the Home screen
  iphone PHONE pointer-check             iOS 16 and older: the phone was turned over or moved, find the turn again
  iphone PHONE pointer abs|rel [--gain G]
  iphone PHONE bindcap                   several phones share one name: find which screen belongs to this one

Python: from iphone_hid import Client; c = Client("NAME"); c.ocr(); c.tap_text("Next", expect="Done")
State: ~/Library/Application Support/iphone-hid (phones.json, deny.json, known.json, pointer.json, log, socket, shots);
another folder with IPHONE_HID_HOME. Socket protocol: one JSON object per line each way.
"""
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser(os.environ.get("IPHONE_HID_HOME") or "~/Library/Application Support/iphone-hid")
SOCK = os.path.join(HOME, "iphonehidd.sock")
APP = os.path.join(HERE, "build", "iPhoneHID.app")
REGISTRY = os.path.join(HOME, "phones.json")
DENY = os.path.join(HOME, "deny.json")


class HIDError(RuntimeError):
    def __init__(self, reply):
        super().__init__(reply.get("error", "failed"))
        self.reply = reply


class Client:
    """One connection to iphonehidd. Methods return the reply dict; `must=True` raises HIDError on ok=false."""

    def __init__(self, phone=None, path=SOCK, timeout=90):
        self.phone, self.path, self.timeout = phone, path, timeout
        self._s = None
        self._buf = b""

    def _conn(self):
        if self._s is None:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(self.timeout)
            s.connect(self.path)
            self._s = s
        return self._s

    def close(self):
        if self._s:
            self._s.close()
            self._s = None

    def call(self, cmd, must=False, **kw):
        req = {"cmd": cmd, **{k: v for k, v in kw.items() if v is not None}}
        if self.phone and "phone" not in req and cmd not in ("status", "quit", "discoverable", "reload", "ocr_image"):
            req["phone"] = self.phone
        s = self._conn()
        s.sendall((json.dumps(req) + "\n").encode())
        while b"\n" not in self._buf:
            chunk = s.recv(65536)
            if not chunk:
                self.close()
                raise HIDError({"error": "daemon closed the connection"})
            self._buf += chunk
        line, self._buf = self._buf.split(b"\n", 1)
        rep = json.loads(line)
        if must and not rep.get("ok"):
            raise HIDError(rep)
        return rep

    # convenience
    def status(self):
        return self.call("status")

    def info(self):
        return self.call("info")["phone"]

    def shot(self, path=None, fresh=True, max=None):
        return self.call("shot", path=path, fresh=fresh, max=max)

    def ocr(self, fresh=True, fast=None, langs=None):
        return self.call("ocr", fresh=fresh, fast=fast, langs=langs)

    def tap(self, x, y):
        return self.call("tap", x=x, y=y)

    def tap_text(self, text, **kw):
        return self.call("tap_text", text=text, **kw)

    def find(self, text, **kw):
        return self.call("find", text=text, **kw)

    def wait_text(self, text, timeout=5, gone=False, **kw):
        return self.call("wait_text", text=text, timeout=timeout, gone=gone, **kw)

    def wait_change(self, timeout=3, threshold=None):
        return self.call("wait_change", timeout=timeout, threshold=threshold)

    def swipe(self, x1, y1, x2, y2, ms=250):
        return self.call("swipe", x1=x1, y1=y1, x2=x2, y2=y2, ms=ms)

    def type(self, text):
        return self.call("type", text=text)

    def key(self, k):
        return self.call("key", key=k)

    def home(self):
        return self.call("home")

    def _gray(self, tag):
        from PIL import Image
        path = os.path.join(HOME, "shots", "cl-%s-%s.png" % (self.phone, tag))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        return Image.open(self.shot(fresh=True, max=900, path=path)["path"]).convert("L")

    def locate(self, near=None, win=0.22, nudge=20, strict=False, settle=0.45, win_y=None):
        """Where the pointer is now, from the screen: nudge it sideways (`nudge` units, negative = left), diff the
        frames before and after, and find the pair of cursor-sized blobs on one row (where it was, where it is now).
        The pair is what makes this work over a playing video: motion in the video rarely makes such a pair.
        `near` keeps only blobs in a window around the expected spot. `strict` (use it over video) accepts only such a
        pair, never a lone blob. Returns (x, y) in 0..1 after the nudge, or None."""
        a = self._gray("a")
        self.call("rel", dx=nudge, dy=0, step=4, us=16000)
        time.sleep(settle)
        b = self._gray("b")
        blobs = _cursor_blobs(a, b)
        if near:
            blobs = [q for q in blobs if abs(q[0] - near[0]) < win and abs(q[1] - near[1]) < (win_y or win)]
        pairs = []
        for p in blobs:
            for q in blobs:
                dx = (q[0] - p[0]) * (1 if nudge > 0 else -1)
                if 0.025 < dx < 0.13 and abs(q[1] - p[1]) < 0.012:
                    pairs.append(q)  # q = the blob in the nudge direction = where the pointer is now
        if pairs:
            if near:
                return min(pairs, key=lambda q: abs(q[0] - near[0]) + abs(q[1] - near[1]))[:2]
            return pairs[0][:2]
        if strict or not blobs or len(blobs) > 2:
            return None
        return (max if nudge > 0 else min)(blobs, key=lambda q: q[0])[:2]

    def tap_cl(self, fx, fy, tol=7, tries=4, loose=None, win=0.35, strict=False, settle=0.45, win_y=None):
        """Closed-loop tap: the relative pointer on iOS 16 lands differently from move to move (acceleration), so move,
        look where the pointer is, correct in small steps until it is within `tol` points, then click."""
        W, H = self.info()["points"]
        self.call("move", x=fx, y=fy)
        time.sleep(0.35)
        nudge = -20 if fx > 0.7 else 20  # never push the pointer off the right edge, where it is half hidden
        last = None
        misses = 0
        for _ in range(tries + (2 if strict else 0)):
            pos = self.locate(near=(fx, fy), win=win, nudge=nudge, strict=strict, settle=settle, win_y=win_y)
            if not pos:
                last = "pointer not found"
                misses += 1
                if strict and misses <= 2:  # over video: wait for a calmer moment and look again
                    time.sleep(0.5)
                    continue
                break
            ex, ey = (fx - pos[0]) * W, (fy - pos[1]) * H
            last = (round(ex, 1), round(ey, 1))
            if abs(ex) <= tol and abs(ey) <= tol:
                r = self.call("click")
                return {"ok": bool(r.get("ok")), "err_pt": last}
            # small moves are close to linear at ~1.2 pt per unit (calibrate's first point: 24 units -> 28.8 pt)
            self.call("rel", dx=int(round(ex / 1.2)), dy=int(round(ey / 1.2)), step=4, us=16000)
            time.sleep(0.35)
        # over text fields and buttons iOS morphs the pointer (I-beam, highlight), so it may never "settle":
        # for big targets the caller passes `loose`, the error still small enough to land inside the target
        if loose and isinstance(last, tuple) and abs(last[0]) <= loose and abs(last[1]) <= loose:
            r = self.call("click")
            return {"ok": bool(r.get("ok")), "err_pt": last, "loose": True}
        return {"ok": False, "error": "pointer did not settle on the target", "err_pt": last}

    def open_app(self, name, expect=None, timeout=6):
        """Home, Spotlight, type the name, Enter, checking each step: never press Enter blind (on the Home screen
        it opens whatever has keyboard focus, e.g. the Weather widget)."""
        self.home()
        time.sleep(1.0)
        for _ in range(3):
            self.key("cmd+space")
            if self.wait_text("Suggestions", timeout=2).get("ok"):  # Spotlight is up: iOS 16 "Siri Suggestions", 18 "Suggestions"
                break
            self.home()
            time.sleep(1.0)
        else:
            return {"ok": False, "error": "Spotlight did not open"}
        time.sleep(0.6)  # the header shows before the field has focus: keys typed in that gap are lost
        self.key("cmd+a")  # iOS 18 keeps the last query in the field: select it so typing replaces it
        self.type(name)
        time.sleep(1.2)
        if not (self.wait_text("Top Hit", timeout=3).get("ok") and self.find(name).get("ok")):
            self.key("esc")
            return {"ok": False, "error": "Spotlight shows no %r" % name}
        r = self.key("enter")
        if not r.get("ok"):
            return r
        if expect:
            return self.wait_text(expect, timeout=timeout)
        return {"ok": True}


# ---------------------------------------------------------------- daemon control

def _pid():
    try:
        return int(open(os.path.join(HOME, "iphonehidd.pid")).read().split()[0])
    except Exception:
        return None


def _alive():
    try:
        Client(timeout=3).call("status")
        return True
    except Exception:
        return False


CAPTURE_IDLE = "60"  # seconds: capture opens on demand and closes when idle (less time with UIScreen.isCaptured on)

# LaunchAgent: after a reboot nothing else starts the daemon. Phones are linked explicitly (`connect`), hence
# --no-reconnect: a linked phone never auto-locks, so linking every phone at login would keep all screens on.
LABEL = "dev.iphone-hid.daemon"
AGENT = os.path.expanduser("~/Library/LaunchAgents/%s.plist" % LABEL)
DOMAIN = "gui/%d" % os.getuid()


def _agent_plist():
    import plistlib
    return plistlib.dumps({
        "Label": LABEL,
        "ProgramArguments": [os.path.join(APP, "Contents", "MacOS", "iphonehidd"), "--registry", REGISTRY,
                             "--home", HOME, "--no-reconnect", "--capture-idle", CAPTURE_IDLE],
        "RunAtLoad": True,
        "KeepAlive": {"SuccessfulExit": False},  # back after a crash; `stop` sends quit = exit 0 and stays stopped
        "ThrottleInterval": 15,
        "ProcessType": "Interactive",
        "LimitLoadToSessionType": "Aqua",
        "StandardOutPath": os.path.join(HOME, "launchd.log"),
        "StandardErrorPath": os.path.join(HOME, "launchd.log"),
    })


def _launchctl(*args):
    return subprocess.run(["launchctl"] + list(args), capture_output=True, text=True)


def _wait_up(what):
    for _ in range(60):
        time.sleep(0.5)
        if _alive():
            print("iphonehidd up, pid %s (%s)" % (_pid(), what))
            return 0
    print("iphonehidd did not come up (a permission prompt waiting on the Mac?). Log:", os.path.join(HOME, "iphonehidd.log"))
    return 1


def daemon(action, extra=()):
    if action == "install":
        if not os.path.exists(APP):
            print("not built: run ./setup.sh")
            return 1
        daemon("stop")  # one copy only: a running one (from `start`) gives way to the agent's
        _launchctl("bootout", "%s/%s" % (DOMAIN, LABEL))
        os.makedirs(os.path.dirname(AGENT), exist_ok=True)
        with open(AGENT, "wb") as f:
            f.write(_agent_plist())
        r = _launchctl("bootstrap", DOMAIN, AGENT)
        if r.returncode != 0:
            print("launchctl bootstrap failed:", (r.stderr or r.stdout).strip())
            return 1
        print("installed", AGENT)
        return _wait_up("LaunchAgent")
    if action == "uninstall":
        _launchctl("bootout", "%s/%s" % (DOMAIN, LABEL))
        if os.path.exists(AGENT):
            os.remove(AGENT)
        print("LaunchAgent removed; iphonehidd", "still running" if _alive() else "stopped")
        return 0
    if action == "start":
        if _alive():
            print("iphonehidd already running, pid", _pid())
            return 0
        if not os.path.exists(APP):
            print("not built: run ./setup.sh")
            return 1
        if os.path.exists(AGENT) and not extra:
            if _launchctl("kickstart", "%s/%s" % (DOMAIN, LABEL)).returncode != 0:
                _launchctl("bootstrap", DOMAIN, AGENT)
            return _wait_up("LaunchAgent")
        if os.path.exists(AGENT):
            print("note: flags given, starting outside the LaunchAgent (it will not bring this copy back after a crash)")
        # `open` makes the app its own responsible process, so the Bluetooth / camera prompts name iPhone HID.
        args = ["--registry", REGISTRY, "--home", HOME] + list(extra)
        if "--capture-idle" not in args:
            args += ["--capture-idle", CAPTURE_IDLE]
        subprocess.run(["open", "-g", "-n", APP, "--args"] + args, check=True)
        return _wait_up("open")
    if action == "stop":
        if _alive():
            Client(timeout=3).call("quit")
            for _ in range(20):
                time.sleep(0.25)
                if not _alive():
                    break
        print("iphonehidd stopped")
        return 0
    if action == "restart":
        daemon("stop")
        time.sleep(1)
        return daemon("start", extra)
    if action == "status":
        print("running, pid %s" % _pid() if _alive() else "not running",
              "| LaunchAgent", "installed" if os.path.exists(AGENT) else "not installed")
        return 0
    if action == "log":
        os.execvp("tail", ["tail", "-n", "60", os.path.join(HOME, "iphonehidd.log")])
    print(__doc__)
    return 2


# ---------------------------------------------------------------- calibration (relative-only pointers)

def _cursor(bg, img, skip_corner=True):
    """Cursor centre (0..1) = the blob of cursor size that differs from bg (cursor parked in the top-left corner)."""
    from PIL import ImageChops
    d = ImageChops.difference(bg, img).point(lambda v: 255 if v > 35 else 0)
    w, h = d.size
    if skip_corner:  # where the parked cursor sits; with a turned pointer (rot) that can be any corner
        cw, ch = int(w * 0.12), int(h * 0.06)
        for box in ((0, 0, cw, ch), (w - cw, 0, w, ch), (0, h - ch, cw, h), (w - cw, h - ch, w, h)):
            d.paste(0, box)
    px, seen, blobs = d.load(), set(), []
    for y in range(0, h, 2):
        for x in range(0, w, 2):
            if px[x, y] and (x, y) not in seen:
                stack, pts = [(x, y)], []
                seen.add((x, y))
                while stack:
                    a, b = stack.pop()
                    pts.append((a, b))
                    for na, nb in ((a + 2, b), (a - 2, b), (a, b + 2), (a, b - 2)):
                        if 0 <= na < w and 0 <= nb < h and px[na, nb] and (na, nb) not in seen:
                            seen.add((na, nb))
                            stack.append((na, nb))
                xs, ys = [q[0] for q in pts], [q[1] for q in pts]
                blobs.append((min(xs), min(ys), max(xs), max(ys), len(pts)))
    # the cursor is a ~19 pt dot: 3..7 % of the screen width, roughly round
    good = [b for b in blobs if 0.025 * w <= b[2] - b[0] <= 0.08 * w and 0.6 <= (b[2] - b[0] + 1) / (b[3] - b[1] + 1) <= 1.6]
    if len(good) != 1:
        return None
    b = good[0]
    return ((b[0] + b[2]) / 2 / w, (b[1] + b[3]) / 2 / h)


def _cursor_blobs(a, b, thr=35):
    """Cursor-sized, roundish blobs (cx, cy, size) where frames a and b differ, as 0..1 of the frame."""
    from PIL import ImageChops
    d = ImageChops.difference(a, b).point(lambda v: 255 if v > thr else 0)
    w, h = d.size
    px, seen, out = d.load(), set(), []
    for y in range(0, h, 2):
        for x in range(0, w, 2):
            if px[x, y] and (x, y) not in seen:
                stack, pts = [(x, y)], []
                seen.add((x, y))
                while stack:
                    p, q = stack.pop()
                    pts.append((p, q))
                    for np_, nq in ((p + 2, q), (p - 2, q), (p, q + 2), (p, q - 2)):
                        if 0 <= np_ < w and 0 <= nq < h and px[np_, nq] and (np_, nq) not in seen:
                            seen.add((np_, nq))
                            stack.append((np_, nq))
                xs, ys = [t[0] for t in pts], [t[1] for t in pts]
                bw, bh = max(xs) - min(xs) + 1, max(ys) - min(ys) + 1
                if 0.025 * w <= bw <= 0.09 * w and 0.55 <= bw / bh <= 1.8:
                    out.append(((min(xs) + max(xs)) / 2 / w, (min(ys) + max(ys)) / 2 / h, len(pts)))
    return out


def check_pointer(c):
    """Pointer turn check for a phone lying flat: iOS turns the relative pointer with the phone's physical orientation,
    and a flat phone keeps whatever turn it last had. Run it on a static screen (Home). Park, move to two known points, find
    the cursor; the first turn (current one first) that lands within 5 % on both wins and is saved. Needs Pillow."""
    from PIL import Image
    shots = os.path.join(HOME, "shots")
    os.makedirs(shots, exist_ok=True)

    def grab(tag):
        time.sleep(0.7)
        p = c.shot(fresh=True, max=900, path=os.path.join(shots, "rot-%s-%s.png" % (c.phone, tag)))["path"]
        return Image.open(p).convert("L")

    cur = c.info().get("rot", 0)
    c.shot(fresh=True, max=200)  # the first frame after capture starts can be stale: throw it away
    for rot in [cur] + [r for r in (0, 90, 180, 270) if r != cur]:
        c.call("pointer", rot=rot, must=True)
        for _ in range(2):  # a cursor that has just woken up can be missed once
            c.call("rel", dx=-3000, dy=-3000, step=127, us=4000, must=True)
            bg = grab("bg")
            got = []
            for fx, fy in ((0.3, 0.3), (0.65, 0.6)):
                c.call("move", x=fx, y=fy, must=True)  # move parks in the corner first, like calibrate's go()
                r = _cursor(bg, grab("m"))
                got.append(r and [round(r[0], 3), round(r[1], 3)])
                if not r or abs(r[0] - fx) > 0.05 or abs(r[1] - fy) > 0.05:
                    break
            else:
                if rot != cur:
                    c.call("pointer", rot=rot, save=True, must=True)
                return {"ok": True, "rot": rot, "was": cur, "landed": got}
    c.call("pointer", rot=cur, must=True)
    return {"ok": False, "was": cur, "error": "the cursor landed right on no turn (AssistiveTouch on? Home screen?)"}


def calibrate(c):
    """Relative pointer curve, for phones where iOS ignores the absolute report (iOS 16, iPhone X).

    The daemon moves the pointer from the top-left corner along x, then y, in small slow steps. iOS's pointer
    acceleration makes the result non-linear in the units sent, so measure points-per-units for each axis on a static
    screen (Settings / Home) and store the curve on the daemon (pointer.json, kept across restarts). Needs Pillow.
    """
    try:
        from PIL import Image
    except ImportError:
        return {"ok": False, "error": "calibrate needs Pillow: run ./setup.sh"}
    c.call("pointer", mode="rel", gain=1.0, curve=[], must=True)
    W, H = c.info()["points"]
    shots = os.path.join(HOME, "shots")
    os.makedirs(shots, exist_ok=True)

    def grab(tag):
        time.sleep(0.6)
        return Image.open(c.shot(fresh=True, max=900, path=os.path.join(shots, "cal-%s-%s.png" % (c.phone, tag)))["path"]).convert("L")

    def go(dx, dy):  # corner, then x, then y: what moveTo does
        c.call("rel", dx=-3000, dy=-3000, step=127, us=4000, must=True)
        time.sleep(0.06)
        if dx:
            c.call("rel", dx=dx, dy=0, step=8, us=16000, must=True)  # REL_STEP / REL_US in iphonehidd.m
            time.sleep(0.03)
        if dy:
            c.call("rel", dx=0, dy=dy, step=8, us=16000, must=True)

    # Orientation first: iOS turns the relative pointer with the phone's physical orientation (a phone on its side
    # moves it 90 degrees off). From the corner a raw (-,-) move reaches, +y then +x move inward; their screen
    # directions give the turn, stored as rot and undone by the daemon.
    c.call("pointer", rot=0, must=True)
    c.shot(fresh=True, max=200)  # the first frame after capture starts can be stale (an old icon state): throw it away
    time.sleep(1.5)
    c.call("rel", dx=-3000, dy=-3000, step=127, us=4000, must=True)
    bg = grab("bg0")
    vx = vy = 0
    for off in (120, 220, 340):  # a few start points: the cursor can sit on a spot where it does not show in the diff
        c.call("rel", dx=-3000, dy=-3000, step=127, us=4000, must=True)
        c.call("rel", dx=off, dy=off, step=8, us=16000, must=True)  # off the edges: a cursor on an edge is half hidden
        c.call("rel", dx=0, dy=150, step=8, us=16000, must=True)
        p1 = _cursor(bg, grab("o1"))
        c.call("rel", dx=150, dy=0, step=8, us=16000, must=True)
        p2 = _cursor(bg, grab("o2"))
        if p1 and p2:
            vx, vy = (p2[0] - p1[0]) * W, (p2[1] - p1[1]) * H  # screen direction of our +x
            if max(abs(vx), abs(vy)) > 40:
                break
    if max(abs(vx), abs(vy)) <= 40:
        return {"ok": False, "error": "cursor not found for the orientation check (AssistiveTouch on? static screen?)"}
    rot = (0 if vx > 0 else 180) if abs(vx) > abs(vy) else (90 if vy < 0 else 270)
    c.call("pointer", rot=rot, must=True)
    go(0, 0)
    bg = grab("bg")
    xs, ys = [], []
    for n in (24, 48, 80, 120, 160, 200, 260, 330, 420, 500):
        go(n, int(H * 0.45))
        r = _cursor(bg, grab("x%d" % n))
        if r and r[0] < 0.97:
            xs.append((n, round(r[0] * W, 1)))
    for n in (24, 48, 80, 120, 160, 220, 300, 400, 500, 640, 800, 960, 1080):
        go(int(W * 0.4), n)
        r = _cursor(bg, grab("y%d" % n))
        if r and r[1] < 0.97:
            ys.append((n, round(r[1] * H, 1)))
    # one curve for both axes (same pointer speed): merge, keep it increasing
    pts, curve = sorted(xs + ys), []
    for u, q in pts:
        if not curve or (u > curve[-1][0] and q > curve[-1][1]):
            curve.append([u, q])
    if len(curve) < 4:
        return {"ok": False, "error": "cursor not found often enough (AssistiveTouch on? static screen?)", "x": xs, "y": ys}
    c.call("pointer", mode="rel", curve=curve, rot=rot, save=True, must=True)
    # check: where does the pointer land now?
    err = []
    for fx, fy in ((0.2, 0.25), (0.5, 0.5), (0.8, 0.75), (0.35, 0.9)):
        c.call("move", x=fx, y=fy, must=True)
        r = _cursor(bg, grab("chk"))
        err.append(None if not r else [round((r[0] - fx) * W, 1), round((r[1] - fy) * H, 1)])
    return {"ok": True, "rot": rot, "curve": curve, "x": xs, "y": ys, "check_error_pt": err, "points": [W, H]}


# ---------------------------------------------------------------- set up: registry, deny list, doctor

def _load(path):
    try:
        with open(path) as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def _save(path, d):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f, ensure_ascii=False, indent=1)
    os.replace(tmp, path)


TOOLS = os.environ.get("IPHONE_HID_TOOLS")  # tests put fake idevice_id / ideviceinfo here


def _out(*cmd, timeout=15):
    if TOOLS and cmd[0].startswith("idevice"):
        cmd = (os.path.join(TOOLS, cmd[0]),) + cmd[1:]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip() if r.returncode == 0 else ""
    except (OSError, subprocess.TimeoutExpired):
        return ""


def _reload():
    """Tell a running daemon that phones.json or deny.json changed."""
    try:
        return bool(Client(timeout=5).call("reload").get("ok"))
    except (OSError, HIDError):
        return False


def denied_ids():
    return {str(e.get(k)).upper() for e in _load(DENY).get("phones", []) for k in ("udid", "bt") if e.get(k)}


def usb_phones():
    """iPhones on USB. A denied phone is listed by its UDID only: nothing is asked of it."""
    names = {str(v.get("mac")).lower(): n for n, v in _load(REGISTRY).items() if isinstance(v, dict)}
    deny, out = denied_ids(), []
    for udid in dict.fromkeys(_out("idevice_id", "-l").split()):
        if udid.upper() in deny:
            out.append({"udid": udid, "state": "denied"})
            continue
        kv = dict(l.split(": ", 1) for l in _out("ideviceinfo", "-u", udid).splitlines() if ": " in l and l[0] != " ")
        mac = kv.get("WiFiAddress", "").lower()
        if not mac:
            out.append({"udid": udid, "state": "not trusted"})
            continue
        out.append({"udid": udid, "state": "registered" if mac in names else "new", "name": names.get(mac), "mac": mac,
                    "device_name": kv.get("DeviceName", "").strip(), "model": kv.get("ProductType"), "ios": kv.get("ProductVersion")})
    return out


def sample_image(path):
    """A phone-sized picture with the word Continue, to check text recognition without a phone."""
    from PIL import Image, ImageDraw, ImageFont
    im = Image.new("RGB", (750, 1624), "white")
    ImageDraw.Draw(im).text((200, 1200), "Continue", fill="black", font=ImageFont.load_default(64))
    im.save(path)


def _ocr_check():
    """(ok, detail) of the daemon's text recognition. The first run on a Mac loads models: up to ~2 minutes."""
    path = os.path.join(HOME, "shots", "doctor.png")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    sample_image(path)
    try:
        r = Client(timeout=200).call("ocr_image", path=path)
    except (OSError, HIDError) as e:
        return False, str(e)
    if not r.get("ok"):
        return False, r.get("error", "")
    return any("Continue" in l["text"] for l in r["lines"]), "on the %s, %d ms" % (r["device"].upper(), r["ms"])


NEXT = {"denied": "never touched (deny.json)", "not trusted": "unlock it, tap Trust on it, enter its passcode there",
        "new": "iphone add NAME %s   (or, if it is your personal phone: iphone deny %s)"}


def cmd_phones():
    ps = usb_phones()
    for p in ps:
        about = " ".join(x for x in (p.get("device_name"), p.get("model"), p.get("ios") and "iOS " + p["ios"]) if x)
        print("%-11s %-12s %s  %s" % (p["state"], p.get("name") or "-", p["udid"], about))
        if p["state"] in NEXT:
            print("            ->", NEXT[p["state"]].replace("%s", p["udid"]))
    if not ps:
        print("no iPhone on USB (cable, unlocked, Trust tapped?)")
    off = sorted(set(_load(REGISTRY)) - {p.get("name") for p in ps})
    if off:
        print("registered, not on USB:", ", ".join(off))
    return 0


RESERVED = {"daemon", "discoverable", "status", "phones", "add", "remove", "deny", "doctor", "help"}


def cmd_add(args):
    if not args or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,23}", args[0]) or args[0] in RESERVED:
        print("usage: iphone add NAME [UDID]   (NAME: letters, digits, - _ . only, not a command name)")
        return 2
    name, ps = args[0], usb_phones()
    pick = [p for p in ps if p["udid"].upper() == args[1].upper()] if len(args) > 1 else [p for p in ps if p["state"] == "new"]
    if len(pick) != 1 or not pick[0].get("mac"):
        print("not added:", "several new phones on USB, give the UDID" if len(pick) > 1 else
              "that phone is " + pick[0]["state"] if pick else "no new phone found on USB")
        cmd_phones()
        return 1
    p, reg = pick[0], _load(REGISTRY)
    if name in reg and str(reg[name].get("mac")).lower() != p["mac"]:
        print("not added: %s is already another phone (iphone remove %s first)" % (name, name))
        return 1
    reg = {n: v for n, v in reg.items() if str(v.get("mac")).lower() != p["mac"]}  # the same phone under a new name
    reg[name] = {"mac": p["mac"], "model": p["model"]}
    _save(REGISTRY, reg)
    print("added %s: %s, iOS %s%s" % (name, p["model"], p["ios"], "" if _reload() else " (the daemon is not running)"))
    return 0


def cmd_remove(args):
    reg = _load(REGISTRY)
    if len(args) != 1 or args[0] not in reg:
        print("usage: iphone remove NAME   (registered: %s)" % (", ".join(sorted(reg)) or "none"))
        return 2
    del reg[args[0]]
    _save(REGISTRY, reg)
    _reload()
    print("removed %s. To unpair it as well: on the phone, Settings > Bluetooth > this Mac > Forget" % args[0])
    return 0


def cmd_deny(args):
    if not args or not re.fullmatch(r"[0-9A-Fa-f-]{20,40}", args[0]):
        print("usage: iphone deny UDID [NOTE]   (UDID: from `iphone phones`)")
        return 2
    d = _load(DENY)
    ph = [e for e in d.get("phones", []) if str(e.get("udid")).upper() != args[0].upper()]
    d["phones"] = ph + [{"udid": args[0], "note": " ".join(args[1:])}]
    _save(DENY, d)
    _reload()
    print("denied: this phone gets no query, no screen capture and no input, even if it is registered")
    return 0


def cmd_doctor():
    """Checks in set-up order. Reads only; the first ✗ is the next thing to do."""
    bad = []

    def line(ok, what, todo=""):
        print("  %s %s" % ("✓" if ok else "✗", what))
        if not ok:
            bad.append(todo)
            print("      ->", todo)
        return ok

    print("Mac")
    v = _out("sw_vers", "-productVersion")
    line(int((v or "0").split(".")[0]) >= 15, "macOS %s" % v, "needs macOS 15 or newer")
    line(bool(shutil.which("idevice_id")), "libimobiledevice", "./setup.sh")
    try:
        import PIL  # noqa: F401
        pil = True
    except ImportError:
        pil = False
    line(pil, "Pillow", "./setup.sh")
    built = line(os.path.exists(os.path.join(APP, "Contents", "MacOS", "iphonehidd")), "daemon built", "./setup.sh")
    st = None
    if built:
        try:
            st = Client(timeout=5).status()
        except (OSError, HIDError):
            pass
        if line(bool(st), "daemon running", "./iphone daemon start   (macOS asks for Bluetooth and Camera: allow both)"):
            if pil:
                good, how = _ocr_check()
                line(good, "text recognition %s" % how, "./iphone daemon restart, then ./iphone daemon log")
            if st.get("dry"):
                print("    (dry run: no Bluetooth, no camera)")
            else:
                line(st["bluetooth"], "Bluetooth allowed", "System Settings > Privacy & Security > Bluetooth > iPhone HID on, "
                     "then ./iphone daemon restart")
                line(st["camera"], "Camera allowed (this is how the screen comes over USB)",
                     "System Settings > Privacy & Security > Camera > iPhone HID on, then ./iphone daemon restart")
    print("Phones")
    usb, live = usb_phones(), {p["name"]: p for p in (st or {}).get("phones", [])}
    for p in usb:
        if p["state"] in ("new", "not trusted"):
            line(False, "%s %s" % (p.get("device_name") or "iPhone", p["udid"]), NEXT[p["state"]].replace("%s", p["udid"]))
        elif p["state"] == "denied":
            print("  - %s denied, left alone" % p["udid"])
    reg = _load(REGISTRY)
    if not reg and not any(p["state"] == "new" for p in usb):
        line(False, "no phone registered", "plug one in, unlock it, tap Trust, then ./iphone phones")
    for n in sorted(reg):
        u = next((p for p in usb if p.get("name") == n), None)
        if not line(bool(u), "%s on USB" % n, "plug %s in and unlock it" % n) or not st or st.get("dry"):
            continue
        q = live.get(n)
        if not line(bool(q), "%s known to the daemon" % n, "wait 5 s and run doctor again; then ./iphone daemon log"):
            continue
        if not q["paired"]:
            line(False, "%s paired over Bluetooth" % n, "on the phone: Settings > Accessibility > Touch > AssistiveTouch on. "
                 "Then ./iphone discoverable on, on the phone Settings > Bluetooth > this Mac, then ./iphone discoverable off")
        elif line(q["hid"]["interrupt"], "%s Bluetooth link" % n, "./iphone %s connect" % n):
            old = int((q["ios"] or "99").split(".")[0]) < 17
            if old:
                line(q["pointer"] == "rel" and q["curve"], "%s pointer calibrated (iOS %s needs it)" % (n, q["ios"]),
                     "show the Home screen, then ./iphone %s calibrate" % n)
    print("\nall good" if not bad else "\nnext: " + bad[0])
    return 1 if bad else 0


# ---------------------------------------------------------------- CLI

def _opt(args, name, default=None, cast=str):
    if name in args:
        i = args.index(name)
        v = args[i + 1] if i + 1 < len(args) else None
        del args[i:i + 2]
        return cast(v) if v is not None else default
    return default


def _flag(args, name):
    if name in args:
        args.remove(name)
        return True
    return False


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help", "help"):
        print(__doc__)
        return 0
    if argv[1] in ("phones", "doctor"):
        return cmd_phones() if argv[1] == "phones" else cmd_doctor()
    if argv[1] in ("add", "remove", "deny"):
        return {"add": cmd_add, "remove": cmd_remove, "deny": cmd_deny}[argv[1]](argv[2:])
    if argv[1] == "daemon":
        return daemon(argv[2] if len(argv) > 2 else "", argv[3:])
    if argv[1] == "discoverable":
        print(json.dumps(Client().call("discoverable", on=(argv[2:] or ["on"])[0] == "on")))
        return 0
    if argv[1] == "status":
        print(json.dumps(Client().status(), ensure_ascii=False, indent=1))
        return 0
    if len(argv) < 3:
        print(__doc__)
        return 2
    phone = "" if argv[1] == "-" else argv[1]
    cmd, args = argv[2], list(argv[3:])
    if cmd == "do":
        os.execv(sys.executable, [sys.executable, os.path.join(HERE, "steps.py"), phone] + args)
    c = Client(phone)
    if cmd == "shot":
        r = c.shot(path=_opt(args, "--out"), max=_opt(args, "--max", None, float))
    elif cmd == "ocr":
        langs = _opt(args, "--langs")
        r = c.ocr(langs=langs.split(",") if langs else None)
        if r.get("ok") and not _flag(args, "--json"):
            for l in r["lines"]:
                print("%5.3f %5.3f  %s" % (l["x"] + l["w"] / 2, l["y"] + l["h"] / 2, l["text"]))
            print("(%d lines, %d ms)" % (len(r["lines"]), r["ms"]))
            return 0
    elif cmd == "tap" and "--text" in args:
        r = c.tap_text(_opt(args, "--text"), exact=_flag(args, "--exact") or None, nth=_opt(args, "--nth", None, int),
                       expect=_opt(args, "--expect"), verify=_opt(args, "--verify"), timeout=_opt(args, "--timeout", None, float))
    elif cmd == "tap":
        r = c.tap(float(args[0]), float(args[1]))
    elif cmd == "find":
        r = c.find(" ".join(args))
    elif cmd == "wait":
        gone, t = _flag(args, "--gone"), _opt(args, "--timeout", 5, float)
        r = c.wait_text(" ".join(args), timeout=t, gone=gone)
    elif cmd == "swipe":
        r = c.swipe(*map(float, args[:4]), ms=int(args[4]) if len(args) > 4 else 250)
    elif cmd == "scroll":  # feed: "down" = next item (finger moves up)
        r = c.swipe(0.5, 0.72, 0.5, 0.28, 230) if (args or ["down"])[0] == "down" else c.swipe(0.5, 0.28, 0.5, 0.72, 230)
    elif cmd == "type":
        r = c.type(" ".join(args))
    elif cmd == "key":
        r = c.key(args[0])
    elif cmd == "home":
        r = c.home()
    elif cmd == "open":
        r = c.open_app(" ".join(args))
    elif cmd == "pointer":
        r = c.call("pointer", mode=args[0] if args else None, gain=_opt(args, "--gain", None, float))
    elif cmd == "calibrate":
        r = calibrate(c)
    elif cmd == "pointer-check":
        r = check_pointer(c)
    elif cmd in ("info", "connect", "click", "wait_change", "bindcap"):
        r = c.call(cmd)
    else:
        print("unknown command", cmd)
        return 2
    print(json.dumps(r, ensure_ascii=False))
    return 0 if r.get("ok") else 1


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except (ConnectionRefusedError, FileNotFoundError):
        print("the daemon is not running: ./iphone daemon start")
        sys.exit(1)
    except HIDError as e:
        print(json.dumps(e.reply, ensure_ascii=False))
        sys.exit(1)
