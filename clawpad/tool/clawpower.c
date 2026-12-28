// clawpower: the Claw 8 AI+'s package power limit (TDP) and speed mode, through HybridPM's own sysctls.
// HybridPM (io.github.yusufklncc.HybridPM, on the EFI) already writes MSR 0x610 (pl1_mw 8000-28000, pl2_mw
// 15000-37000) and the energy-performance preference (epp); this only asks it, inside MSI's range, so no kext of ours
// touches MSRs or memory. Runs as a root LaunchDaemon (com.claw.power): ClawKeyboard writes a request to
// /var/run/claw/power.req (cleared at every boot, so the firmware's limits come back after a restart).
//   clawpower status            limits now (MSR and the MMIO copy; the lower one applies), lock bit, mode
//   clawpower follow            the daemon: applies power.req, writes /var/run/claw-power/power.status
//   clawpower selftest          CI: parsing and limits
// Refuses: another machine (not a Core Ultra 258V/268V/288V with HybridPM), a locked MSR 0x610, values out of range.
// The fan and thermal protection stay with the firmware.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <grp.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <time.h>
#ifdef __APPLE__
#include <sys/sysctl.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/ps/IOPSKeys.h>
#include <CoreFoundation/CoreFoundation.h>
#endif

// requests: the only file in an admin-writable folder; everything root writes is in a root-only folder others can read
#define REQ_DIR "/var/run/claw"
#define REQ REQ_DIR "/power.req"
#define OUT_DIR "/var/run/claw-power"
#define STATUS OUT_DIR "/power.status"
#define ORIG OUT_DIR "/power.orig"
#define PL1_MIN 8
#define PL1_MAX 28   // MSI's range is 8-30 W; HybridPM takes up to 28
#define PL2_MAX 37

typedef struct { int ok; double pl1, pl2; int pl1on, pl2on, lock; } Lim;
typedef struct { Lim msr, mmio; } Limits;

static int parse_lim(const char *s, const char *tag, Lim *l) {
    const char *p = strstr(s, tag);
    memset(l, 0, sizeof *l);
    if (!p) return 0;
    const char *e = strchr(p, '\n');
    char line[512];
    size_t n = e ? (size_t)(e - p) : strlen(p);
    if (n >= sizeof line) n = sizeof line - 1;
    memcpy(line, p, n); line[n] = 0;
    const char *a = strstr(line, "PL1 "), *b = strstr(line, "PL2 "), *k = strstr(line, "lock=");
    if (!a || !b || !k) return 0;
    l->pl1 = atof(a + 4); l->pl2 = atof(b + 4); l->lock = atoi(k + 5);
    // "(on)" / "(off)" or ", on" / " off," after the watts ("disabled" read the same way)
    char s1[256], s2[256];
    size_t n1 = (size_t)(b - a) < sizeof s1 - 1 ? (size_t)(b - a) : sizeof s1 - 1, n2 = (size_t)(k - b) < sizeof s2 - 1 ? (size_t)(k - b) : sizeof s2 - 1;
    memcpy(s1, a, n1); s1[n1] = 0; memcpy(s2, b, n2); s2[n2] = 0;
    l->pl1on = !strstr(s1, "off") && !strstr(s1, "disabled");
    l->pl2on = !strstr(s2, "off") && !strstr(s2, "disabled");
    l->ok = 1;
    return 1;
}
static void parse_limits(const char *s, Limits *L) {
    parse_lim(s, "MSR 0x610", &L->msr);
    if (!parse_lim(s, "THERM", &L->mmio)) parse_lim(s, "MCHBAR", &L->mmio);
}
static double applies(const Limits *L) {   // the lower enabled PL1 is the one the package keeps
    double v = L->msr.ok && L->msr.pl1on ? L->msr.pl1 : 0;
    if (L->mmio.ok && L->mmio.pl1on && L->mmio.pl1 > 0 && (v == 0 || L->mmio.pl1 < v)) v = L->mmio.pl1;
    return v;
}
static int clamp_pl1(int w) { return w < PL1_MIN ? PL1_MIN : w > PL1_MAX ? PL1_MAX : w; }
// the short-burst limit (PL2) goes down with the chosen limit: 1.25 x PL1, never above the firmware's PL2, never below
// PL1, and at least 15 W (HybridPM's lowest PL2); so 8 and 12 W burst to 15 W, 20 W to 25 W, 28 W to the firmware's
static int pl2_for(int mw1, int fw2) {
    int v = mw1 + mw1 / 4;
    if (fw2 > 0 && v > fw2) v = fw2;
    if (v < mw1) v = mw1;
    if (v < 15000) v = 15000;
    if (v > PL2_MAX * 1000) v = PL2_MAX * 1000;
    return v;
}

// Byte 0 of each fan's 8-byte block is EC 0x71 / 0x89, the fan's live speed (Linux's msi-wmi-platform reads the
// curve from bytes 1-6 and leaves byte 0 alone): it changes from start to start, so tables are compared without it.
static int fan_tables_same(const uint8_t a[16], const uint8_t b[16]) {
    return !memcmp(a + 1, b + 1, 7) && !memcmp(a + 9, b + 9, 7);
}
// every curve this build sends has 100 % at its top point; the firmware's own tables don't (75 % on the Claw)
static int fan_tables_could_be_ours(const uint8_t raw[16]) {
    return raw[6] == 100 || raw[14] == 100;
}

// ---- Bluetooth retry: the steps, kept apart from the hardware so the selftest can run them on a pretend controller ----
// A retry acts only on a failed load (the driver's IBT-Error) or one that stalled (still loading 60 s after the Wi-Fi
// driver's last PCIe reset); never while Bluetooth is up. It waits until the Wi-Fi driver's resets have stopped (30 s for
// a failure, 60 s for a stall), then makes up to three tries: Intel's reset to the bootloader; if the controller stayed on
// USB as the same device, the board's hard reset (its power line, only when GBTR reads 1, under the Wi-Fi reset's lock);
// if one of our resets left it off USB, the board's hard reset too. Each step is logged with its time and result.
// Any other request (a mode the battery picked, the quick panel, a charge limit) only pauses it: the helper applies the
// request and the retry goes on where it was, with the same count of tries. The helper stopping ends it at once (and a
// safe shutdown ends everything). Three tries per start at most; his own Retry press starts a fresh three.
typedef struct {
    int (*state)(char *err, size_t el);   // 0 not on USB, 1 firmware loaded, 2 failed (IBT-Error), 3 loading
    uint64_t (*entry)(void);              // the USB device's registry entry (0: not on USB); a new one: it came back
    int (*boot_reset)(void);              // Intel's reset to the bootloader: its IOReturn
    int (*hard_reset)(void);              // the board's BRST answer, -1 if ClawPad didn't answer
    int (*reenumerate)(void);             // USB re-enumeration: only where the board has no hard reset
    int (*flr)(void);                     // the Wi-Fi driver's PCIe reset count
    const char *(*link)(void);            // Wi-Fi's link (it shares the chip)
    long long (*req_stamp)(void);         // the request file's stamp: a change is a new request
    int (*stopping)(void);                // the helper is stopping
    void (*sleep1)(void);
    void (*log)(const char *fmt, ...);
} BtOps;
enum { BT_P_WAIT, BT_P_TRY, BT_P_AFTER_BOOT, BT_P_AFTER_HARD, BT_P_REENUM, BT_P_LOAD, BT_P_GAP };
enum { BT_DONE, BT_PAUSED, BT_STOPPED };
#define BT_MAX_TRIES 3
typedef struct {
    int active, phase, tries, waited, quiet, flr, reset_done, hard, load_left, manual;
    uint64_t id0; char w0[16], err[96];
} BtRun;
static void bt_start(BtRun *r, int manual, int flr_now) {
    int tries = manual ? 0 : r->tries;   // the automatic retry shares this start's three tries
    memset(r, 0, sizeof *r);
    r->active = 1; r->manual = manual; r->tries = tries; r->flr = flr_now; r->hard = -2;
}
static void bt_describe_hard(int a, char *o, size_t ol) {
    if (a == 0xFF) snprintf(o, ol, "not available (BTRK, GBTR or the CNMT lock missing)");
    else if (a == 0xFE) snprintf(o, ol, "not done: the Wi-Fi reset lock was busy for 1 s");
    else if (a == 0x100) snprintf(o, ol, "not available (SSDT-CLAWBT not loaded)");
    else if (a < 0 || a > 0x1FFF) snprintf(o, ol, "failed (0x%x)", a);
    else if (!(a & 0x1000)) snprintf(o, ol, "not switched: GBTR read %d before (the board's reset needs 1)", a & 0xF);
    else snprintf(o, ol, "line switched: GBTR %d before, %d while off, %d after", a & 0xF, (a >> 4) & 0xF, (a >> 8) & 0xF);
}
static int bt_wait_ops(const BtOps *o, int seconds, long long stamp) {   // BT_PAUSED: a new request; BT_STOPPED: the helper stops
    for (int i = 0; i < seconds; i++) {
        if (o->stopping()) return BT_STOPPED;
        if (o->req_stamp() != stamp) return BT_PAUSED;
        o->sleep1();
    }
    return o->stopping() ? BT_STOPPED : o->req_stamp() != stamp ? BT_PAUSED : BT_DONE;
}
// Runs the retry until it ends (BT_DONE), a request pauses it (BT_PAUSED: call again once the request is applied) or
// the helper stops (BT_STOPPED). msg gets the line for the quick panel.
static int bt_run(const BtOps *o, BtRun *r, char *msg, size_t ml) {
    long long stamp = o->req_stamp(); int w, st;
#define BT_HOLD(w) do { if ((w) == BT_STOPPED) { r->active = 0; snprintf(msg, ml, "Bluetooth: retry stopped (the helper stopped)"); } \
        else snprintf(msg, ml, "Bluetooth: retry paused for a new request after %d of %d tries; it goes on next", r->tries, BT_MAX_TRIES); \
        o->log("%s", msg); return (w); } while (0)
#define BT_END(...) do { snprintf(msg, ml, __VA_ARGS__); o->log("%s", msg); r->active = 0; return BT_DONE; } while (0)
    if (!r->active) { snprintf(msg, ml, "Bluetooth: no retry running"); return BT_DONE; }
    for (;;) switch (r->phase) {
    case BT_P_WAIT:
        st = o->state(r->err, sizeof r->err);
        if (st == 0) BT_END("Bluetooth: no Intel Bluetooth device on USB");
        if (st == 1) BT_END("Bluetooth: running");
        while (r->waited < 180) {
            if ((w = bt_wait_ops(o, 1, stamp))) BT_HOLD(w);
            r->waited++;
            int f = o->flr(); if (f != r->flr) { o->log("Wi-Fi driver reset its PCIe function (count %d to %d)", r->flr, f); r->flr = f; r->quiet = 0; } else r->quiet++;
            if ((st = o->state(r->err, sizeof r->err)) == 1) BT_END("Bluetooth: running (it finished while waiting)");
            if (st == 0) BT_END("Bluetooth: the device left USB while waiting");
            if (r->quiet >= (st == 2 ? 30 : 60)) break;
        }
        if (st == 3) snprintf(r->err, sizeof r->err, "still loading %d s after Wi-Fi's last reset", r->quiet);
        o->log("acting on: %s (Wi-Fi resets %d, quiet %d s)", *r->err ? r->err : "no firmware", r->flr, r->quiet);
        r->phase = BT_P_TRY; break;
    case BT_P_TRY:   // a load that finished in the gap or while a request was applied is never reset again
        if (o->state(r->err, sizeof r->err) == 1) BT_END("Bluetooth: running again after %d %s", r->tries, r->tries == 1 ? "try" : "tries");
        if (r->tries >= BT_MAX_TRIES) BT_END("Bluetooth: still off after %d tries this start (%s): Save report shows each try", r->tries, *r->err ? r->err : "no firmware");
        r->tries++; r->id0 = o->entry(); snprintf(r->w0, sizeof r->w0, "%s", o->link());
        if (!r->id0) {   // one of our resets left it off USB: only the board's power line can bring it back
            o->log("try %d: the controller isn't on USB after our reset: the board's hard reset", r->tries);
            r->hard = o->hard_reset(); r->reset_done = 1; r->phase = BT_P_AFTER_HARD;
        } else {
            int rr = o->boot_reset(); r->reset_done = 1;
            o->log("try %d: reset to bootloader sent 0x%x", r->tries, rr);
            r->phase = BT_P_AFTER_BOOT;
        }
        break;
    case BT_P_AFTER_BOOT: {
        if ((w = bt_wait_ops(o, 3, stamp))) BT_HOLD(w);
        uint64_t id1 = o->entry();
        o->log("try %d: after the reset to bootloader the controller %s", r->tries,
               id1 == r->id0 ? "stayed on USB as the same device (reset ignored)" : id1 ? "left USB and came back" : "left USB");
        if (id1 == r->id0) { r->hard = o->hard_reset(); r->phase = BT_P_AFTER_HARD; }
        else { r->phase = BT_P_LOAD; r->load_left = 40; }
        break; }
    case BT_P_AFTER_HARD: {
        if ((w = bt_wait_ops(o, 5, stamp))) BT_HOLD(w);
        uint64_t id2 = o->entry(); char d[120]; bt_describe_hard(r->hard, d, sizeof d);
        o->log("try %d: hard reset %s; the controller %s; Wi-Fi %s before, %s after", r->tries, d,
               !r->id0 ? (id2 ? "came back on USB" : "is still not on USB") :
               id2 == r->id0 ? "stayed on USB as the same device (not counted as a reset)" : id2 ? "left USB and came back" : "left USB",
               r->w0, o->link());
        if (r->id0 && id2 == r->id0 && (r->hard == 0xFF || r->hard == 0x100 || r->hard < 0)) {
            int re = o->reenumerate();
            o->log("try %d: no hard reset here, USB re-enumeration 0x%x", r->tries, re);
            r->phase = BT_P_REENUM;
        } else { r->phase = BT_P_LOAD; r->load_left = 40; }
        break; }
    case BT_P_REENUM:
        if ((w = bt_wait_ops(o, 3, stamp))) BT_HOLD(w);
        o->log("try %d: after the re-enumeration the controller %s", r->tries, o->entry() == r->id0 ? "stayed the same device" : "came back as a new device");
        r->phase = BT_P_LOAD; r->load_left = 40; break;
    case BT_P_LOAD:   // the driver's load after a reset is never cut short by a try: a pause resumes this wait
        st = o->state(r->err, sizeof r->err);
        while (r->load_left > 0 && st != 1) {
            if ((w = bt_wait_ops(o, 1, stamp))) BT_HOLD(w);
            r->load_left--; st = o->state(r->err, sizeof r->err);
        }
        if (st == 1) BT_END("Bluetooth: running again after %d %s", r->tries, r->tries == 1 ? "try" : "tries");
        o->log("try %d: still off (%s)", r->tries, *r->err ? r->err : st == 3 ? "loading" : st == 0 ? "not on USB" : "no firmware");
        r->phase = BT_P_GAP; break;
    case BT_P_GAP:
        if ((w = bt_wait_ops(o, 5, stamp))) BT_HOLD(w);
        r->phase = BT_P_TRY; break;
    default: BT_END("Bluetooth: retry ended");
    }
#undef BT_HOLD
#undef BT_END
}
#ifdef __APPLE__
static int sget_str(const char *n, char *buf, size_t len) { size_t l = len - 1; if (sysctlbyname(n, buf, &l, NULL, 0)) return -1; buf[l] = 0; return 0; }
static int sget_int(const char *n, int *v) { size_t l = sizeof *v; return sysctlbyname(n, v, &l, NULL, 0); }
static int sset_int(const char *n, int v) { return sysctlbyname(n, NULL, NULL, &v, sizeof v); }
static int machine_ok(char *why, size_t wl) {
    char brand[256] = "";
    sget_str("machdep.cpu.brand_string", brand, sizeof brand);
    if (!strstr(brand, "258V") && !strstr(brand, "268V") && !strstr(brand, "288V")) { snprintf(why, wl, "not a Claw 8 AI+ CPU (%s)", brand); return 0; }
    int x; if (sget_int("debug.hybridpm.pl1_mw", &x)) { snprintf(why, wl, "HybridPM not loaded (no debug.hybridpm.pl1_mw)"); return 0; }
    return 1;
}
static int read_limits(Limits *L, char *raw, size_t rl) {
    if (sget_str("debug.hybridpm.limits", raw, rl)) return -1;
    parse_limits(raw, L);
    return 0;
}
// battery charge limit: ClawPad.kext's ClawCharge (the MSI WMI method, EC 0xD7), 60, 80 or 100 %
static int charge_get(void) {
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ClawCharge"));
    if (!s) return -1;
    int v = -1;
    CFTypeRef n = IORegistryEntryCreateCFProperty(s, CFSTR("ClawChargeLimit"), kCFAllocatorDefault, 0);
    if (n && CFGetTypeID(n) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)n, kCFNumberIntType, &v);
    if (n) CFRelease(n);
    IOObjectRelease(s);
    return v;
}
static int charge_set(int v) {
    if (v != 60 && v != 80 && v != 100) return -1;
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ClawCharge"));
    if (!s) return -2;
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &v);
    kern_return_t r = IORegistryEntrySetCFProperty(s, CFSTR("ClawChargeLimit"), n);
    CFRelease(n); IOObjectRelease(s);
    return r == KERN_SUCCESS ? 0 : -3;
}
// fan curves: ClawPad.kext's ClawCharge (MSI WMI fan tables); the rules are in the kext (ClawFanRules.h)
#define FAN_SAVED "/var/db/claw-fan-factory"
static io_service_t fan_svc(void) { return IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ClawCharge")); }
static int fan_data(io_service_t s, const char *key, uint8_t *out, int n) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFTypeRef v = IORegistryEntryCreateCFProperty(s, k, kCFAllocatorDefault, 0); CFRelease(k);
    int got = -1;
    if (v && CFGetTypeID(v) == CFDataGetTypeID() && CFDataGetLength(v) == n) { CFDataGetBytes(v, CFRangeMake(0, n), out); got = n; }
    if (v) CFRelease(v);
    return got;
}
static int fan_num(io_service_t s, const char *key) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFTypeRef v = IORegistryEntryCreateCFProperty(s, k, kCFAllocatorDefault, 0); CFRelease(k);
    int r = -1;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberIntType, &r);
    else if (v && CFGetTypeID(v) == CFBooleanGetTypeID()) r = CFBooleanGetValue(v);
    if (v) CFRelease(v);
    return r;
}
static kern_return_t fan_set(io_service_t s, const char *key, CFTypeRef val) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    kern_return_t r = IORegistryEntrySetCFProperty(s, k, val); CFRelease(k);
    return r;
}
static void fan_refresh(void) { io_service_t s = fan_svc(); if (s) { fan_set(s, "ClawFanRefresh", kCFBooleanTrue); IOObjectRelease(s); } }
// ClawCharge reads the battery's firmware figures again (read only, for the report)
static void battery_refresh(void) { io_service_t s = fan_svc(); if (s) { fan_set(s, "ClawBatteryRefresh", kCFBooleanTrue); IOObjectRelease(s); } }
static int fan_auto(void) {
    io_service_t s = fan_svc(); if (!s) return -2;
    kern_return_t r = fan_set(s, "ClawFanMode", CFSTR("auto")); IOObjectRelease(s);
    return r == KERN_SUCCESS ? 0 : -3;
}
// "s1,..,s6/s1,..,s6": both fans' speeds in % at the firmware's six temperature points
static int fan_curve(const char *spec) {
    int v[12], n = 0; const char *p = spec;
    while (*p && n < 12) {
        char *e; long x = strtol(p, &e, 10); if (e == p || x < 0 || x > 100) return -1;
        v[n++] = (int)x; p = e;
        if (*p == ',' || *p == '/') p++; else if (*p) return -1;
    }
    if (n != 12 || *p) return -1;
    CFMutableArrayRef both = CFArrayCreateMutable(NULL, 2, &kCFTypeArrayCallBacks);
    for (int f = 0; f < 2; f++) {
        CFMutableArrayRef a = CFArrayCreateMutable(NULL, 6, &kCFTypeArrayCallBacks);
        for (int i = 0; i < 6; i++) { CFNumberRef x = CFNumberCreate(NULL, kCFNumberIntType, &v[f * 6 + i]); CFArrayAppendValue(a, x); CFRelease(x); }
        CFArrayAppendValue(both, a); CFRelease(a);
    }
    io_service_t s = fan_svc(); kern_return_t r = s ? fan_set(s, "ClawFanCurve", both) : KERN_FAILURE;
    if (s) IOObjectRelease(s);
    CFRelease(both);
    return !s ? -2 : r == KERN_SUCCESS ? 0 : -3;
}
// at the helper's start: keep the firmware's tables (from a start in automatic), give them back to a kext that started
// with a curve on, and run automatic: a curve lasts until a restart, the helper stops, or Automatic is chosen
// at the helper's start: keep the firmware's tables (from a start in automatic), give them back to a kext that started
// with a curve on, and run automatic: a curve lasts until a restart, the helper stops, or Automatic is chosen
static void fan_start(void) {
    io_service_t s = fan_svc(); if (!s) return;
    uint8_t raw[16];
    if (fan_num(s, "ClawFanStartedCustom") == 0 && fan_data(s, "ClawFanFactoryRaw", raw, 16) == 16) {
        // the first copy is kept. A later start in automatic that reads other tables gets the first copy back only if
        // what it read can be a curve of ours (another tool cleared the flag and left our tables); tables that can't
        // be ours are the firmware's own: nothing is written, they are noted beside the first copy
        uint8_t old[16]; int have = 0, fd = open(FAN_SAVED, O_RDONLY | O_NOFOLLOW); struct stat st;
        if (fd >= 0) { have = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == 0 && st.st_size == 16 && read(fd, old, 16) == 16; close(fd); }
        if (!have) {
            char tmp[64]; snprintf(tmp, sizeof tmp, "%s.tmp", FAN_SAVED);
            fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
            if (fd >= 0) { if (write(fd, raw, 16) == 16) rename(tmp, FAN_SAVED); close(fd); }
        } else if (fan_tables_same(old, raw)) {
            unlink(FAN_SAVED ".differs");   // only the live fan speed byte differed (older builds noted it)
        } else {
            char tmp[64]; snprintf(tmp, sizeof tmp, "%s.tmp", FAN_SAVED ".differs");
            fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
            if (fd >= 0) { if (write(fd, raw, 16) == 16) rename(tmp, FAN_SAVED ".differs"); close(fd); }
            if (fan_tables_could_be_ours(raw)) {
                fprintf(stderr, "clawpower: the fan tables at this start look like a curve of ours: the first saved copy is put back\n");
                CFDataRef d = CFDataCreate(NULL, old, 16); fan_set(s, "ClawFanFactoryRaw", d); CFRelease(d);
            } else
                fprintf(stderr, "clawpower: the fan tables at this start differ from the first saved copy but are the firmware's own: left as they are (noted in %s)\n", FAN_SAVED ".differs");
        }
    } else if (fan_num(s, "ClawFanFactoryKnown") == 0) {
        int fd = open(FAN_SAVED, O_RDONLY | O_NOFOLLOW); struct stat st;
        if (fd >= 0 && !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == 0 && st.st_size == 16 && read(fd, raw, 16) == 16) {
            CFDataRef d = CFDataCreate(NULL, raw, 16); fan_set(s, "ClawFanFactoryRaw", d); CFRelease(d);
        }
        if (fd >= 0) close(fd);
    }
    if (fan_num(s, "ClawFanCustom") == 1) fan_set(s, "ClawFanMode", CFSTR("auto"));
    IOObjectRelease(s);
}
static void fan_status(FILE *o) {
    io_service_t s = fan_svc(); if (!s) return;
    static const char *k[] = { "Temps", "Speeds", "Factory", "Floor" }, *n[] = { "temps", "speeds", "factory", "floor" };
    for (int f = 1; f <= 2; f++)
        for (int j = 0; j < 4; j++) {
            char key[32]; uint8_t b[6]; snprintf(key, sizeof key, "ClawFan%d%s", f, k[j]);
            if (fan_data(s, key, b, 6) == 6) fprintf(o, "fan%d_%s=%d,%d,%d,%d,%d,%d\n", f, n[j], b[0], b[1], b[2], b[3], b[4], b[5]);
        }
    if (!access(FAN_SAVED ".differs", F_OK)) fprintf(o, "fan_saved_differs=1\n");
    fprintf(o, "fan_custom=%d fan_known=%d fan1_rpm=%d fan2_rpm=%d cpu_temp=%d\n", fan_num(s, "ClawFanCustom"), fan_num(s, "ClawFanFactoryKnown"),
            fan_num(s, "ClawFan1RPM"), fan_num(s, "ClawFan2RPM"), fan_num(s, "ClawCPUTemp"));
    CFTypeRef note = IORegistryEntryCreateCFProperty(s, CFSTR("ClawFanNote"), kCFAllocatorDefault, 0);
    char buf[160];
    if (note && CFGetTypeID(note) == CFStringGetTypeID() && CFStringGetCString(note, buf, sizeof buf, kCFStringEncodingUTF8)) fprintf(o, "fan_note=%s\n", buf);
    if (note) CFRelease(note);
    IOObjectRelease(s);
}
static void status(FILE *o) {
    char why[300], raw[8192] = ""; Limits L;
    if (!machine_ok(why, sizeof why)) { fprintf(o, "unavailable: %s\n", why); return; }
    read_limits(&L, raw, sizeof raw);
    int epp = -1; sget_int("debug.hybridpm.epp", &epp);
    fprintf(o, "pl1_now=%.1f pl2_now=%.1f\n", applies(&L), L.msr.pl2);
    fprintf(o, "msr_pl1=%.1f msr_pl2=%.1f msr_lock=%d\n", L.msr.pl1, L.msr.pl2, L.msr.lock);
    if (L.mmio.ok) fprintf(o, "mmio_pl1=%.1f%s mmio_pl2=%.1f mmio_lock=%d\n", L.mmio.pl1, L.mmio.pl1on ? "" : " (off)", L.mmio.pl2, L.mmio.lock);
    fprintf(o, "epp=%d\n", epp);
    int c = charge_get(); if (c >= 0) fprintf(o, "charge=%d\n", c);
    fan_status(o);
}
static char chosen_pl1[16] = "default", chosen_mode[16] = "auto";
// Bluetooth (Intel 8087:0037): IntelBluetoothFirmware loads its firmware in two steps at each start; when the second
// fails (IBT-Error, no FirmwareLoaded: Dec 27) the controller stays off. A retry sends Intel's reset to the bootloader, then
// asks the USB device to enumerate again if it is still there, so the driver starts over; nothing is written to flash.
static volatile sig_atomic_t stop_now = 0;
static void on_stop(int sig) { (void)sig; stop_now = 1; }
// the request file's stamp: a new request pauses a retry (see bt_run)
static long long bt_req_stamp(void) {
    struct stat st; if (lstat(REQ, &st)) return 0;
    return (long long)st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec + ((long long)st.st_size << 40);
}
static io_service_t bt_device(void) {
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostDevice"); if (!m) return 0;
    int v = 0x8087, p = 0x0037;
    CFNumberRef nv = CFNumberCreate(NULL, kCFNumberIntType, &v), np = CFNumberCreate(NULL, kCFNumberIntType, &p);
    CFDictionarySetValue(m, CFSTR("idVendor"), nv); CFDictionarySetValue(m, CFSTR("idProduct"), np); CFRelease(nv); CFRelease(np);
    return IOServiceGetMatchingService(kIOMainPortDefault, m);
}
// 0 not found, 1 firmware loaded, 2 failed (the driver's IBT-Error), 3 loading or unknown
static int bt_state(char *err, size_t el) {
    if (err && el) *err = 0;
    io_service_t d = bt_device(); if (!d) return 0;
    int st = 3;
    CFTypeRef l = IORegistryEntryCreateCFProperty(d, CFSTR("FirmwareLoaded"), NULL, 0);
    if (l && CFGetTypeID(l) == CFBooleanGetTypeID() && CFBooleanGetValue(l)) st = 1;
    if (l) CFRelease(l);
    CFTypeRef e = IORegistryEntryCreateCFProperty(d, CFSTR("IBT-Error"), NULL, 0);
    if (e && CFGetTypeID(e) == CFStringGetTypeID()) { if (st != 1) st = 2; if (err) CFStringGetCString(e, err, el, kCFStringEncodingUTF8); }
    if (e) CFRelease(e);
    IOObjectRelease(d);
    return st;
}
static uint64_t bt_entry_id(void) {   // the USB device's registry entry: a new one means it left USB and came back
    io_service_t d = bt_device(); uint64_t id = 0;
    if (d) { IORegistryEntryGetRegistryEntryID(d, &id); IOObjectRelease(d); }
    return id;
}
static void bt_log(const char *fmt, ...) {   // into clawpower's log, with the time (the report puts it beside the drivers' lines)
    char t[16]; time_t now = time(NULL); strftime(t, sizeof t, "%H:%M:%S", localtime(&now));
    va_list ap; va_start(ap, fmt);
    fprintf(stderr, "clawpower: %s Bluetooth: ", t); vfprintf(stderr, fmt, ap); fputc('\n', stderr);
    va_end(ap);
}
// the Wi-Fi driver's PCIe reset count (AirportItlwm-PcieFlrCount on the Wi-Fi PCI device), -1 if it has none yet
static int wifi_flr_count(void) {
    io_iterator_t it = 0; int n = -1;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPCIDevice"), &it) != KERN_SUCCESS) return -1;
    io_service_t s;
    while ((s = IOIteratorNext(it))) {
        CFTypeRef v = IORegistryEntryCreateCFProperty(s, CFSTR("AirportItlwm-PcieFlrCount"), NULL, 0);
        if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberIntType, &n);
        if (v) CFRelease(v);
        IOObjectRelease(s);
    }
    IOObjectRelease(it);
    return n;
}
static const char *wifi_link(void) {   // Wi-Fi shares the chip: whether it stays connected through a reset
    static char r[16]; snprintf(r, sizeof r, "?");
    FILE *f = popen("/sbin/ifconfig en0 2>/dev/null", "r"); if (!f) return r;
    char l[256];
    while (fgets(l, sizeof l, f)) if (strstr(l, "status: ")) { snprintf(r, sizeof r, "%s", strstr(l, "status: ") + 8); r[strcspn(r, "\n")] = 0; }
    pclose(f);
    return r;
}
// Intel's reset to the bootloader (HCI 0xFC01: reset type 1, patch enable 1, DDC reload 1, boot option 0, boot
// parameter 0), what Linux's btintel sends after a failed download. Sent on the control pipe with the device opened;
// a controller that hung during its download ignores it (Dec 28: accepted, but it never left USB). RAM only.
// Returns the IOReturn of the request, or of the open.
static IOReturn bt_reset_to_bootloader(void) {
    io_service_t d = bt_device(); if (!d) return kIOReturnNotFound;
    IOCFPlugInInterface **pi = NULL; SInt32 score = 0; IOReturn r = kIOReturnError;
    if (IOCreatePlugInInterfaceForService(d, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &pi, &score) == kIOReturnSuccess && pi) {
        IOUSBDeviceInterface **dev = NULL;
        if ((*pi)->QueryInterface(pi, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&dev) == S_OK && dev) {
            if ((r = (*dev)->USBDeviceOpen(dev)) == kIOReturnSuccess) {
                uint8_t cmd[11] = { 0x01, 0xFC, 8, 0x01, 0x01, 0x01, 0x00, 0, 0, 0, 0 };
                IOUSBDevRequest req = { .bmRequestType = 0x20, .bRequest = 0, .wValue = 0, .wIndex = 0, .wLength = sizeof cmd, .pData = cmd };
                r = (*dev)->DeviceRequest(dev, &req);
                (*dev)->USBDeviceClose(dev);
            }
            (*dev)->Release(dev);
        }
        IODestroyPlugInInterface(pi);
    }
    IOObjectRelease(d);
    return r;
}
// the USB device asked to enumerate again (opened first: without it macOS refuses, -3 on Dec 28); used only when the
// board's hard reset isn't there. A hung controller keeps its state through this.
static IOReturn bt_reenumerate(void) {
    io_service_t d = bt_device(); if (!d) return kIOReturnNotFound;
    IOCFPlugInInterface **pi = NULL; SInt32 score = 0; IOReturn r = kIOReturnError;
    if (IOCreatePlugInInterfaceForService(d, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &pi, &score) == kIOReturnSuccess && pi) {
        IOUSBDeviceInterface **dev = NULL;
        if ((*pi)->QueryInterface(pi, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&dev) == S_OK && dev) {
            if ((r = (*dev)->USBDeviceOpen(dev)) == kIOReturnSuccess) {
                r = (*dev)->USBDeviceReEnumerate(dev, 0);
                if (r != kIOReturnSuccess) (*dev)->USBDeviceClose(dev);   // after a re-enumeration the device is gone
            }
            (*dev)->Release(dev);
        }
        IODestroyPlugInInterface(pi);
    }
    IOObjectRelease(d);
    return r;
}
// the board's hard reset (ClawPad.kext -> SSDT-CLAWBT's BRST: Bluetooth's power line off 160 ms and on, under the
// lock the firmware's Wi-Fi reset takes). Returns BRST's answer, or -1 if ClawPad didn't answer
static int bt_hard_reset(void) {
    io_service_t s = fan_svc(); if (!s) return -1;
    int before = fan_num(s, "ClawBluetoothResets");
    kern_return_t k = fan_set(s, "ClawBluetoothReset", kCFBooleanTrue);
    int after = fan_num(s, "ClawBluetoothResets"), ans = fan_num(s, "ClawBluetoothReset");
    IOObjectRelease(s);
    if (after == before) { bt_log("hard reset: ClawPad.kext didn't answer (0x%x)", k); return -1; }
    return ans;
}
// the retry's steps on this Mac's hardware
static int bt_op_boot(void) { return (int)bt_reset_to_bootloader(); }
static int bt_op_reenum(void) { return (int)bt_reenumerate(); }
static int bt_op_stopping(void) { return stop_now != 0; }
static void bt_op_sleep(void) { sleep(1); }
static const BtOps bt_ops = { bt_state, bt_entry_id, bt_op_boot, bt_hard_reset, bt_op_reenum, wifi_flr_count, wifi_link,
                              bt_req_stamp, bt_op_stopping, bt_op_sleep, bt_log };
static BtRun bt_run_state;   // this start's retry: kept through the requests that pause it
static void write_status(const char *note) {
    FILE *f = fopen(STATUS ".tmp", "w"); if (!f) return;
    status(f); if (note && *note) fprintf(f, "note=%s\n", note);
    fprintf(f, "chosen_pl1=%s chosen_mode=%s\n", chosen_pl1, chosen_mode);
    { char e[96]; int b = bt_state(e, sizeof e); fprintf(f, "bt=%s bt_retry=%s\n", b == 0 ? "missing" : b == 1 ? "on" : b == 2 ? "failed" : "loading", bt_run_state.active ? "running" : "idle"); }
    fclose(f); chmod(STATUS ".tmp", 0644); rename(STATUS ".tmp", STATUS);
}
// the request file: a regular file, not a link, small; read through one descriptor
static FILE *open_request(void) {
    int fd = open(REQ, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size > 256) { close(fd); return NULL; }
    return fdopen(fd, "r");
}
// power.req: "pl1=<W>|default" and "mode=auto|speed|balanced|battery"
static void apply(void) {
    char why[300], raw[8192] = "", line[128], note[300] = ""; Limits L;
    FILE *f = open_request();
    if (!f) return;
    if (!machine_ok(why, sizeof why)) { fclose(f); write_status(why); return; }
    read_limits(&L, raw, sizeof raw);
    // the firmware's values, kept once per boot so "default" can put them back
    int o1 = 0, o2 = 0; FILE *og = fopen(ORIG, "r");
    if (og) { if (fscanf(og, "%d %d", &o1, &o2) != 2) o1 = o2 = 0; fclose(og); }
    if (!o1 && L.msr.ok) { o1 = (int)(L.msr.pl1 * 1000 + .5); o2 = (int)(L.msr.pl2 * 1000 + .5); og = fopen(ORIG, "w"); if (og) { fprintf(og, "%d %d\n", o1, o2); fclose(og); } }
    while (fgets(line, sizeof line, f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (!strncmp(line, "pl1=", 4)) {
            if (L.msr.lock) { snprintf(note, sizeof note, "the power limit is locked by the firmware: not changed"); continue; }
            int mw1, mw2;
            if (!strcmp(line + 4, "default")) { if (!o1) continue; mw1 = o1; mw2 = o2; snprintf(chosen_pl1, sizeof chosen_pl1, "default"); }
            else {
                int w = clamp_pl1(atoi(line + 4));
                mw1 = w * 1000;
                mw2 = pl2_for(mw1, o2);
                snprintf(chosen_pl1, sizeof chosen_pl1, "%d", w);
            }
            if (mw1 < 8000 || mw1 > 28000) mw1 = mw1 < 8000 ? 8000 : 28000;
            if (sset_int("debug.hybridpm.pl2_mw", mw2) || sset_int("debug.hybridpm.pl1_mw", mw1))
                snprintf(note, sizeof note, "HybridPM refused the limit (%s)", strerror(errno));
        } else if (!strncmp(line, "charge=", 7)) {
            int r = charge_set(atoi(line + 7));
            if (r == -2) snprintf(note, sizeof note, "no charge-limit driver (ClawPad.kext, update the drive)");
            else if (r) snprintf(note, sizeof note, "the charge limit was not changed");
        } else if (!strcmp(line, "shutdown=critical")) {
            // ClawKeyboard's safe shutdown, if macOS's own didn't happen: only when the battery says so itself
            int pct = -1, ac = 1, chg = 0;
            CFTypeRef info = IOPSCopyPowerSourcesInfo();
            CFArrayRef list = info ? IOPSCopyPowerSourcesList(info) : NULL;
            for (CFIndex i = 0; list && i < CFArrayGetCount(list); i++) {
                CFDictionaryRef d = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
                if (!d) continue;
                CFStringRef t = CFDictionaryGetValue(d, CFSTR(kIOPSTypeKey));
                if (!t || CFStringCompare(t, CFSTR(kIOPSInternalBatteryType), 0)) continue;
                int cur = -1, mx = 100; CFNumberRef n;
                if ((n = CFDictionaryGetValue(d, CFSTR(kIOPSCurrentCapacityKey)))) CFNumberGetValue(n, kCFNumberIntType, &cur);
                if ((n = CFDictionaryGetValue(d, CFSTR(kIOPSMaxCapacityKey)))) CFNumberGetValue(n, kCFNumberIntType, &mx);
                pct = mx > 0 && cur >= 0 ? cur * 100 / mx : -1;
                CFStringRef st2 = CFDictionaryGetValue(d, CFSTR(kIOPSPowerSourceStateKey));
                ac = st2 && !CFStringCompare(st2, CFSTR(kIOPSACPowerValue), 0);
                CFBooleanRef c = CFDictionaryGetValue(d, CFSTR(kIOPSIsChargingKey)); chg = c && CFBooleanGetValue(c);
            }
            if (list) CFRelease(list);
            if (info) CFRelease(info);
            if (!ac && !chg && pct >= 0 && pct <= 5) { fan_auto(); sync(); execl("/sbin/shutdown", "shutdown", "-h", "now", (char *)NULL); }
            snprintf(note, sizeof note, "safe shutdown refused: the battery reads %d %%%s", pct, ac ? ", plugged in" : "");
        } else if (!strcmp(line, "bt=retry")) {
            bt_start(&bt_run_state, 1, wifi_flr_count());   // his press: a fresh three tries, run by the helper's loop
            snprintf(note, sizeof note, "Bluetooth: retry started");
        } else if (!strcmp(line, "fan=auto")) {
            if (fan_auto()) snprintf(note, sizeof note, "the fans did not go back to automatic: see ClawPad in the USB report");
        } else if (!strncmp(line, "fancurve=", 9)) {
            int r = fan_curve(line + 9);
            if (r == -2) snprintf(note, sizeof note, "no fan driver (ClawPad.kext, update the drive)");
            else if (r) snprintf(note, sizeof note, "fan curve refused (below the minimum, not rising, or read back differently): fans automatic");
        } else if (!strncmp(line, "mode=", 5)) {
            const char *m = line + 5; int epp = !strcmp(m, "speed") ? 0 : !strcmp(m, "balanced") ? 128 : !strcmp(m, "battery") ? 192 : -1;
            if (sset_int("debug.hybridpm.epp", epp)) snprintf(note, sizeof note, "HybridPM refused the mode (%s)", strerror(errno));
            else snprintf(chosen_mode, sizeof chosen_mode, "%s", epp == 0 ? "speed" : epp == 128 ? "balanced" : epp == 192 ? "battery" : "auto");
        }
    }
    fclose(f);
    read_limits(&L, raw, sizeof raw);
    if (!*note && L.mmio.ok && L.mmio.pl1on && L.mmio.pl1 > 0 && L.msr.pl1 > L.mmio.pl1 + .05)
        snprintf(note, sizeof note, "the firmware's second limit (%.0f W) caps it", L.mmio.pl1);
    write_status(note);
}
static int own_dir(const char *d, mode_t mode, gid_t gid) {   // a real folder owned by root (not a link put there)
    struct stat st;
    if (mkdir(d, mode) && errno != EEXIST) return -1;
    if (lstat(d, &st) || !S_ISDIR(st.st_mode) || st.st_uid != 0) return -1;
    chown(d, 0, gid); chmod(d, mode);
    return 0;
}
static int follow(void) {
    struct group *g = getgrnam("admin");
    if (own_dir(OUT_DIR, 0755, 0) || own_dir(REQ_DIR, 0775, g ? g->gr_gid : 0)) { fprintf(stderr, "clawpower: %s or %s is not a root folder\n", OUT_DIR, REQ_DIR); return 1; }
    // power.orig stays for this boot (/var/run is emptied at every start): a restarted daemon keeps the firmware's values
    fan_start();
    struct sigaction sa = { 0 }; sa.sa_handler = on_stop; sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL);
    write_status("");
    struct stat st; long long last = 0; int tick = 0, bt_checked = 0;
#define STAMP(st) ((long long)(st).st_mtimespec.tv_sec * 1000000000LL + (st).st_mtimespec.tv_nsec + ((long long)(st).st_size << 40))
    if (!lstat(REQ, &st)) last = STAMP(st);   // a request from before a restart of the helper isn't applied again (a curve stays off)
    for (;;) {
        if (stop_now) { fan_auto(); return 0; }   // the helper stops (shutdown, unload, update): the firmware's curve
        if (!lstat(REQ, &st) && STAMP(st) != last) { last = STAMP(st); apply(); continue; }   // a paused retry goes on after it
        if (bt_run_state.active) {   // a request pauses it (applied at the top of the loop); the helper stopping ends it
            char m[200]; int r = bt_run(&bt_ops, &bt_run_state, m, sizeof m);
            if (r != BT_STOPPED) write_status(m);
            continue;
        }
        if (++tick % 3 == 0) { fan_refresh(); write_status(""); if (tick % 180 == 0) battery_refresh(); }   // temperature and fan speed for the quick panel; the battery's figures now and then
        // once per start, from 1 minute in: Bluetooth's driver gave up on its firmware, or it is still loading: start it
        // over (bt_run waits for the Wi-Fi driver's resets to stop and never resets a load that is still moving)
        if (!bt_checked && tick >= 60 && tick % 10 == 0 && tick <= 600) {
            int bs = bt_state(NULL, 0);
            if (bs == 1 || bs == 0) { if (bs == 1 || tick >= 300) bt_checked = 1; }
            else { bt_checked = 1; bt_start(&bt_run_state, 0, wifi_flr_count()); write_status("Bluetooth: retry started (the firmware didn't load)"); continue; }
        }
        sleep(1);
    }
}
#endif

#include "../kext/ClawFanRules.h"

// a pretend controller for the Bluetooth retry's selftest: virtual seconds, requests at set times, a controller that
// fails its load, ignores Intel's reset, or leaves USB after it
static struct {
    int t, req_at[8], nreq, stop_at, present, loaded, leaves_on_boot, hard_brings_back, loads_after_hard, load_at;
    int boot_n, hard_n, hard_missing_n, reenum_n; uint64_t id;
} F;
static int f_state(char *e, size_t el) { if (F.load_at && F.t >= F.load_at) F.loaded = 1; if (e && el) snprintf(e, el, "%s", F.present && !F.loaded ? "stage2-download-failed" : ""); return !F.present ? 0 : F.loaded ? 1 : 2; }
static uint64_t f_entry(void) { return F.present ? F.id : 0; }
static int f_boot(void) { F.boot_n++; if (F.leaves_on_boot) F.present = 0; return 0; }
static int f_hard(void) {
    F.hard_n++; if (!F.present) F.hard_missing_n++;
    if (F.hard_brings_back) { F.present = 1; F.id++; if (F.loads_after_hard) F.loaded = 1; }
    return 0x1111;   // line switched, GBTR 1 before and after
}
static int f_reenum(void) { F.reenum_n++; return 0; }
static int f_flr(void) { return 3; }
static const char *f_link(void) { return "active"; }
static long long f_stamp(void) { int n = 0; for (int i = 0; i < F.nreq; i++) if (F.t >= F.req_at[i]) n++; return n; }
static int f_stopping(void) { return F.stop_at && F.t >= F.stop_at; }
static void f_sleep(void) { F.t++; }
static void f_log(const char *fmt, ...) { (void)fmt; }
static const BtOps f_ops = { f_state, f_entry, f_boot, f_hard, f_reenum, f_flr, f_link, f_stamp, f_stopping, f_sleep, f_log };
static void f_reset(void) { memset(&F, 0, sizeof F); F.present = 1; F.id = 100; }
// runs a retry the way the helper's loop does: a pause means a request was applied, then it goes on; returns the
// number of pauses (capped), and the last result in *last
static char f_msg[200];
static int f_drive(BtRun *r, int *last) {
    int pauses = 0, x;
    while ((x = bt_run(&f_ops, r, f_msg, sizeof f_msg)) == BT_PAUSED && pauses < 50) pauses++;
    *last = x; return pauses;
}
static int selftest(void) {
    const char *s =
        "MSR 0x610 (PKG)  ok=1 raw=0x00df8270001580b0 -> PL1 22.000 W (on) PL2 30.000 W (on) lock=0\n"
        "MSR 0x65C (PSYS) ok=1 raw=0x0 -> PL1 0.000 W (off) PL2 0.000 W (off) lock=0\n"
        "THERM  (00:04.0) did=0x641d cmd=0x0006 phys=0xfedc0000 59A0=0x00df8270001580b0 (PL1 17.000 W on, PL2 30.000 W on, lock=0)\n";
    Limits L; parse_limits(s, &L);
    int fails = 0;
#define CHECK(c, m) do { if (c) printf("ok    %s\n", m); else { printf("FAIL  %s\n", m); fails++; } } while (0)
    CHECK(L.msr.ok && L.msr.pl1 == 22.0 && L.msr.pl2 == 30.0 && !L.msr.lock, "MSR 0x610 parsed");
    CHECK(L.mmio.ok && L.mmio.pl1 == 17.0 && L.mmio.pl1on, "MMIO copy parsed");
    CHECK(applies(&L) == 17.0, "the lower limit applies");
    CHECK(clamp_pl1(3) == 8 && clamp_pl1(45) == 28 && clamp_pl1(15) == 15, "limits clamped to 8-28 W");
    CHECK(pl2_for(8000, 30000) == 15000 && pl2_for(12000, 30000) == 15000 && pl2_for(20000, 30000) == 25000 &&
          pl2_for(28000, 30000) == 30000 && pl2_for(28000, 25000) == 28000, "burst limit follows: 15, 15, 25, 30, never below PL1");
    const char *s2 = "MSR 0x610 (PKG)  ok=1 raw=0x80df8270001580b0 -> PL1 22.000 W (on) PL2 30.000 W (on) lock=1\n";
    Limits L2; parse_limits(s2, &L2);
    CHECK(L2.msr.lock == 1 && !L2.mmio.ok && applies(&L2) == 22.0, "lock bit seen, no MMIO copy");
    {   // the fan curve rules the kext uses
        const uint8_t t[6] = { 45, 55, 65, 75, 85, 95 }, fac[6] = { 0, 30, 45, 60, 80, 100 };
        uint8_t fl[6];
        const uint8_t ok1[6] = { 0, 20, 40, 60, 85, 100 }, quiet[6] = { 0, 0, 10, 20, 40, 100 }, fall[6] = { 0, 30, 25, 60, 85, 100 },
                      top[6] = { 0, 30, 45, 60, 80, 90 };
        CHECK(claw_fan_check(t, fac, ok1, fl) == 0, "fan curve within the rules is allowed");
        CHECK(fl[0] == 0 && fl[2] == 16 && fl[3] == 50 && fl[4] == 80 && fl[5] == 100, "floor: lower of firmware and 0-100 % over 60-90 C");
        CHECK(claw_fan_check(t, fac, quiet, fl) == 3, "below the floor when hot is refused");
        CHECK(claw_fan_check(t, fac, fall, fl) == 3, "a falling speed is refused");
        CHECK(claw_fan_check(t, fac, top, fl) == 6, "the top point must be 100 %");
        CHECK(claw_fan_check(t, fac, fac, fl) == 0, "the firmware's own curve passes");
        const uint8_t badt[6] = { 45, 55, 55, 75, 85, 95 };
        CHECK(claw_fan_sane(t, fac) && !claw_fan_sane(badt, fac), "firmware tables checked before they are kept");
        // the Claw 8 AI+'s own tables (his report, Dec 27): the first point at 0 C
        const uint8_t ct[6] = { 0, 50, 60, 70, 80, 88 }, cs[6] = { 0, 40, 49, 58, 67, 75 }, low1[6] = { 0, 10, 60, 70, 80, 88 };
        CHECK(claw_fan_sane(ct, cs), "the Claw's own tables (first point 0 C) are kept");
        CHECK(!claw_fan_sane(low1, cs), "only the first point may be under 20 C");
        CHECK(claw_fan_check(ct, cs, cs, fl) == 6, "the Claw's own curve needs 100 % at its top point (88 C) as a custom curve");
        const uint8_t cmine[6] = { 0, 40, 49, 58, 67, 100 }, cquiet[6] = { 0, 20, 30, 40, 50, 100 };
        CHECK(claw_fan_check(ct, cs, cmine, fl) == 0 && fl[0] == 0 && fl[1] == 0 && fl[2] == 0 && fl[3] == 33 && fl[4] == 66 && fl[5] == 75,
              "his tables: the firmware's speeds with 100 % at 88 C pass; floor 0, 0, 0, 33, 66, 75");
        CHECK(claw_fan_check(ct, cs, cquiet, fl) == 5, "his tables: under the floor at 80 C is refused");
        // his raw tables (Dec 27 15:39): byte 0 of each block is the fan's live speed, so these are the same tables
        const uint8_t first[16] = { 0x28, 0, 40, 49, 58, 67, 75, 75, 0, 0, 40, 49, 58, 67, 75, 75 };
        const uint8_t now[16] = { 0, 0, 40, 49, 58, 67, 75, 75, 0x1e, 0, 40, 49, 58, 67, 75, 75 };
        uint8_t mine[16]; memcpy(mine, first, 16); mine[6] = 100; mine[14] = 100;
        CHECK(fan_tables_same(first, now), "his tables: only the live fan speed byte differs, so nothing is put back");
        CHECK(!fan_tables_same(first, mine) && fan_tables_could_be_ours(mine), "a curve of ours left in the tables is put back");
        CHECK(!fan_tables_could_be_ours(now), "the firmware's own tables (75 % at the top) are never overwritten at a start");
        const uint8_t cmoved[6] = { 0, 40, 55, 58, 67, 100 };   // Advanced: one dot moved, top point 100 as the page sends it
        CHECK(claw_fan_check(ct, cs, cmoved, fl) == 0, "his tables: one dot moved in Advanced, sent with 100 % at the top, is accepted");
    }
    {   // the Bluetooth retry: requests pause it, they never end it; three tries per start; a controller our reset
        // left off USB gets the board's hard reset
        BtRun r = { 0 }; int last, p;
        f_reset(); F.req_at[0] = 10; F.nreq = 1; bt_start(&r, 0, 3); p = f_drive(&r, &last);
        CHECK(p == 1 && last == BT_DONE && !r.active && r.tries == 3 && F.boot_n == 3 && F.hard_n == 3,
              "a request during the wait for Wi-Fi pauses the retry; it goes on and makes its three tries");
        f_reset(); F.req_at[0] = 80; F.req_at[1] = 125; F.req_at[2] = 126; F.nreq = 3; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); p = f_drive(&r, &last);
        CHECK(p == 3 && last == BT_DONE && r.tries == 3 && F.boot_n == 3, "requests between and during tries pause it; still three tries in all");
        { int many = 0; f_reset(); for (int i = 0; i < 8; i++) F.req_at[i] = 20 + i * 15; F.nreq = 8; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
          many = F.boot_n + (F.hard_n - F.hard_missing_n);
          CHECK(r.tries == 3 && F.boot_n <= 3 && many <= 6 && last == BT_DONE, "a request every 15 s never makes more than three tries"); }
        bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(r.tries == 3 && F.boot_n <= 3 && last == BT_DONE, "the automatic retry doesn't start again after its three tries this start");
        bt_start(&r, 1, 3); f_drive(&r, &last);
        CHECK(F.boot_n > 3 && r.tries == 3, "his Retry press starts a fresh three tries");
        f_reset(); F.stop_at = 12; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(last == BT_STOPPED && !r.active && F.boot_n == 0, "the helper stopping ends the retry at once");
        f_reset(); F.leaves_on_boot = 1; F.hard_brings_back = 1; F.loads_after_hard = 1; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(F.boot_n == 1 && F.hard_missing_n == 1 && F.loaded && r.tries == 2 && last == BT_DONE,
              "a controller our reset left off USB gets the board's hard reset at the next try, and loads");
        f_reset(); F.hard_brings_back = 1; F.loads_after_hard = 1; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(F.boot_n == 1 && F.hard_n == 1 && F.loaded && r.tries == 1, "a controller that ignores Intel's reset gets the hard reset in the same try");
        f_reset(); F.load_at = 133; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(F.boot_n == 2 && r.tries == 2 && strstr(f_msg, "running again"), "a load that finishes in the gap before the last try isn't reset again");
        f_reset(); F.load_at = 186; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(F.boot_n == 3 && r.tries == 3 && strstr(f_msg, "running again"), "a load that finishes after the last try's wait is reported running, not still off");
        f_reset(); F.load_at = 132; F.req_at[0] = 132; F.nreq = 1; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(F.boot_n == 2 && strstr(f_msg, "running again"), "a load that finishes while a request is applied isn't reset again");
        f_reset(); F.loaded = 1; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(F.boot_n == 0 && F.hard_n == 0 && last == BT_DONE, "never a reset while Bluetooth is running");
        f_reset(); F.present = 0; memset(&r, 0, sizeof r); bt_start(&r, 0, 3); f_drive(&r, &last);
        CHECK(F.hard_n == 0 && F.boot_n == 0, "no controller on USB before any reset of ours: nothing is done");
    }
    return fails ? 1 : 0;
}

int main(int argc, char **argv) {
    const char *c = argc > 1 ? argv[1] : "status";
    if (!strcmp(c, "selftest")) return selftest();
#ifdef __APPLE__
    if (!strcmp(c, "status")) { status(stdout); return 0; }
    if (!strcmp(c, "follow")) { if (geteuid()) { fprintf(stderr, "run as root\n"); return 1; } return follow(); }
#endif
    fprintf(stderr, "usage: clawpower status|follow|selftest\n");
    return 2;
}
