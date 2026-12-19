#!/usr/bin/env python3
"""Smoke test on real phones: every linked phone runs the same harmless job at once, each on its own connection.

Job per round (only Spotlight, Safari and Clock; no accounts, nothing saved on the phone):
  math  Spotlight: type a phone-specific product (e.g. 473*86), read the answer Spotlight shows. Keyboard + OCR.
  wiki  Safari: open a phone-specific Wikipedia article (cmd+L, type the address), wait for its title, scroll twice
        with Space. Keyboard, app switching, network, OCR.
  tap   Pointer: tap the Clock icon on the Home screen by its label; the Clock tab bar must appear.

Every step is timed; a failed task is logged and the round moves on (no retries: this measures raw reliability).
Output: <state folder>/runs/<yymmdd-HHMMSS>/log.jsonl, a screenshot per task, a summary at the end.

  .venv/bin/python smoke.py [PHONE ...] [--rounds N] [--only math|wiki|tap]      (no phones: every phone with a Bluetooth link)
"""
import json, os, random, sys, threading, time
from concurrent.futures import ThreadPoolExecutor

from iphone_hid import HOME, Client

OUT = os.path.join(HOME, "runs")
ARTICLES = [("Honey_bee", "Honey bee"), ("Lighthouse", "Lighthouse"), ("Saturn", "Saturn"), ("Volcano", "Volcano"),
            ("Coral_reef", "Coral reef"), ("Origami", "Origami"), ("Telescope", "Telescope"), ("Glacier", "Glacier"),
            ("Penguin", "Penguin"), ("Violin", "Violin"), ("Rainbow", "Rainbow"), ("Bicycle", "Bicycle"),
            ("Chess", "Chess"), ("Tea", "Tea")]
LOCK = threading.Lock()


def log(run, rec):
    rec["t"] = round(time.time(), 2)
    with LOCK:
        with open(os.path.join(run, "log.jsonl"), "a") as f:
            f.write(json.dumps(rec) + "\n")
        flag = "ok " if rec.get("ok") else "ERR"
        print(f'{rec["phone"]:6} r{rec["round"]} {rec["task"]:5} {flag} {rec.get("s", 0):6.1f}s  {rec.get("note", "")}', flush=True)


def lines_of(c):
    return [l["text"].strip() for l in c.ocr().get("lines", [])]


def spotlight(c):
    """Home, then Spotlight up (checked by its 'Siri Suggestions' header)."""
    c.home()
    time.sleep(1.0)
    for _ in range(3):
        c.key("cmd+space")
        if c.wait_text("Suggestions", timeout=2.5).get("ok"):  # iOS 16: "Siri Suggestions", iOS 18: "Suggestions"
            time.sleep(0.6)  # the header shows before the field has focus: keys typed in that gap are lost
            c.key("cmd+a")  # iOS 18 keeps the last query in the field: select it so typing replaces it
            return True
        c.home()
        time.sleep(1.0)
    return False


def task_math(c, rnd, state):
    """Spotlight evaluates arithmetic: type a phone-specific product, read the answer it shows."""
    a, b = rnd.randint(101, 999), rnd.randint(11, 99)
    if not spotlight(c):
        return False, "Spotlight did not open"
    c.type(f"{a}*{b}")
    want = f"{a * b:,}"
    r = c.wait_text(want, timeout=5)
    c.key("esc")
    got = [t for t in lines_of(c) if "=" in t][:1] if not r.get("ok") else [want]
    return bool(r.get("ok")), f"{a} x {b} = {want}, screen {got}"


def task_wiki(c, rnd, state):
    """Safari: open a phone-specific Wikipedia article by address, wait for its title, scroll twice with Space."""
    slug, title = state["articles"][state["round"] % len(state["articles"])]
    r = c.open_app("Safari", timeout=6)
    if not r.get("ok"):
        return False, "open Safari: %s" % r.get("error")
    time.sleep(1.5)
    c.key("cmd+l")
    time.sleep(0.8)
    c.type("en.m.wikipedia.org/wiki/" + slug)
    time.sleep(0.3)
    c.key("enter")
    r = c.wait_text(title, timeout=25)
    if not r.get("ok"):
        return False, "%s: title not on screen in 25 s" % slug
    time.sleep(1.5)
    before = lines_of(c)
    for _ in range(2):
        c.key("space")
        time.sleep(1.0)
    after = lines_of(c)
    moved = before != after
    return moved, f"{title}: loaded in {r.get('ms', 0) / 1000:.1f} s, scrolled {'yes' if moved else 'NO'}"


def task_tap(c, rnd, state):
    """Pointer accuracy: tap the Clock icon's label on the Home screen; its tab bar must show up."""
    c.home()
    time.sleep(1.2)
    c.home()  # second press: first page of the Home screen
    time.sleep(1.0)
    r = c.tap_text("Clock", exact=True, expect="Stopwatch", timeout=4)
    ok = bool(r.get("ok"))
    return ok, "Clock opened" if ok else "tap missed: %s" % r.get("error")


TASKS = {"math": task_math, "wiki": task_wiki, "tap": task_tap}
ORDER = ("math", "wiki", "tap")


def worker(run, phone, rounds, only, t_start):
    c = Client(phone, timeout=180)
    seed = sum(map(ord, phone))
    rnd = random.Random(seed)
    arts = ARTICLES[seed % len(ARTICLES):] + ARTICLES[:seed % len(ARTICLES)]
    state = {"articles": arts}
    results = []
    for i in range(1, rounds + 1):
        state["round"] = i
        for name in only or ORDER:
            t0 = time.time()
            try:
                ok, note = TASKS[name](c, rnd, state)
            except Exception as e:  # a crash in one phone's job must not stop the others
                ok, note = False, "%s: %s" % (type(e).__name__, e)
            s = time.time() - t0
            shot = os.path.join(run, f"{phone}-r{i}-{name}.jpg")
            try:
                c.shot(path=shot, fresh=True, max=700)
            except Exception:
                shot = None
            rec = {"phone": phone, "round": i, "task": name, "ok": ok, "s": round(s, 1), "note": note,
                   "since_start": round(time.time() - t_start, 1)}
            log(run, rec)
            results.append(rec)
    try:
        c.home()
    except Exception:
        pass
    return results


def main(argv):
    rounds = int(argv[argv.index("--rounds") + 1]) if "--rounds" in argv else 2
    only = [argv[argv.index("--only") + 1]] if "--only" in argv else None
    skip = {"--rounds", "--only"}
    phones = [a for i, a in enumerate(argv) if not a.startswith("--") and (i == 0 or argv[i - 1] not in skip)]
    if not phones:
        st = Client().status()
        phones = [p["label"] for p in st["phones"] if p["hid"]["interrupt"] and p["usb"]]
    if not phones:
        sys.exit("no phone has both a Bluetooth link and USB: ./iphone doctor")
    run = os.path.join(OUT, time.strftime("%y%m%d-%H%M%S"))
    os.makedirs(run, exist_ok=True)
    print(f"smoke test: {len(phones)} phones {phones}, {rounds} rounds, tasks {only or list(ORDER)} -> {run}", flush=True)
    t0 = time.time()
    with ThreadPoolExecutor(len(phones)) as ex:
        futs = {p: ex.submit(worker, run, p, rounds, only, t0) for p in phones}
        res = {}
        for p, f in futs.items():
            try:
                res[p] = f.result()
            except Exception as e:
                res[p] = [{"phone": p, "task": "setup", "ok": False, "note": str(e), "s": 0}]
    wall = time.time() - t0
    allr = [r for v in res.values() for r in v]
    summary = {"phones": phones, "rounds": rounds, "wall_s": round(wall, 1),
               "tasks": len(allr), "ok": sum(r["ok"] for r in allr), "per_phone": {}}
    for p, v in res.items():
        summary["per_phone"][p] = {"ok": sum(r["ok"] for r in v), "of": len(v),
                                   "avg_s": round(sum(r["s"] for r in v) / max(1, len(v)), 1),
                                   "fails": [f'r{r.get("round")} {r["task"]}: {r["note"]}' for r in v if not r["ok"]]}
    with open(os.path.join(run, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    print(json.dumps(summary, indent=1))


if __name__ == "__main__":
    main(sys.argv[1:])
