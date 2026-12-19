// iphonehidd: drives iPhones from this Mac. No jailbreak, no Developer Mode, no extra hardware.
//   Input: the Mac is a Bluetooth Classic HID keyboard + mouse for each iPhone (private CoreBluetooth).
//   Output: USB screen capture (the QuickTime path) kept open per phone, plus on-device OCR (Apple Vision).
//   One long-running process, one unix socket (JSON lines), several phones at once.
// Client and CLI: iphone_hid.py. Build: build.sh. Behaviour of real phones, worth reading first: docs/NOTES.md.
//
// ---- How it works (seen on macOS 15.7 - 27.2, Apple silicon; iPhones on iOS 16, 18, 26, 27) ----
// Bluetooth HID
// - Public BLE HID (CBPeripheralManager + 0x1812) is refused: "The specified UUID is not allowed".
// - SDP record: build an IOBluetooth-style dictionary, convert with the private
//   -[BluetoothDeviceManager _serviceToNSData:] (bluetoothd's own element format), then
//   -[CBClassicManager addServiceWithData:]. Keys must enumerate in ascending attribute order (SortedDict in
//   hidrecord.h), and the manager must pass the system Bluetooth permission check first: call -checkForTCC
//   (asks the user; never force -setTccApproved:) until -tccApproved is YES, or addServiceWithData returns 0.
//   One record serves every phone: each iPhone that connects gets its own pair of L2CAP channels.
// - -setBTDiscoverable:YES makes the Mac show up in the iPhone's Bluetooth list: needed for the first pairing only,
//   so it is off unless asked ("discoverable" command or --discoverable).
// - Incoming L2CAP 0x11 (control) / 0x13 (interrupt): CoreBluetooth closes channels nobody holds. Swizzle
//   -[CBClassicPeer handleMsg:args:] (msg 27 = channel opened, 28 = closed), install
//   -[CBClassicPeer setConnectL2CAPCallback:] (^(CBL2CAPChannel *, NSInteger result)) and also adopt channels
//   from -L2CAPChannels after the original handler; keep strong references. -addressString keys the phone.
// - The channel socket has a 75 s receive timeout: never block in a stream read. Use the native fd
//   (kCFStreamPropertySocketNativeHandle), write() reports, poll() before recv() on the control channel and
//   answer GET_REPORT / GET_PROTOCOL / GET_IDLE there.
// - Clicks: iOS ignores the button when it arrives in both mouse reports. Move with the absolute report (id 1),
//   press with the relative report (id 7) only. Swipe = button down in the relative report, then relative
//   steps with the button held, then button up (absolute moves while held do not drag; arrows / wheel do not
//   scroll most feeds). One relative unit is about one screen point at low speed.
// - iOS 16 ignores the absolute report (the cursor does not move); relative works. Use pointer rel + calibrate:
//   corner, then x, then y at 8 units / 16 ms along a measured curve (pointer.json, kept across restarts).
//   A tap costs ~1.5-4 s there: the move is slow on purpose.
// - AssistiveTouch must be on while a pointer is connected; the cursor is a grey dot and shows up in the USB
//   capture, which is how `calibrate` finds it.
// - Keep-alive: a bare Left Control press every 20 s while idle keeps a connected phone from auto-locking.
// - Cmd+H = Home, Cmd+Space = Spotlight (open an app by typing its name). US layout only; text that the US
//   layout cannot type is skipped.
// Reconnect (works from the Mac, no tap on the phone, ~1-3 s)
// - First pairing is iPhone-initiated (Settings -> Bluetooth -> the Mac); the phone opens 0x11 then 0x13.
// - Afterwards the Mac reconnects by itself: -[CBClassicManager connectPeer:options:@{}] (nil options crashes)
//   pages the phone, bluetoothd runs its own SDP query and reports "connection complete" (manager msg 55).
//   Open 0x11 right then, and 0x13 as soon as 0x11 is up (-[CBClassicPeer openL2CAPChannel:]). bluetoothd drops
//   an ACL with no profile on it ~1.2 s after its SDP query, so do not wait with a sleep.
//   Read bluetoothd with: /usr/bin/log show --last 5m --predicate 'process == "bluetoothd"'.
// - The daemon reconnects only phones that already had an HID link (known.json "hid": true): connectPeer to an
//   unpaired phone would start a pairing. Backoff 30 s .. 5 min while a phone is away. --no-reconnect turns it off.
// USB capture
// - iPhone screens appear as AVCaptureDevice (external, muxed) once kCMIOHardwarePropertyAllowScreenCaptureDevices
//   is set. Up to macOS 15 uniqueID carried the phone's UDID; on macOS 27 it is a UUID and nothing in AVFoundation,
//   CoreMediaIO or CoreAudio carries the UDID, so the daemon matches localizedName == DeviceName and refuses when two
//   USB iPhones share a name (captureDeviceFor; `bindcap` settles it). Needs camera permission (prompt on first run)
//   and a trusted USB pairing. Starting a session costs ~4-5 s, so the session stays open per phone and a
//   screenshot is the latest frame (fresh = wait for a frame newer than the request): ~30 fps, 13-30 ms JPEG.
// - Vision's first OCR after a macOS update can take ~45 s (model load), then ~0.1-0.7 s. On macOS 27.2 Vision's
//   default (Neural Engine) path can hang for good, so OCR is pinned to the GPU (--ocr-device).
// - While a capture session is open iOS treats the screen as recorded (status bar frozen at 9:41).
//   --capture-idle S stops a phone's session after S idle seconds (the next screenshot then waits ~1-5 s).
// - The first frames after start are partial: skip 3.
// Allowlist
// - Only registered phones are touched: Wi-Fi MAC in phones.json, seen over USB once so the Bluetooth address is
//   learned (known.json). deny.json beats everything: a denied UDID is not queried over USB; a denied or unknown
//   Bluetooth address gets no channel, no reconnect, no capture, and writeChan refuses it as the last check.
// Several phones at once
// - Five links held at once. Link drops come in bursts, "closed by the phone", when this Mac pages a phone that does
//   not answer while others are being driven; reconnectTick retries such a phone only while nobody is driven.
// - Same-named phones ("iPhone" x4): bindcap blinks the phone over HID (Spotlight open/close) and binds the capture
//   device whose frames react; the ID is kept in known.json.
// - iOS 16 turns the relative pointer with the phone's physical orientation: rot, found by calibrate / pointer-check.
// Private APIs may break on macOS updates.
//
// Usage: iphonehidd [--home DIR] [--registry phones.json] [--discoverable] [--no-reconnect] [--capture-idle S]
//                   [--ocr-device gpu|cpu|auto] [--dry]        (launched via `iphone daemon start`)
//   --dry: registry, USB list and socket only, no Bluetooth and no camera, so no permission prompts (tests/).
// Socket protocol: one JSON object per line in, one per line out. {"cmd": "...", "phone": "NAME", ...}.
#import <AVFoundation/AVFoundation.h>
#import <CoreML/CoreML.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <CoreImage/CoreImage.h>
#import <CoreMediaIO/CMIOHardware.h>
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>

#include "hidrecord.h"

static NSString *gHome, *gLogPath, *gRegistryPath, *gSockPath;
static double now(void) { return CFAbsoluteTimeGetCurrent(); }

static void L(NSString *fmt, ...) {
    va_list a;
    va_start(a, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:a];
    va_end(a);
    static NSDateFormatter *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [NSDateFormatter new]; f.dateFormat = @"MM-dd HH:mm:ss.SSS"; });
    @synchronized(f) {
        FILE *fp = fopen(gLogPath.UTF8String, "a");
        if (fp) { fprintf(fp, "[%s] %s\n", [f stringFromDate:[NSDate date]].UTF8String, s.UTF8String); fclose(fp); }
    }
}
static NSString *hexb(const uint8_t *b, NSInteger n) {
    NSMutableString *h = [NSMutableString string];
    for (NSInteger i = 0; i < n && i < 48; i++) [h appendFormat:@"%02x ", b[i]];
    return h;
}
static id callId(id o, const char *sel) { return o ? ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)) : nil; }
static NSString *oneLine(id o) {
    return [[[o description] componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
}

// ---------------------------------------------------------------- phones

@interface Phone : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(copy) NSString *udid, *name, *deviceName, *product, *ios, *wifi, *bt;
@property(strong) id peer, control, interrupt;  // CBClassicPeer, CBL2CAPChannel x2
@property double lastCmd, linkUpAt, linkDownAt;
@property(strong) AVCaptureSession *session;
@property(strong) AVCaptureDevice *capDev;
@property(copy) NSString *capUID;  // capture device matched to this phone (macOS 26+: a UUID, not the UDID)
@property(strong) NSCondition *cond;
@property double frameAt, capStartAt;
@property long frames;
@property size_t pxW, pxH;
@property(copy) NSString *pointer;  // "abs" (iOS 17+ proven) or "rel" (home to a corner, then relative steps)
@property double gain;              // rel mode: relative units per screen point (when there is no curve)
@property int rot;                  // rel mode: how far iOS turns our axes (0/90/180/270), see unrotate()
@property(copy) NSArray *curve;     // rel mode: measured [[units, points], ...] for a one-axis move from the edge (calibrate)
@property BOOL usbSeen, infoFailed, hidKnown, probing;  // probing: bindcap owns the capture session; hidKnown: had an HID link before = paired, safe to reconnect
@property double nextReconnect, lastFrameReq;
@property(strong) NSRecursiveLock *busy;  // one command at a time per phone
@end

@implementation Phone {
    CMSampleBufferRef _latest;
}
- (instancetype)init {
    if ((self = [super init])) { _cond = [NSCondition new]; _pointer = @"abs"; _gain = 1.0; _busy = [NSRecursiveLock new]; }
    return self;
}
- (NSString *)label {
    for (NSString *v in @[ self.name ?: @"", self.deviceName ?: @"", self.bt ?: @"", self.udid ?: @"" ]) if (v.length) return v;
    return @"?";
}
- (BOOL)hidReady { return self.interrupt != nil; }
// Screen size in points: from the capture frame when we have one, else from the model.
- (CGSize)points {
    if (self.pxW) {
        double scale = (self.pxW == 828 || self.pxW == 750 || self.pxW == 640) ? 2 : 3;
        return CGSizeMake(self.pxW / scale, self.pxH / scale);
    }
    NSDictionary *t = @{@"iPhone10,3" : @"375x812", @"iPhone10,6" : @"375x812", @"iPhone11,8" : @"414x896",
                        @"iPhone12,1" : @"414x896", @"iPhone12,3" : @"375x812", @"iPhone12,5" : @"414x896",
                        @"iPhone14,2" : @"390x844", @"iPhone14,3" : @"428x926"};
    NSArray *p = [(t[self.product ?: @""] ?: @"390x844") componentsSeparatedByString:@"x"];
    return CGSizeMake([p[0] doubleValue], [p[1] doubleValue]);
}
- (void)captureOutput:(AVCaptureOutput *)o didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)c {
    CVPixelBufferRef px = CMSampleBufferGetImageBuffer(sb);
    if (!px) return;
    [_cond lock];
    if (++_frames > 3) {
        if (_latest) CFRelease(_latest);
        _latest = (CMSampleBufferRef)CFRetain(sb);
        _frameAt = now();
        _pxW = CVPixelBufferGetWidth(px);
        _pxH = CVPixelBufferGetHeight(px);
    }
    [_cond broadcast];
    [_cond unlock];
}
// Retained pixel buffer of the latest frame; fresh = wait (up to timeout) for a frame newer than this call.
- (CVPixelBufferRef)copyFrame:(BOOL)fresh timeout:(double)timeout age:(double *)age stale:(BOOL *)stale {
    double t0 = now();
    [_cond lock];
    if (fresh)
        while (_frameAt <= t0 && now() - t0 < timeout) [_cond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    CVPixelBufferRef px = _latest ? CMSampleBufferGetImageBuffer(_latest) : NULL;
    if (px) CVPixelBufferRetain(px);
    if (age) *age = _frameAt ? now() - _frameAt : -1;
    if (stale) *stale = fresh && _frameAt <= t0;
    [_cond unlock];
    return px;
}
- (void)dropFrames {
    [_cond lock];
    if (_latest) CFRelease(_latest);
    _latest = NULL;
    _frameAt = 0;
    _frames = 0;
    [_cond unlock];
}
@end

static NSObject *gLock;
static NSMutableArray<Phone *> *gPhones;
static NSMapTable *gFD;      // channel -> native fd
static NSMutableSet *gKeep;  // peers and channels CoreBluetooth would otherwise drop
static NSMutableDictionary *gKnown;  // BT address -> {name, udid, ...}: lets a BT-only phone keep its registry name
static NSDictionary *gRegistry;
static id gCM;
static dispatch_queue_t gQ;
static CIContext *gCI;
static BOOL gDry = NO;  // --dry: no Bluetooth, no camera
static BOOL gCameraOK, gDiscoverable = NO;  // on only while pairing a new phone (--discoverable / "discoverable")
static double gStartAt;

static void saveKnown(void) {
    NSData *d;
    @synchronized(gLock) { d = [NSJSONSerialization dataWithJSONObject:gKnown options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil]; }
    [d writeToFile:[gHome stringByAppendingPathComponent:@"known.json"] atomically:YES];
}
static void loadRegistry(void) {
    NSData *d = [NSData dataWithContentsOfFile:gRegistryPath];
    NSDictionary *r = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    gRegistry = [r isKindOfClass:NSDictionary.class] ? r : @{};
}
static NSString *registryNameForWiFi(NSString *mac) {
    if (!mac) return nil;
    for (NSString *k in gRegistry) {
        NSString *m = gRegistry[k][@"mac"];
        if ([m isKindOfClass:NSString.class] && [m caseInsensitiveCompare:mac] == NSOrderedSame) return k;
    }
    return nil;
}
// Allowlist: the daemon only touches registered phones, i.e. phones whose Wi-Fi MAC is in phones.json (learned over USB,
// remembered in known.json by Bluetooth address). deny.json (runtime folder) beats everything: a denied
// UDID is not even queried over USB, a denied Bluetooth address gets no channel, no reconnect, no input.
static NSSet *gDeny;
static void loadDeny(void) {
    NSData *d = [NSData dataWithContentsOfFile:[gHome stringByAppendingPathComponent:@"deny.json"]];
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    NSMutableSet *s = [NSMutableSet set];
    for (NSDictionary *e in ([j isKindOfClass:NSDictionary.class] ? j[@"phones"] : nil))
        for (NSString *k in @[ @"bt", @"udid" ])
            if ([e isKindOfClass:NSDictionary.class] && [e[k] isKindOfClass:NSString.class]) [s addObject:[e[k] uppercaseString]];
    gDeny = s;
}
// Pointer settings per phone (pointer.json in the runtime folder), written by the "pointer" command (calibrate).
static NSMutableDictionary *gPointerPrefs;
static void loadPointerPrefs(void) {
    NSData *d = [NSData dataWithContentsOfFile:[gHome stringByAppendingPathComponent:@"pointer.json"]];
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil] : nil;
    gPointerPrefs = [j isKindOfClass:NSMutableDictionary.class] ? j : [NSMutableDictionary dictionary];
}
static void applyPointerPrefs(Phone *p) {
    NSDictionary *e = p.name ? gPointerPrefs[p.name] : nil;
    if (![e isKindOfClass:NSDictionary.class]) return;
    if ([e[@"mode"] isKindOfClass:NSString.class]) p.pointer = [e[@"mode"] isEqualToString:@"rel"] ? @"rel" : @"abs";
    if ([e[@"gain"] isKindOfClass:NSNumber.class]) p.gain = [e[@"gain"] doubleValue];
    if ([e[@"curve"] isKindOfClass:NSArray.class]) p.curve = e[@"curve"];
    if ([e[@"rot"] isKindOfClass:NSNumber.class]) p.rot = [e[@"rot"] intValue];
}
static void savePointerPrefs(Phone *p) {
    if (!p.name) return;
    @synchronized(gLock) {
        gPointerPrefs[p.name] = @{@"mode" : p.pointer, @"gain" : @(p.gain), @"curve" : p.curve ?: @[], @"rot" : @(p.rot)};
        NSData *d = [NSJSONSerialization dataWithJSONObject:gPointerPrefs options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
        [d writeToFile:[gHome stringByAppendingPathComponent:@"pointer.json"] atomically:YES];
    }
}
static BOOL denied(NSString *btOrUDID) { return btOrUDID.length && [gDeny containsObject:btOrUDID.uppercaseString]; }
static BOOL registered(NSString *name) { return name.length && gRegistry[name] != nil; }
static BOOL allowedBT(NSString *addr) {
    if (!addr.length || denied(addr)) return NO;
    NSDictionary *k;
    @synchronized(gLock) { k = gKnown[addr.uppercaseString]; }
    return registered(k[@"name"]) && !denied(k[@"udid"]);
}
static BOOL allowedPhone(Phone *p) { return p && !denied(p.bt) && !denied(p.udid) && registered(p.name); }
static void logOnce(NSString *key, NSString *msg) {
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet set]; });
    @synchronized(seen) {
        if ([seen containsObject:key]) return;
        [seen addObject:key];
    }
    L(@"%@", msg);
}

static Phone *phoneForBT(NSString *addr, BOOL create) {
    if (!addr.length) return nil;
    addr = addr.uppercaseString;
    @synchronized(gLock) {
        for (Phone *p in gPhones) if ([p.bt isEqualToString:addr]) return p;
        if (!create || !allowedBT(addr)) return nil;
        Phone *p = [Phone new];
        p.bt = addr;
        NSDictionary *k = gKnown[addr];
        if (k) {
            NSString *(^v)(NSString *) = ^NSString *(NSString *key) { return [k[key] length] ? k[key] : nil; };
            p.name = v(@"name"); p.udid = v(@"udid"); p.deviceName = v(@"device_name"); p.product = v(@"product"); p.ios = v(@"ios"); p.wifi = v(@"wifi");
            p.hidKnown = [k[@"hid"] boolValue];
            p.capUID = v(@"cap_uid");  // set by bindcap; capture device IDs stay the same across restarts and days
        }
        applyPointerPrefs(p);
        [gPhones addObject:p];
        return p;
    }
}

static NSString *norm(NSString *s) {
    NSString *t = [[s lowercaseString] stringByReplacingOccurrencesOfString:@"’" withString:@"'"];
    NSArray *w = [t componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [[w filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
}

// Registry name, a UDID (or its prefix), a Bluetooth address, the device name; empty = the only phone with a link.
static Phone *resolvePhone(NSString *key, NSString **err) {
    @synchronized(gLock) {
        if (!key.length) {
            NSArray *ready = [gPhones filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(Phone *p, id b) {
                return allowedPhone(p) && (p.hidReady || p.session);
            }]];
            if (ready.count == 1) return ready[0];
            *err = ready.count ? @"several phones are connected: pass phone" : @"no phone connected";
            return nil;
        }
        for (Phone *p in gPhones) {
            if (!allowedPhone(p)) continue;
            for (NSString *v in @[ p.name ?: @"", p.bt ?: @"", p.udid ?: @"", p.deviceName ?: @"" ])
                if (v.length && [v caseInsensitiveCompare:key] == NSOrderedSame) return p;
        }
        for (Phone *p in gPhones)
            if (allowedPhone(p) && key.length >= 8 && [[p.udid uppercaseString] hasPrefix:key.uppercaseString]) return p;
    }
    *err = [NSString stringWithFormat:@"unknown phone %@ (only phones added with `iphone add`, seen over USB once)", key];
    return nil;
}

// ---------------------------------------------------------------- Bluetooth HID

static int fdOf(id ch) {
    @synchronized(gLock) {
        NSNumber *n = [gFD objectForKey:ch];
        if (n) return n.intValue;
    }
    NSOutputStream *o = [ch outputStream];
    if (o.streamStatus == NSStreamStatusNotOpen) [o open];
    NSData *h = [o propertyForKey:(__bridge NSString *)kCFStreamPropertySocketNativeHandle];
    int fd = -1;
    if (h.length >= sizeof(int)) [h getBytes:&fd length:sizeof(int)];
    @synchronized(gLock) { [gFD setObject:@(fd) forKey:ch]; }
    return fd;
}

static void linkDown(Phone *p, id ch, NSString *why) {
    @synchronized(gLock) {
        BOOL was = p.interrupt != nil;
        if (!ch || ch == p.interrupt) p.interrupt = nil;
        if (!ch || ch == p.control) p.control = nil;
        if (was && !p.interrupt) { p.linkDownAt = now(); L(@"%@: HID link down (%@)", p.label, why); }
    }
}

static BOOL writeChan(Phone *p, id ch, const uint8_t *b, NSInteger n) {
    if (!ch) return NO;
    if (!allowedPhone(p)) { logOnce([@"w" stringByAppendingString:p.bt ?: @"?"], [NSString stringWithFormat:@"refused to write to %@: not a registered phone", p.bt]); return NO; }
    int fd = fdOf(ch);
    ssize_t w = fd >= 0 ? write(fd, b, (size_t)n) : -1;
    if (w != n) {
        L(@"%@: write %zd/%ld fd %d errno %d (%s)", p.label, w, (long)n, fd, errno, strerror(errno));
        linkDown(p, ch, @"write failed");
        return NO;
    }
    return YES;
}

static void serveControl(Phone *p, id ch) {
    int fd = fdOf(ch);
    uint8_t buf[256];
    for (;;) {
        struct pollfd pf = {fd, POLLIN, 0};
        int pr = poll(&pf, 1, 1000);
        @synchronized(gLock) { if (p.control != ch) { L(@"%@: control thread: channel replaced, exit", p.label); return; } }
        if (pr == 0) continue;
        if (pr < 0 || (pf.revents & (POLLERR | POLLHUP | POLLNVAL))) { L(@"%@: control poll ended revents 0x%x", p.label, pf.revents); break; }
        ssize_t n = recv(fd, buf, sizeof buf, MSG_DONTWAIT);
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == ETIMEDOUT)) continue;
        if (n <= 0) { L(@"%@: control recv ended (%zd) errno %d", p.label, n, errno); break; }
        L(@"%@: control <- %@", p.label, hexb(buf, n));
        uint8_t type = buf[0] >> 4, reply[16] = {0};
        NSInteger rlen = 1;  // HANDSHAKE: successful
        if (type == 0x4) {   // GET_REPORT
            uint8_t rid = n > 1 ? buf[1] : 0;
            reply[0] = 0xA1; reply[1] = rid;
            rlen = rid == 1 ? 7 : rid == 7 ? 6 : 10;
        } else if (type == 0x6) {  // GET_PROTOCOL
            reply[0] = 0xA0; reply[1] = 0x01; rlen = 2;
        } else if (type == 0x8) {  // GET_IDLE
            reply[0] = 0xA0; reply[1] = 0x00; rlen = 2;
        } else if (type == 0x1) {  // HID_CONTROL (e.g. virtual cable unplug)
            L(@"%@: HID_CONTROL op %d", p.label, buf[0] & 0x0F);
            continue;
        }
        writeChan(p, ch, reply, rlen);
    }
    linkDown(p, ch, @"control channel closed");
}

// Mac-initiated reconnect in flight: peer UUID -> phone. bluetoothd drops an idle ACL ~1.2 s after its own SDP
// query, so the HID channels must be opened on the connection-complete event (manager msg 55), not after a sleep.
static NSMutableDictionary *gPending;
static NSString *peerUUID(id peer) { return [[callId(peer, "identifier") UUIDString] uppercaseString]; }
static void openPSM(id peer, unsigned short psm) {
    dispatch_async(gQ, ^{ ((void (*)(id, SEL, unsigned short))objc_msgSend)(peer, sel_registerName("openL2CAPChannel:"), psm); });
}

static void gotChannel(id peer, id ch, long result) {
    if (!ch || result != 0) { L(@"L2CAP callback without a channel (result %ld)", result); return; }
    if (!peer) peer = callId(ch, "peer");
    NSString *addr = callId(peer, "addressString");
    Phone *p = phoneForBT(addr, YES);
    if (!p) { logOnce([@"c" stringByAppendingString:addr ?: @"?"], [NSString stringWithFormat:@"%@: not a registered phone, HID channels left to close", addr]); return; }
    unsigned psm = ((unsigned short (*)(id, SEL))objc_msgSend)(ch, @selector(PSM));
    BOOL up = NO;
    @synchronized(gLock) {
        [gKeep addObject:ch];
        [gKeep addObject:peer];
        p.peer = peer;
        if (!p.deviceName) p.deviceName = callId(peer, "name");
        if (psm == 0x11) p.control = ch;
        if (psm == 0x13) { p.interrupt = ch; up = YES; p.linkUpAt = now(); }
    }
    L(@"%@ (%@): channel psm 0x%02x fd %d", p.label, addr, psm, fdOf(ch));
    if (psm == 0x11) [NSThread detachNewThreadWithBlock:^{ serveControl(p, ch); }];
    BOOL pending;
    @synchronized(gLock) { pending = gPending[peerUUID(peer)] != nil; }
    if (psm == 0x11 && pending && !p.interrupt) { L(@"%@: reconnect: control open, opening interrupt", p.label); openPSM(peer, 0x13); }
    if (up) {
        L(@"%@: HID link up", p.label);
        if (!p.hidKnown) {
            p.hidKnown = YES;
            @synchronized(gLock) {
                NSMutableDictionary *k = [gKnown[p.bt] mutableCopy] ?: [NSMutableDictionary dictionary];
                k[@"hid"] = @YES;
                if (!k[@"device_name"] && p.deviceName) k[@"device_name"] = p.deviceName;
                gKnown[p.bt] = k;
            }
            saveKnown();
        }
    }
}

static IMP gPeerHandle, gMgrHandle;
static void peerHandle(id self, SEL _cmd, int msg, id args) {
    NSString *addr = callId(self, "addressString");
    BOOL ours = allowedBT(addr);
    if (!ours) {
        if (msg == 27) logOnce([@"p" stringByAppendingString:addr ?: @"?"], [NSString stringWithFormat:@"peer %@: not a registered phone, ignored", addr]);
        ((void (*)(id, SEL, int, id))gPeerHandle)(self, _cmd, msg, args);
        return;
    }
    if (msg == 27 || msg == 28 || msg == 56 || msg == 57) L(@"peer %@ msg %d %@", addr, msg, oneLine(args));
    if (msg == 27 && !callId(self, "connectL2CAPCallback")) {
        @synchronized(gLock) { [gKeep addObject:self]; }
        __unsafe_unretained id weakPeer = self;  // peers live in gKeep for the whole run
        void (^cb)(id, long) = ^(id ch, long result) { gotChannel(weakPeer, ch, result); };
        ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setConnectL2CAPCallback:"), cb);
    }
    if (msg == 28) {
        Phone *p = phoneForBT(addr, NO);
        unsigned psm = [args[@"kCBMsgArgPSM"] unsignedIntValue];
        if (p) linkDown(p, psm == 0x11 ? p.control : psm == 0x13 ? p.interrupt : (id)[NSNull null], @"channel closed by the phone");
    }
    ((void (*)(id, SEL, int, id))gPeerHandle)(self, _cmd, msg, args);
    // Do not rely on the callback: take any open HID channel straight from the peer's list.
    if (msg == 27 && [args[@"kCBMsgArgResult"] intValue] == 0 && [args[@"kCBMsgArgCID"] intValue] != 0) {
        Phone *p = phoneForBT(addr, YES);
        NSArray *chans = [callId(self, "L2CAPChannels") copy];
        for (id ch in chans) {
            unsigned psm = ((unsigned short (*)(id, SEL))objc_msgSend)(ch, @selector(PSM));
            BOOL known;
            @synchronized(gLock) { known = (psm == 0x11 && ch == p.control) || (psm == 0x13 && ch == p.interrupt); }
            if (!known && (psm == 0x11 || psm == 0x13)) { L(@"%@: adopting psm 0x%02x from the peer list", p.label, psm); gotChannel(self, ch, 0); }
        }
    }
}
// Manager messages, logged once per id with their args (reconnect forensics).
static void mgrHandle(id self, SEL _cmd, unsigned short msg, id args) {
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet set]; });
    BOOL first;
    @synchronized(seen) { first = ![seen containsObject:@(msg)]; [seen addObject:@(msg)]; }
    NSString *s = oneLine(args);
    if (first || msg == 52 || msg == 55 || msg == 56 || msg == 57) L(@"mgr msg %d %@", msg, s.length > 300 ? [s substringToIndex:300] : s);
    ((void (*)(id, SEL, unsigned short, id))gMgrHandle)(self, _cmd, msg, args);
    if (msg == 55 && [args[@"kCBMsgArgResult"] intValue] == 0) {  // connection complete (after bluetoothd's SDP)
        NSString *u = [[args[@"kCBMsgArgDeviceUUID"] description] uppercaseString];
        Phone *p;
        @synchronized(gLock) { p = gPending[u]; }
        if (p && p.peer && !p.control) { L(@"%@: reconnect: link up, opening control", p.label); openPSM(p.peer, 0x11); }
    }
}

static BOOL sendAbs(Phone *p, double fx, double fy) {
    uint16_t x = (uint16_t)(fmax(0, fmin(1, fx)) * 32767), y = (uint16_t)(fmax(0, fmin(1, fy)) * 32767);
    uint8_t r[7] = {0xA1, 0x01, 0, x & 0xFF, x >> 8, y & 0xFF, y >> 8};
    return writeChan(p, p.interrupt, r, 7);
}
// iOS 16 turns the relative pointer with the phone's physical orientation, even on the portrait-only Home screen: a
// phone lying on its side moves the pointer 90 degrees off. rot = how far iOS turns our
// axes, measured by calibrate: 90 = our +x moves the pointer up, our +y moves it right. Undo it before sending.
static void unrotate(Phone *p, int *dx, int *dy) {
    int x = *dx, y = *dy;
    if (p.rot == 90) { *dx = -y; *dy = x; }
    else if (p.rot == 180) { *dx = -x; *dy = -y; }
    else if (p.rot == 270) { *dx = y; *dy = -x; }
}
static BOOL sendRel(Phone *p, int dx, int dy, uint8_t btn) {
    unrotate(p, &dx, &dy);
    uint8_t r[6] = {0xA1, 0x07, btn, (uint8_t)(int8_t)dx, (uint8_t)(int8_t)dy, 0};
    return writeChan(p, p.interrupt, r, 6);
}
static BOOL sendWheel(Phone *p, int ticks) {
    uint8_t r[6] = {0xA1, 0x07, 0, 0, 0, (uint8_t)(int8_t)ticks};
    return writeChan(p, p.interrupt, r, 6);
}
static BOOL relMove(Phone *p, int dx, int dy, int step, int us) {
    BOOL ok = YES;
    do {
        int sx = MAX(-step, MIN(step, dx)), sy = MAX(-step, MIN(step, dy));
        ok = sendRel(p, sx, sy, 0) && ok;
        dx -= sx; dy -= sy;
        usleep(us);
    } while (ok && (dx || dy));
    return ok;
}
// Drag from wherever the pointer is: press, move with the button held, release. For repeated swipes in one spot
// (photo slides): no trip to the corner and back before each one (~0.2 s a swipe instead of ~2.6 s).
static BOOL relDrag(Phone *p, int dx, int dy, int step, int us) {
    BOOL ok = sendRel(p, 0, 0, 1);
    usleep(40000);
    do {
        int sx = MAX(-step, MIN(step, dx)), sy = MAX(-step, MIN(step, dy));
        ok = sendRel(p, sx, sy, 1) && ok;
        dx -= sx; dy -= sy;
        usleep(us);
    } while (ok && (dx || dy));
    usleep(30000);
    return sendRel(p, 0, 0, 0) && ok;
}
// rel mode: units to send for a one-axis move of `points` from the edge. iOS 16 (iPhone X, AssistiveTouch) applies
// pointer acceleration: small moves give more points per unit than long ones, and at 8 units / 8 ms long moves drift
// (+-6 pt on a repeat, up to 50 pt off the curve). At 8 units / 16 ms the travel is linear past ~200 units
// (0.735 pt/unit, repeats within 1 pt; 4 units / 12 ms is linear too but slower). calibrate measures the curve at that
// rate and this inverts it piecewise-linearly; without a curve, points * gain.
enum { REL_STEP = 8, REL_US = 16000 };
static int unitsFor(Phone *p, double points) {
    NSArray *c = p.curve;
    if (c.count < 2) return (int)lround(points * p.gain);
    double u0 = 0, p0 = 0;
    for (NSArray *e in c) {
        double u1 = [e[0] doubleValue], p1 = [e[1] doubleValue];
        if (p1 > p0 && points <= p1) return (int)lround(u0 + (points - p0) * (u1 - u0) / (p1 - p0));
        if (p1 > p0) { u0 = u1; p0 = p1; }
    }
    NSArray *a = c[c.count - 2], *b = c.lastObject;  // past the last point: last segment's slope
    double du = [b[0] doubleValue] - [a[0] doubleValue], dp = [b[1] doubleValue] - [a[1] doubleValue];
    return (int)lround(u0 + (points - p0) * (dp > 0 ? du / dp : p.gain));
}
// Pointer to a screen fraction. rel mode: slam into the top-left corner, then x, then y, in small slow steps, so each
// axis follows the calibrated one-axis curve.
static BOOL moveTo(Phone *p, double fx, double fy) {
    if ([p.pointer isEqualToString:@"rel"]) {
        CGSize pt = p.points;
        if (!relMove(p, -3000, -3000, 127, 4000)) return NO;
        usleep(60000);
        if (!relMove(p, unitsFor(p, fmax(0, fx) * pt.width), 0, REL_STEP, REL_US)) return NO;
        usleep(30000);
        return relMove(p, 0, unitsFor(p, fmax(0, fy) * pt.height), REL_STEP, REL_US);
    }
    return sendAbs(p, fx, fy);
}
static BOOL clickOnce(Phone *p, int holdMs) {
    BOOL ok = sendRel(p, 0, 0, 1);
    usleep(holdMs * 1000);
    return sendRel(p, 0, 0, 0) && ok;
}
static BOOL tapAt(Phone *p, double x, double y) {
    if (!moveTo(p, x, y)) return NO;
    usleep(120000);
    return clickOnce(p, 240);  // button only in the relative report (both = ignored)
}
static BOOL swipe(Phone *p, double x1, double y1, double x2, double y2, int ms) {
    int steps = MAX(6, ms / 16);
    CGSize pt = p.points;
    if (!moveTo(p, x1, y1)) return NO;
    usleep(80000);
    sendRel(p, 0, 0, 1);
    usleep(40000);
    double g = [p.pointer isEqualToString:@"rel"] ? p.gain : 1.0;
    double dx = (x2 - x1) * pt.width * g, dy = (y2 - y1) * pt.height * g, sx = 0, sy = 0;
    BOOL ok = YES;
    for (int i = 1; i <= steps && ok; i++) {
        int mx = (int)lround(dx * i / steps - sx), my = (int)lround(dy * i / steps - sy);
        sx += mx; sy += my;
        ok = sendRel(p, MAX(-127, MIN(127, mx)), MAX(-127, MIN(127, my)), 1);
        usleep((useconds_t)(ms * 1000 / steps));
    }
    usleep(30000);
    return sendRel(p, 0, 0, 0) && ok;
}

// Keyboard: report 2 = modifiers, reserved, 6 keys. US layout usages.
static BOOL sendKey(Phone *p, uint8_t mod, uint8_t usage) {
    uint8_t down[10] = {0xA1, 0x02, mod, 0, usage, 0, 0, 0, 0, 0}, up[10] = {0xA1, 0x02, 0, 0, 0, 0, 0, 0, 0, 0};
    BOOL ok = writeChan(p, p.interrupt, down, 10);
    usleep(25000);
    ok = writeChan(p, p.interrupt, up, 10) && ok;
    usleep(25000);
    return ok;
}
static BOOL usageForChar(unichar ch, uint8_t *mod, uint8_t *usage) {
    *mod = 0;
    if (ch >= 'a' && ch <= 'z') { *usage = 0x04 + (ch - 'a'); return YES; }
    if (ch >= 'A' && ch <= 'Z') { *mod = 0x02; *usage = 0x04 + (ch - 'A'); return YES; }
    if (ch >= '1' && ch <= '9') { *usage = 0x1E + (ch - '1'); return YES; }
    if (ch == '0') { *usage = 0x27; return YES; }
    if (ch == '\n') { *usage = 0x28; return YES; }
    const char *plain = " -=[]\\;'`,./", *shifted = " _+{}|:\"~<>?";
    const uint8_t codes[] = {0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38};
    for (int i = 0; plain[i]; i++) {
        if (ch == (unichar)plain[i]) { *usage = codes[i]; return YES; }
        if (i > 0 && ch == (unichar)shifted[i]) { *mod = 0x02; *usage = codes[i]; return YES; }
    }
    const char *shnum = "!@#$%^&*()";
    for (int i = 0; shnum[i]; i++)
        if (ch == (unichar)shnum[i]) { *mod = 0x02; *usage = i == 9 ? 0x27 : 0x1E + i; return YES; }
    return NO;
}
static NSDictionary *hidType(Phone *p, NSString *s) {
    NSMutableString *skipped = [NSMutableString string];
    for (NSUInteger i = 0; i < s.length; i++) {
        uint8_t mod, usage;
        if (!usageForChar([s characterAtIndex:i], &mod, &usage)) { [skipped appendFormat:@"%C", [s characterAtIndex:i]]; continue; }
        if (!sendKey(p, mod, usage)) return @{@"ok" : @NO, @"error" : @"HID link lost while typing", @"typed" : @(i)};
    }
    return skipped.length ? @{@"ok" : @YES, @"skipped" : skipped} : @{@"ok" : @YES};
}
// "cmd+space", "enter", "ctrl+space", "backspace", "esc", "tab", "up", "cmd+a"...
static BOOL keyChord(Phone *p, NSString *spec) {
    uint8_t mod = 0, usage = 0;
    NSDictionary *names = @{@"enter" : @0x28, @"return" : @0x28, @"esc" : @0x29, @"backspace" : @0x2A, @"delete" : @0x2A,
                            @"tab" : @0x2B, @"space" : @0x2C, @"right" : @0x4F, @"left" : @0x50, @"down" : @0x51, @"up" : @0x52};
    for (NSString *k in [spec.lowercaseString componentsSeparatedByString:@"+"]) {
        if ([k isEqualToString:@"cmd"]) mod |= 0x08;
        else if ([k isEqualToString:@"ctrl"]) mod |= 0x01;
        else if ([k isEqualToString:@"shift"]) mod |= 0x02;
        else if ([k isEqualToString:@"alt"] || [k isEqualToString:@"opt"]) mod |= 0x04;
        else if (names[k]) usage = [names[k] unsignedCharValue];
        else if (k.length == 1) { uint8_t m2; usageForChar([k characterAtIndex:0], &m2, &usage); mod |= m2; }
        else return NO;
    }
    return sendKey(p, mod, usage);
}

// Mac-initiated reconnect (see the header): connectPeer; manager msg 55 (link up) opens 0x11, the 0x11 callback opens 0x13.
static NSDictionary *macConnect(Phone *p, double timeout) {
    if (!allowedPhone(p)) return @{@"ok" : @NO, @"error" : @"not a registered phone"};
    __block id peer = p.peer;
    if (!peer && p.bt) {
        dispatch_sync(gQ, ^{ peer = ((id (*)(id, SEL, id))objc_msgSend)(gCM, sel_registerName("retrievePeerWithAddress:"), p.bt); });
    }
    if (!peer) return @{@"ok" : @NO, @"error" : @"no CoreBluetooth peer for this address"};
    @synchronized(gLock) { [gKeep addObject:peer]; p.peer = peer; }
    if (!callId(peer, "connectL2CAPCallback")) {
        __unsafe_unretained id wp = peer;
        void (^cb)(id, long) = ^(id ch, long result) { gotChannel(wp, ch, result); };
        ((void (*)(id, SEL, id))objc_msgSend)(peer, sel_registerName("setConnectL2CAPCallback:"), cb);
    }
    NSString *u = peerUUID(peer);
    @synchronized(gLock) { gPending[u] = p; }
    double t0 = now();
    L(@"%@: reconnect: connectPeer %@", p.label, peer);
    dispatch_sync(gQ, ^{ ((void (*)(id, SEL, id, id))objc_msgSend)(gCM, sel_registerName("connectPeer:options:"), peer, @{}); });
    while (!p.hidReady && now() - t0 < timeout) usleep(100000);
    @synchronized(gLock) { [gPending removeObjectForKey:u]; }
    L(@"%@: reconnect %@ after %.1f s", p.label, p.hidReady ? @"done" : @"failed", now() - t0);
    return @{@"ok" : @(p.hidReady), @"s" : @(round((now() - t0) * 10) / 10), @"peer" : oneLine(peer)};
}

// Phones that had an HID link (paired with this Mac) and lost it: reconnect from the Mac, backing off 30 s .. 5 min.
// Never for a phone that has not had a link: connectPeer to an unpaired phone would start a pairing.
static BOOL gAutoReconnect = YES;
static void reconnectTick(void) {
    if (!gAutoReconnect || !gCM) return;
    NSArray *phones;
    @synchronized(gLock) {
        for (NSString *bt in [gKnown allKeys]) if ([gKnown[bt][@"hid"] boolValue] && allowedBT(bt)) phoneForBT(bt, YES);
        phones = [gPhones copy];
    }
    // A page to a phone that does not answer keeps the radio busy for the whole timeout, and the links where the Mac is
    // the slave miss their slots: the phones drop them. So a
    // phone that already failed is retried only while no other phone is being driven, and pages last 8 s, not 12.
    double lastActive = 0;
    for (Phone *q in phones) if (q.hidReady) lastActive = MAX(lastActive, q.lastCmd);
    BOOL othersBusy = now() - lastActive < 20;
    static NSMutableDictionary *fails;
    if (!fails) fails = [NSMutableDictionary dictionary];
    for (Phone *p in phones) {
        if (!allowedPhone(p) || !p.hidKnown || p.hidReady || now() < p.nextReconnect) continue;
        if (othersBusy && [fails[p.bt] intValue] > 0) continue;
        if (![p.busy tryLock]) continue;
        NSDictionary *r = macConnect(p, 8);
        int n = [r[@"ok"] boolValue] ? 0 : [fails[p.bt] intValue] + 1;
        fails[p.bt] = @(n);
        p.nextReconnect = now() + (n ? MIN(300, 30 * (1 << MIN(n - 1, 4))) : 0);
        [p.busy unlock];
    }
}

// ---------------------------------------------------------------- USB capture

static NSString *run(NSString *path, NSArray *args, double timeout) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:path];
    t.arguments = args;
    NSPipe *out = [NSPipe pipe];
    t.standardOutput = out;
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![t launchAndReturnError:nil]) return nil;
    __block BOOL killed = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), dispatch_get_global_queue(0, 0), ^{
        if (t.running) { killed = YES; [t terminate]; }
    });
    NSData *d = [out.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    if (killed || t.terminationStatus != 0) return nil;
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
static NSString *toolPath(NSString *name) {
    NSString *own = NSProcessInfo.processInfo.environment[@"IPHONE_HID_TOOLS"];  // tests put fake tools here
    for (NSString *dir in own ? @[ own ] : @[ @"/opt/homebrew/bin", @"/usr/local/bin" ]) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        if ([NSFileManager.defaultManager isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

static void startCapture(Phone *p, AVCaptureDevice *dev) {
    if (!allowedPhone(p)) return;
    NSError *err = nil;
    AVCaptureDeviceInput *in = [AVCaptureDeviceInput deviceInputWithDevice:dev error:&err];
    if (!in) { L(@"%@: capture input error %@", p.label, err); return; }
    AVCaptureSession *s = [AVCaptureSession new];
    if (![s canAddInput:in]) { L(@"%@: cannot add capture input", p.label); return; }
    [s addInput:in];
    AVCaptureVideoDataOutput *vo = [AVCaptureVideoDataOutput new];
    vo.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)};
    vo.alwaysDiscardsLateVideoFrames = YES;
    [vo setSampleBufferDelegate:p queue:dispatch_queue_create("capture", DISPATCH_QUEUE_SERIAL)];
    [s addOutput:vo];
    [p dropFrames];
    p.capDev = dev;
    p.session = s;
    p.capStartAt = now();
    [s startRunning];
    L(@"%@: capture started on %@ (%@)", p.label, dev.localizedName, dev.uniqueID);
}
static void stopCapture(Phone *p, NSString *why) {
    if (!p.session) return;
    [p.session stopRunning];
    p.session = nil;
    p.capDev = nil;
    [p dropFrames];
    L(@"%@: capture stopped (%@)", p.label, why);
}

static volatile BOOL gForgetIgnored;  // set by `reload`: phones.json or deny.json changed, look at every USB phone again
static double gCaptureIdle = 0;  // >0: stop a phone's capture after this many idle seconds (UIScreen.isCaptured off)
static NSString *compact(NSString *s) { return [[s stringByReplacingOccurrencesOfString:@"-" withString:@""] uppercaseString]; }
static NSString *trimmed(NSString *s) { return [s ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]; }

// Which capture device is this phone's screen? Up to macOS 15 the uniqueID carried the UDID. On macOS 27 it is a
// UUID and nothing in AVFoundation / CoreMediaIO / CoreAudio carries the UDID, so match by the device name
// (ideviceinfo DeviceName == localizedName), and only when that is safe: every USB iPhone already has its capture
// device (count matches) and exactly one of them has this name. Two phones with the same name: refuse, never guess
// (a wrong match would show one phone's screen while taps go to another).
static AVCaptureDevice *captureDeviceFor(Phone *p, NSArray<AVCaptureDevice *> *devs, NSUInteger usbCount, NSString **why) {
    for (AVCaptureDevice *d in devs)
        if ([compact(d.uniqueID) containsString:compact(p.udid)] || (p.capUID && [d.uniqueID isEqualToString:p.capUID])) return d;
    NSString *want = trimmed(p.deviceName);
    if (!want.length) { *why = @"no device name"; return nil; }
    NSMutableArray *same = [NSMutableArray array];
    for (AVCaptureDevice *d in devs)
        if ([trimmed(d.localizedName) isEqualToString:want]) [same addObject:d];
    if (same.count == 0) { *why = @"no capture device with this name yet (appears a few seconds after plug-in and unlock)"; return nil; }
    if (same.count > 1) {
        *why = [NSString stringWithFormat:@"%lu USB iPhones are named \"%@\": rename one (Settings > General > About > Name) so the screen can be matched",
                                          (unsigned long)same.count, want];
        return nil;
    }
    if (devs.count < usbCount) { *why = @"waiting until every USB iPhone has its capture device"; return nil; }
    AVCaptureDevice *d = same.firstObject;
    p.capUID = d.uniqueID;
    return d;
}

// Every 3 s: USB phones (idevice_id / ideviceinfo) -> Phone with UDID, names, BT address; capture sessions.
static void usbTick(void) {
    static NSString *idl, *info;
    if (!idl) { idl = toolPath(@"idevice_id"); info = toolPath(@"ideviceinfo"); }
    if (!idl) return;
    static NSMutableSet *ignored;  // USB phones that are not registered: asked once, then left alone until `reload`
    if (!ignored || gForgetIgnored) { ignored = [NSMutableSet set]; gForgetIgnored = NO; }
    NSString *out = run(idl, @[ @"-l" ], 5) ?: @"";
    NSMutableSet *usb = [NSMutableSet set];
    for (NSString *u in [out componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet])
        if (u.length) [usb addObject:u];
    for (NSString *udid in usb) {
        Phone *p = nil;
        @synchronized(gLock) {
            for (Phone *q in gPhones) if ([q.udid isEqualToString:udid] && q.bt) p = q;
        }
        if (p && p.usbSeen) continue;
        if (denied(udid)) { logOnce([@"u" stringByAppendingString:udid], [NSString stringWithFormat:@"usb %@: in deny.json, ignored", udid]); continue; }
        if ([ignored containsObject:udid]) continue;
        NSString *txt = run(info, @[ @"-u", udid, @"-k", @"WiFiAddress" ], 10);
        if (txt && !registryNameForWiFi([[txt stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString])) {
            [ignored addObject:udid];
            L(@"usb %@: not in phones.json (Wi-Fi MAC), ignored", udid);
            continue;
        }
        if (txt) txt = run(info, @[ @"-u", udid ], 10);
        if (!txt) {
            static NSMutableSet *warned;
            if (!warned) warned = [NSMutableSet set];
            if (![warned containsObject:udid]) { [warned addObject:udid]; L(@"usb %@: ideviceinfo failed (not trusted / locked?)", udid); }
            continue;
        }
        NSMutableDictionary *kv = [NSMutableDictionary dictionary];
        for (NSString *line in [txt componentsSeparatedByString:@"\n"]) {
            NSRange r = [line rangeOfString:@": "];
            if (r.location != NSNotFound) kv[[line substringToIndex:r.location]] = [line substringFromIndex:NSMaxRange(r)];
        }
        NSString *bt = [kv[@"BluetoothAddress"] uppercaseString], *name = registryNameForWiFi([kv[@"WiFiAddress"] lowercaseString]);
        if (!bt || denied(bt) || !name) { [ignored addObject:udid]; L(@"usb %@: no Bluetooth address, denied or not a registered phone, ignored", udid); continue; }
        @synchronized(gLock) {  // learn BT address -> registry name first, so the allowlist admits this phone
            NSMutableDictionary *k = [gKnown[bt] mutableCopy] ?: [NSMutableDictionary dictionary];
            k[@"name"] = name;
            k[@"udid"] = udid;
            gKnown[bt] = k;
        }
        p = phoneForBT(bt, YES);
        if (!p) continue;
        @synchronized(gLock) {
            p.udid = udid;
            p.deviceName = kv[@"DeviceName"];
            p.product = kv[@"ProductType"];
            p.ios = kv[@"ProductVersion"];
            p.wifi = [kv[@"WiFiAddress"] lowercaseString];
            p.name = name;
            p.usbSeen = YES;
            applyPointerPrefs(p);
            NSString *cap = [gKnown[p.bt][@"cap_uid"] length] ? gKnown[p.bt][@"cap_uid"] : nil;
            if (!p.capUID && cap) p.capUID = cap;  // replugged: the binding bindcap made still holds
            gKnown[p.bt] = @{@"name" : p.name ?: @"", @"udid" : udid, @"device_name" : p.deviceName ?: @"", @"product" : p.product ?: @"",
                             @"ios" : p.ios ?: @"", @"wifi" : p.wifi ?: @"", @"hid" : @(p.hidKnown), @"cap_uid" : p.capUID ?: @""};
        }
        saveKnown();
        L(@"usb %@: %@ \"%@\" %@ iOS %@ wifi %@ bt %@", udid, p.name ?: @"(not in the registry)", p.deviceName, p.product, p.ios, p.wifi, bt);
        if ([p.ios integerValue] && [p.ios integerValue] < 17 && [p.pointer isEqualToString:@"abs"])
            L(@"%@: iOS %@ (absolute pointer unverified below iOS 17; use pointer rel + calibrate if taps miss)", p.label, p.ios);
    }
    NSArray *phones;
    @synchronized(gLock) { phones = [gPhones copy]; }
    for (Phone *p in phones) {
        if (p.udid && ![usb containsObject:p.udid] && p.usbSeen) { p.usbSeen = NO; p.capUID = nil; L(@"%@: unplugged from USB", p.label); }
        if (p.session && (!p.capDev.connected || !p.session.running)) stopCapture(p, p.capDev.connected ? @"session stopped" : @"device gone");
        if (p.session && gCaptureIdle > 0 && now() - MAX(p.lastFrameReq, p.capStartAt) > gCaptureIdle && [p.busy tryLock]) {
            stopCapture(p, @"idle");
            [p.busy unlock];
        }
    }
    if (!gCameraOK) return;
    NSArray *devs = nil;
    for (Phone *p in phones) {
        if (p.session || p.probing || !p.udid || !p.usbSeen) continue;
        if (gCaptureIdle > 0 && now() - p.lastFrameReq > gCaptureIdle) continue;  // on demand: needFrame starts it
        if (!devs)
            devs = [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[ AVCaptureDeviceTypeExternal ]
                                                                         mediaType:AVMediaTypeMuxed
                                                                          position:AVCaptureDevicePositionUnspecified].devices;
        NSString *why = nil;
        AVCaptureDevice *d = captureDeviceFor(p, devs, usb.count, &why);
        if (d) startCapture(p, d);
        if (!p.session) {
            static NSMutableDictionary *warned;
            if (!warned) warned = [NSMutableDictionary dictionary];
            if (why && ![warned[p.udid] isEqualToString:why]) {
                warned[p.udid] = why;
                for (AVCaptureDevice *c in devs) L(@"capture device: \"%@\" | %@", c.localizedName, c.uniqueID);
                L(@"%@: no capture: %@", p.label, why);
            }
        }
    }
}

// ---------------------------------------------------------------- images, OCR

static BOOL writeImage(CVPixelBufferRef px, NSString *path, double maxSide) {
    CIImage *ci = [CIImage imageWithCVPixelBuffer:px];
    double side = MAX(ci.extent.size.width, ci.extent.size.height);
    if (maxSide > 0 && side > maxSide) ci = [ci imageByApplyingTransform:CGAffineTransformMakeScale(maxSide / side, maxSide / side)];
    CGImageRef img = [gCI createCGImage:ci fromRect:ci.extent];
    if (!img) return NO;
    BOOL jpg = [path.pathExtension.lowercaseString hasPrefix:@"jp"];
    CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                              (__bridge CFStringRef)(jpg ? UTTypeJPEG : UTTypePNG).identifier, 1, NULL);
    if (!d) { CGImageRelease(img); return NO; }
    CGImageDestinationAddImage(d, img, jpg ? (__bridge CFDictionaryRef) @{(id)kCGImageDestinationLossyCompressionQuality : @0.85} : NULL);
    BOOL ok = CGImageDestinationFinalize(d);
    CFRelease(d);
    CGImageRelease(img);
    return ok;
}

// OCR compute device. macOS 27.2: with Vision's default device the Neural Engine path can hang for good
// (TextRecognition waits on a semaphore after its ANE program runs, and every later OCR in the
// process queues behind it). Pinned to the GPU: 60-90 ms a frame, no hang in the stress test. --ocr-device cpu|gpu|auto.
static NSString *gOCRDevice = @"gpu";
static NSString *gOCRError;  // set when Vision hung or failed on every device: later OCR fails fast, the daemon needs a restart
static void pinOCRDevice(VNRequest *req) {
    if ([gOCRDevice isEqualToString:@"auto"]) return;
    NSDictionary *st = [req supportedComputeStageDevicesAndReturnError:nil];
    for (VNComputeStage stage in st) {
        id<MLComputeDeviceProtocol> pick = nil;
        for (id<MLComputeDeviceProtocol> d in st[stage]) {
            BOOL gpu = [(id)d isKindOfClass:MLGPUComputeDevice.class], cpu = [(id)d isKindOfClass:MLCPUComputeDevice.class];
            if (([gOCRDevice isEqualToString:@"gpu"] && gpu) || ([gOCRDevice isEqualToString:@"cpu"] && cpu)) pick = d;
            if (!pick && cpu) pick = d;  // no GPU for this stage: CPU, never the Neural Engine
        }
        if (pick) [req setComputeDevice:pick forComputeStage:stage];
    }
}

// Text lines, origin top-left, 0..1 screen fractions (= HID abs coordinates). Keeps the Vision objects for sub-boxes.
// Runs Vision on a worker with a watchdog: a hang sets gOCRError instead of blocking the caller for ever.
static NSArray<NSDictionary *> *ocrLines(CVPixelBufferRef px, NSArray *langs, BOOL fast) {
    if (gOCRError) return @[];
    VNRecognizeTextRequest *req = [VNRecognizeTextRequest new];
    req.recognitionLevel = fast ? VNRequestTextRecognitionLevelFast : VNRequestTextRecognitionLevelAccurate;
    req.recognitionLanguages = langs.count ? langs : @[ @"en-US" ];
    req.usesLanguageCorrection = YES;
    pinOCRDevice(req);
    static BOOL warm;
    NSString *device = gOCRDevice;
    __block BOOL done = NO, ok = NO;
    __block NSError *err = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    CVPixelBufferRetain(px);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        VNImageRequestHandler *h = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:px options:@{}];
        NSError *e = nil;
        ok = [h performRequests:@[ req ] error:&e];
        err = e;
        CVPixelBufferRelease(px);
        done = YES;
        dispatch_semaphore_signal(sem);
    });
    double limit = warm ? 20 : 90;  // the first OCR after a macOS update loads models (~25-45 s)
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(limit * NSEC_PER_SEC))) != 0 || !done) {
        [req cancel];
        gOCRError = [NSString stringWithFormat:@"OCR hung for %.0f s inside Vision (device %@): restart the daemon", limit, gOCRDevice];
        L(@"%@", gOCRError);
        return @[];
    }
    if (!ok) {  // seen on macOS 27.2: the GPU model fails to load while the CPU one works. Never report that as "no text".
        L(@"ocr error on %@: %@", device, oneLine(err));
        if (![device isEqualToString:@"cpu"]) {
            gOCRDevice = @"cpu";
            warm = NO;  // the CPU model loads now: allow the long limit again
            L(@"ocr: switched to the CPU until the next start");
            return ocrLines(px, langs, fast);
        }
        gOCRError = [NSString stringWithFormat:@"OCR failed inside Vision (%@): restart the daemon", err.localizedDescription];
        return @[];
    }
    warm = YES;
    NSMutableArray *out = [NSMutableArray array];
    for (VNRecognizedTextObservation *o in req.results) {
        VNRecognizedText *t = [o topCandidates:1].firstObject;
        if (!t) continue;
        CGRect b = o.boundingBox;
        [out addObject:@{@"text" : t.string, @"x" : @(round(b.origin.x * 1000) / 1000), @"y" : @(round((1 - CGRectGetMaxY(b)) * 1000) / 1000),
                         @"w" : @(round(b.size.width * 1000) / 1000), @"h" : @(round(b.size.height * 1000) / 1000),
                         @"conf" : @(round(t.confidence * 100) / 100), @"_vn" : t}];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ya = [a[@"y"] doubleValue], yb = [b[@"y"] doubleValue];
        if (fabs(ya - yb) > 0.008) return ya < yb ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"x"] doubleValue] < [b[@"x"] doubleValue] ? NSOrderedAscending : NSOrderedDescending;
    }];
    return out;
}
static NSArray *publicLines(NSArray *lines) {
    NSMutableArray *o = [NSMutableArray array];
    for (NSDictionary *l in lines) {
        NSMutableDictionary *m = [l mutableCopy];
        [m removeObjectForKey:@"_vn"];
        [o addObject:m];
    }
    return o;
}
static BOOL isWordChar(unichar c) { return [NSCharacterSet.alphanumericCharacterSet characterIsMember:c]; }

// Matches of `query` in the OCR lines, best first: whole line (3), whole words (2), substring (1).
// Each match carries the center of the matched part, via -[VNRecognizedText boundingBoxForRange:].
static NSArray<NSDictionary *> *findText(NSArray *lines, NSString *query, BOOL exact, NSArray *region) {
    NSString *q = norm(query);
    if (!q.length) return @[];
    double y0 = region.count == 2 ? [region[0] doubleValue] : 0, y1 = region.count == 2 ? [region[1] doubleValue] : 1;
    NSMutableArray *m = [NSMutableArray array];
    NSUInteger order = 0;
    for (NSDictionary *l in lines) {
        order++;
        double cy = [l[@"y"] doubleValue] + [l[@"h"] doubleValue] / 2;
        if (cy < y0 || cy > y1) continue;
        NSString *text = l[@"text"], *lt = [[text lowercaseString] stringByReplacingOccurrencesOfString:@"’" withString:@"'"];
        int score = 0;
        NSRange r = NSMakeRange(NSNotFound, 0);
        if ([norm(text) isEqualToString:q]) { score = 3; r = NSMakeRange(0, text.length); }
        else if (!exact) {
            r = [lt rangeOfString:q];
            if (r.location != NSNotFound) {
                BOOL before = r.location == 0 || !isWordChar([lt characterAtIndex:r.location - 1]);
                BOOL after = NSMaxRange(r) >= lt.length || !isWordChar([lt characterAtIndex:NSMaxRange(r)]);
                score = before && after ? 2 : 1;
            }
        }
        if (!score) continue;
        double cx = [l[@"x"] doubleValue] + [l[@"w"] doubleValue] / 2;
        if (score < 3 && lt.length == text.length) {
            VNRectangleObservation *sub = [(VNRecognizedText *)l[@"_vn"] boundingBoxForRange:r error:nil];
            if (sub) { CGRect b = sub.boundingBox; cx = CGRectGetMidX(b); cy = 1 - CGRectGetMidY(b); }
        }
        [m addObject:@{@"text" : text, @"x" : @(round(cx * 1000) / 1000), @"y" : @(round(cy * 1000) / 1000), @"score" : @(score), @"order" : @(order)}];
    }
    [m sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        if ([a[@"score"] intValue] != [b[@"score"] intValue]) return [a[@"score"] intValue] > [b[@"score"] intValue] ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"order"] compare:b[@"order"]];
    }];
    return m;
}

// 27x48 grey thumbnail of the frame; mean absolute difference between two = how much the screen changed.
static NSData *sigOf(CVPixelBufferRef px) {
    enum { GW = 27, GH = 48 };
    uint8_t out[GW * GH];
    CVPixelBufferLockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
    size_t w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px), bpr = CVPixelBufferGetBytesPerRow(px);
    const uint8_t *base = CVPixelBufferGetBaseAddress(px);
    for (int gy = 0; gy < GH; gy++)
        for (int gx = 0; gx < GW; gx++) {
            size_t cx = (gx * 2 + 1) * w / (GW * 2), cy = (gy * 2 + 1) * h / (GH * 2);
            unsigned sum = 0;
            for (int dy = -2; dy <= 2; dy++)
                for (int dx = -2; dx <= 2; dx++) {
                    const uint8_t *q = base + MIN(h - 1, cy + dy) * bpr + MIN(w - 1, cx + dx) * 4;
                    sum += (q[0] + 2 * q[1] + q[2]) / 4;
                }
            out[gy * GW + gx] = sum / 25;
        }
    CVPixelBufferUnlockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
    return [NSData dataWithBytes:out length:sizeof out];
}
static double sigDiff(NSData *a, NSData *b) {
    if (a.length != b.length || !a.length) return 1;
    const uint8_t *x = a.bytes, *y = b.bytes;
    double s = 0;
    for (NSUInteger i = 0; i < a.length; i++) s += abs((int)x[i] - (int)y[i]);
    return s / a.length / 255.0;
}

// ---------------------------------------------------------------- commands

static double num(NSDictionary *r, NSString *k, double dflt) {
    id v = r[k];
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : dflt;
}
static BOOL flag(NSDictionary *r, NSString *k, BOOL dflt) {
    id v = r[k];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : dflt;
}
static NSString *str(NSDictionary *r, NSString *k) {
    id v = r[k];
    return [v isKindOfClass:NSString.class] ? v : nil;
}
static NSDictionary *fail(NSString *fmt, ...) {
    va_list a;
    va_start(a, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:a];
    va_end(a);
    return @{@"ok" : @NO, @"error" : s};
}
static NSDictionary *hidResult(Phone *p, BOOL ok) {
    return ok ? @{@"ok" : @YES} : fail(@"%@: no HID link (pair / tap the Mac in the phone's Bluetooth list)", p.label);
}

static NSDictionary *phoneInfo(Phone *p) {
    double t = now();
    CGSize pt = p.points;
    NSMutableDictionary *d = [@{@"name" : p.name ?: [NSNull null], @"label" : p.label, @"udid" : p.udid ?: [NSNull null],
                                @"bt" : p.bt ?: [NSNull null], @"device_name" : p.deviceName ?: [NSNull null],
                                @"product" : p.product ?: [NSNull null], @"ios" : p.ios ?: [NSNull null], @"wifi" : p.wifi ?: [NSNull null],
                                @"usb" : @(p.usbSeen), @"paired" : @(p.hidKnown), @"points" : @[ @(pt.width), @(pt.height) ], @"pointer" : p.pointer, @"gain" : @(p.gain), @"curve" : @(p.curve.count > 0), @"rot" : @(p.rot)} mutableCopy];
    d[@"hid"] = @{@"control" : @(p.control != nil), @"interrupt" : @(p.interrupt != nil),
                  @"up_s" : p.interrupt ? @(round(t - p.linkUpAt)) : [NSNull null],
                  @"down_s" : (!p.interrupt && p.linkDownAt) ? @(round(t - p.linkDownAt)) : [NSNull null],
                  @"idle_s" : p.lastCmd ? @(round(t - p.lastCmd)) : [NSNull null]};
    d[@"capture"] = @{@"running" : @(p.session.running), @"frames" : @(p.frames), @"size" : @[ @(p.pxW), @(p.pxH) ],
                      @"last_frame_s" : p.frameAt ? @(round((t - p.frameAt) * 100) / 100) : [NSNull null],
                      @"fps" : (p.session && t - p.capStartAt > 1) ? @(round(p.frames / (t - p.capStartAt) * 10) / 10) : @0};
    return d;
}

static NSDictionary *needFrame(Phone *p, BOOL fresh, CVPixelBufferRef *out, NSMutableDictionary *meta) {
    p.lastFrameReq = now();
    if (!p.session && p.usbSeen && gCaptureIdle > 0)  // on-demand mode: start now, the USB thread attaches the device
        for (int i = 0; i < 40 && !p.session; i++) usleep(250000);
    if (!p.session) return fail(@"%@: no USB capture (cable, Trust, unlocked, camera permission?)", p.label);
    double age = -1;
    BOOL stale = NO;
    CVPixelBufferRef px = [p copyFrame:fresh timeout:0.7 age:&age stale:&stale];
    if (!px) {
        // A session that just started has no frame yet: wait for the first one. Sessions that start together come up one
        // after another (~2.5 s each, five at once ~8+ s for the last), so allow 15 s.
        for (int i = 0; i < 150 && !px; i++) { usleep(100000); px = [p copyFrame:NO timeout:0 age:&age stale:&stale]; }
        if (!px) return fail(@"%@: no frame from the phone (locked or asleep?)", p.label);
    }
    meta[@"frame_age_ms"] = @(round(age * 1000));
    if (stale) meta[@"stale"] = @YES;  // nothing new on screen since the request
    *out = px;
    return nil;
}

static NSDictionary *cmdShot(Phone *p, NSDictionary *r) {
    double t0 = now();
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    CVPixelBufferRef px = NULL;
    NSDictionary *e = needFrame(p, flag(r, @"fresh", YES), &px, m);
    if (e) return e;
    NSString *path = str(r, @"path") ?: [[gHome stringByAppendingPathComponent:@"shots"]
                                             stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", p.label]];
    BOOL ok = writeImage(px, path, num(r, @"max", 0));
    m[@"ok"] = @(ok);
    m[@"path"] = path;
    m[@"size"] = @[ @(CVPixelBufferGetWidth(px)), @(CVPixelBufferGetHeight(px)) ];
    CVPixelBufferRelease(px);
    m[@"ms"] = @(round((now() - t0) * 1000));
    return m;
}

static NSDictionary *cmdOCR(Phone *p, NSDictionary *r) {
    double t0 = now();
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    CVPixelBufferRef px = NULL;
    NSDictionary *e = needFrame(p, flag(r, @"fresh", YES), &px, m);
    if (e) return e;
    NSArray *lines = ocrLines(px, r[@"langs"], flag(r, @"fast", NO));
    if (str(r, @"path")) writeImage(px, str(r, @"path"), num(r, @"max", 0));
    CVPixelBufferRelease(px);
    if (gOCRError) return fail(@"%@", gOCRError);
    m[@"ok"] = @YES;
    m[@"lines"] = publicLines(lines);
    m[@"ms"] = @(round((now() - t0) * 1000));
    return m;
}

// Wait until `text` is on screen (or gone). Returns the match.
static NSDictionary *waitText(Phone *p, NSString *text, BOOL exact, NSArray *region, double timeout, BOOL gone, NSArray *langs) {
    double t0 = now();
    NSArray *lines = @[];
    int scans = 0;
    do {
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        CVPixelBufferRef px = NULL;
        NSDictionary *e = needFrame(p, scans > 0, &px, m);
        if (e) return e;
        lines = ocrLines(px, langs, NO);
        CVPixelBufferRelease(px);
        if (gOCRError) return fail(@"%@", gOCRError);
        scans++;
        NSArray *hits = findText(lines, text, exact, region);
        if (gone ? hits.count == 0 : hits.count > 0)
            return @{@"ok" : @YES, @"match" : hits.firstObject ?: [NSNull null], @"matches" : @(hits.count), @"scans" : @(scans),
                     @"ms" : @(round((now() - t0) * 1000))};
        if (now() - t0 < timeout) usleep(250000);
    } while (now() - t0 < timeout);
    NSMutableArray *seen = [NSMutableArray array];
    for (NSDictionary *l in lines) if (seen.count < 25) [seen addObject:l[@"text"]];
    return @{@"ok" : @NO, @"error" : gone ? [NSString stringWithFormat:@"\"%@\" still on screen", text] : [NSString stringWithFormat:@"\"%@\" not on screen", text],
             @"seen" : seen, @"scans" : @(scans), @"ms" : @(round((now() - t0) * 1000))};
}

static NSDictionary *waitChange(Phone *p, NSData *ref, double threshold, double timeout) {
    double t0 = now(), best = 0;
    while (now() - t0 < timeout) {
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        CVPixelBufferRef px = NULL;
        NSDictionary *e = needFrame(p, YES, &px, m);
        if (e) return e;
        double d = sigDiff(ref, sigOf(px));
        CVPixelBufferRelease(px);
        best = MAX(best, d);
        if (d >= threshold) return @{@"ok" : @YES, @"diff" : @(round(d * 1000) / 1000), @"ms" : @(round((now() - t0) * 1000))};
    }
    return @{@"ok" : @NO, @"error" : @"screen did not change", @"diff" : @(round(best * 1000) / 1000), @"ms" : @(round((now() - t0) * 1000))};
}
static NSData *currentSig(Phone *p) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    CVPixelBufferRef px = NULL;
    if (needFrame(p, NO, &px, m)) return nil;
    NSData *s = sigOf(px);
    CVPixelBufferRelease(px);
    return s;
}

// tap_text: find the text (waiting up to timeout), tap its center, then verify:
//   expect = text that must appear | verify = "change" (default: the screen changes) | "gone" | "none".
static NSDictionary *cmdTapText(Phone *p, NSDictionary *r) {
    double t0 = now();
    NSString *text = str(r, @"text");
    if (!text.length) return fail(@"tap_text needs text");
    if (!p.hidReady) return hidResult(p, NO);
    BOOL exact = flag(r, @"exact", NO);
    NSArray *region = r[@"region"], *langs = r[@"langs"];
    int nth = (int)num(r, @"nth", 0);
    NSDictionary *w = waitText(p, text, exact, region, num(r, @"timeout", 3), NO, langs);
    if (![w[@"ok"] boolValue]) return w;
    NSDictionary *hit = w[@"match"];
    if (nth > 0) {
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        CVPixelBufferRef px = NULL;
        NSDictionary *e = needFrame(p, NO, &px, m);
        if (e) return e;
        NSArray *hits = findText(ocrLines(px, langs, NO), text, exact, region);
        CVPixelBufferRelease(px);
        if ((int)hits.count <= nth) return fail(@"only %lu matches for \"%@\"", (unsigned long)hits.count, text);
        hit = hits[nth];
    }
    double x = [hit[@"x"] doubleValue] + num(r, @"dx", 0), y = [hit[@"y"] doubleValue] + num(r, @"dy", 0);
    NSData *before = currentSig(p);
    if (!tapAt(p, x, y)) return hidResult(p, NO);
    NSMutableDictionary *out = [@{@"ok" : @YES, @"x" : @(x), @"y" : @(y), @"matched" : hit[@"text"]} mutableCopy];
    NSString *expect = str(r, @"expect"), *verify = str(r, @"verify") ?: @"change";
    double vt = num(r, @"verify_timeout", 3);
    NSDictionary *v = nil;
    if (expect.length) v = waitText(p, expect, NO, nil, vt, NO, langs);
    else if ([verify isEqualToString:@"gone"]) v = waitText(p, hit[@"text"], YES, region, vt, YES, langs);
    else if ([verify isEqualToString:@"change"] && before) v = waitChange(p, before, num(r, @"threshold", 0.02), vt);
    if (v) {
        out[@"verified"] = v[@"ok"];
        if (![v[@"ok"] boolValue]) { out[@"ok"] = @NO; out[@"error"] = [NSString stringWithFormat:@"tapped \"%@\" but %@", hit[@"text"], v[@"error"]]; }
        if (v[@"seen"]) out[@"seen"] = v[@"seen"];
    }
    out[@"ms"] = @(round((now() - t0) * 1000));
    return out;
}

// Several USB iPhones with the same name: the name cannot say which capture device is whose screen. bindcap finds it by
// blinking the phone over HID: cmd+space opens Spotlight, esc closes it. A candidate is this phone's screen when its
// frames change on open and come back on close. Exactly one candidate must react, or nothing is bound (never guess).
static NSDictionary *cmdBindCapture(Phone *p, NSDictionary *r) {
    if (!p.hidReady) return fail(@"%@: bindcap needs the Bluetooth link", p.label);
    if (!p.usbSeen || !gCameraOK) return fail(@"%@: not on USB or no camera permission", p.label);
    NSArray *devs = [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[ AVCaptureDeviceTypeExternal ]
                                                                          mediaType:AVMediaTypeMuxed
                                                                           position:AVCaptureDevicePositionUnspecified].devices;
    NSMutableSet *taken = [NSMutableSet set];
    NSArray *phones;
    @synchronized(gLock) { phones = [gPhones copy]; }
    for (Phone *q in phones)
        if (q != p) {
            if (q.capUID) [taken addObject:q.capUID];
            if (q.capDev) [taken addObject:q.capDev.uniqueID];
        }
    NSString *want = trimmed(p.deviceName);
    NSMutableArray *cands = [NSMutableArray array];
    for (AVCaptureDevice *d in devs)
        if ([trimmed(d.localizedName) isEqualToString:want] && ![taken containsObject:d.uniqueID]) [cands addObject:d];
    if (!cands.count) return fail(@"%@: no free capture device named \"%@\"", p.label, want);
    p.probing = YES;
    NSMutableArray *probes = [NSMutableArray array], *hits = [NSMutableArray array];
    for (AVCaptureDevice *d in cands) {
        stopCapture(p, @"bindcap probe");
        p.capUID = d.uniqueID;
        p.lastFrameReq = now();
        startCapture(p, d);
        NSData *ref = currentSig(p);
        if (!ref) { [probes addObject:@{@"uid" : d.uniqueID, @"error" : @"no frame"}]; continue; }
        keyChord(p, @"cmd+space");
        NSDictionary *open = waitChange(p, ref, num(r, @"threshold", 0.08), 2.5);
        keyChord(p, @"esc");
        usleep(900000);
        NSData *after = currentSig(p);
        double opened = [open[@"diff"] doubleValue], back = after ? sigDiff(ref, after) : 1;
        if ([open[@"ok"] boolValue] && back >= opened / 2) {  // iOS 26: esc only leaves the search field; Home closes it
            keyChord(p, @"cmd+h");
            usleep(1200000);
            after = currentSig(p);
            back = after ? sigDiff(ref, after) : 1;
        }
        BOOL hit = [open[@"ok"] boolValue], back_ok = back < opened / 2;
        [probes addObject:@{@"uid" : d.uniqueID, @"open" : @(round(opened * 1000) / 1000), @"back" : @(round(back * 1000) / 1000), @"hit" : @(hit)}];
        if (hit) [hits addObject:@[ d, @(back_ok) ]];
    }
    // More than one screen moved (a video playing on another phone): keep those that also came back on close.
    if (hits.count > 1) [hits filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSArray *h, id _) { return [h[1] boolValue]; }]];
    stopCapture(p, @"bindcap probe done");
    if (hits.count != 1) {
        p.capUID = nil;
        p.probing = NO;
        return @{@"ok" : @NO, @"error" : [NSString stringWithFormat:@"%lu of %lu candidates reacted: not bound (phone unlocked? retry)", (unsigned long)hits.count, (unsigned long)cands.count], @"probes" : probes};
    }
    AVCaptureDevice *d = [hits.firstObject firstObject];
    p.capUID = d.uniqueID;
    p.lastFrameReq = now();
    startCapture(p, d);
    p.probing = NO;
    L(@"%@: bindcap -> %@ (%lu candidates)", p.label, d.uniqueID, (unsigned long)cands.count);
    @synchronized(gLock) {
        NSMutableDictionary *k = [gKnown[p.bt] mutableCopy] ?: [NSMutableDictionary dictionary];
        k[@"cap_uid"] = d.uniqueID;
        gKnown[p.bt] = k;
    }
    saveKnown();
    return @{@"ok" : @YES, @"uid" : d.uniqueID, @"candidates" : @(cands.count), @"probes" : probes};
}

static NSDictionary *phoneCmd(Phone *p, NSString *c, NSDictionary *r) {
    p.lastCmd = now();
    if ([c isEqualToString:@"info"]) return @{@"ok" : @YES, @"phone" : phoneInfo(p)};
    if ([c isEqualToString:@"shot"]) return cmdShot(p, r);
    if ([c isEqualToString:@"ocr"]) return cmdOCR(p, r);
    if ([c isEqualToString:@"find"]) {
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        CVPixelBufferRef px = NULL;
        NSDictionary *e = needFrame(p, flag(r, @"fresh", YES), &px, m);
        if (e) return e;
        NSArray *hits = findText(ocrLines(px, r[@"langs"], NO), str(r, @"text") ?: @"", flag(r, @"exact", NO), r[@"region"]);
        CVPixelBufferRelease(px);
        return @{@"ok" : @(hits.count > 0), @"matches" : hits};
    }
    if ([c isEqualToString:@"wait_text"])
        return waitText(p, str(r, @"text") ?: @"", flag(r, @"exact", NO), r[@"region"], num(r, @"timeout", 5), flag(r, @"gone", NO), r[@"langs"]);
    if ([c isEqualToString:@"wait_change"]) {
        NSData *ref = currentSig(p);
        if (!ref) return fail(@"%@: no frame", p.label);
        return waitChange(p, ref, num(r, @"threshold", 0.02), num(r, @"timeout", 3));
    }
    if (gOCRError && [@[ @"tap_text", @"find" ] containsObject:c]) return fail(@"%@", gOCRError);
    if ([c isEqualToString:@"tap_text"]) return cmdTapText(p, r);
    if ([c isEqualToString:@"pointer"]) {
        if (str(r, @"mode")) p.pointer = [str(r, @"mode") isEqualToString:@"rel"] ? @"rel" : @"abs";
        if (r[@"gain"]) p.gain = MAX(0.1, MIN(10, num(r, @"gain", 1)));
        if ([r[@"curve"] isKindOfClass:NSArray.class]) p.curve = [r[@"curve"] count] ? r[@"curve"] : nil;
        if (r[@"rot"]) p.rot = (((int)num(r, @"rot", 0) / 90) % 4 + 4) % 4 * 90;
        if (flag(r, @"save", NO)) savePointerPrefs(p);
        return @{@"ok" : @YES, @"pointer" : p.pointer, @"gain" : @(p.gain), @"curve" : p.curve ?: @[], @"rot" : @(p.rot)};
    }
    if ([c isEqualToString:@"connect"]) return macConnect(p, num(r, @"timeout", 12));
    if ([c isEqualToString:@"bindcap"]) return cmdBindCapture(p, r);
    if (!p.hidReady) return hidResult(p, NO);
    if ([c isEqualToString:@"tap"]) return hidResult(p, tapAt(p, num(r, @"x", 0.5), num(r, @"y", 0.5)));
    if ([c isEqualToString:@"move"]) return hidResult(p, moveTo(p, num(r, @"x", 0.5), num(r, @"y", 0.5)));
    if ([c isEqualToString:@"click"]) return hidResult(p, clickOnce(p, (int)num(r, @"hold_ms", 240)));
    if ([c isEqualToString:@"rel"]) return hidResult(p, relMove(p, (int)num(r, @"dx", 0), (int)num(r, @"dy", 0), (int)num(r, @"step", 127), (int)num(r, @"us", 12000)));
    if ([c isEqualToString:@"drag"]) return hidResult(p, relDrag(p, (int)num(r, @"dx", 0), (int)num(r, @"dy", 0), (int)num(r, @"step", 18), (int)num(r, @"us", 16000)));
    if ([c isEqualToString:@"swipe"])
        return hidResult(p, swipe(p, num(r, @"x1", 0.5), num(r, @"y1", 0.72), num(r, @"x2", 0.5), num(r, @"y2", 0.28), (int)num(r, @"ms", 250)));
    if ([c isEqualToString:@"type"]) return hidType(p, str(r, @"text") ?: @"");
    if ([c isEqualToString:@"key"]) return keyChord(p, str(r, @"key") ?: @"") ? @{@"ok" : @YES} : fail(@"bad key or no link: %@", str(r, @"key"));
    if ([c isEqualToString:@"home"]) return hidResult(p, keyChord(p, @"cmd+h"));
    if ([c isEqualToString:@"wheel"]) {
        int n = (int)num(r, @"n", 1);
        BOOL ok = YES;
        for (int i = 0; i < abs(n) && ok; i++) { ok = sendWheel(p, n > 0 ? 1 : -1); usleep(30000); }
        return hidResult(p, ok);
    }
    if ([c isEqualToString:@"raw"]) {  // {"hex": "a1 07 01 00 f0 00"}: any report, for experiments
        uint8_t b[64];
        NSInteger n = 0;
        for (NSString *h in [str(r, @"hex") ?: @"" componentsSeparatedByString:@" "])
            if (h.length && n < 64) b[n++] = (uint8_t)strtoul(h.UTF8String, NULL, 16);
        return hidResult(p, writeChan(p, p.interrupt, b, n));
    }
    return fail(@"unknown command %@", c);
}

// OCR of an image file with the daemon's own engine, no phone involved: `doctor` and the tests check Vision with it.
static NSDictionary *cmdOCRImage(NSDictionary *r) {
    double t0 = now();
    CIImage *ci = str(r, @"path") ? [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:str(r, @"path")]] : nil;
    if (!ci) return fail(@"cannot read the image %@", str(r, @"path"));
    CVPixelBufferRef px = NULL;
    CVPixelBufferCreate(NULL, (size_t)ci.extent.size.width, (size_t)ci.extent.size.height, kCVPixelFormatType_32BGRA,
                        (__bridge CFDictionaryRef) @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}}, &px);
    if (!px) return fail(@"no pixel buffer");
    [gCI render:ci toCVPixelBuffer:px];
    NSArray *lines = ocrLines(px, r[@"langs"], NO);
    CVPixelBufferRelease(px);
    if (gOCRError) return fail(@"%@", gOCRError);
    return @{@"ok" : @YES, @"lines" : publicLines(lines), @"device" : gOCRDevice, @"ms" : @(round((now() - t0) * 1000))};
}

static NSDictionary *dispatchCmd(NSDictionary *r) {
    NSString *c = str(r, @"cmd") ?: @"";
    if ([c isEqualToString:@"ocr_image"]) return cmdOCRImage(r);
    if ([c isEqualToString:@"status"]) {
        NSMutableArray *a = [NSMutableArray array];
        NSArray *phones;
        @synchronized(gLock) { phones = [gPhones copy]; }
        for (Phone *p in phones) [a addObject:phoneInfo(p)];
        return @{@"ok" : @YES, @"pid" : @(getpid()), @"up_s" : @(round(now() - gStartAt)), @"camera" : @(gCameraOK),
                 @"bluetooth" : @(gCM && ((BOOL (*)(id, SEL))objc_msgSend)(gCM, sel_registerName("tccApproved"))),
                 @"discoverable" : @(gDiscoverable), @"dry" : @(gDry), @"phones" : a};
    }
    if ([c isEqualToString:@"discoverable"]) {
        gDiscoverable = flag(r, @"on", YES);
        ((void (*)(id, SEL, BOOL))objc_msgSend)(gCM, sel_registerName("setBTDiscoverable:"), gDiscoverable);
        return @{@"ok" : @YES, @"discoverable" : @(gDiscoverable)};
    }
    if ([c isEqualToString:@"reload"]) {
        loadRegistry();
        loadDeny();
        @synchronized(gLock) { for (Phone *q in gPhones) q.usbSeen = NO; }  // a renamed phone gets its new name
        gForgetIgnored = YES;
        return @{@"ok" : @YES, @"registry" : @(gRegistry.count), @"deny" : @(gDeny.count)};
    }
    if ([c isEqualToString:@"quit"]) {
        L(@"quit requested");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ exit(0); });
        return @{@"ok" : @YES};
    }
    NSString *err = nil;
    Phone *p = resolvePhone(str(r, @"phone"), &err);
    if (!p) return fail(@"%@", err);
    [p.busy lock];
    NSDictionary *out = phoneCmd(p, c, r);
    [p.busy unlock];
    return out;
}

static void serveClient(int fd) {
    FILE *in = fdopen(fd, "r");
    char *line = NULL;
    size_t cap = 0;
    ssize_t n;
    while ((n = getline(&line, &cap, in)) > 0) {
        @autoreleasepool {
            NSDictionary *resp;
            double t0 = now();
            id req = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:line length:n] options:0 error:nil];
            if (![req isKindOfClass:NSDictionary.class]) resp = fail(@"bad request: one JSON object per line");
            else {
                @try { resp = dispatchCmd(req); } @catch (NSException *e) { resp = fail(@"exception %@: %@", e.name, e.reason); }
                NSString *c = req[@"cmd"];
                if (![c isEqual:@"status"] && ![c isEqual:@"info"]) {
                    NSString *rq = oneLine([NSString stringWithFormat:@"%@", req]), *rs = [resp[@"ok"] boolValue] ? @"ok" : resp[@"error"];
                    L(@"> %@ -> %@ (%.0f ms)", rq.length > 200 ? [rq substringToIndex:200] : rq, rs, (now() - t0) * 1000);
                }
            }
            NSData *d = nil;
            @try { d = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil]; } @catch (NSException *e) {}
            if (!d) d = [@"{\"ok\":false,\"error\":\"unserializable reply\"}" dataUsingEncoding:NSUTF8StringEncoding];
            NSMutableData *o = [d mutableCopy];
            [o appendBytes:"\n" length:1];
            const uint8_t *b = o.bytes;
            size_t left = o.length;
            while (left) {
                ssize_t w = write(fd, b, left);
                if (w <= 0) break;
                b += w; left -= w;
            }
        }
    }
    free(line);
    fclose(in);
}

static void serveSocket(void) {
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a = {0};
    a.sun_family = AF_UNIX;
    strlcpy(a.sun_path, gSockPath.fileSystemRepresentation, sizeof a.sun_path);
    unlink(a.sun_path);
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 16) != 0) { L(@"socket %@: %s", gSockPath, strerror(errno)); exit(1); }
    chmod(a.sun_path, 0600);
    L(@"listening on %@", gSockPath);
    for (;;) {
        int c = accept(s, NULL, NULL);
        if (c < 0) continue;
        [NSThread detachNewThreadWithBlock:^{ serveClient(c); }];
    }
}

// ---------------------------------------------------------------- main

int main(int argc, const char *argv[]) {
    // A client that goes away mid-reply (a script killed with Ctrl-C / pkill) must not take the daemon with it:
    // without this, the write to its closed socket raises SIGPIPE and the daemon dies silently.
    signal(SIGPIPE, SIG_IGN);
    @autoreleasepool {
        gStartAt = now();
        gHome = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/iphone-hid"];
        gRegistryPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/iphone-hid/phones.json"];
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--home") && i + 1 < argc) gHome = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--registry") && i + 1 < argc) gRegistryPath = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--discoverable")) gDiscoverable = YES;
            else if (!strcmp(argv[i], "--no-reconnect")) gAutoReconnect = NO;
            else if (!strcmp(argv[i], "--dry")) gDry = YES;
            else if (!strcmp(argv[i], "--capture-idle") && i + 1 < argc) gCaptureIdle = atof(argv[++i]);
            else if (!strcmp(argv[i], "--ocr-device") && i + 1 < argc) gOCRDevice = [NSString stringWithUTF8String:argv[++i]];
        }
        [NSFileManager.defaultManager createDirectoryAtPath:[gHome stringByAppendingPathComponent:@"shots"] withIntermediateDirectories:YES attributes:nil error:nil];
        gLogPath = [gHome stringByAppendingPathComponent:@"iphonehidd.log"];
        gSockPath = [gHome stringByAppendingPathComponent:@"iphonehidd.sock"];
        int lock = open([gHome stringByAppendingPathComponent:@"iphonehidd.pid"].fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
        // Exit 0, not 1: under the LaunchAgent (KeepAlive SuccessfulExit=false) a second copy that finds one running
        // must not be retried by launchd every few seconds.
        if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB) != 0) { L(@"another iphonehidd is running, exit"); return 0; }
        ftruncate(lock, 0);
        dprintf(lock, "%d\n", getpid());

        gLock = [NSObject new];
        gPhones = [NSMutableArray array];
        gFD = [NSMapTable strongToStrongObjectsMapTable];
        gKeep = [NSMutableSet set];
        gPending = [NSMutableDictionary dictionary];
        gCI = [CIContext context];
        NSData *kd = [NSData dataWithContentsOfFile:[gHome stringByAppendingPathComponent:@"known.json"]];
        NSDictionary *known = kd ? [NSJSONSerialization JSONObjectWithData:kd options:0 error:nil] : nil;
        gKnown = [known isKindOfClass:NSDictionary.class] ? [known mutableCopy] : [NSMutableDictionary dictionary];
        loadRegistry();
        loadDeny();
        loadPointerPrefs();
        for (NSString *bt in [gKnown allKeys])
            if (denied(bt) || denied(gKnown[bt][@"udid"]) || !registered(gKnown[bt][@"name"])) [gKnown removeObjectForKey:bt];
        saveKnown();
        L(@"deny list: %lu ids; allowlist: phones.json", (unsigned long)gDeny.count);
        L(@"start pid %d, registry %@ (%lu phones), %lu known Bluetooth addresses", getpid(), gRegistryPath, (unsigned long)gRegistry.count,
          (unsigned long)gKnown.count);

        if (gDry) {
            L(@"dry run: registry, USB list and socket only");
            [NSThread detachNewThreadWithBlock:^{ for (;;) { @autoreleasepool { usbTick(); } sleep(1); } }];
            [NSThread detachNewThreadWithBlock:^{ serveSocket(); }];
            [[NSRunLoop mainRunLoop] run];
        }

        // Capture: camera permission (system prompt on first run), screen capture devices on.
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL g) {
            gCameraOK = g;
            L(@"camera permission %d", g);
        }];
        CMIOObjectPropertyAddress prop = {kCMIOHardwarePropertyAllowScreenCaptureDevices, kCMIOObjectPropertyScopeGlobal, kCMIOObjectPropertyElementMain};
        UInt32 allow = 1;
        CMIOObjectSetPropertyData(kCMIOObjectSystemObject, &prop, 0, NULL, sizeof(allow), &allow);
        [NSThread detachNewThreadWithBlock:^{
            for (;;) { @autoreleasepool { usbTick(); } sleep(3); }
        }];

        // Bluetooth: hooks, permission, SDP record.
        Method mp = class_getInstanceMethod(NSClassFromString(@"CBClassicPeer"), sel_registerName("handleMsg:args:"));
        Method mm = class_getInstanceMethod(NSClassFromString(@"CBClassicManager"), sel_registerName("handleMsg:args:"));
        if (!mp || !mm) L(@"CBClassicPeer / CBClassicManager missing: private API changed in this macOS");
        gPeerHandle = method_setImplementation(mp, (IMP)peerHandle);
        gMgrHandle = method_setImplementation(mm, (IMP)mgrHandle);
        id bdm = callId(NSClassFromString(@"BluetoothDeviceManager"), "sharedDeviceManager");
        NSData *rec = ((id (*)(id, SEL, id))objc_msgSend)(bdm, sel_registerName("_serviceToNSData:"), HIDRecordDictionary());
        CBCentralManager *central = [[CBCentralManager alloc] initWithDelegate:nil queue:dispatch_queue_create("central", NULL)];
        for (int i = 0; i < 240 && [CBManager authorization] == CBManagerAuthorizationNotDetermined; i++) usleep(500000);
        L(@"bluetooth authorization %ld central %ld, record %lu bytes", (long)[CBManager authorization], (long)central.state, (unsigned long)rec.length);
        gQ = dispatch_queue_create("classic", DISPATCH_QUEUE_SERIAL);
        gCM = ((id (*)(id, SEL, id, id))objc_msgSend)([NSClassFromString(@"CBClassicManager") alloc], sel_registerName("initWithQueue:options:"), gQ, nil);
        for (int i = 0; i < 50 && ((long (*)(id, SEL))objc_msgSend)(gCM, @selector(state)) != 5; i++) usleep(200000);
        dispatch_sync(gQ, ^{ ((void (*)(id, SEL))objc_msgSend)(gCM, sel_registerName("checkForTCC")); });  // asks TCC; no override
        for (int i = 0; i < 20 && !((BOOL (*)(id, SEL))objc_msgSend)(gCM, sel_registerName("tccApproved")); i++) usleep(200000);
        unsigned h = ((unsigned (*)(id, SEL, id))objc_msgSend)(gCM, sel_registerName("addServiceWithData:"), rec);
        L(@"classic state %ld tccApproved %d, HID record handle 0x%08x", ((long (*)(id, SEL))objc_msgSend)(gCM, @selector(state)),
          ((BOOL (*)(id, SEL))objc_msgSend)(gCM, sel_registerName("tccApproved")), h);
        ((void (*)(id, SEL, BOOL))objc_msgSend)(gCM, sel_registerName("setBTDiscoverable:"), gDiscoverable);

        [NSThread detachNewThreadWithBlock:^{ serveSocket(); }];
        // Keep-alive per phone (idle Left Control every 20 s) and discoverability.
        [NSThread detachNewThreadWithBlock:^{
            for (long tick = 1;; tick++) {
                sleep(1);
                @autoreleasepool {
                    NSArray *phones;
                    @synchronized(gLock) { phones = [gPhones copy]; }
                    for (Phone *p in phones) {
                        if (!p.interrupt || tick % 20 || now() - p.lastCmd < 10 || ![p.busy tryLock]) continue;
                        uint8_t down[10] = {0xA1, 0x02, 0x01, 0, 0, 0, 0, 0, 0, 0}, up[10] = {0xA1, 0x02, 0, 0, 0, 0, 0, 0, 0, 0};
                        if (writeChan(p, p.interrupt, down, 10)) { usleep(30000); writeChan(p, p.interrupt, up, 10); }
                        [p.busy unlock];
                    }
                    if (tick % 30 == 0 && gDiscoverable) ((void (*)(id, SEL, BOOL))objc_msgSend)(gCM, sel_registerName("setBTDiscoverable:"), YES);
                }
            }
        }];
        [NSThread detachNewThreadWithBlock:^{
            sleep(4);  // let a phone that is reconnecting by itself win first
            for (;;) { @autoreleasepool { reconnectTick(); } sleep(5); }
        }];
        L(@"ready");
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
