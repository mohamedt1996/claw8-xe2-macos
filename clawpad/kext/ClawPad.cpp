// SPDX-License-Identifier: GPL-2.0-or-later
// ClawPad: MSI Claw XInput controller -> Xbox 360 HID device (see ClawPad.hpp).
// Report handling follows 360Controller (Xbox360Peripheral::ReadComplete / fiddleReport, setReport) and the
// XInput packet layout in Linux drivers/input/joystick/xpad.c (0db0:1901 is listed there as XTYPE_XBOX360).
#include "ClawPad.hpp"
#include "X360Descriptor.h"
#include <IOKit/IOLib.h>
#include <IOKit/usb/StandardUSB.h>
#include <libkern/OSByteOrder.h>
#include <libkern/OSAtomic.h>
#include <pexpert/pexpert.h>

#define LOG(fmt, ...) IOLog("ClawPad: " fmt "\n", ##__VA_ARGS__)

OSDefineMetaClassAndStructors(ClawPad, IOService)
OSDefineMetaClassAndStructors(Xbox360ControllerClass, IOHIDDevice)
OSDefineMetaClassAndStructors(ClawPadPointer, IOHIDDevice)

// pointer mode asked for in this boot: a controller that reconnects (mode switch, wake) comes back in it
static volatile bool gPointerWanted = false;

static constexpr uint32_t kXInputReport = 20;     // XInput input packet: 00 14 buttons LT RT LX LY RX RY reserved[6]
static constexpr uint32_t kMaxErrors = 8;
static const uint8_t kLedPlayer1[] = {0x01, 0x03, 0x06};

// ---------------------------------------------------------------- start / stop
bool ClawPad::start(IOService *provider)
{
	if (!IOService::start(provider))
		return false;
	fIntf = OSDynamicCast(IOUSBHostInterface, provider);
	if (!fIntf) {
		LOG("provider is not a USB interface");
		return false;
	}
	if (IOUSBHostDevice *dev = fIntf->getDevice()) {
		if (OSNumber *n = OSDynamicCast(OSNumber, dev->getProperty(kUSBHostMatchingPropertyVendorID)))
			fVendor = (uint16_t)n->unsigned32BitValue();
		if (OSNumber *n = OSDynamicCast(OSNumber, dev->getProperty(kUSBHostMatchingPropertyProductID)))
			fProduct = (uint16_t)n->unsigned32BitValue();
	}
	if (!fIntf->open(this)) {
		LOG("cannot open the interface");
		fIntf = nullptr;
		return false;
	}

	const StandardUSB::ConfigurationDescriptor *cfg = fIntf->getConfigurationDescriptor();
	const StandardUSB::InterfaceDescriptor *ifd = fIntf->getInterfaceDescriptor();
	const StandardUSB::EndpointDescriptor *ep = nullptr;
	while (cfg && ifd && (ep = StandardUSB::getNextEndpointDescriptor(cfg, ifd, ep))) {
		if (StandardUSB::getEndpointType(ep) != kEndpointTypeInterrupt)
			continue;
		uint8_t addr = StandardUSB::getEndpointAddress(ep);
		bool in = StandardUSB::getEndpointDirection(ep) == kEndpointDirectionIn;
		if (in && !fIn)
			fIn = fIntf->copyPipe(addr);
		else if (!in && !fOut)
			fOut = fIntf->copyPipe(addr);
	}
	if (!fIn) {
		LOG("no interrupt IN endpoint on %04x:%04x", fVendor, fProduct);
		teardown();
		return false;
	}

	fInBuf = fIntf->createIOBuffer(kIODirectionIn, 64);
	fOutBuf = fIntf->createIOBuffer(kIODirectionOut, 32);
	fReport = IOBufferMemoryDescriptor::withCapacity(kXInputReport, kIODirectionOutIn);
	fOutLock = IOLockAlloc();
	if (!fInBuf || !fOutBuf || !fReport || !fOutLock) {
		teardown();
		return false;
	}
	fReport->setLength(kXInputReport);
	bzero(fReport->getBytesNoCopy(), kXInputReport);

	fHid = OSTypeAlloc(Xbox360ControllerClass);
	if (!fHid || !fHid->init(nullptr) || !fHid->attach(this) || !fHid->start(this)) {
		LOG("cannot start the HID device");
		if (fHid) {
			fHid->detach(this);
			fHid->release();
			fHid = nullptr;
		}
		teardown();
		return false;
	}

	if (fOut)
		sendOut(kLedPlayer1, sizeof(kLedPlayer1));    // player-1 LED, as Windows does
	fInDone.owner = this;
	fInDone.action = readDone;
	fInDone.parameter = nullptr;
	if (queueRead() != kIOReturnSuccess) {
		teardown();
		return false;
	}
	startRequest();     // after the read is queued, as xpad does
	registerService();
	if (ifd) {
		setProperty("ClawPadInterface", ifd->bInterfaceNumber, 8);
		setProperty("ClawPadEndpoints", (uint64_t)(((fIn ? 1 : 0) << 1) | (fOut ? 1 : 0)), 8);   // 3 = in and out
	}
	setProperty("ClawPadReads", 0ULL, 32);
	setProperty("ClawPadInputReports", 0ULL, 32);
	LOG("%04x:%04x XInput controller as Xbox 360 HID (rumble %s)", fVendor, fProduct, fOut ? "on" : "off");
	if (gPointerWanted)
		setPointer(true);
	{	// boot-arg clawpadmode=xinput|desktop: sent once per boot (the PID does not show the mode on this firmware)
		char want[16] = {};
		static volatile UInt32 sentOnce = 0;
		if (PE_parse_boot_argn("clawpadmode", want, sizeof(want)) && OSCompareAndSwap(0, 1, &sentOnce)) {
			if (!strncmp(want, "desktop", sizeof(want)))
				sendMode(4);
			else if (!strncmp(want, "xinput", sizeof(want)))
				sendMode(1);
		}
	}
	return true;
}

bool ClawPad::willTerminate(IOService *provider, IOOptionBits options)
{
	fStopping = true;
	if (fIn)
		fIn->abort();
	if (fOut)
		fOut->abort();
	return IOService::willTerminate(provider, options);
}

bool ClawPad::didTerminate(IOService *provider, IOOptionBits options, bool *defer)
{
	return IOService::didTerminate(provider, options, defer);
}

IOReturn ClawPad::configureReport(IOReportChannelList *channels, IOReportConfigureAction action, void *result, void *destination)
{
	return IOService::configureReport(channels, action, result, destination);
}

IOReturn ClawPad::updateReport(IOReportChannelList *channels, IOReportUpdateAction action, void *result, void *destination)
{
	return IOService::updateReport(channels, action, result, destination);
}

void ClawPad::stop(IOService *provider)
{
	// IOKit terminates the attached HID child by itself; only ask (asynchronously) if it is still active, and keep our
	// reference until free(). (The shutdown panic itself was IOHIDDevice::didTerminate run on ClawPad: see the header.)
	fStopping = true;
	fPointerOn = false;
	if (fTimer) {
		fTimer->cancelTimeout();
		if (fLoop)
			fLoop->removeEventSource(fTimer);
		OSSafeReleaseNULL(fTimer);
	}
	OSSafeReleaseNULL(fLoop);
	if (fPtr && !fPtr->isInactive())
		fPtr->terminate(kIOServiceRequired);
	if (fHid && !fHid->isInactive())
		fHid->terminate(kIOServiceRequired);
	teardown();
	IOService::stop(provider);
}

void ClawPad::free()
{
	OSSafeReleaseNULL(fHid);
	OSSafeReleaseNULL(fPtr);
	OSSafeReleaseNULL(fPtrReport);
	IOService::free();
}

void ClawPad::teardown()
{
	fStopping = true;
	if (fIn) {
		fIn->abort();
		fIn->release();
		fIn = nullptr;
	}
	if (fOut) {
		fOut->abort();
		fOut->release();
		fOut = nullptr;
	}
	OSSafeReleaseNULL(fInBuf);
	OSSafeReleaseNULL(fOutBuf);
	OSSafeReleaseNULL(fReport);
	if (fOutLock) {
		IOLockFree(fOutLock);
		fOutLock = nullptr;
	}
	if (fIntf) {
		fIntf->close(this);
		fIntf = nullptr;
	}
}

// ---------------------------------------------------------------- input
IOReturn ClawPad::queueRead()
{
	if (fStopping || !fIn || !fInBuf)
		return kIOReturnNotReady;
	fPending = true;
	IOReturn r = fIn->io(fInBuf, (uint32_t)fInBuf->getCapacity(), &fInDone, 0);
	if (r != kIOReturnSuccess) {
		fPending = false;
		LOG("read not queued: 0x%08x", r);
		setProperty("ClawPadQueueError", (uint64_t)r, 32);
	} else if (++fQueued <= 2 || (fQueued & 1023) == 0) {
		setProperty("ClawPadReadsQueued", fQueued, 32);
	}
	return r;
}

// Linux xpad (xpad_start_input): "Some third-party controllers Xbox 360-style controllers require this message to
// finish initialization": vendor IN request 0x01, wValue 0x100, wIndex 0, 20 bytes, to the interface; a failure is
// only a warning there. 0db0:1901 is in xpad's table as XTYPE_XBOX360. His b96354a: no read ever completed.
IOReturn ClawPad::startRequest()
{
	if (fStopping || !fIntf)
		return kIOReturnNotReady;
	uint8_t buf[20] = {};
	StandardUSB::DeviceRequest req;
	req.bmRequestType = 0xC1;                                // device to host, vendor, interface
	req.bRequest = 0x01;
	req.wValue = 0x0100;
	req.wIndex = 0x0000;
	req.wLength = sizeof(buf);
	uint32_t done = 0;
	IOReturn r = fIntf->deviceRequest(req, buf, done, 100);
	LOG("start request: 0x%08x (%u bytes)", r, done);
	setProperty("ClawPadStartRequest", (uint64_t)r, 32);
	setProperty("ClawPadStartRequestBytes", done, 32);
	return r;
}

IOReturn ClawPad::restartInput()
{
	if (fStopping)
		return kIOReturnNotReady;
	fErrors = 0;
	removeProperty("ClawPadInputStopped");
	startRequest();
	return fPending ? kIOReturnSuccess : queueRead();
}

void ClawPad::readDone(void *owner, void *param, IOReturn status, uint32_t bytes)
{
	static_cast<ClawPad *>(owner)->handleRead(status, bytes);
}

void ClawPad::handleRead(IOReturn status, uint32_t bytes)
{
	fPending = false;
	if (fStopping || status == kIOReturnNoDevice) {
		if (!fStopping)
			setProperty("ClawPadInputStopped", "device gone");
		return;
	}
	// Aborted and NotResponding no longer end input for the rest of the boot (b96354a): counted with the other errors
	if (++fReads == 1 || (fReads & 1023) == 0)
		setProperty("ClawPadReads", fReads, 32);                   // completions of the interrupt read, any kind
	if (status != kIOReturnSuccess) {
		setProperty("ClawPadLastReadError", (uint64_t)status, 32);
		setProperty("ClawPadReadErrors", fErrors + 1, 32);
		if (++fErrors > kMaxErrors) {
			setProperty("ClawPadInputStopped", "too many read errors");
			LOG("too many read errors (last 0x%08x), stopping input", status);
			return;
		}
		if (fIn)
			fIn->clearStall(true);
		queueRead();
		return;
	}
	fErrors = 0;
	const uint8_t *in = static_cast<const uint8_t *>(fInBuf->getBytesNoCopy());
	if (fReads <= 4 || (fReads & 255) == 0)                         // what the pad sends, for the report
		if (OSData *d = OSData::withBytes(in, bytes < 20 ? bytes : 20)) { setProperty("ClawPadLastPacket", d); d->release(); }
	// 00 14: input state. Other packets (01: LED status, 02/03: link/headset, 08: rumble ack) are not input.
	if (bytes >= 14 && in[0] == 0x00 && in[1] == 0x14 && fHid) {
		fButtons = (uint16_t)(in[2] | (in[3] << 8));           // raw XInput state for pointer mode (Y up = positive)
		fLX = (int16_t)OSReadLittleInt16(in, 6); fLY = (int16_t)OSReadLittleInt16(in, 8);
		fRX = (int16_t)OSReadLittleInt16(in, 10); fRY = (int16_t)OSReadLittleInt16(in, 12);
		uint8_t *rep = static_cast<uint8_t *>(fReport->getBytesNoCopy());
		bzero(rep, kXInputReport);
		memcpy(rep, in, bytes < kXInputReport ? bytes : kXInputReport);
		// 360Controller's default (fiddleReport with InvertLeftY/InvertRightY off): flip both Y axes, so the HID
		// report reads down = positive; SDL reads it unflipped for this class.
		static const size_t kYOffsets[] = {8, 12};
		for (size_t off : kYOffsets) {
			uint16_t y = OSReadLittleInt16(rep, off);
			OSWriteLittleInt16(rep, off, (uint16_t)~y);
		}
		fHid->handleReport(fReport, kIOHIDReportTypeInput);
		if (++fReports == 1 || (fReports & 1023) == 0)     // the report shows whether input arrives (Dec 26: sticks moved nothing)
			setProperty("ClawPadInputReports", fReports, 32);
	} else if (++fOther == 1 || (fOther & 255) == 0) {
		setProperty("ClawPadOtherPackets", fOther, 32);
		if (bytes >= 2)
			setProperty("ClawPadLastOtherPacket", (uint64_t)((in[0] << 8) | in[1]), 16);
	}
	queueRead();
}

// ---------------------------------------------------------------- controller mode (configuration interface)
static constexpr uint8_t kCfgInterface = 1;                 // MI_01 on 0db0:1901 (Windows device manager)
IOReturn ClawPad::sendMode(uint8_t mode)
{
	if (fStopping || !fIntf)
		return kIOReturnNotReady;
	uint8_t rep[64] = {0x0f, 0x00, 0x00, 0x3c, 0x24, mode, 0x00};   // SWITCH_MODE <mode> <M keys: default>
	StandardUSB::DeviceRequest req;
	req.bmRequestType = 0x21;                                // host to device, class, interface
	req.bRequest = 0x09;                                     // HID SET_REPORT
	req.wValue = (uint16_t)((2 << 8) | 0x0f);                // output report 0x0f
	req.wIndex = kCfgInterface;
	req.wLength = sizeof(rep);
	uint32_t done = 0;
	IOReturn r = fIntf->deviceRequest(req, rep, done, 1000);
	LOG("mode %u sent to interface %u: 0x%08x (%u bytes)", mode, kCfgInterface, r, done);
	if (r == kIOReturnSuccess)
		setProperty("ClawPadModeSent", mode == 4 ? "desktop" : mode == 1 ? "xinput" : "other");
	return r;
}

// A light write from clawpad when the configuration interface is not reachable as a HID device: only
// WRITE_PROFILE_DATA (0x21) of profile 1 into the light frames (8 frames of 0x24 bytes at 0x01fa, older firmware,
// or 0x024a, Linux hid-msi's rgb_addr_old/new), and the two M-key mappings (hid-msi's button_mapping_addr_old/new:
// 0x007a/0x011f or 0x00bb/0x0164, "07 04 00" then five key codes). Nothing else passes: no SYNC_TO_ROM, no reset,
// no firmware, so all of it is working memory only and a power-off gives MSI's own settings back.
IOReturn ClawPad::sendLight(OSData *data)
{
	if (fStopping || !fIntf || !data || data->getLength() < 9 || data->getLength() > 64)
		return kIOReturnBadArgument;
	uint8_t rep[64] = {};
	memcpy(rep, data->getBytesNoCopy(), data->getLength());
	uint16_t addr = (uint16_t)((rep[6] << 8) | rep[7]);
	bool inOld = addr >= 0x01fa && addr < 0x01fa + 8 * 0x24, inNew = addr >= 0x024a && addr < 0x024a + 8 * 0x24;
	bool mkey = (addr == 0x007a || addr == 0x011f || addr == 0x00bb || addr == 0x0164) && rep[8] == 0x07 && rep[9] == 0x04 && rep[10] == 0x00;
	if (rep[0] != 0x0f || rep[1] || rep[2] || rep[3] != 0x3c || rep[4] != 0x21 || rep[5] != 0x01 || !(inOld || inNew || mkey))
		return kIOReturnNotPermitted;
	StandardUSB::DeviceRequest req;
	req.bmRequestType = 0x21;
	req.bRequest = 0x09;
	req.wValue = (uint16_t)((2 << 8) | 0x0f);
	req.wIndex = kCfgInterface;
	req.wLength = sizeof(rep);
	uint32_t done = 0;
	IOReturn r = fIntf->deviceRequest(req, rep, done, 1000);
	setProperty("ClawPadLightSent", (uint64_t)r, 32);
	return r;
}

IOReturn ClawPad::setProperties(OSObject *properties)
{
	OSDictionary *d = OSDynamicCast(OSDictionary, properties);
	if (OSData *l = d ? OSDynamicCast(OSData, d->getObject("ClawPadLight")) : nullptr)
		return sendLight(l);
	if (d && d->getObject("ClawPadRestart"))
		return restartInput();
	if (OSBoolean *b = d ? OSDynamicCast(OSBoolean, d->getObject("ClawPadPointer")) : nullptr) {
		gPointerWanted = b->isTrue();
		return setPointer(b->isTrue());
	}
	OSString *m = d ? OSDynamicCast(OSString, d->getObject("ClawPadMode")) : nullptr;
	if (!m)
		return kIOReturnUnsupported;
	if (m->isEqualTo("desktop"))
		return sendMode(4);
	if (m->isEqualTo("xinput"))
		return sendMode(1);
	return kIOReturnBadArgument;
}

// ---------------------------------------------------------------- pointer mode
static constexpr uint32_t kPtrTickMS = 8, kPtrReport = 5;    // 125 reports a second; buttons X Y wheel pan
static constexpr int32_t kPtrSpeed = 14;                        // counts a tick at full tilt (about 1750 a second)
static constexpr uint16_t kBtnA = 0x1000, kBtnB = 0x2000, kBtnX = 0x4000;

static int32_t stickAxis(int32_t v)     // -1000..1000: 15% dead zone, then squared (fine control near the centre)
{
	const int32_t dz = 4915;
	int32_t a = v < 0 ? -v : v;
	if (a <= dz)
		return 0;
	int32_t n = (a - dz) * 1000 / (32767 - dz);
	if (n > 1000)
		n = 1000;
	n = n * n / 1000;
	return v < 0 ? -n : n;
}

static int8_t takeCounts(int32_t &acc)
{
	int32_t c = acc / 1000;
	if (c > 127) c = 127;
	if (c < -127) c = -127;
	acc -= c * 1000;
	return (int8_t)c;
}

IOReturn ClawPad::setPointer(bool on)
{
	if (fStopping)
		return kIOReturnNotReady;
	if (!on) {
		fPointerOn = false;
		if (fTimer)
			fTimer->cancelTimeout();
		if (fPtr && fPtrReport && fPtrLast) {                       // let go of a held button
			bzero(fPtrReport->getBytesNoCopy(), kPtrReport);
			fPtr->handleReport(fPtrReport, kIOHIDReportTypeInput);
			fPtrLast = 0;
		}
		setProperty("ClawPadPointer", false);
		return kIOReturnSuccess;
	}
	if (!fPtrReport) {
		fPtrReport = IOBufferMemoryDescriptor::withCapacity(kPtrReport, kIODirectionOutIn);
		if (!fPtrReport)
			return kIOReturnNoResources;
		fPtrReport->setLength(kPtrReport);
	}
	if (!fPtr) {
		ClawPadPointer *p = OSTypeAlloc(ClawPadPointer);
		if (!p || !p->init(nullptr) || !p->attach(this) || !p->start(this)) {
			LOG("cannot start the pointer device");
			if (p) {
				p->detach(this);
				p->release();
			}
			return kIOReturnError;
		}
		fPtr = p;
	}
	if (!fLoop) {
		fLoop = IOWorkLoop::workLoop();
		if (!fLoop)
			return kIOReturnNoResources;
	}
	if (!fTimer) {
		fTimer = IOTimerEventSource::timerEventSource(this, pointerTimer);
		if (!fTimer || fLoop->addEventSource(fTimer) != kIOReturnSuccess) {
			OSSafeReleaseNULL(fTimer);
			return kIOReturnNoResources;
		}
	}
	restartInput();     // also a second chance for a pad that sent nothing since boot
	fAccX = fAccY = fAccW = fAccP = 0;
	fPointerOn = true;
	fTimer->setTimeoutMS(kPtrTickMS);
	setProperty("ClawPadPointer", true);
	LOG("pointer mode on");
	return kIOReturnSuccess;
}

void ClawPad::pointerTimer(OSObject *owner, IOTimerEventSource *sender)
{
	ClawPad *me = OSDynamicCast(ClawPad, owner);
	if (!me || me->fStopping || !me->fPointerOn)
		return;
	me->pointerTick();
	if (me->fPointerOn && !me->fStopping)
		sender->setTimeoutMS(kPtrTickMS);
}

void ClawPad::pointerTick()
{
	if (!fPtr || !fPtrReport)
		return;
	uint16_t b = fButtons;
	fAccX += stickAxis(fLX) * kPtrSpeed;
	fAccY -= stickAxis(fLY) * kPtrSpeed;              // stick up (positive) moves the pointer up (HID: negative Y)
	fAccW += stickAxis(fRY) / 4;                      // right stick: about 30 wheel steps a second at full tilt
	fAccP += stickAxis(fRX) / 4;
	uint8_t buttons = (uint8_t)(((b & kBtnA) ? 1 : 0) | ((b & kBtnB) ? 2 : 0) | ((b & kBtnX) ? 4 : 0));
	int8_t dx = takeCounts(fAccX), dy = takeCounts(fAccY), w = takeCounts(fAccW), pan = takeCounts(fAccP);
	if (!dx && !dy && !w && !pan && buttons == fPtrLast)
		return;
	uint8_t *r = static_cast<uint8_t *>(fPtrReport->getBytesNoCopy());
	r[0] = buttons; r[1] = (uint8_t)dx; r[2] = (uint8_t)dy; r[3] = (uint8_t)w; r[4] = (uint8_t)pan;
	fPtr->handleReport(fPtrReport, kIOHIDReportTypeInput);
	fPtrLast = buttons;
	if (++fPtrReports == 1 || (fPtrReports & 1023) == 0)
		setProperty("ClawPadPointerReports", fPtrReports, 32);
}

static const uint8_t kMouseDescriptor[] = {
	0x05, 0x01, 0x09, 0x02, 0xA1, 0x01,       // Generic Desktop, Mouse, Application
	0x09, 0x01, 0xA1, 0x00,                   //   Pointer, Physical
	0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01, 0x95, 0x03, 0x75, 0x01, 0x81, 0x02,   // 3 buttons
	0x95, 0x01, 0x75, 0x05, 0x81, 0x03,       //     padding
	0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x03, 0x81, 0x06,   // X Y wheel
	0x05, 0x0C, 0x0A, 0x38, 0x02, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,   // AC Pan
	0xC0, 0xC0
};

IOReturn ClawPadPointer::newReportDescriptor(IOMemoryDescriptor **descriptor) const
{
	IOBufferMemoryDescriptor *b = IOBufferMemoryDescriptor::withBytes(kMouseDescriptor, sizeof(kMouseDescriptor), kIODirectionOutIn);
	if (!b)
		return kIOReturnNoResources;
	*descriptor = b;
	return kIOReturnSuccess;
}
OSString *ClawPadPointer::newManufacturerString() const { return OSString::withCString("MSI"); }
OSString *ClawPadPointer::newProductString() const { return OSString::withCString("MSI Claw sticks as pointer"); }
OSString *ClawPadPointer::newTransportString() const { return OSString::withCString("Virtual"); }
OSNumber *ClawPadPointer::newVendorIDNumber() const { return OSNumber::withNumber(0x0db0, 32); }
OSNumber *ClawPadPointer::newProductIDNumber() const { return OSNumber::withNumber(0x19ff, 32); }
OSNumber *ClawPadPointer::newPrimaryUsageNumber() const { return OSNumber::withNumber(kHIDUsage_GD_Mouse, 32); }
OSNumber *ClawPadPointer::newPrimaryUsagePageNumber() const { return OSNumber::withNumber(kHIDPage_GenericDesktop, 32); }

// ---------------------------------------------------------------- output
IOReturn ClawPad::sendOut(const uint8_t *data, uint32_t len)
{
	if (fStopping || !fOut || !fOutBuf || !fOutLock || len == 0 || len > fOutBuf->getCapacity())
		return kIOReturnNotReady;
	IOLockLock(fOutLock);
	memcpy(fOutBuf->getBytesNoCopy(), data, len);
	fOutBuf->setLength(len);
	uint32_t done = 0;
	IOReturn r = fOut->io(fOutBuf, len, done, 100);
	IOLockUnlock(fOutLock);
	return r;
}

// ---------------------------------------------------------------- HID device
IOReturn Xbox360ControllerClass::newReportDescriptor(IOMemoryDescriptor **descriptor) const
{
	IOBufferMemoryDescriptor *b = IOBufferMemoryDescriptor::withBytes(X360HID::ReportDescriptor,
		sizeof(X360HID::ReportDescriptor), kIODirectionOutIn);
	if (!b)
		return kIOReturnNoResources;
	*descriptor = b;
	return kIOReturnSuccess;
}

// 360Controller's output reports: 00 04 big little (rumble), 01 03 pattern (LED). SDL sends the first one.
IOReturn Xbox360ControllerClass::setReport(IOMemoryDescriptor *report, IOHIDReportType type, IOOptionBits options)
{
	ClawPad *o = owner();
	uint8_t d[4] = {};
	if (!o || !report || report->getLength() < 3)
		return kIOReturnBadArgument;
	report->readBytes(0, d, report->getLength() < 4 ? report->getLength() : 4);
	if (d[0] == 0x00 && d[1] == 0x04 && report->getLength() == 4) {
		const uint8_t rumble[8] = {0x00, 0x08, 0x00, d[2], d[3], 0x00, 0x00, 0x00};
		return o->sendOut(rumble, sizeof(rumble));
	}
	if (d[0] == 0x01 && d[1] == 0x03 && report->getLength() == 3) {
		const uint8_t led[3] = {0x01, 0x03, d[2]};
		return o->sendOut(led, sizeof(led));
	}
	return kIOReturnUnsupported;
}

IOReturn Xbox360ControllerClass::getReport(IOMemoryDescriptor *report, IOHIDReportType type, IOOptionBits options)
{
	return kIOReturnUnsupported;
}

OSString *Xbox360ControllerClass::newManufacturerString() const { return OSString::withCString("MSI"); }
OSString *Xbox360ControllerClass::newProductString() const { return OSString::withCString("Xbox 360 Wired Controller (MSI Claw)"); }
OSString *Xbox360ControllerClass::newTransportString() const { return OSString::withCString("USB"); }
OSString *Xbox360ControllerClass::newSerialNumberString() const { return OSString::withCString("ClawPad"); }
// 045e:028e (Xbox 360 wired): the ID SDL's controller database and games know, as 360Controller's "pretend 360"
OSNumber *Xbox360ControllerClass::newVendorIDNumber() const { return OSNumber::withNumber(0x045e, 32); }
OSNumber *Xbox360ControllerClass::newProductIDNumber() const { return OSNumber::withNumber(0x028e, 32); }
OSNumber *Xbox360ControllerClass::newPrimaryUsageNumber() const { return OSNumber::withNumber(kHIDUsage_GD_GamePad, 32); }
OSNumber *Xbox360ControllerClass::newPrimaryUsagePageNumber() const { return OSNumber::withNumber(kHIDPage_GenericDesktop, 32); }

OSNumber *Xbox360ControllerClass::newLocationIDNumber() const
{
	ClawPad *o = owner();
	if (o && o->usbInterface())
		if (IOUSBHostDevice *dev = o->usbInterface()->getDevice())
			if (OSNumber *n = OSDynamicCast(OSNumber, dev->getProperty("locationID")))
				return OSNumber::withNumber(n->unsigned32BitValue(), 32);
	return OSNumber::withNumber(0x1901u, 32);
}

// ---------------------------------------------------------------- ClawPadMode (firmware mode at boot)

OSDefineMetaClassAndStructors(ClawPadMode, IOService)

static constexpr uint32_t kPidXInput = 0x1901, kPidDInput = 0x1902, kPidDesktop = 0x1903;
static constexpr uint8_t kModeXInput = 1, kModeDesktop = 4;

static uint32_t numberProp(IOService *s, const char *key)
{
	OSNumber *n = OSDynamicCast(OSNumber, s->getProperty(key));
	return n ? n->unsigned32BitValue() : 0;
}

IOService *ClawPadMode::probe(IOService *provider, SInt32 *score)
{
	char want[16] = {};
	if (!PE_parse_boot_argn("clawpadmode", want, sizeof(want)))
		return nullptr;
	uint32_t pid = numberProp(provider, kIOHIDProductIDKey);
	if (pid != kPidXInput && pid != kPidDInput && pid != kPidDesktop)
		return nullptr;
	if (numberProp(provider, kIOHIDMaxOutputReportSizeKey) < 64)      // not the configuration interface
		return nullptr;
	// Once per boot: the first time the controller shows up. After that `clawpad desktop|xinput` (ClawKeyboard's menu)
	// owns the mode; without this the boot-arg switched the reconnected controller straight back.
	static volatile UInt32 seen = 0;
	if (!OSCompareAndSwap(0, 1, &seen))
		return nullptr;
	bool desktop = !strncmp(want, "desktop", sizeof(want));
	bool xinput = !strncmp(want, "xinput", sizeof(want));
	if (!desktop && !xinput)
		return nullptr;                                                // unknown value
	// No "already in that mode" by PID: on firmware 0230 the PID stays 1901 in desktop mode too (Windows, measured)
	return IOService::probe(provider, score);
}

bool ClawPadMode::start(IOService *provider)
{
	IOHIDDevice *hid = OSDynamicCast(IOHIDDevice, provider);
	if (!hid || !IOService::start(provider))
		return false;
	char want[16] = {};
	PE_parse_boot_argn("clawpadmode", want, sizeof(want));
	uint8_t mode = !strncmp(want, "desktop", sizeof(want)) ? kModeDesktop : kModeXInput;
	IOBufferMemoryDescriptor *buf = IOBufferMemoryDescriptor::withCapacity(64, kIODirectionOut);
	if (buf) {
		uint8_t *p = (uint8_t *)buf->getBytesNoCopy();
		bzero(p, 64);
		p[0] = 0x0f; p[3] = 0x3c; p[4] = 0x24; p[5] = mode; p[6] = 0;   // SWITCH_MODE <mode> <M keys: default>
		buf->setLength(64);
		IOReturn r = hid->setReport(buf, kIOHIDReportTypeOutput, 0x0f);
		LOG("controller %04x -> %s mode: 0x%x", numberProp(provider, kIOHIDProductIDKey), want, r);
		buf->release();
	}
	IOService::stop(provider);
	return false;      // nothing to keep: the controller reconnects in the new mode
}

// ---------------------------------------------------------------- ClawPadAux (interface 2, read only)
OSDefineMetaClassAndStructors(ClawPadAux, IOService)

bool ClawPadAux::start(IOService *provider)
{
	if (!IOService::start(provider))
		return false;
	fIntf = OSDynamicCast(IOUSBHostInterface, provider);
	if (!fIntf || !fIntf->open(this)) {
		fIntf = nullptr;
		return false;
	}
	const StandardUSB::ConfigurationDescriptor *cfg = fIntf->getConfigurationDescriptor();
	const StandardUSB::InterfaceDescriptor *ifd = fIntf->getInterfaceDescriptor();
	if (cfg) {   // the whole configuration: every interface and endpoint of the pad
		uint16_t len = OSSwapLittleToHostInt16(cfg->wTotalLength);
		if (OSData *d = OSData::withBytes(cfg, len < 1024 ? len : 1024)) { setProperty("ClawPadConfigDescriptor", d); d->release(); }
	}
	if (ifd) {
		uint8_t rd[512] = {};
		StandardUSB::DeviceRequest req;
		req.bmRequestType = 0x81;                     // device to host, standard, interface
		req.bRequest = 6;                             // GET_DESCRIPTOR
		req.wValue = 0x2200;                          // HID report descriptor
		req.wIndex = ifd->bInterfaceNumber;
		req.wLength = sizeof(rd);
		uint32_t done = 0;
		IOReturn r = fIntf->deviceRequest(req, rd, done, 500);
		setProperty("ClawPadReportDescriptorRead", (uint64_t)r, 32);
		if (r == kIOReturnSuccess && done)
			if (OSData *d = OSData::withBytes(rd, done)) { setProperty("ClawPadReportDescriptor", d); d->release(); }
		IOLog("ClawPadAux: interface %u report descriptor: 0x%08x, %u bytes\n", ifd->bInterfaceNumber, r, done);
	}
	const StandardUSB::EndpointDescriptor *ep = nullptr;
	while (cfg && ifd && (ep = StandardUSB::getNextEndpointDescriptor(cfg, ifd, ep)))
		if (StandardUSB::getEndpointType(ep) == kEndpointTypeInterrupt && StandardUSB::getEndpointDirection(ep) == kEndpointDirectionIn && !fIn)
			fIn = fIntf->copyPipe(StandardUSB::getEndpointAddress(ep));
	fBuf = fIntf->createIOBuffer(kIODirectionIn, 64);
	if (!fIn || !fBuf) {
		setProperty("ClawPadAuxNoInput", true);
		registerService();
		return true;          // the descriptors are still worth showing
	}
	fDone.owner = this;
	fDone.action = readDone;
	setProperty("ClawPadPackets", 0ULL, 32);
	queueRead();
	registerService();
	return true;
}

IOReturn ClawPadAux::queueRead()
{
	if (fStopping || !fIn || !fBuf)
		return kIOReturnNotReady;
	return fIn->io(fBuf, (uint32_t)fBuf->getCapacity(), &fDone, 0);
}

void ClawPadAux::readDone(void *owner, void *param, IOReturn status, uint32_t bytes)
{
	static_cast<ClawPadAux *>(owner)->handleRead(status, bytes);
}

void ClawPadAux::handleRead(IOReturn status, uint32_t bytes)
{
	if (fStopping || status == kIOReturnNoDevice)
		return;
	if (status != kIOReturnSuccess) {
		setProperty("ClawPadLastReadError", (uint64_t)status, 32);
		if (++fErrors > 8)
			return;
		queueRead();
		return;
	}
	fErrors = 0;
	const uint8_t *in = static_cast<const uint8_t *>(fBuf->getBytesNoCopy());
	// the keyboard interface: keys the controller sends (the M keys once mapped) go to ClawKeyboard, which listens here,
	// since this driver holds the interface and macOS sees none of it otherwise
	uint32_t n = bytes < sizeof fLastRep ? bytes : (uint32_t)sizeof fLastRep;
	if (n && (n != fLastLen || memcmp(in, fLastRep, n))) {
		memcpy(fLastRep, in, n); fLastLen = n;
		if (OSData *d = OSData::withBytes(in, n)) { setProperty("ClawPadAuxReport", d); d->release(); }
		messageClients(kIOMessageServicePropertyChange);
	}
	if (++fPackets <= 8 || (fPackets & 255) == 0) {
		setProperty("ClawPadPackets", fPackets, 32);
		if (OSData *d = OSData::withBytes(in, bytes < 32 ? bytes : 32)) { setProperty("ClawPadLastPacket", d); d->release(); }
		if (fPackets <= 4)
			IOLog("ClawPadAux: packet %u, %u bytes: %02x %02x %02x %02x %02x %02x %02x %02x\n", fPackets, bytes,
			      in[0], in[1], in[2], in[3], in[4], in[5], in[6], in[7]);
	}
	queueRead();
}

bool ClawPadAux::willTerminate(IOService *provider, IOOptionBits options)
{
	fStopping = true;
	if (fIn)
		fIn->abort();
	return IOService::willTerminate(provider, options);
}

bool ClawPadAux::didTerminate(IOService *provider, IOOptionBits options, bool *defer)
{
	return IOService::didTerminate(provider, options, defer);
}

void ClawPadAux::teardown()
{
	fStopping = true;
	if (fIn) {
		fIn->abort();
		OSSafeReleaseNULL(fIn);
	}
	OSSafeReleaseNULL(fBuf);
	if (fIntf) {
		fIntf->close(this);
		fIntf = nullptr;
	}
}

void ClawPadAux::stop(IOService *provider)
{
	teardown();
	IOService::stop(provider);
}

// ---------------------------------------------------------------------------------------------- ClawCharge
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <IOKit/IOUserClient.h>

OSDefineMetaClassAndStructors(ClawCharge, IOService)

static const uint8_t kMsiWmiGuid[16] = { 0x6A, 0x0F, 0xBC, 0xAB, 0xA1, 0x8E, 0xD1, 0x11, 0x00, 0xA0, 0xC9, 0x06, 0x29, 0x10, 0x00, 0x00 };
static constexpr uint8_t kChargeAddr = 0xD7;
static constexpr uint32_t kGetData = 0x1B, kSetData = 0x1C;

IOService *ClawCharge::probe(IOService *provider, SInt32 *score)
{
	IOACPIPlatformDevice *dev = OSDynamicCast(IOACPIPlatformDevice, provider);
	if (!dev || dev->validateObject("WMAM") != kIOReturnSuccess)
		return nullptr;
	OSObject *wdg = nullptr;   // only the MSI interface (other WMI devices of the Claw have no WMAM, or another GUID)
	if (dev->evaluateObject("_WDG", &wdg) != kIOReturnSuccess || !wdg)
		return nullptr;
	OSData *d = OSDynamicCast(OSData, wdg);
	bool msi = d && d->getLength() >= 16 && !memcmp(d->getBytesNoCopy(), kMsiWmiGuid, 16);
	wdg->release();
	return msi ? IOService::probe(provider, score) : nullptr;
}

IOReturn ClawCharge::wmam(uint32_t method, uint8_t addr, uint8_t value, uint8_t *out)
{
	uint8_t in[32] = { addr, value };
	OSNumber *a0 = OSNumber::withNumber(0ULL, 32), *a1 = OSNumber::withNumber(method, 32);
	OSData *a2 = OSData::withBytes(in, sizeof in);
	OSObject *args[3] = { a0, a1, a2 }, *res = nullptr;
	IOReturn r = (a0 && a1 && a2) ? fAcpi->evaluateObject("WMAM", &res, args, 3) : kIOReturnNoMemory;
	if (a0) a0->release(); if (a1) a1->release(); if (a2) a2->release();
	if (r == kIOReturnSuccess) {
		OSData *rd = OSDynamicCast(OSData, res);
		if (!rd || rd->getLength() < 2) r = kIOReturnUnderrun;
		else if (out) *out = ((const uint8_t *)rd->getBytesNoCopy())[1];
	}
	if (res) res->release();
	return r;
}

void ClawCharge::publish()
{
	uint8_t v = 0;
	IOReturn r = wmam(kGetData, kChargeAddr, 0, &v);
	setProperty("ClawChargeRead", (uint64_t)r, 32);
	if (r == kIOReturnSuccess) {
		setProperty("ClawChargeLimit", (uint64_t)(v & 0x7F), 32);
		setProperty("ClawChargeLimitOn", (v & 0x80) ? kOSBooleanTrue : kOSBooleanFalse);
	}
}

// ---- fan curves
#include "ClawFanRules.h"
static constexpr uint32_t kGetTemp = 0x0D, kGetFan = 0x11, kSetFan = 0x12, kGetAP = 0x19, kSetAP = 0x1A;
static inline void speedsOf(const uint8_t raw[8], uint8_t sp[6]) { for (int i = 0; i < 6; i++) sp[i] = raw[1 + i]; }   // EC 0x72-0x77
// byte 0 of a fan block is EC 0x71 / 0x89, the fan's live speed: never part of a table comparison
static inline bool tablesSame(const uint8_t a[2][8], const uint8_t b[2][8]) { return !memcmp(a[0] + 1, b[0] + 1, 7) && !memcmp(a[1] + 1, b[1] + 1, 7); }

IOReturn ClawCharge::wmamBuf(uint32_t method, const uint8_t in[32], uint8_t out[32])
{
	OSNumber *a0 = OSNumber::withNumber(0ULL, 32), *a1 = OSNumber::withNumber(method, 32);
	OSData *a2 = OSData::withBytes(in, 32);
	OSObject *args[3] = { a0, a1, a2 }, *res = nullptr;
	IOReturn r = (a0 && a1 && a2) ? fAcpi->evaluateObject("WMAM", &res, args, 3) : kIOReturnNoMemory;
	if (a0) a0->release(); if (a1) a1->release(); if (a2) a2->release();
	if (r == kIOReturnSuccess) {
		OSData *rd = OSDynamicCast(OSData, res);
		if (!rd || rd->getLength() < 9) r = kIOReturnUnderrun;
		else if (((const uint8_t *)rd->getBytesNoCopy())[0] != 1) r = kIOReturnError;   // BL00 = One: the method ran
		else if (out) memcpy(out, rd->getBytesNoCopy(), rd->getLength() < 32 ? rd->getLength() : 32);
	}
	if (res) res->release();
	return r;
}

IOReturn ClawCharge::readFans()
{
	for (int f = 0; f < 2; f++) {
		uint8_t in[32] = { (uint8_t)(f + 1) }, out[32] = {};
		IOReturn r = wmamBuf(kGetFan, in, out);
		if (r) return r;
		memcpy(fRaw[f], out + 1, 8);
		in[0] = (uint8_t)(f + 1); memset(out, 0, sizeof out);
		if ((r = wmamBuf(kGetTemp, in, out))) return r;
		// Get_Temperature returns EC 0x69, 0x6F, 0x70, 0x6A-0x6E (fan 2: 0x81, 0x87, 0x88, 0x82-0x86): the points are
		// bytes 1 and 4-8, as Linux's driver reads them
		fTemps[f][0] = out[1];
		for (int i = 1; i < 6; i++) fTemps[f][i] = out[3 + i];
	}
	uint8_t in[32] = { 1 }, out[32] = {};
	IOReturn r = wmamBuf(kGetAP, in, out);
	if (!r) fCustom = (out[1] & 0x80) != 0;
	return r;
}

IOReturn ClawCharge::writeFan(int fan, const uint8_t raw[8])
{
	uint8_t in[32] = { (uint8_t)(fan + 1) }, out[32] = {};
	memcpy(in + 1, raw, 8);
	// the live speed byte as the fan has it now, never a stale one from a saved copy (Linux writes back what it read)
	uint8_t cur[32] = { (uint8_t)(fan + 1) };
	if (!wmamBuf(kGetFan, cur, out)) in[1] = out[1];
	memset(out, 0, sizeof out);
	return wmamBuf(kSetFan, in, out);
}

IOReturn ClawCharge::setTablesMode(bool on)
{
	uint8_t in[32] = { 1 }, out[32] = {};
	IOReturn r = wmamBuf(kGetAP, in, out);   // read, change bit 7 of EC 0xD4 only, write the three bytes back
	if (r) return r;
	uint8_t w[32] = { 1, (uint8_t)(on ? (out[1] | 0x80) : (out[1] & 0x7F)), out[2], out[3] };
	return wmamBuf(kSetAP, w, out);
}

IOReturn ClawCharge::fanAuto(const char *why)
{
	IOReturn r = kIOReturnSuccess, r2;
	if (fFactoryValid)
		for (int f = 0; f < 2; f++) if ((r2 = writeFan(f, fFactoryRaw[f]))) r = r2;
	if ((r2 = setTablesMode(false))) r = r2;
	readFans();
	if (fFactoryValid && !tablesSame(fRaw, fFactoryRaw)) r = r ? r : kIOReturnIOError;
	if (fCustom) r = r ? r : kIOReturnIOError;
	setProperty("ClawFanNote", why);
	IOLog("ClawCharge: fans automatic (%s), 0x%x\n", why, r);
	publishFans(false);
	return r;
}

IOReturn ClawCharge::fanCurve(OSArray *curve)
{
	if (!fFactoryValid) return kIOReturnNotReady;
	if (!curve || curve->getCount() != 2) return kIOReturnBadArgument;
	uint8_t want[2][8];
	memcpy(want, fRaw, sizeof want);
	for (int f = 0; f < 2; f++) {
		OSArray *pts = OSDynamicCast(OSArray, curve->getObject(f));
		if (!pts || pts->getCount() != 6) return kIOReturnBadArgument;
		uint8_t sp[6], fac[6], fl[6];
		for (int i = 0; i < 6; i++) {
			OSNumber *n = OSDynamicCast(OSNumber, pts->getObject(i));
			if (!n || n->unsigned32BitValue() > 100) return kIOReturnBadArgument;
			sp[i] = (uint8_t)n->unsigned32BitValue();
		}
		speedsOf(fFactoryRaw[f], fac);
		if (claw_fan_check(fTemps[f], fac, sp, fl)) return kIOReturnBadArgument;   // the rules, here and not only in the menu
		for (int i = 0; i < 6; i++) want[f][1 + i] = sp[i];
	}
	IOReturn r = kIOReturnSuccess;
	for (int f = 0; f < 2 && !r; f++) r = writeFan(f, want[f]);
	if (!r) r = setTablesMode(true);
	if (!r) r = readFans();
	if (r || !tablesSame(fRaw, want) || !fCustom) {
		fanAuto("the fan tables read back differently: back to automatic");
		return kIOReturnIOError;
	}
	setProperty("ClawFanNote", "your curve");
	publishFans(false);
	return kIOReturnSuccess;
}

void ClawCharge::publishFans(bool live)
{
	if (live) readFans();
	char k[24];
	for (int f = 0; f < 2; f++) {
		uint8_t sp[6], fac[6], fl[6];
		speedsOf(fRaw[f], sp);
		speedsOf(fFactoryValid ? fFactoryRaw[f] : fRaw[f], fac);
		claw_fan_check(fTemps[f], fac, fac, fl);
		snprintf(k, sizeof k, "ClawFan%dTemps", f + 1); setProperty(k, fTemps[f], 6);
		snprintf(k, sizeof k, "ClawFan%dSpeeds", f + 1); setProperty(k, sp, 6);
		snprintf(k, sizeof k, "ClawFan%dFactory", f + 1); if (fFactoryValid) setProperty(k, fac, 6); else removeProperty(k);
		snprintf(k, sizeof k, "ClawFan%dFloor", f + 1); if (fFactoryValid) setProperty(k, fl, 6); else removeProperty(k);
	}
	if (fFactoryValid) setProperty("ClawFanFactoryRaw", fFactoryRaw, sizeof fFactoryRaw);
	setProperty("ClawFanCustom", fCustom ? kOSBooleanTrue : kOSBooleanFalse);
	setProperty("ClawFanFactoryKnown", fFactoryValid ? kOSBooleanTrue : kOSBooleanFalse);
	uint8_t in[32] = { 0 }, out[32] = {};
	if (!wmamBuf(kGetFan, in, out)) {          // fan speed readings: big-endian, RPM = 480000 / reading
		for (int f = 0; f < 2; f++) {
			uint32_t v = ((uint32_t)out[1 + 2 * f] << 8) | out[2 + 2 * f];
			snprintf(k, sizeof k, "ClawFan%dRPM", f + 1); setProperty(k, (uint64_t)(v ? 480000 / v : 0), 32);
		}
	}
	memset(in, 0, sizeof in); memset(out, 0, sizeof out);
	if (!wmamBuf(kGetTemp, in, out)) setProperty("ClawCPUTemp", (uint64_t)out[1], 32);   // EC 0x68
}

// The battery as the firmware gives it, for the report: _BIF's numbers (BAT1, PNP0C0A; the model and serial strings left
// out) and the EC's battery bytes the DSDT names at 0x38-0x4F (MDC design capacity, MDV design voltage, MFC full charge,
// MCU rate, MRC remaining, MVO voltage, MTE temperature; MCA, MST, MCC, MPO and MCV are declared but no method reads
// them: MCC may be the cycle count, to compare with Windows' battery report). Read only: _BIF reads the EC's memory
// window, and the fields are read by name, as SMCBatteryManager's own _BIF and _BST calls do.
// An ACPI device found in the ACPI plane (every device there, with or without a _HID, unlike the service plane where
// the battery and EC weren't found by name on Dec 28): by its _HID (the "name" property, as "PNP0C0A") or by its ACPI
// name, and if given, the name of its parent. Retained.
static bool acpi_name_is(const char *have, const char *want)
{
	size_t n = strlen(want);
	if (!have || strncmp(have, want, n)) return false;
	for (const char *p = have + n; *p; p++) if (*p != '_') return false;   // "EC__" is "EC"
	return true;
}
static IOACPIPlatformDevice *acpiFind(const char *hid, const char *name, const char *parent = nullptr)
{
	const IORegistryPlane *plane = IORegistryEntry::getPlane("IOACPIPlane");
	IORegistryIterator *it = plane ? IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively) : nullptr;
	if (!it) return nullptr;
	IOACPIPlatformDevice *found = nullptr;
	while (IORegistryEntry *e = it->getNextObject()) {
		IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
		if (!d) continue;
		bool ok = false;
		if (hid) {
			OSData *n = OSDynamicCast(OSData, d->getProperty("name"));
			size_t l = strlen(hid);
			ok = n && n->getLength() >= l && !strncmp((const char *)n->getBytesNoCopy(), hid, l) &&
			     (n->getLength() == l || ((const char *)n->getBytesNoCopy())[l] == 0);
		}
		if (!ok && name) ok = acpi_name_is(d->getName(plane), name);
		if (ok && parent) { IORegistryEntry *pe = d->getParentEntry(plane); ok = pe && acpi_name_is(pe->getName(plane), parent); }
		if (ok) { d->retain(); found = d; break; }
	}
	it->release();
	return found;
}

void ClawCharge::publishBattery()
{
	if (IOACPIPlatformDevice *bat = acpiFind("PNP0C0A", nullptr)) {
		{
			OSObject *res = nullptr;
			if (bat->evaluateObject("_BIF", &res) == kIOReturnSuccess && res) {
				if (OSArray *a = OSDynamicCast(OSArray, res)) {
					OSArray *out = OSArray::withCapacity(10);
					for (unsigned i = 0; out && i < a->getCount() && i < 13; i++) {
						if (i == 9 || i == 10) continue;        // model number and serial number
						if (OSNumber *n = OSDynamicCast(OSNumber, a->getObject(i))) out->setObject(n);
						else if (OSString *t = OSDynamicCast(OSString, a->getObject(i))) out->setObject(t);
					}
					if (out) { setProperty("ClawBatteryBIF", out); out->release(); }
				}
				res->release();
			}
		}
		bat->release();
	} else setProperty("ClawBatteryBIF", "no battery (PNP0C0A) in the ACPI plane");
	static const char *const names[] = {"MDC", "MDV", "MCA", "MST", "MCC", "MPO", "MFC", "MCU", "MRC", "MVO", "MTE", "MCV"};
	if (IOACPIPlatformDevice *ec = acpiFind("PNP0C09", nullptr)) {
		{
			OSDictionary *d = OSDictionary::withCapacity(12);
			for (unsigned i = 0; d && i < sizeof names / sizeof names[0]; i++) {
				char lo[5], hi[5]; UInt32 l = 0, h = 0;
				snprintf(lo, sizeof lo, "%sL", names[i]); snprintf(hi, sizeof hi, "%sH", names[i]);
				if (ec->evaluateInteger(lo, &l) != kIOReturnSuccess || ec->evaluateInteger(hi, &h) != kIOReturnSuccess)
					continue;
				if (OSNumber *n = OSNumber::withNumber((uint64_t)(((h & 0xFF) << 8) | (l & 0xFF)), 32)) {
					d->setObject(names[i], n); n->release();
				}
			}
			if (d) { setProperty("ClawBatteryEC", d); d->release(); }
		}
		ec->release();
	} else setProperty("ClawBatteryEC", "no EC (PNP0C09) in the ACPI plane");
}

// Bluetooth (Intel 8087:0037 on HS06), read only: whether SSDT-CLAWBT's hard reset can run (bit 0 BTRK, bit 1 GBTR,
// bit 2 the CNMT lock), the line as GBTR reads it, and for the report what Linux's btintel looks at on the USB port:
// _PRR (its reset method) and GLAI (the lock status that says whether the board's UEFI Bluetooth settings are trusted)
void ClawCharge::publishBluetooth()
{
	OSDictionary *d = OSDictionary::withCapacity(6);
	if (!d) return;
	if (IOACPIPlatformDevice *b = acpiFind("CLAW0B70", "CLBT")) {
		UInt32 have = 0, g = 0xFF;
		if (b->evaluateInteger("HAVE", &have) == kIOReturnSuccess)
			if (OSNumber *n = OSNumber::withNumber(have, 32)) { d->setObject("methods", n); n->release(); }
		if (b->evaluateInteger("GBT", &g) == kIOReturnSuccess)
			if (OSNumber *n = OSNumber::withNumber(g, 32)) { d->setObject("GBTR", n); n->release(); }
		b->release();
	} else if (OSString *t = OSString::withCString("SSDT-CLAWBT not loaded")) { d->setObject("table", t); t->release(); }
	if (IOACPIPlatformDevice *p = acpiFind(nullptr, "HS06", "RHUB")) {
		d->setObject("HS06 _PRR", p->validateObject("_PRR") == kIOReturnSuccess ? kOSBooleanTrue : kOSBooleanFalse);
		d->setObject("HS06 BTTM", p->validateObject("BTTM") == kIOReturnSuccess ? kOSBooleanTrue : kOSBooleanFalse);
		OSObject *g = nullptr;
		if (p->evaluateObject("GLAI", &g) == kIOReturnSuccess && g) { d->setObject("HS06 GLAI", g); g->release(); }
		else d->setObject("HS06 GLAI", kOSBooleanFalse);
		p->release();
	}
	setProperty("ClawBluetoothAcpi", d);
	d->release();
}

// The hard reset (SSDT-CLAWBT's BRST), only on clawpower's request after Bluetooth's firmware load failed or stalled.
// ClawBluetoothReset: BRST's answer (see SSDT-CLAWBT.dsl), 0x100 table missing, 0x200 the call failed;
// ClawBluetoothResets counts the calls so clawpower knows the answer is new.
IOReturn ClawCharge::bluetoothReset()
{
	IOACPIPlatformDevice *b = acpiFind("CLAW0B70", "CLBT");
	UInt32 r = 0x100;
	IOReturn e = kIOReturnNotFound;
	if (b) {
		e = b->evaluateInteger("BRST", &r);
		if (e != kIOReturnSuccess) r = 0x200;
		b->release();
	}
	setProperty("ClawBluetoothReset", (uint64_t)r, 32);
	setProperty("ClawBluetoothResetError", (uint64_t)(uint32_t)e, 32);
	setProperty("ClawBluetoothResets", (uint64_t)++fBtResets, 32);
	IOLog("ClawCharge: Bluetooth hard reset %u: answer 0x%x (0x%x)\n", fBtResets, r, e);
	publishBluetooth();
	return e == kIOReturnSuccess && r < 0xFE ? kIOReturnSuccess : kIOReturnError;
}

bool ClawCharge::start(IOService *provider)
{
	if (!IOService::start(provider))
		return false;
	fAcpi = OSDynamicCast(IOACPIPlatformDevice, provider);
	if (!fAcpi)
		return false;
	publish();
	publishBattery();
	publishBluetooth();
	if (readFans() == kIOReturnSuccess) {
		uint8_t sp0[6], sp1[6];
		speedsOf(fRaw[0], sp0); speedsOf(fRaw[1], sp1);
		// the firmware's own tables: only from a start in automatic, and only if they look like fan tables
		if (!fCustom && claw_fan_sane(fTemps[0], sp0) && claw_fan_sane(fTemps[1], sp1)) {
			memcpy(fFactoryRaw, fRaw, sizeof fRaw); fFactoryValid = true;
		}
		setProperty("ClawFanStartedCustom", fCustom ? kOSBooleanTrue : kOSBooleanFalse);
		if (fCustom && !fFactoryValid) {         // an earlier run ended badly: back to automatic (the tables stay until clawpower gives the saved ones)
			setTablesMode(false); readFans();
			setProperty("ClawFanNote", "started with a curve on: fans set back to automatic");
		}
		publishFans(true);
		IOLog("ClawCharge: fans %s, firmware tables %s\n", fCustom ? "custom" : "automatic", fFactoryValid ? "kept" : "not known");
	}
	registerService();
	IOLog("ClawCharge: MSI WMI found; charge limit %u\n", getProperty("ClawChargeLimit") ? ((OSNumber *)getProperty("ClawChargeLimit"))->unsigned32BitValue() : 0);
	return true;
}

IOReturn ClawCharge::setProperties(OSObject *properties)
{
	OSDictionary *d = OSDynamicCast(OSDictionary, properties);
	if (!d)
		return kIOReturnUnsupported;
	if (IOUserClient::clientHasPrivilege(current_task(), kIOClientPrivilegeAdministrator) != kIOReturnSuccess)
		return kIOReturnNotPrivileged;
	if (d->getObject("ClawFanRefresh")) { publishFans(true); return kIOReturnSuccess; }
	if (d->getObject("ClawBatteryRefresh")) { publishBattery(); publishBluetooth(); return kIOReturnSuccess; }
	if (d->getObject("ClawBluetoothReset")) return bluetoothReset();
	if (OSString *m = OSDynamicCast(OSString, d->getObject("ClawFanMode"))) {
		if (!m->isEqualTo("auto")) return kIOReturnBadArgument;
		return fanAuto("automatic");
	}
	if (OSArray *c = OSDynamicCast(OSArray, d->getObject("ClawFanCurve")))
		return fanCurve(c);
	if (OSData *fr = OSDynamicCast(OSData, d->getObject("ClawFanFactoryRaw"))) {   // clawpower's saved copy, after a start with a curve on
		if (fr->getLength() != sizeof fFactoryRaw) return kIOReturnBadArgument;
		if (fFactoryValid && tablesSame(fFactoryRaw, (const uint8_t (*)[8])fr->getBytesNoCopy())) return kIOReturnSuccess;
		// a copy that differs from what this start read: clawpower's first saved copy wins (this start may have read a
		// curve of ours that another tool left in the tables with the flag cleared)
		uint8_t raw[2][8], sp[6];
		memcpy(raw, fr->getBytesNoCopy(), sizeof raw);
		for (int f = 0; f < 2; f++) { speedsOf(raw[f], sp); if (!claw_fan_sane(fTemps[f], sp)) return kIOReturnBadArgument; }
		memcpy(fFactoryRaw, raw, sizeof raw); fFactoryValid = true;
		return fanAuto("firmware tables put back");
	}
	OSNumber *n = OSDynamicCast(OSNumber, d->getObject("ClawChargeLimit"));
	if (!n)
		return kIOReturnUnsupported;
	uint32_t v = n->unsigned32BitValue();
	if (v != 60 && v != 80 && v != 100)
		return kIOReturnBadArgument;
	IOReturn r = wmam(kSetData, kChargeAddr, (uint8_t)(v | 0x80), nullptr);
	setProperty("ClawChargeWrite", (uint64_t)r, 32);
	publish();
	return r;
}

void ClawCharge::systemWillShutdown(IOOptionBits specifier)
{
	if (fAcpi && fCustom) fanAuto("shutdown or restart");   // the next start runs the firmware's own curve
	IOService::systemWillShutdown(specifier);
}
