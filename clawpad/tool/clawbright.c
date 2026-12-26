/*
 * clawbright: screen brightness for the MSI Claw 8 AI+ in macOS.
 *
 * IntelXeFB drives the Claw's panel brightness over eDP AUX (VESA DPCD 0x722), because the panel advertises that.
 * On his Claw the Displays slider moves and the light does not change (Dec 26). Linux picks the brightness path from
 * the VBT and, for PWM panels, ignores AUX even when the DPCD advertises it (intel_dp_aux_backlight.c: "devices ...
 * whose PWM path is the actual backlight control, but whose DPCD optimistically advertises ..."); on Lunar Lake the
 * PWM is the south display's (PCH_LNL >= PCH_CNP: cnp_pwm_funcs, BXT_BLC_PWM_CTL/FREQ/DUTY at 0xC8250/54/58,
 * second controller 0xC8350/54/58; intel_backlight.c, intel_backlight_regs.h).
 *
 * This tool uses IntelXeFB's own debug sysctls (no driver change):
 *   debug.intelxefb_peek  write: MMIO offset; read: the register      debug.intelxefb_poke  write: value for it
 *   debug.intelxefb_dpcd  write: DPCD address (or 0x40000000|addr<<8|byte to write); read: the byte
 *   debug.intelxefb_bl    the level macOS sets (0..1024), what the Displays slider and ClawKeyboard move
 * and only writes the PWM duty register of a controller the firmware left enabled (never CTL or FREQ), between
 * 3% and 100% of its FREQ, and DPCD 0x721 back to PWM-pin mode when the panel was put in AUX mode.
 *
 *   clawbright info              registers, DPCD backlight block, driver state (no writes)
 *   clawbright set <0-100>       one level now (root)
 *   clawbright follow            daemon: the PWM duty follows macOS's level (root; LaunchDaemon com.claw.brightness)
 */
#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#define CTL(c) ((c) ? 0xC8350u : 0xC8250u)
#define FREQ(c) (CTL(c) + 4)
#define DUTY(c) (CTL(c) + 8)
#define PWM_ENABLE (1u << 31)
#define STATUS "/Library/Application Support/Claw/brightness.txt"

static int sget(const char *n, int *v) { size_t l = sizeof *v; return sysctlbyname(n, v, &l, NULL, 0); }
static int sset(const char *n, int v) { return sysctlbyname(n, NULL, NULL, &v, sizeof v); }

static int peek(uint32_t off, uint32_t *val)
{
	int v;
	if (sset("debug.intelxefb_peek", (int)off) || sget("debug.intelxefb_peek", &v)) return -1;
	*val = (uint32_t)v;
	return 0;
}
static int poke(uint32_t off, uint32_t val)
{
	if (off != DUTY(0) && off != DUTY(1)) return -1;   /* the only registers this tool writes */
	if (sset("debug.intelxefb_peek", (int)off)) return -1;
	return sset("debug.intelxefb_poke", (int)val);
}
static int dpcd_read(uint32_t a)
{
	int v;
	if (sset("debug.intelxefb_dpcd", (int)a) || sget("debug.intelxefb_dpcd", &v)) return -1;
	return v;
}
static int dpcd_write(uint32_t a, uint8_t b)
{
	if (a != 0x721) return -1;
	return sset("debug.intelxefb_dpcd", (int)(0x40000000u | (a << 8) | b));
}

/* the enabled PWM controller, its FREQ (the duty's full scale) */
static int pwm_find(int *ctrl, uint32_t *freq)
{
	for (int c = 0; c < 2; c++) {
		uint32_t ctl, f;
		if (peek(CTL(c), &ctl) || peek(FREQ(c), &f)) continue;
		if (ctl == 0xffffffffu || f == 0xffffffffu) continue;   /* display powered down */
		if ((ctl & PWM_ENABLE) && f >= 100) { *ctrl = c; *freq = f; return 0; }
	}
	return -1;
}

/* the display's power state (IODisplayWrangler: 4 on, 3 dimmed, 2 and below off); -1 when it can't be read */
static int display_state(void)
{
	static io_service_t w = 0;
	if (!w) w = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IODisplayWrangler"));
	if (!w) return -1;
	int st = -1;
	CFTypeRef pm = IORegistryEntryCreateCFProperty(w, CFSTR("IOPowerManagement"), kCFAllocatorDefault, 0);
	if (pm && CFGetTypeID(pm) == CFDictionaryGetTypeID()) {
		CFNumberRef n = CFDictionaryGetValue((CFDictionaryRef)pm, CFSTR("CurrentPowerState"));
		if (n) CFNumberGetValue(n, kCFNumberIntType, &st);
	}
	if (pm) CFRelease(pm);
	return st;
}

static uint32_t duty_for(double frac, uint32_t freq)
{
	if (frac < 0.03) frac = 0.03;            /* never dark: a black screen can't be fixed by touch */
	if (frac > 1) frac = 1;
	return (uint32_t)lround(frac * freq);
}

static void status(const char *s)
{
	mkdir("/Library/Application Support/Claw", 0755);
	FILE *f = fopen(STATUS ".tmp", "w");
	if (!f) return;
	time_t t = time(NULL); char ts[32]; strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", localtime(&t));
	fprintf(f, "%s %s\n", ts, s);
	fclose(f); chmod(STATUS ".tmp", 0644); rename(STATUS ".tmp", STATUS);
}

/* the panel back in PWM-pin mode (DPCD 0x721 bits 1:0 = 00), if the driver put it in AUX (10) mode */
static int pin_mode(void)
{
	int m = dpcd_read(0x721);
	if (m < 0) return -1;
	if ((m & 3) == 2) { dpcd_write(0x721, (uint8_t)(m & ~3)); return 1; }
	return 0;
}

static int info(void)
{
	int v;
	if (sget("debug.intelxefb_bl", &v)) { printf("debug.intelxefb_bl: not there (IntelXeFB not loaded): %s\n", strerror(errno)); return 1; }
	printf("macOS level (debug.intelxefb_bl): %d / 1024\n", v);
	char buf[1024]; size_t l = sizeof buf;
	if (!sysctlbyname("debug.intelxefb_blinfo", buf, &l, NULL, 0)) printf("driver: %.*s\n", (int)l, buf);
	for (int c = 0; c < 2; c++) {
		uint32_t ctl = 0, f = 0, d = 0;
		int ok = (peek(CTL(c), &ctl) | peek(FREQ(c), &f) | peek(DUTY(c), &d)) == 0;
		printf("PWM controller %d: %s CTL 0x%08x (enable %d, polarity %d) FREQ %u DUTY %u (%.1f%%)\n", c, ok ? "" : "unreadable",
		       ctl, !!(ctl & PWM_ENABLE), !!(ctl & (1u << 29)), f, d, f ? 100.0 * d / f : 0);
	}
	printf("DPCD 0x700-0x732 (eDP backlight block; 0x701 caps, 0x721 mode: 0 PWM pin, 2 AUX):\n ");
	for (uint32_t a = 0x700; a <= 0x732; a++) { int b = dpcd_read(a); printf(b < 0 ? " --" : " %02x", b & 0xff); if ((a & 15) == 15) printf("\n "); }
	printf("\n");
	FILE *f = fopen(STATUS, "r");
	if (f) { if (fgets(buf, sizeof buf, f)) printf("clawbright: %s", buf); fclose(f); }
	return 0;
}

static int set(double frac)
{
	int c; uint32_t freq;
	if (pwm_find(&c, &freq)) { status("method=none (no PWM controller enabled; the panel may be AUX only)"); fprintf(stderr, "no enabled PWM controller\n"); return 2; }
	pin_mode();
	uint32_t d = duty_for(frac, freq);
	if (poke(DUTY(c), d)) { fprintf(stderr, "write failed: %s\n", strerror(errno)); return 1; }
	char s[160]; snprintf(s, sizeof s, "method=pwm controller=%d freq=%u duty=%u (%.0f%%)", c, freq, d, 100.0 * d / freq);
	status(s); puts(s);
	return 0;
}

static int follow(void)
{
	int last = -1, lastc = -2, misses = 0, lastoff = -1;
	uint32_t want = 0;
	for (;;) {
		int ui, c; uint32_t freq, duty;
		/* display asleep: the backlight fully off (the 3% floor is for a screen in use), back on at wake */
		int ds = display_state(), off = ds >= 0 && ds <= 2;
		if (off != lastoff) {
			lastoff = off;
			last = -1;                                  /* recompute the level when the display comes back */
			char s[96]; snprintf(s, sizeof s, "display %s (power state %d)", off ? "asleep: backlight off" : "on", ds);
			status(s);
		}
		if (off) {
			if (!pwm_find(&c, &freq) && !peek(DUTY(c), &duty) && duty != 0) poke(DUTY(c), 0);
			usleep(250000);
			continue;
		}
		if (sget("debug.intelxefb_bl", &ui)) { sleep(10); continue; }   /* driver not up yet */
		if (pwm_find(&c, &freq)) {
			if (lastc != -1 && ++misses > 4) { status("method=none (no PWM controller enabled; the panel may be AUX only)"); lastc = -1; }
			usleep(500000); continue;
		}
		misses = 0;
		if (ui < 0) ui = 0;
		if (ui > 1024) ui = 1024;
		double frac = pow(ui / 1024.0, 2.0);       /* the slider is perceptual, the PWM duty linear */
		if (ui != last || c != lastc) {
			want = duty_for(frac, freq);
			int pm = pin_mode();
			char s[200]; snprintf(s, sizeof s, "method=pwm controller=%d freq=%u level=%d/1024 duty=%u (%.0f%%)%s", c, freq, ui, want,
			                      100.0 * want / freq, pm == 1 ? ", panel set back to PWM-pin mode" : "");
			status(s);
			last = ui; lastc = c;
		}
		/* also after sleep or a modeset, which reprogram the duty */
		if (!peek(DUTY(c), &duty) && duty != want) poke(DUTY(c), want);
		usleep(250000);
	}
}

int main(int argc, char **argv)
{
	if (argc >= 2 && !strcmp(argv[1], "info")) return info();
	if (argc >= 3 && !strcmp(argv[1], "set")) {
		char *e; double p = strtod(argv[2], &e);
		if (*e || p < 0 || p > 100) { fprintf(stderr, "set 0-100\n"); return 2; }
		return set(p / 100);
	}
	if (argc >= 2 && !strcmp(argv[1], "follow")) return follow();
	if (argc >= 2 && !strcmp(argv[1], "selftest")) {   /* CI: the duty limits */
		return !(duty_for(0, 1000) == 30 && duty_for(0.5, 1000) == 500 && duty_for(2, 1000) == 1000 &&
		         poke(0xC8250, 1) == -1 && poke(0xC8254, 1) == -1 && dpcd_write(0x722, 0) == -1);
	}
	fprintf(stderr, "usage: clawbright info | set <0-100> | follow\n");
	return 2;
}
