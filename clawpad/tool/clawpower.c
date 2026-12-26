// clawpower: the Claw 8 AI+'s package power limit (TDP) and speed mode, through HybridPM's own sysctls.
// HybridPM (io.github.yusufklncc.HybridPM, on the EFI) already writes MSR 0x610 (pl1_mw 8000-28000, pl2_mw
// 15000-37000) and the energy-performance preference (epp); this only asks it, inside MSI's range, so no kext of ours
// touches MSRs or memory. Runs as a root LaunchDaemon (com.claw.power): ClawKeyboard writes a request to
// /var/run/claw/power.req (cleared at every boot, so the firmware's limits come back after a restart).
//   clawpower status            limits now (MSR and the MMIO copy; the lower one applies), lock bit, mode
//   clawpower follow            the daemon: applies power.req, writes /var/run/claw/power.status
//   clawpower selftest          CI: parsing and limits
// Refuses: another machine (not a Core Ultra 258V/268V/288V with HybridPM), a locked MSR 0x610, values out of range.
// The fan and thermal protection stay with the firmware.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <grp.h>
#ifdef __APPLE__
#include <sys/sysctl.h>
#endif

#define REQ_DIR "/var/run/claw"
#define REQ REQ_DIR "/power.req"
#define STATUS REQ_DIR "/power.status"
#define ORIG REQ_DIR "/power.orig"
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
static void status(FILE *o) {
    char why[300], raw[8192] = ""; Limits L;
    if (!machine_ok(why, sizeof why)) { fprintf(o, "unavailable: %s\n", why); return; }
    read_limits(&L, raw, sizeof raw);
    int epp = -1; sget_int("debug.hybridpm.epp", &epp);
    fprintf(o, "pl1_now=%.1f\n", applies(&L));
    fprintf(o, "msr_pl1=%.1f msr_pl2=%.1f msr_lock=%d\n", L.msr.pl1, L.msr.pl2, L.msr.lock);
    if (L.mmio.ok) fprintf(o, "mmio_pl1=%.1f%s mmio_pl2=%.1f mmio_lock=%d\n", L.mmio.pl1, L.mmio.pl1on ? "" : " (off)", L.mmio.pl2, L.mmio.lock);
    fprintf(o, "epp=%d\n", epp);
}
static void write_status(const char *note) {
    FILE *f = fopen(STATUS ".tmp", "w"); if (!f) return;
    status(f); if (note && *note) fprintf(f, "note=%s\n", note);
    fclose(f); chmod(STATUS ".tmp", 0644); rename(STATUS ".tmp", STATUS);
}
// power.req: "pl1=<W>|default" and "mode=auto|speed|balanced|battery"
static void apply(void) {
    char why[300], raw[8192] = "", line[128], note[300] = ""; Limits L;
    FILE *f = fopen(REQ, "r");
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
            if (!strcmp(line + 4, "default")) { if (!o1) continue; mw1 = o1; mw2 = o2; }
            else {
                int w = clamp_pl1(atoi(line + 4));
                mw1 = w * 1000;
                mw2 = o2 > mw1 ? o2 : mw1;                       // PL2 never below PL1
                if (mw2 > PL2_MAX * 1000) mw2 = PL2_MAX * 1000;
                if (mw2 < 15000) mw2 = 15000;                    // HybridPM's PL2 range starts at 15 W
            }
            if (mw1 < 8000 || mw1 > 28000) mw1 = mw1 < 8000 ? 8000 : 28000;
            if (sset_int("debug.hybridpm.pl2_mw", mw2) || sset_int("debug.hybridpm.pl1_mw", mw1))
                snprintf(note, sizeof note, "HybridPM refused the limit (%s)", strerror(errno));
        } else if (!strncmp(line, "mode=", 5)) {
            const char *m = line + 5; int epp = !strcmp(m, "speed") ? 0 : !strcmp(m, "balanced") ? 128 : !strcmp(m, "battery") ? 192 : -1;
            if (sset_int("debug.hybridpm.epp", epp)) snprintf(note, sizeof note, "HybridPM refused the mode (%s)", strerror(errno));
        }
    }
    fclose(f);
    read_limits(&L, raw, sizeof raw);
    if (!*note && L.mmio.ok && L.mmio.pl1on && L.mmio.pl1 > 0 && L.msr.pl1 > L.mmio.pl1 + .05)
        snprintf(note, sizeof note, "the firmware's second limit (%.0f W) caps it", L.mmio.pl1);
    write_status(note);
}
static int follow(void) {
    struct group *g = getgrnam("admin");
    mkdir(REQ_DIR, 0775); chmod(REQ_DIR, 0775); if (g) chown(REQ_DIR, 0, g->gr_gid);
    write_status("");
    struct stat st; time_t last = 0;
    for (;;) {
        if (!stat(REQ, &st) && st.st_mtime != last) { last = st.st_mtime; apply(); }
        sleep(1);
    }
}
#endif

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
    const char *s2 = "MSR 0x610 (PKG)  ok=1 raw=0x80df8270001580b0 -> PL1 22.000 W (on) PL2 30.000 W (on) lock=1\n";
    Limits L2; parse_limits(s2, &L2);
    CHECK(L2.msr.lock == 1 && !L2.mmio.ok && applies(&L2) == 22.0, "lock bit seen, no MMIO copy");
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
