/* ClawTrial.efi: the one-time start of a graphics update, as EFI/BOOT/BOOTx64.efi while the trial runs.
 *
 * NVRAM variable ClawGfxTrial (vendor 3C1A7D52-9B4E-4F6A-8D2E-C1A5E0F7B913), written by claw-wujie-gfx.sh in macOS:
 *   armed    the update is in place: write "started" and start EFI\OC (new driver, Accel)
 *   started  the trial start never reported back (panic, hang, power cut): write "failed" and start EFI\OCSAFE
 *   failed   start EFI\OCSAFE (Safe mode, today's driver comes back from macOS)
 *   ok       start EFI\OC (macOS settled the trial; it normally puts OpenCore's own start file back first)
 *   anything else, or no note at all: start EFI\OCSAFE. This file is in place only during a trial, so a note that
 *            never reached the firmware or was lost must not let a new driver that panics start again and again.
 * The firmware keeps the note before macOS starts, so a panic in the new driver cannot repeat: the next start
 * goes to OCSAFE. If "started" cannot be written, it starts OCSAFE (macOS then undoes the update).
 * A folder that does not start is followed by the other one, then by OpenCore's own BOOTx64-oc.efi.
 * Nothing else is read or written. */
#include <efi.h>
#include <efilib.h>

static EFI_GUID Vendor = { 0x3c1a7d52, 0x9b4e, 0x4f6a, { 0x8d, 0x2e, 0xc1, 0xa5, 0xe0, 0xf7, 0xb9, 0x13 } };
#define VARNAME L"ClawGfxTrial"
#define ATTRS (EFI_VARIABLE_NON_VOLATILE | EFI_VARIABLE_BOOTSERVICE_ACCESS | EFI_VARIABLE_RUNTIME_ACCESS)

static void get_state(CHAR8 *buf, UINTN len)
{
	UINTN n = len - 1;
	UINT32 attr = 0;
	EFI_STATUS s = uefi_call_wrapper(RT->GetVariable, 5, VARNAME, &Vendor, &attr, &n, buf);
	if (EFI_ERROR(s) || n >= len) n = 0;
	buf[n] = 0;
}
static BOOLEAN is(const CHAR8 *a, const char *b)
{
	while (*a && *a == (CHAR8)*b) { a++; b++; }
	return *a == 0 && *b == 0;
}
static BOOLEAN set_state(const char *v)
{
	UINTN n = 0;
	CHAR8 back[16];
	while (v[n]) n++;
	if (EFI_ERROR(uefi_call_wrapper(RT->SetVariable, 5, VARNAME, &Vendor, ATTRS, n, (VOID *)v))) return FALSE;
	get_state(back, sizeof back);
	return is(back, v);
}
static EFI_STATUS chain(EFI_HANDLE self, EFI_HANDLE dev, CHAR16 *path)
{
	EFI_DEVICE_PATH *dp = FileDevicePath(dev, path);
	EFI_HANDLE h = NULL;
	EFI_STATUS s;
	if (!dp) return EFI_OUT_OF_RESOURCES;
	s = uefi_call_wrapper(BS->LoadImage, 6, FALSE, self, dp, NULL, 0, &h);
	FreePool(dp);
	if (EFI_ERROR(s)) { Print(L"ClawTrial: %s did not load (%r)\n", path, s); return s; }
	Print(L"ClawTrial: starting %s\n", path);
	s = uefi_call_wrapper(BS->StartImage, 3, h, NULL, NULL);
	Print(L"ClawTrial: %s returned (%r)\n", path, s);
	return s;
}

EFI_STATUS efi_main(EFI_HANDLE image, EFI_SYSTEM_TABLE *systab)
{
	EFI_LOADED_IMAGE *li = NULL;
	CHAR8 st[32];
	CHAR16 *oc = L"\\EFI\\OC\\OpenCore.efi", *safe = L"\\EFI\\OCSAFE\\OpenCore.efi", *orig = L"\\EFI\\BOOT\\BOOTx64-oc.efi";
	CHAR16 *order[3];
	BOOLEAN use_safe = FALSE;
	int i;

	InitializeLib(image, systab);
	if (EFI_ERROR(uefi_call_wrapper(BS->HandleProtocol, 3, image, &LoadedImageProtocol, (VOID **)&li)) || !li) return EFI_LOAD_ERROR;
	get_state(st, sizeof st);
	if (is(st, "armed")) {
		if (!set_state("started")) { use_safe = TRUE; Print(L"ClawTrial: armed, but the note could not be written: Safe\n"); }
		else Print(L"ClawTrial: armed -> started: new graphics driver\n");
	} else if (is(st, "started")) {
		use_safe = TRUE;
		Print(L"ClawTrial: the trial start did not finish -> %a: Safe\n", set_state("failed") ? "failed" : "failed (not written)");
	} else if (is(st, "failed")) {
		use_safe = TRUE;
		Print(L"ClawTrial: failed: Safe\n");
	} else if (is(st, "ok")) {
		Print(L"ClawTrial: ok: OpenCore\n");
	} else {
		use_safe = TRUE;
		Print(L"ClawTrial: no usable note (%a): Safe\n", st[0] ? "unknown" : "none");
	}
	order[0] = use_safe ? safe : oc;
	order[1] = use_safe ? oc : safe;
	order[2] = orig;
	for (i = 0; i < 3; i++) chain(image, li->DeviceHandle, order[i]);   /* OCSAFE is there only during a trial */
	Print(L"ClawTrial: nothing started\n");
	uefi_call_wrapper(BS->Stall, 1, 10 * 1000 * 1000);
	return EFI_LOAD_ERROR;
}
