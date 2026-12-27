// SPDX-License-Identifier: GPL-2.0-or-later
// clawpad: read or switch the MSI Claw controller's mode from macOS (xinput | dinput | desktop).
//
//   clawpad                 show the mode
//   clawpad xinput          gamepad as Windows uses it (ClawPad.kext makes it an Xbox 360 controller in macOS)
//   clawpad desktop         sticks and buttons drive the mouse and keyboard (MSI's desktop mode)
//   clawpad dinput          generic HID gamepad
//   clawpad toggle          desktop <-> xinput
//   clawpad light <effect> [rings=RRGGBB] [buttons=RRGGBB] [brightness=0-100] [speed=0-20]
//                           the lights around the sticks and under A B X Y; effects: off solid breathe chroma rainbow
//                           frostfire. Written to the controller's working memory only (no SYNC_TO_ROM), as Handheld
//                           Daemon and Handheld Companion do: Windows and the next power-on keep MSI's own setting.
//
// Protocol from Linux drivers/hid/hid-msi.c (MSI Claw HID configuration driver): 64-byte output report 0x0f
// "0f 00 00 3c <cmd> <data>"; SWITCH_MODE = 0x24 with <mode> <M-key function>; READ_GAMEPAD_MODE = 0x26, answered
// by input report 0x10 "10 00 00 3c 27 <mode> <M-key function>". Modes: 1 xinput, 2 dinput, 4 desktop.
// On firmware 0230 (Claw 8 AI+) the PID stays 1901 in every mode and the controller does not reconnect (Windows,
// measured). The configuration channel is interface MI_01, vendor HID usage page 0xFFA0, usage 1; only that one is
// opened (vendor pages need no Input Monitoring; the keyboard/mouse interface MI_02 does). When it cannot be reached
// as a HID device, the mode goes through ClawPad.kext (a SET_REPORT to MI_01 over the control pipe).
// Not done: firmware updates, or writing the mode to the controller's own memory.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MSI_VID 0x0db0
enum { MODE_XINPUT = 1, MODE_DINPUT = 2, MODE_DESKTOP = 4 };
enum { CMD_SWITCH_MODE = 0x24, CMD_READ_MODE = 0x26, CMD_MODE_ACK = 0x27 };

static uint8_t g_in[64];
static int g_mode = -1, g_mkeys = 0;

static const char *mode_name(int m)
{
	return m == MODE_XINPUT ? "xinput" : m == MODE_DINPUT ? "dinput" : m == MODE_DESKTOP ? "desktop" : "unknown";
}

static void on_input(void *ctx, IOReturn r, void *sender, IOHIDReportType type, uint32_t id, uint8_t *rep, CFIndex len)
{
	if (r != kIOReturnSuccess || len < 7)
		return;
	if (rep[0] == 0x10 && rep[3] == 0x3c && rep[4] == CMD_MODE_ACK) {   // answered within ~25 ms on Windows
		g_mode = rep[5];
		g_mkeys = rep[6];
		CFRunLoopStop(CFRunLoopGetCurrent());
	}
}

static int prop_int(IOHIDDeviceRef d, CFStringRef key)
{
	int v = 0;
	CFTypeRef t = IOHIDDeviceGetProperty(d, key);
	if (t && CFGetTypeID(t) == CFNumberGetTypeID())
		CFNumberGetValue((CFNumberRef)t, kCFNumberIntType, &v);
	return v;
}

static IOReturn send_cmd(IOHIDDeviceRef d, uint8_t cmd, const uint8_t *data, int n)
{
	uint8_t out[64] = {0x0f, 0x00, 0x00, 0x3c, cmd};
	if (n > 0)
		memcpy(out + 5, data, (size_t)n);
	return IOHIDDeviceSetReport(d, kIOHIDReportTypeOutput, 0x0f, out, sizeof(out));
}

// What each MSI HID interface did, for the message when none answered (no permission looks like no controller).
static int g_seen = 0, g_denied = 0, g_quiet = 0;
static IOHIDDeviceRef g_silent = NULL;   // opened but did not answer the read: still sent the switch (HHD does not wait)
static char g_why[1024];

static void note(IOHIDDeviceRef d, const char *what, IOReturn r)
{
	size_t l = strlen(g_why);
	if (l < sizeof(g_why) - 80)
		snprintf(g_why + l, sizeof(g_why) - l, "  0db0:%04x (out %d bytes): %s 0x%08x\n", prop_int(d, CFSTR(kIOHIDProductIDKey)),
		         prop_int(d, CFSTR(kIOHIDMaxOutputReportSizeKey)), what, r);
}

// the configuration interface: the MSI HID interface with 64-byte output reports that answers READ_GAMEPAD_MODE
static IOHIDDeviceRef find_config(IOHIDManagerRef m)
{
	CFSetRef set = IOHIDManagerCopyDevices(m);
	if (!set)
		return NULL;
	CFIndex n = CFSetGetCount(set);
	const void **devs = calloc((size_t)n, sizeof(*devs));
	CFSetGetValues(set, devs);
	IOHIDDeviceRef found = NULL;
	for (CFIndex i = 0; i < n && !found; i++) {
		IOHIDDeviceRef d = (IOHIDDeviceRef)devs[i];
		g_seen++;
		if (prop_int(d, CFSTR(kIOHIDMaxOutputReportSizeKey)) < 64)
			continue;
		IOReturn r = IOHIDDeviceOpen(d, kIOHIDOptionsTypeNone);
		if (r != kIOReturnSuccess) {
			if (r == kIOReturnNotPermitted || r == kIOReturnNotPrivileged)
				g_denied++;
			note(d, "cannot open", r);
			continue;
		}
		IOHIDDeviceScheduleWithRunLoop(d, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
		IOHIDDeviceRegisterInputReportCallback(d, g_in, sizeof(g_in), on_input, NULL);
		g_mode = -1;
		for (int t = 0; t < 3 && g_mode < 0; t++) {      // up to 3 asks, 0.5 s each: a busy controller answers late
			r = send_cmd(d, CMD_READ_MODE, NULL, 0);
			if (r != kIOReturnSuccess)
				break;
			CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
		}
		if (g_mode >= 0) {
			found = (IOHIDDeviceRef)CFRetain(d);
		} else {
			g_quiet++;
			note(d, r != kIOReturnSuccess ? "mode request refused" : "no answer to the mode request", r);
			IOHIDDeviceRegisterInputReportCallback(d, g_in, sizeof(g_in), NULL, NULL);
			if (r == kIOReturnSuccess && !g_silent)
				g_silent = (IOHIDDeviceRef)CFRetain(d);   // writes worked: keep it open for the switch
			else {
				IOHIDDeviceUnscheduleFromRunLoop(d, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
				IOHIDDeviceClose(d, kIOHIDOptionsTypeNone);
			}
		}
	}
	free(devs);
	CFRelease(set);
	return found;
}

// ClawPad.kext route: the kext sends the report to MI_01 over the control pipe (no HID driver needed)
static int kext_switch(int want)
{
	io_service_t svc = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("ClawPad"));
	if (!svc) {
		fprintf(stderr, "clawpad: ClawPad.kext is not running either (controller not on its USB port, or the kext not loaded)\n");
		return 1;
	}
	if (want == 0) {   // toggle: from the last mode the kext sent (xinput at boot unless clawpadmode says otherwise)
		CFTypeRef t = IORegistryEntryCreateCFProperty(svc, CFSTR("ClawPadModeSent"), kCFAllocatorDefault, 0);
		want = (t && CFGetTypeID(t) == CFStringGetTypeID() && CFStringCompare((CFStringRef)t, CFSTR("desktop"), 0) == kCFCompareEqualTo)
		       ? MODE_XINPUT : MODE_DESKTOP;
		if (t) CFRelease(t);
	}
	if (want != MODE_XINPUT && want != MODE_DESKTOP) {
		fprintf(stderr, "clawpad: through ClawPad.kext only xinput and desktop\n");
		IOObjectRelease(svc);
		return 1;
	}
	kern_return_t r = IORegistryEntrySetCFProperty(svc, CFSTR("ClawPadMode"), want == MODE_DESKTOP ? CFSTR("desktop") : CFSTR("xinput"));
	IOObjectRelease(svc);
	if (r != KERN_SUCCESS) {
		fprintf(stderr, "clawpad: ClawPad.kext could not send the mode (0x%08x)\n", r);
		return 1;
	}
	printf("switched to %s (through ClawPad.kext)\n", mode_name(want));
	return 0;
}


// ---------------------------------------------------------------- lights
// Layout from Linux hid-msi (RGB patch, v13), Handheld Daemon and Handheld Companion: WRITE_PROFILE_DATA 0x21,
// profile 1, big-endian address, then frame_bytes 0x24, 0, frame count, state 0x09, speed (0 fastest .. 20),
// brightness 0-100, 9 zones x RGB. Zones 0-3: right stick ring, 4-7: left stick ring, 8: A B X Y. Frame k goes to
// address + k * 0x24 and every frame repeats the header. Address 0x024a on firmware 1.66+, 2.17+ and 3.x+
// (the Claw 8 AI+'s 0230 included), else 0x01fa.
enum { ZONES = 9, FRAMES_MAX = 8 };
typedef struct { uint8_t z[ZONES][3]; } frame_t;

static void fill(frame_t *f, const uint8_t ring[3], const uint8_t btn[3])
{
	for (int z = 0; z < ZONES; z++)
		memcpy(f->z[z], z < 8 ? ring : btn, 3);
}

static int parse_rgb(const char *s, uint8_t out[3])
{
	unsigned v;
	if (strlen(s) != 6 || sscanf(s, "%6x", &v) != 1)
		return -1;
	out[0] = (uint8_t)(v >> 16); out[1] = (uint8_t)(v >> 8); out[2] = (uint8_t)v;
	return 0;
}

static int build_frames(const char *effect, const uint8_t ring[3], const uint8_t btn[3], frame_t *fr)
{
	static const uint8_t black[3] = {0, 0, 0};
	memset(fr, 0, sizeof(frame_t) * FRAMES_MAX);
	if (!strcmp(effect, "off")) { fill(&fr[0], black, black); return 1; }
	if (!strcmp(effect, "solid")) { fill(&fr[0], ring, btn); return 1; }
	if (!strcmp(effect, "breathe")) { fill(&fr[0], ring, btn); fill(&fr[1], black, black); return 2; }
	if (!strcmp(effect, "chroma")) {
		static const uint8_t c[6][3] = {{255, 0, 0}, {255, 255, 0}, {0, 255, 0}, {0, 255, 255}, {0, 0, 255}, {255, 0, 255}};
		for (int f = 0; f < 6; f++) fill(&fr[f], c[f], c[f]);
		return 6;
	}
	if (!strcmp(effect, "rainbow")) {
		static const uint8_t c[4][3] = {{255, 0, 0}, {0, 255, 0}, {0, 255, 255}, {0, 0, 255}};
		for (int f = 0; f < 4; f++) {
			for (int z = 0; z < 8; z++) memcpy(fr[f].z[z], c[((z % 4) + f) % 4], 3);
			memcpy(fr[f].z[8], c[f], 3);
		}
		return 4;
	}
	if (!strcmp(effect, "frostfire")) {
		static const uint8_t c[4][3] = {{255, 40, 0}, {0, 0, 0}, {0, 120, 255}, {0, 0, 0}};
		for (int f = 0; f < 4; f++) {
			for (int z = 0; z < 4; z++) memcpy(fr[f].z[z], c[(z + f) % 4], 3);
			for (int z = 4; z < 8; z++) memcpy(fr[f].z[z], c[(z - f + 6) % 4], 3);
			memcpy(fr[f].z[8], c[f], 3);
		}
		return 4;
	}
	return 0;
}

static uint16_t light_addr(int version)   // bcdDevice: 0x0230 = firmware 2.30
{
	int major = version >> 8, minor = version & 0xff;
	if ((major == 1 && minor >= 0x66) || (major == 2 && minor >= 0x17) || major >= 3)
		return 0x024a;
	return 0x01fa;
}

static void light_report(uint8_t out[64], uint16_t addr, int frames, int speed, int bright, const frame_t *f)
{
	memset(out, 0, 64);
	const uint8_t head[] = {0x0f, 0x00, 0x00, 0x3c, 0x21, 0x01, (uint8_t)(addr >> 8), (uint8_t)addr,
	                        0x24, 0x00, (uint8_t)frames, 0x09, (uint8_t)speed, (uint8_t)bright};
	memcpy(out, head, sizeof(head));
	memcpy(out + sizeof(head), f->z, sizeof(f->z));
}

static int light(int argc, char **argv, IOHIDDeviceRef d, int version)
{
	uint8_t ring[3] = {255, 255, 255}, btn[3] = {0, 0, 0};
	int bright = 80, speed = 10, have_btn = 0;
	const char *effect = argc > 2 ? argv[2] : "";
	for (int i = 3; i < argc; i++) {
		if (!strncmp(argv[i], "rings=", 6) && !parse_rgb(argv[i] + 6, ring)) continue;
		if (!strncmp(argv[i], "buttons=", 8) && !parse_rgb(argv[i] + 8, btn)) { have_btn = 1; continue; }
		if (!strncmp(argv[i], "brightness=", 11)) { bright = atoi(argv[i] + 11); continue; }
		if (!strncmp(argv[i], "speed=", 6)) { speed = atoi(argv[i] + 6); continue; }
		fprintf(stderr, "clawpad: unknown light option %s\n", argv[i]);
		return 2;
	}
	if (!have_btn) memcpy(btn, ring, 3);
	bright = bright < 0 ? 0 : bright > 100 ? 100 : bright;
	speed = speed < 0 ? 0 : speed > 20 ? 20 : speed;
	frame_t fr[FRAMES_MAX];
	int n = build_frames(effect, ring, btn, fr);
	if (!n) {
		fprintf(stderr, "usage: clawpad light off|solid|breathe|chroma|rainbow|frostfire [rings=RRGGBB] [buttons=RRGGBB] [brightness=0-100] [speed=0-20]\n");
		return 2;
	}
	if (!strcmp(effect, "off")) bright = 0;
	uint16_t addr = light_addr(version);
	if (getenv("CLAWPAD_DRY")) {   // CI: the reports, without a controller
		for (int f = 0; f < n; f++) {
			uint8_t out[64];
			light_report(out, (uint16_t)(addr + f * 0x24), n, 20 - speed, bright, &fr[f]);
			for (int i = 0; i < 64; i++) printf("%02x", out[i]);
			printf("\n");
		}
		return 0;
	}
	io_service_t svc = d ? 0 : IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("ClawPad"));
	if (!d && !svc) {
		fprintf(stderr, "clawpad: no way to reach the controller's lights (configuration channel and ClawPad.kext)\n");
		fputs(g_why, stderr);
		return 1;
	}
	for (int f = 0; f < n; f++) {
		uint8_t out[64];
		light_report(out, (uint16_t)(addr + f * 0x24), n, 20 - speed, bright, &fr[f]);
		IOReturn r;
		if (d) {
			r = IOHIDDeviceSetReport(d, kIOHIDReportTypeOutput, 0x0f, out, sizeof(out));
		} else {
			CFDataRef data = CFDataCreate(NULL, out, sizeof(out));
			r = IORegistryEntrySetCFProperty(svc, CFSTR("ClawPadLight"), data);
			CFRelease(data);
		}
		if (r != kIOReturnSuccess) {
			fprintf(stderr, "clawpad: light frame %d of %d not sent (0x%08x)\n", f + 1, n, r);
			if (svc) IOObjectRelease(svc);
			return 1;
		}
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.03, false);   // the controller takes one write at a time
	}
	if (svc) IOObjectRelease(svc);
	printf("lights: %s, %d frame(s), brightness %d, speed %d, address 0x%04x (firmware %x.%02x)%s\n", effect, n, bright,
	       speed, addr, version >> 8, version & 0xff, d ? "" : " through ClawPad.kext");
	return 0;
}

// M1 and M2 (the back buttons): in every mode they send nothing until the controller has a mapping for them. Like
// Linux hid-msi (claw_mkey_store) and Handheld Daemon, this writes one, WRITE_PROFILE_DATA 0x21 of profile 1 at
// hid-msi's button_mapping_addr (0x007a/0x011f, firmware 1.66+, 2.17+ and 3.x: 0x00bb/0x0164) with "07 04 00" and five
// key codes, but never SYNC_TO_ROM: working memory only, so a full power-off gives MSI's own mapping back. M1 becomes
// F23 and M2 Insert (hid-msi's codes 0x9c and 0x7a): keys macOS never gets: they come on the controller's keyboard interface,
// which ClawPad.kext holds, so they reach ClawKeyboard only (the Buttons page) and never type anything in macOS.
static void mkey_report(uint8_t out[64], uint16_t addr, const uint8_t codes[5])
{
	memset(out, 0, 64);
	const uint8_t head[] = {0x0f, 0x00, 0x00, 0x3c, 0x21, 0x01, (uint8_t)(addr >> 8), (uint8_t)addr, 0x07, 0x04, 0x00};
	memcpy(out, head, sizeof(head));
	memcpy(out + sizeof(head), codes, 5);
}

static int mkeys(int argc, char **argv, IOHIDDeviceRef d, int version)
{
	int major = version >> 8, minor = version & 0xff;
	int newer = (major == 1 && minor >= 0x66) || (major == 2 && minor >= 0x17) || major >= 3;
	int older = major == 1 && minor < 0x66;
	const char *fn = g_mkeys == 0 ? "macro" : g_mkeys == 1 ? "disabled" : g_mkeys == 2 ? "combination" : "unknown";
	if (argc < 3 || strcmp(argv[2], "set")) {
		printf("M keys: function %s (%d), mapping %s (firmware %x.%02x)\n", d ? fn : "not read", g_mkeys,
		       newer || older ? "can be set" : "not known for this firmware", major, minor);
		return 0;
	}
	if (!newer && !older) { fprintf(stderr, "clawpad: M-key mapping isn't known for firmware %x.%02x: nothing sent\n", major, minor); return 1; }
	const uint16_t addr[2] = {newer ? 0x00bb : 0x007a, newer ? 0x0164 : 0x011f};
	const uint8_t codes[2][5] = {{0x9c, 0xff, 0xff, 0xff, 0xff}, {0x7a, 0xff, 0xff, 0xff, 0xff}};
	io_service_t svc = d || getenv("CLAWPAD_DRY") ? 0 : IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("ClawPad"));
	if (!d && !svc && !getenv("CLAWPAD_DRY")) { fprintf(stderr, "clawpad: no way to reach the controller\n"); fputs(g_why, stderr); return 1; }
	for (int k = 0; k < 2; k++) {
		uint8_t out[64];
		mkey_report(out, addr[k], codes[k]);
		if (getenv("CLAWPAD_DRY")) { for (int i = 0; i < 64; i++) printf("%02x", out[i]); printf("\n"); continue; }
		IOReturn r;
		if (d) r = IOHIDDeviceSetReport(d, kIOHIDReportTypeOutput, 0x0f, out, sizeof(out));
		else { CFDataRef data = CFDataCreate(NULL, out, sizeof(out)); r = IORegistryEntrySetCFProperty(svc, CFSTR("ClawPadLight"), data); CFRelease(data); }
		if (r != kIOReturnSuccess) { fprintf(stderr, "clawpad: M%d mapping not sent (0x%08x)\n", k + 1, r); if (svc) IOObjectRelease(svc); return 1; }
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.03, false);
	}
	if (svc) IOObjectRelease(svc);
	printf("M keys: M1 = F23, M2 = Insert, in the controller's working memory (not saved; a power-off restores MSI's), address 0x%04x/0x%04x, function %s\n",
	       addr[0], addr[1], d ? fn : "not read");
	return 0;
}

// pointer mode in ClawPad.kext: the sticks move the pointer as a mouse (left stick, A click, B right click, X middle,
// right stick scrolls); kept for the rest of the boot, also when the controller reconnects
static int pointer(int on)
{
	io_service_t svc = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("ClawPad"));
	if (!svc) {
		fprintf(stderr, "clawpad: ClawPad.kext is not running (the controller is not in XInput mode, or the kext is not loaded)\n");
		return 1;
	}
	kern_return_t r = IORegistryEntrySetCFProperty(svc, CFSTR("ClawPadPointer"), on ? kCFBooleanTrue : kCFBooleanFalse);
	IOObjectRelease(svc);
	if (r != KERN_SUCCESS) { fprintf(stderr, "clawpad: ClawPad.kext refused pointer mode (0x%08x)\n", r); return 1; }
	printf("pointer mode %s\n", on ? "on" : "off");
	return 0;
}

static void print_prop(const void *key, const void *value, void *ctx)
{
	char k[128], v[256] = "";
	if (!CFStringGetCString((CFStringRef)key, k, sizeof k, kCFStringEncodingUTF8) || strncmp(k, "ClawPad", 7)) return;
	if (CFGetTypeID(value) == CFNumberGetTypeID()) { long long n = 0; CFNumberGetValue((CFNumberRef)value, kCFNumberLongLongType, &n); snprintf(v, sizeof v, "%lld (0x%llx)", n, n); }
	else if (CFGetTypeID(value) == CFStringGetTypeID()) CFStringGetCString((CFStringRef)value, v, sizeof v, kCFStringEncodingUTF8);
	else if (CFGetTypeID(value) == CFBooleanGetTypeID()) snprintf(v, sizeof v, "%s", CFBooleanGetValue((CFBooleanRef)value) ? "yes" : "no");
	else if (CFGetTypeID(value) == CFDataGetTypeID()) {
		const UInt8 *b = CFDataGetBytePtr((CFDataRef)value); CFIndex n = CFDataGetLength((CFDataRef)value);
		for (CFIndex i = 0; i < n && i < 40; i++) snprintf(v + strlen(v), sizeof v - strlen(v), "%02x ", b[i]);
	}
	printf("  %s: %s\n", k, v);
	(void)ctx;
}

// what the controller driver sees: whether ClawPad runs, reads, gets input, and the last packet
static int status(void)
{
	io_iterator_t it;
	int n = 0;
	if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("ClawPad"), &it) == KERN_SUCCESS) {
		io_service_t s;
		while ((s = IOIteratorNext(it))) {
			CFMutableDictionaryRef d = NULL;
			if (IORegistryEntryCreateCFProperties(s, &d, kCFAllocatorDefault, 0) == KERN_SUCCESS && d) {
				printf("ClawPad %d:\n", ++n);
				CFDictionaryApplyFunction(d, print_prop, NULL);
				CFRelease(d);
			}
			IOObjectRelease(s);
		}
		IOObjectRelease(it);
	}
	if (!n) printf("ClawPad: not running (no XInput interface: the controller is in another mode, or not on USB)\n");
	return n ? 0 : 1;
}

int main(int argc, char **argv)
{
	int want = -1;
	const char *arg = argc > 1 ? argv[1] : "";
	if (!strcmp(arg, "xinput")) want = MODE_XINPUT;
	else if (!strcmp(arg, "dinput")) want = MODE_DINPUT;
	else if (!strcmp(arg, "desktop")) want = MODE_DESKTOP;
	else if (!strcmp(arg, "toggle")) want = 0;
	else if (!strcmp(arg, "light")) want = -2;
	else if (!strcmp(arg, "mkeys")) want = -3;
	else if (!strcmp(arg, "pointer") && argc > 2 && (!strcmp(argv[2], "on") || !strcmp(argv[2], "off"))) return pointer(!strcmp(argv[2], "on"));
	else if (!strcmp(arg, "status")) return status();
	else if (*arg) {
		fprintf(stderr, "usage: clawpad [xinput|dinput|desktop|toggle] | clawpad light <effect> [...] | clawpad mkeys [set] | clawpad pointer on|off | clawpad status\n");
		return 2;
	}

	if (want == -2 && getenv("CLAWPAD_DRY"))
		return light(argc, argv, NULL, (int)strtol(getenv("CLAWPAD_DRY"), NULL, 16));
	if (want == -3 && getenv("CLAWPAD_DRY"))
		return mkeys(argc, argv, NULL, (int)strtol(getenv("CLAWPAD_DRY"), NULL, 16));
	IOHIDManagerRef m = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
	int vid = MSI_VID;
	CFNumberRef v = CFNumberCreate(NULL, kCFNumberIntType, &vid);
	int page = 0xFFA0, usage = 1;
	CFNumberRef pg = CFNumberCreate(NULL, kCFNumberIntType, &page), us = CFNumberCreate(NULL, kCFNumberIntType, &usage);
	const void *k[] = {CFSTR(kIOHIDVendorIDKey), CFSTR(kIOHIDDeviceUsagePageKey), CFSTR(kIOHIDDeviceUsageKey)}, *val[] = {v, pg, us};
	CFDictionaryRef match = CFDictionaryCreate(NULL, k, val, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	IOHIDManagerSetDeviceMatching(m, match);
	IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
	IOHIDManagerOpen(m, kIOHIDOptionsTypeNone);   // per-device opens below say what failed
	IOHIDDeviceRef d = find_config(m);
	if (want == -2 || want == -3) {   // lights and M keys: the configuration channel, or a silent but writable one, or ClawPad.kext
		IOHIDDeviceRef ld = d ? d : g_silent;
		int version = ld ? prop_int(ld, CFSTR(kIOHIDVersionNumberKey)) : 0;
		if (!ld) {   // the kext's USB device knows the firmware version too
			io_service_t u = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("ClawPad"));
			if (u) {
				CFTypeRef t = IORegistryEntrySearchCFProperty(u, kIOServicePlane, CFSTR("bcdDevice"), kCFAllocatorDefault,
				                                               kIORegistryIterateRecursively | kIORegistryIterateParents);
				if (t && CFGetTypeID(t) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)t, kCFNumberIntType, &version);
				if (t) CFRelease(t);
				IOObjectRelease(u);
			}
		}
		if (!version) version = 0x0230;   // the Claw 8 AI+ firmware this was checked for
		return want == -3 ? mkeys(argc, argv, ld, version) : light(argc, argv, ld, version);
	}
	if (d) {
		printf("mode: %s\n", mode_name(g_mode));
		if (want < 0)
			return 0;
		if (want == 0)
			want = g_mode == MODE_DESKTOP ? MODE_XINPUT : MODE_DESKTOP;
		if (want == g_mode)
			return 0;
		const uint8_t data[2] = {(uint8_t)want, (uint8_t)g_mkeys};
		IOReturn r = send_cmd(d, CMD_SWITCH_MODE, data, 2);
		if (r == kIOReturnSuccess) {
			printf("switched to %s\n", mode_name(want));
			return 0;
		}
		fprintf(stderr, "clawpad: switch over HID failed (0x%08x), trying ClawPad.kext\n", r);
		return kext_switch(want);
	}
	if (want < 0) {   // only asked for the mode
		fprintf(stderr, "clawpad: the configuration channel (0db0, usage page FFA0) did not answer (%d seen)\n", g_seen);
		fputs(g_why, stderr);
		return 1;
	}
	if (g_silent && want != 0) {   // open and writable but silent: send anyway, as HHD does
		const uint8_t data[2] = {(uint8_t)want, 0};
		if (send_cmd(g_silent, CMD_SWITCH_MODE, data, 2) == kIOReturnSuccess) {
			printf("switched to %s (the controller did not answer the mode read)\n", mode_name(want));
			return 0;
		}
	}
	if (g_denied)
		fprintf(stderr, "clawpad: macOS refused to open the controller's configuration channel; trying ClawPad.kext\n");
	fputs(g_why, stderr);
	return kext_switch(want);
}
