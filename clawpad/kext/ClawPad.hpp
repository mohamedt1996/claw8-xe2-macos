// SPDX-License-Identifier: GPL-2.0-or-later
// ClawPad: the MSI Claw's built-in controller in XInput mode (USB 0db0:1901, interface FF/5D/01), as an Xbox 360
// wired controller HID device. macOS has no XInput driver; this kext reads the controller's XInput reports and hands
// them to IOHIDFamily in the format 360Controller uses, under 360Controller's class name, so SDL (Steam, most games,
// emulators) treats it as an Xbox 360 controller with rumble, and plain HID clients see a game pad.
// The controller stays in the XInput mode Windows uses: nothing to switch when going back to Windows.
#pragma once

#include <IOKit/IOService.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/hid/IOHIDDevice.h>
#include <IOKit/usb/IOUSBHostInterface.h>
#include <IOKit/usb/IOUSBHostPipe.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOTimerEventSource.h>

class Xbox360ControllerClass;
class ClawPadPointer;

class ClawPad : public IOService {
	OSDeclareDefaultStructors(ClawPad)

	IOUSBHostInterface *fIntf = nullptr;
	IOUSBHostPipe *fIn = nullptr;
	IOUSBHostPipe *fOut = nullptr;
	IOBufferMemoryDescriptor *fInBuf = nullptr;
	IOBufferMemoryDescriptor *fReport = nullptr;
	IOBufferMemoryDescriptor *fOutBuf = nullptr;
	IOLock *fOutLock = nullptr;
	IOUSBHostCompletion fInDone = {};
	Xbox360ControllerClass *fHid = nullptr;
	volatile bool fStopping = false;
	uint32_t fErrors = 0;
	uint32_t fReads = 0, fQueued = 0;
	volatile bool fPending = false;           // an interrupt read is queued and not completed yet
	IOReturn startRequest();                  // Linux xpad's vendor request some third-party 360 pads need to send input
	IOReturn restartInput();                  // the start request again, and a read if none is pending
	uint32_t fReports = 0, fOther = 0;     // input-state packets passed on, other packets (ioreg: ClawPadInputReports)
	uint16_t fVendor = 0, fProduct = 0;
	// Pointer mode: the sticks move the pointer through a second HID device (a plain mouse), made here in the kernel,
	// so no app and no Input Monitoring permission is needed (Dec 26: ClawKeyboard got no controller input at all)
	ClawPadPointer *fPtr = nullptr;
	IOWorkLoop *fLoop = nullptr;
	IOTimerEventSource *fTimer = nullptr;
	IOBufferMemoryDescriptor *fPtrReport = nullptr;
	volatile bool fPointerOn = false;
	volatile int16_t fLX = 0, fLY = 0, fRX = 0, fRY = 0;
	volatile uint16_t fButtons = 0;
	int32_t fAccX = 0, fAccY = 0, fAccW = 0, fAccP = 0;
	uint8_t fPtrLast = 0;
	uint32_t fPtrReports = 0;
	static void pointerTimer(OSObject *owner, IOTimerEventSource *sender);
	void pointerTick();
	IOReturn setPointer(bool on);

	static void readDone(void *owner, void *param, IOReturn status, uint32_t bytes);
	void handleRead(IOReturn status, uint32_t bytes);
	IOReturn queueRead();
	void teardown();

public:
	bool start(IOService *provider) override;
	void stop(IOService *provider) override;
	void free() override;
	bool willTerminate(IOService *provider, IOOptionBits options) override;
	// macOS 26's IOHIDDevice overrides didTerminate, configureReport and updateReport (not in MacKernelSDK's header).
	// Defined here so ClawPad's own vtable never takes IOHIDDevice's: both shutdown panics (Dec 26) ran
	// IOHIDDevice::didTerminate on the ClawPad object itself (its "_reserved" read was ClawPad's fInDone.action).
	bool didTerminate(IOService *provider, IOOptionBits options, bool *defer) override;
	IOReturn configureReport(IOReportChannelList *channels, IOReportConfigureAction action, void *result, void *destination) override;
	IOReturn updateReport(IOReportChannelList *channels, IOReportUpdateAction action, void *result, void *destination) override;

	IOReturn sendOut(const uint8_t *data, uint32_t len);   // raw XInput output packet (rumble, LED)
	// Controller mode over the default control pipe, as Windows' MSI Center and Bazzite send it, but as a HID
	// SET_REPORT to the configuration interface (MI_01, vendor HID FFA0:0001) without that interface's HID driver:
	// report 0f 00 00 3c 24 <mode> <M keys>. The PID stays 1901 in every mode on firmware 0230 (no reconnect).
	IOReturn sendMode(uint8_t mode);
	IOReturn sendLight(OSData *data);     // one light-frame write (validated: profile writes to the light frames only)
	// clawpad's route when the configuration interface is not reachable as a HID device: setProperties
	// {"ClawPadMode": "desktop"|"xinput"}; the last mode sent is published as ClawPadModeSent.
	IOReturn setProperties(OSObject *properties) override;
	uint16_t vendor() const { return fVendor; }
	uint16_t product() const { return fProduct; }
	IOUSBHostInterface *usbInterface() const { return fIntf; }
};

// The name is 360Controller's: SDL checks IOObjectConformsTo(service, "Xbox360ControllerClass") to read the raw
// XInput report and to send its short rumble report. Do not install 360Controller.kext next to this kext.
class Xbox360ControllerClass : public IOHIDDevice {
	OSDeclareDefaultStructors(Xbox360ControllerClass)

	ClawPad *owner() const { return OSDynamicCast(ClawPad, getProvider()); }

public:
	IOReturn newReportDescriptor(IOMemoryDescriptor **descriptor) const override;
	IOReturn setReport(IOMemoryDescriptor *report, IOHIDReportType type, IOOptionBits options = 0) override;
	IOReturn getReport(IOMemoryDescriptor *report, IOHIDReportType type, IOOptionBits options) override;
	OSString *newManufacturerString() const override;
	OSString *newProductString() const override;
	OSString *newTransportString() const override;
	OSString *newSerialNumberString() const override;
	OSNumber *newVendorIDNumber() const override;
	OSNumber *newProductIDNumber() const override;
	OSNumber *newPrimaryUsageNumber() const override;
	OSNumber *newPrimaryUsagePageNumber() const override;
	OSNumber *newLocationIDNumber() const override;
};

// ClawPadMode: puts the controller's firmware in the mode the boot-arg clawpadmode= names (desktop | xinput), with the
// command MSI Center sends (protocol from Linux hid-msi.c, as clawpad does). The wujie-lnl EFI sets clawpadmode=desktop
// in its safe mode, so the sticks and buttons drive the pointer in the macOS installer, and clawpadmode=xinput in the
// display/accel modes, so ClawPad above gets the gamepad back. Matches the Claw's HID configuration interface (the one
// with 64-byte output reports), sends one command and detaches; the controller then reconnects in the new mode.
class ClawPadMode : public IOService {
	OSDeclareDefaultStructors(ClawPadMode)
public:
	IOService *probe(IOService *provider, SInt32 *score) override;
	bool start(IOService *provider) override;
};

// The pointer: a relative mouse (3 buttons, X, Y, wheel, horizontal pan) fed by ClawPad's timer in pointer mode.
class ClawPadPointer : public IOHIDDevice {
	OSDeclareDefaultStructors(ClawPadPointer)

public:
	IOReturn newReportDescriptor(IOMemoryDescriptor **descriptor) const override;
	OSString *newManufacturerString() const override;
	OSString *newProductString() const override;
	OSString *newTransportString() const override;
	OSNumber *newVendorIDNumber() const override;
	OSNumber *newProductIDNumber() const override;
	OSNumber *newPrimaryUsageNumber() const override;
	OSNumber *newPrimaryUsagePageNumber() const override;
};

// Interface 2 of 0db0:1901: a HID interface macOS cannot start ("failed to parse report descriptor", his b96354a
// report), probably where MSI's desktop mode sends keyboard and mouse input. This reads it instead, passes nothing on,
// and shows in ioreg what it is: its report descriptor, packets counted, the last packet (for the next fix).
class ClawPadAux : public IOService {
	OSDeclareDefaultStructors(ClawPadAux)

	IOUSBHostInterface *fIntf = nullptr;
	IOUSBHostPipe *fIn = nullptr;
	IOBufferMemoryDescriptor *fBuf = nullptr;
	IOUSBHostCompletion fDone = {};
	volatile bool fStopping = false;
	uint32_t fPackets = 0, fErrors = 0;
	uint8_t fLastRep[32] = {};
	uint32_t fLastLen = 0;
	static void readDone(void *owner, void *param, IOReturn status, uint32_t bytes);
	void handleRead(IOReturn status, uint32_t bytes);
	IOReturn queueRead();
	void teardown();

public:
	bool start(IOService *provider) override;
	void stop(IOService *provider) override;
	bool willTerminate(IOService *provider, IOOptionBits options) override;
	bool didTerminate(IOService *provider, IOOptionBits options, bool *defer) override;
};

// The Claw's battery charge limit, the one MSI Center sets in Windows: the MSI WMI device (PNP0C14 with the
// ABBC0F6A-8EA1-11D1-00A0-C90629100000 interface) writes EC byte 0xD7 = limit | 0x80 through its own WMAM method
// (method 0x1C, as Linux's msi-wmi-platform does for "charge_control_end_threshold"). Only this: 60, 80 or 100 %,
// set by root through the ClawChargeLimit property; no other EC access. The EC keeps it (as it does Windows' value).
// Fan curves (MSI Center M's "Advanced" fan speeds), through the same WMAM: Get_Fan/Set_Fan 0x11/0x12 (subfeature 1 =
// fan 1, EC 0x71-0x78; 2 = fan 2, 0x89-0x90), Get_Temperature 0x0D (the firmware's temperature points), Get_AP/Set_AP
// 0x19/0x1A subfeature 1 (EC 0xD4: bit 7 on = the fans follow the tables). Layout as Linux's msi-wmi-platform (Claw
// quirk dual_fans, restore_curves). Automatic is the default: nothing is written until root sends a curve, which
// must pass ClawFanRules.h; the firmware's tables are kept (from a start in automatic, or given back by clawpower)
// and put back with bit 7 cleared on "auto", on a read-back that differs, and at shutdown or restart.
class ClawCharge : public IOService {
	OSDeclareDefaultStructors(ClawCharge)
	class IOACPIPlatformDevice *fAcpi = nullptr;
	uint8_t fTemps[2][6] = {}, fRaw[2][8] = {}, fFactoryRaw[2][8] = {};
	bool fFactoryValid = false, fCustom = false;
	IOReturn wmam(uint32_t method, uint8_t addr, uint8_t value, uint8_t *out);
	IOReturn wmamBuf(uint32_t method, const uint8_t in[32], uint8_t out[32]);
	IOReturn readFans();
	IOReturn writeFan(int fan, const uint8_t raw[8]);
	IOReturn setTablesMode(bool on);
	IOReturn fanAuto(const char *why);
	IOReturn fanCurve(OSArray *curve);
	void publish();
	void publishFans(bool live);
	void publishBattery();
	void publishBluetooth();
	IOReturn bluetoothReset();
	uint32_t fBtResets = 0;
public:
	IOService *probe(IOService *provider, SInt32 *score) override;
	bool start(IOService *provider) override;
	IOReturn setProperties(OSObject *properties) override;
	void systemWillShutdown(IOOptionBits specifier) override;
};
