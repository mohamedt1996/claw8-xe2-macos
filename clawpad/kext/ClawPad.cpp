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
	registerService();
	LOG("%04x:%04x XInput controller as Xbox 360 HID (rumble %s)", fVendor, fProduct, fOut ? "on" : "off");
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
	if (fHid && !fHid->isInactive())
		fHid->terminate(kIOServiceRequired);
	teardown();
	IOService::stop(provider);
}

void ClawPad::free()
{
	OSSafeReleaseNULL(fHid);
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
	IOReturn r = fIn->io(fInBuf, (uint32_t)fInBuf->getCapacity(), &fInDone, 0);
	if (r != kIOReturnSuccess)
		LOG("read not queued: 0x%08x", r);
	return r;
}

void ClawPad::readDone(void *owner, void *param, IOReturn status, uint32_t bytes)
{
	static_cast<ClawPad *>(owner)->handleRead(status, bytes);
}

void ClawPad::handleRead(IOReturn status, uint32_t bytes)
{
	if (fStopping || status == kIOReturnAborted || status == kIOReturnNotResponding || status == kIOReturnNoDevice)
		return;
	if (status != kIOReturnSuccess) {
		if (++fErrors > kMaxErrors) {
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
	// 00 14: input state. Other packets (01: LED status, 02/03: link/headset, 08: rumble ack) are not input.
	if (bytes >= 14 && in[0] == 0x00 && in[1] == 0x14 && fHid) {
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
// or 0x024a, Linux hid-msi's rgb_addr_old/new). Nothing else passes: no SYNC_TO_ROM, no M keys, no reset, no firmware.
IOReturn ClawPad::sendLight(OSData *data)
{
	if (fStopping || !fIntf || !data || data->getLength() < 9 || data->getLength() > 64)
		return kIOReturnBadArgument;
	uint8_t rep[64] = {};
	memcpy(rep, data->getBytesNoCopy(), data->getLength());
	uint16_t addr = (uint16_t)((rep[6] << 8) | rep[7]);
	bool inOld = addr >= 0x01fa && addr < 0x01fa + 8 * 0x24, inNew = addr >= 0x024a && addr < 0x024a + 8 * 0x24;
	if (rep[0] != 0x0f || rep[1] || rep[2] || rep[3] != 0x3c || rep[4] != 0x21 || rep[5] != 0x01 || !(inOld || inNew))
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
	OSString *m = d ? OSDynamicCast(OSString, d->getObject("ClawPadMode")) : nullptr;
	if (!m)
		return kIOReturnUnsupported;
	if (m->isEqualTo("desktop"))
		return sendMode(4);
	if (m->isEqualTo("xinput"))
		return sendMode(1);
	return kIOReturnBadArgument;
}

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
