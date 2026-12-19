"""Tests without a phone: fake USB tools, a temporary state folder, the daemon in --dry mode (no Bluetooth, no camera).
Run: .venv/bin/python -m unittest discover tests        (after ./build.sh)
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
from iphone_hid import Client, sample_image  # noqa: E402

DAEMON = os.path.join(ROOT, "build", "iPhoneHID.app", "Contents", "MacOS", "iphonehidd")
A, B, MINE = "a" * 40, "b" * 40, "c" * 40


class Case(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="ih", dir="/tmp")  # short: a unix socket path must fit 104 bytes
        self.tools, self.home = os.path.join(self.dir, "t"), os.path.join(self.dir, "h")
        os.makedirs(self.tools)
        os.makedirs(self.home)
        self.env = {**os.environ, "IPHONE_HID_HOME": self.home, "IPHONE_HID_TOOLS": self.tools}
        self.tool("idevice_id", 'cat "%s/usb"' % self.tools)
        self.tool("ideviceinfo", 'echo "$2" >> "{0}/asked"\n[ -f "{0}/$2" ] || exit 1\n'
                                 'if [ "$3" = -k ]; then sed -n "s/^$4: //p" "{0}/$2"; else cat "{0}/$2"; fi'.format(self.tools))
        self.phone(A, "00:00:5e:00:53:01", "00:00:5E:00:53:11", "Test A")
        self.phone(B, "00:00:5e:00:53:02", "00:00:5E:00:53:12", "Test B")
        self.usb(A)
        self.proc = None

    def tearDown(self):
        if self.proc:
            self.proc.kill()
            self.proc.wait()
        shutil.rmtree(self.dir)

    def tool(self, name, body):
        path = os.path.join(self.tools, name)
        with open(path, "w") as f:
            f.write("#!/bin/sh\n" + body + "\n")
        os.chmod(path, 0o755)

    def phone(self, udid, wifi, bt, name):
        with open(os.path.join(self.tools, udid), "w") as f:
            f.write("BluetoothAddress: %s\nDeviceName: %s\nProductType: iPhone10,3\nProductVersion: 16.7\nWiFiAddress: %s\n"
                    % (bt, name, wifi))

    def usb(self, *udids):
        with open(os.path.join(self.tools, "usb"), "w") as f:
            f.write("".join(u + "\n" for u in udids))

    def asked(self):
        path = os.path.join(self.tools, "asked")
        if not os.path.exists(path):
            return []
        with open(path) as f:
            return f.read().split()

    def cli(self, *args):
        r = subprocess.run([sys.executable, os.path.join(ROOT, "iphone_hid.py"), *args], env=self.env, capture_output=True, text=True)
        return r.returncode, r.stdout + r.stderr

    def registry(self):
        with open(os.path.join(self.home, "phones.json")) as f:
            return json.load(f)

    def start(self):
        self.proc = subprocess.Popen([DAEMON, "--dry", "--home", self.home, "--registry", os.path.join(self.home, "phones.json")],
                                     env=self.env)
        self.until(lambda: self.cli("status")[0] == 0, "daemon did not start")

    def names(self):
        return [p["name"] for p in json.loads(self.cli("status")[1])["phones"]]

    def until(self, check, msg, timeout=15):
        t = time.time()
        while time.time() - t < timeout:
            if check():
                return
            time.sleep(0.2)
        self.fail(msg)


class Registry(Case):
    def test_add_rename_remove(self):
        self.assertIn("new", self.cli("phones")[1])
        self.assertEqual(self.cli("add", "a1")[0], 0)
        self.assertEqual(self.registry(), {"a1": {"mac": "00:00:5e:00:53:01", "model": "iPhone10,3"}})
        self.assertEqual(self.cli("add", "a2", A)[0], 0)
        self.assertEqual(list(self.registry()), ["a2"])
        self.assertEqual(self.cli("remove", "a2")[0], 0)
        self.assertEqual(self.registry(), {})

    def test_add_never_guesses(self):
        self.usb(A, B)
        self.assertEqual(self.cli("add", "a1")[0], 1)
        self.assertEqual(self.cli("add", "a1", A)[0], 0)
        self.assertEqual(self.cli("add", "a1", B)[0], 1)  # the name is taken by another phone
        for bad in ("doctor", "two words", "-x", ""):
            self.assertEqual(self.cli("add", bad, B)[0], 2, bad)
        self.assertEqual(list(self.registry()), ["a1"])

    def test_denied_phone_is_not_asked_anything(self):
        self.usb(A, MINE)
        self.assertEqual(self.cli("deny", MINE, "personal")[0], 0)
        self.cli("phones"), self.cli("doctor"), self.cli("add", "x", MINE)
        self.assertNotIn(MINE, self.asked())
        self.assertFalse(os.path.exists(os.path.join(self.home, "phones.json")))

    def test_untrusted_phone(self):
        self.usb(MINE)  # ideviceinfo has no answer for it
        self.assertIn("tap Trust", self.cli("phones")[1])
        self.assertEqual(self.cli("add", "x", MINE)[0], 1)

    def test_no_daemon(self):
        rc, out = self.cli("a1", "ocr")
        self.assertEqual(rc, 1)
        self.assertIn("daemon start", out)


@unittest.skipUnless(os.path.exists(DAEMON), "run ./build.sh first")
class Daemon(Case):
    def test_changes_apply_without_restart(self):
        self.usb(A, MINE)
        self.cli("deny", MINE)
        self.start()
        self.until(lambda: A in self.asked(), "the USB list was not read")
        self.assertEqual(self.names(), [])  # on USB but not registered
        self.cli("add", "a1")
        self.until(lambda: self.names() == ["a1"], "an added phone did not appear")
        self.cli("add", "a2", A)
        self.until(lambda: self.names() == ["a2"], "a renamed phone kept its old name")
        self.assertNotIn(MINE, self.asked())

    def test_only_registered_phones(self):
        self.cli("add", "a1")
        self.start()
        self.until(lambda: self.names() == ["a1"], "the phone did not appear")
        self.assertIn("no HID link", self.cli("a1", "tap", "0.5", "0.5")[1])
        self.assertIn("unknown phone", self.cli("other", "home")[1])
        self.cli("deny", A)
        self.until(lambda: "unknown phone" in self.cli("a1", "home")[1], "a denied phone still resolves")

    def test_text_recognition(self):
        self.start()
        img = os.path.join(self.dir, "s.png")
        sample_image(img)
        c = Client(path=os.path.join(self.home, "iphonehidd.sock"), timeout=200)
        r = c.call("ocr_image", path=img)
        self.assertEqual([l["text"] for l in r.get("lines", [])], ["Continue"], r)
        self.assertFalse(c.call("ocr_image", path="/nowhere.png")["ok"])
        c.close()

    def test_second_copy_exits_and_quit_stops(self):
        self.start()
        second = subprocess.run([DAEMON, "--dry", "--home", self.home], env=self.env, timeout=15)
        self.assertEqual(second.returncode, 0)
        self.cli("daemon", "stop")
        self.assertEqual(self.proc.wait(timeout=10), 0)


@unittest.skipUnless(os.path.exists(os.path.join(ROOT, "build", "ocr")), "run ./build.sh first")
class OCR(unittest.TestCase):
    def test_text_and_place(self):
        with tempfile.TemporaryDirectory() as d:
            sample_image(os.path.join(d, "s.png"))
            r = subprocess.run([os.path.join(ROOT, "build", "ocr"), os.path.join(d, "s.png"), "accurate", "cpu"],
                               capture_output=True, text=True, timeout=120)
        hit = [l for l in json.loads(r.stdout) if l["text"] == "Continue"]
        self.assertEqual(len(hit), 1, r.stdout)
        self.assertAlmostEqual(hit[0]["y"] + hit[0]["h"] / 2, 1240 / 1624, delta=0.03)


if __name__ == "__main__":
    unittest.main()
