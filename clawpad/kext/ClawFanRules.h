// The fan curve rules, shared by ClawPad.kext (which refuses a curve that breaks them) and clawpower (selftest).
// A curve is the firmware's 6 points per fan: temperatures (the firmware's own, never changed here) and speeds in %.
// Rules: speeds 0-100, rising (never lower at a hotter point), 100 % at the top point, and never below the floor:
// at each point the lower of the firmware's own speed there and a line from 0 % at 60 C to 100 % at 90 C.
// So nothing can be quieter than both the firmware and that line when the Claw is hot.
#pragma once
#include <stdint.h>

#define CLAW_FAN_POINTS 6

static inline int claw_fan_floor(int temp, int factory) {
	int line = temp <= 60 ? 0 : temp >= 90 ? 100 : (temp - 60) * 100 / 30;
	return factory < line ? factory : line;
}

// the firmware's own table looks like a fan table: temperatures rising within 20-110 C (the first point may be 0 C, as
// on the Claw 8 AI+: 0,50,60,70,80,88 with 0,40,49,58,67,75 %), speeds 0-100 and not falling
static inline int claw_fan_sane(const uint8_t temps[CLAW_FAN_POINTS], const uint8_t speeds[CLAW_FAN_POINTS]) {
	for (int i = 0; i < CLAW_FAN_POINTS; i++) {
		if ((i ? temps[i] < 20 : 0) || temps[i] > 110 || speeds[i] > 100) return 0;
		if (i && (temps[i] <= temps[i - 1] || speeds[i] < speeds[i - 1])) return 0;
	}
	return 1;
}

// 0: allowed; otherwise 1 + the first point that breaks a rule (floor[] filled either way)
static inline int claw_fan_check(const uint8_t temps[CLAW_FAN_POINTS], const uint8_t factory[CLAW_FAN_POINTS],
                                 const uint8_t want[CLAW_FAN_POINTS], uint8_t floor_out[CLAW_FAN_POINTS]) {
	int bad = 0;
	for (int i = 0; i < CLAW_FAN_POINTS; i++) {
		int f = claw_fan_floor(temps[i], factory[i]);
		floor_out[i] = (uint8_t)f;
		if (bad) continue;
		if (want[i] > 100 || want[i] < f || (i && want[i] < want[i - 1]) || (i == CLAW_FAN_POINTS - 1 && want[i] != 100)) bad = i + 1;
	}
	return bad;
}
