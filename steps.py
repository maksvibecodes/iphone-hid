"""A chain of steps on one phone: iphone PHONE do STEP [STEP ...]. Stops at the first step that fails (exit 1).
Every run ends with a screenshot and the text on screen, so the next chain can be planned from it.

Link and apps    connect | home | open:App | sleep:1.2
Tap by text      at:Text      aim in a closed loop, click only when the cursor is seen on the text (still screens)
                 tt:Text      faster, for screens that move | te:Text exact text | ttn:Text@1 the second match
                 row:Text,0.9 the row of this text, at x = 0.9 (a switch) | below:Text,0.05 under the text
Tap by position  xt:0.5,0.5   aimed, still screens | xy:0.5,0.5 faster | mc:0.5,0.5 move and click, not checked
Move only        mv:0.5,0.5 | am:0.5,0.5 aimed | rl:dx,dy relative units | clk click where the pointer is
Wait             wait:Text@20 | gone:Text@20
Scroll           sw:x1,y1,x2,y2[,ms] | vis:Text scroll until the text is clear of the edges
Type             type:hello | key:cmd+a
Look             shot:name | ocr
Pointer          pc check the turn (iOS 16) | rot:0 | sc:1.02,1.15 correction when `move` lands short or long

Example: iphone a1 do connect open:Settings "wait:General@8" "at:General" "wait:About@8"
Positions are fractions of the screen from the top left. Screenshots: <state folder>/shots/steps/.
"""
import json
import os
import subprocess
import sys
import time

from PIL import Image, ImageChops

from iphone_hid import HERE, HOME, Client, check_pointer

if len(sys.argv) < 3 or sys.argv[2] in ("help", "-h", "--help"):
    print(__doc__)
    sys.exit(0)
OUT = os.path.join(HOME, 'shots', 'steps'); os.makedirs(OUT, exist_ok=True)
p = sys.argv[1]; c = Client(p); p = p or 'phone'
OCR = os.path.join(HERE, 'build', 'ocr')


def my_ocr(fresh=True, fast=None):
    f = f'{OUT}/{p}-ocr.png'; r = c.shot(path=f, max=1500)
    if not r.get('ok'): return r
    for mode in (['accurate', 'cpu'], ['accurate', 'cpu', '2'], ['fast', 'auto']):  # separate processes: a hung Vision call is killed, the next engine takes over
        try:
            q = subprocess.run([OCR, f, *mode], capture_output=True, text=True, timeout=8)
            if q.returncode == 0: return {'ok': True, 'lines': sorted(json.loads(q.stdout or '[]'), key=lambda l: (round(l['y'], 2), l['x']))}
        except subprocess.TimeoutExpired: pass
        print('ocr fallback after', mode, flush=True)
    print('ocr: loading the model, up to 2 minutes (once per Mac and macOS update)', flush=True)
    try:
        q = subprocess.run([OCR, f, 'accurate', 'cpu'], capture_output=True, text=True, timeout=150)
        if q.returncode == 0: return {'ok': True, 'lines': sorted(json.loads(q.stdout or '[]'), key=lambda l: (round(l['y'], 2), l['x']))}
    except subprocess.TimeoutExpired: pass
    return {'ok': False, 'error': 'ocr timed out'}


def my_find(text, **kw):
    for l in my_ocr().get('lines', []):
        if text.lower() in l['text'].lower(): return {'ok': True, 'text': l['text']}
    return {'ok': False, 'error': '%r not on screen' % text}


def my_wait(text, timeout=5, gone=False, **kw):
    t = time.time()
    while True:
        r = my_ocr()
        if 'lines' in r and any(text.lower() in l['text'].lower() for l in r['lines']) != gone: return {'ok': True}
        if time.time() - t > timeout: return {'ok': False, 'error': '%r %s' % (text, 'still on screen' if gone else 'not on screen')}
        time.sleep(0.25)


c.ocr, c.find, c.wait_text = my_ocr, my_find, my_wait


def brief(r): return {k: v for k, v in r.items() if k in ('ok','error','err_pt','x','y','text','s','loose')} if isinstance(r, dict) else r


def locate_text(t, exact=False, n=0):
    ls = c.ocr().get('lines', [])
    m = [l for l in ls if (l['text'].strip().lower() == t.lower() if exact else t.lower() in l['text'].lower())]
    return m[n] if len(m) > n else None


def center(l): return l['x'] + l.get('w', 0) / 2, l['y'] + l.get('h', 0) / 2


def aim(x, y, tol=7, tries=12, click=True):
    """closed loop for static screens: park for a clean frame, move short of the target, then small measured nudges; click only when the cursor is seen within tol points"""
    W, H = c.info()['points']; rot = c.info()['rot']; last = 'no cursor'
    def grab(tag):
        time.sleep(0.4); f = f'{OUT}/{p}-aim-{tag}.png'; c.shot(path=f, max=900); return Image.open(f).convert('RGB')
    def _cursor(b0, m0):  # strongest colour channel, amplified: sees the grey dot on coloured buttons too
        r_, g_, b_ = ImageChops.difference(b0, m0).split(); d = ImageChops.lighter(ImageChops.lighter(r_, g_), b_).point(lambda v: min(255, v * 2))
        d = d.point(lambda v: 255 if v > 35 else 0); w, h = d.size; u = min(w, h)  # the dot is ~5 % of the short side, whichever way the screen is turned
        cw, ch = int(u * 0.12), int(u * 0.12)
        for box in ((0, 0, cw, ch), (w - cw, 0, w, ch), (0, h - ch, cw, h), (w - cw, h - ch, w, h)): d.paste(0, box)
        px, seen, good = d.load(), set(), []
        for y0 in range(0, h, 2):
            for x0 in range(0, w, 2):
                if px[x0, y0] and (x0, y0) not in seen:
                    st_, xs, ys = [(x0, y0)], [], []; seen.add((x0, y0))
                    while st_:
                        a_, b_ = st_.pop(); xs.append(a_); ys.append(b_)
                        for n_ in ((a_ + 2, b_), (a_ - 2, b_), (a_, b_ + 2), (a_, b_ - 2)):
                            if 0 <= n_[0] < w and 0 <= n_[1] < h and px[n_] and n_ not in seen: seen.add(n_); st_.append(n_)
                    bw, bh = max(xs) - min(xs) + 1, max(ys) - min(ys) + 1
                    if 0.03 * u <= bw <= 0.08 * u and 0.6 <= bw / bh <= 1.6: good.append(((max(xs) + min(xs)) / 2 / w, (max(ys) + min(ys)) / 2 / h))
        return good[0] if len(good) == 1 else None
    _call('rel', dx=-3000, dy=-3000, step=127, us=4000); bg = grab('bg')
    if (bg.size[0] > bg.size[1]) != (W > H): W, H = H, W
    k = 0.8; c.call('move', x=x * k, y=y * k); g = 0.5; q = _cursor(bg, grab('m')); prev = None
    for i in range(tries):
        if not q:  # off the edge or over something busy: start again from nearer the middle
            k -= 0.15; c.call('move', x=x * max(k, 0.2), y=y * max(k, 0.2)); q = _cursor(bg, grab('m')); prev = None; continue
        ex, ey = (x - q[0]) * W, (y - q[1]) * H; last = (round(ex, 1), round(ey, 1))
        if abs(ex) <= tol and abs(ey) <= tol:
            time.sleep(0.35); q2 = _cursor(bg, grab('v'))  # still there: the pointer has stopped
            if q2 and abs(x - q2[0]) * W <= tol + 2 and abs(y - q2[1]) * H <= tol + 2:
                r = c.call('click') if click else {'ok': True}
                r['err_pt'] = last; return r
            q = q2; continue
        if prev:
            want, got = prev[0], ((q[0] - prev[1][0]) * W, (q[1] - prev[1][1]) * H)
            w2 = want[0] ** 2 + want[1] ** 2
            if w2 > 25: g = min(2.0, max(0.12, g * max(0.2, (want[0] * got[0] + want[1] * got[1]) / w2)))
        print('   aim', last, 'g', round(g, 2), flush=True); prev = ((ex, ey), q); ux, uy = ex / g, ey / g
        dx, dy = ux, uy  # the daemon turns rel itself
        _call('rel', dx=int(round(dx)), dy=int(round(dy)), step=4, us=16000)
        q = _cursor(bg, grab('n'))
    return {'ok': False, 'error': 'aim missed', 'err_pt': last}
ok = True; SC = (1.0, 1.0)  # sc: how far `move` really goes compared with what was asked
_call = c.call


def scaled(cmd, **kw):
    if cmd == 'move': kw['x'], kw['y'] = kw['x'] / SC[0], kw['y'] / SC[1]
    return _call(cmd, **kw)
c.call = scaled


for st in sys.argv[2:]:
    k, _, a = st.partition(':')
    if k == 'sc': v = [float(q) for q in a.split(',')]; SC = (v[0], v[-1]); r = {'ok': True}
    elif k == 'connect':
        t0 = time.time()
        while True:
            r = c.call('connect')
            if r.get('ok') or 'unknown phone' not in str(r.get('error')) or time.time() - t0 > 40: break
            time.sleep(0.5)
    elif k == 'home': r = c.home()
    elif k == 'open': r = c.open_app(a)
    elif k in ('tt', 'te', 'ttn'):
        n = 0
        if k == 'ttn': a, _, n = a.rpartition('@'); n = int(n)
        l = locate_text(a, k == 'te', n)
        if not l: r = {'ok': False, 'error': 'no text ' + a}
        else:
            x, y = center(l); r = c.tap_cl(x, y, tol=8, loose=16); r['text'] = l['text']; r['x'], r['y'] = round(x, 3), round(y, 3)
    elif k == 'xy': x, y = map(float, a.split(',')); r = c.tap_cl(x, y, tol=8, loose=14)
    elif k == 'mv': x, y = map(float, a.split(',')); r = c.call('move', x=x, y=y)
    elif k == 'row':
        t, _, x = a.rpartition(','); l = locate_text(t, True) or locate_text(t)
        if not l: r = {'ok': False, 'error': 'no row ' + t}
        else: y = center(l)[1]; c.call('move', x=float(x), y=y); time.sleep(0.35); r = c.call('click'); r['y'] = round(y, 3)
    elif k == 'rot': r = c.call('pointer', rot=int(a))
    elif k == 'below':
        t, _, dy = a.rpartition(','); l = locate_text(t)
        if not l: r = {'ok': False, 'error': 'no text ' + t}
        else: x, y = center(l); y += float(dy); c.call('move', x=x, y=y); time.sleep(0.35); r = c.call('click'); r['x'], r['y'] = round(x, 3), round(y, 3)
    elif k == 'xt': x, y = map(float, a.split(',')); r = aim(x, y)
    elif k == 'am': x, y = map(float, a.split(',')); r = aim(x, y, click=False)
    elif k == 'at':
        l = locate_text(a, True) or locate_text(a)
        if not l: r = {'ok': False, 'error': 'no text ' + a}
        else: r = aim(*center(l), tol=8)
    elif k == 'vis':  # vis:Text - scroll in small steps until the text sits clear of the edges (and of the home bar)
        r = {'ok': False, 'error': 'never visible: ' + a}
        for i in range(7):
            l = locate_text(a)
            if l and 0.27 < center(l)[1] < 0.9: r = {'ok': True, 'y': round(center(l)[1], 3)}; break
            up = not (l and center(l)[1] <= 0.27)
            c.swipe(0.72, 0.72 if up else 0.45, 0.72, 0.45 if up else 0.72, ms=450); time.sleep(0.7)
    elif k == 'rl': x, y = map(float, a.split(',')); r = _call('rel', dx=int(x), dy=int(y), step=4, us=16000)
    elif k == 'clk': r = c.call('click')
    elif k == 'mc': x, y = map(float, a.split(',')); c.call('move', x=x, y=y); time.sleep(0.35); r = c.call('click')
    elif k in ('wait', 'gone'):
        t, _, s = a.partition('@'); r = c.wait_text(t, timeout=float(s or 8), gone=(k == 'gone'))
    elif k == 'type': r = c.type(a)
    elif k == 'key': r = c.key(a)
    elif k == 'sw': v = [float(q) for q in a.split(',')]; r = c.swipe(*v[:4], ms=int(v[4]) if len(v) > 4 else 280)
    elif k == 'sleep': time.sleep(float(a)); r = {'ok': True}
    elif k == 'pc': r = {'ok': True, 'pc': check_pointer(c)}; print(r)
    elif k == 'shot': r = c.shot(path=f'{OUT}/{p}-{a or "s"}.png', max=1100)
    elif k == 'ocr': r = {'ok': True}  # the text is printed at the end anyway
    else: r = {'ok': False, 'error': 'unknown step ' + st}
    print(st[:60], brief(r), flush=True)
    if not r.get('ok'): ok = False; break
time.sleep(0.5); c.shot(path=f'{OUT}/{p}-last.png', max=1100)
o = c.ocr()
if 'lines' not in o: print('OCR', o); sys.exit(2)
for l in o['lines']: print('   %.2f %.2f  %s' % (l['x'] + l.get('w', 0) / 2, l['y'] + l.get('h', 0) / 2, l['text'][:90]))
sys.exit(0 if ok else 1)
