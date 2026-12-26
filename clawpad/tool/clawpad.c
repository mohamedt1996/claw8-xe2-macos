// SPDX-License-Identifier: GPL-2.0-or-later
// clawpad: read or switch the MSI Claw controller's mode from macOS (xinput | dinput | desktop).
//
//   clawpad                 show the mode
//   clawpad xinput          gamepad as Windows uses it (ClawPad.kext makes it an Xbox 360 controller in macOS)
//   clawpad desktop         sticks and buttons drive the mouse and keyboard (MSI's desktop mode)
//   clawpad dinput          generic HID gamepad
//   clawpad toggle          desktop <-> xinput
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

int main(int argc, char **argv)
{
	int want = -1;
	const char *arg = argc > 1 ? argv[1] : "";
	if (!strcmp(arg, "xinput")) want = MODE_XINPUT;
	else if (!strcmp(arg, "dinput")) want = MODE_DINPUT;
	else if (!strcmp(arg, "desktop")) want = MODE_DESKTOP;
	else if (!strcmp(arg, "toggle")) want = 0;
	else if (*arg) {
		fprintf(stderr, "usage: clawpad [xinput|dinput|desktop|toggle]\n");
		return 2;
	}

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
