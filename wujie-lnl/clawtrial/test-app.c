/* Test stand-ins for the QEMU check of ClawTrial.efi: built with -DSET_STATE="armed" (sets the note and powers off)
 * or -DNAME=L"OC" (prints "CLAWTEST <NAME> <note>" and powers off), in place of OpenCore. */
#include <efi.h>
#include <efilib.h>
static EFI_GUID Vendor = { 0x3c1a7d52, 0x9b4e, 0x4f6a, { 0x8d, 0x2e, 0xc1, 0xa5, 0xe0, 0xf7, 0xb9, 0x13 } };
EFI_STATUS efi_main(EFI_HANDLE image, EFI_SYSTEM_TABLE *systab)
{
	CHAR8 b[32]; UINTN n = sizeof b - 1; UINT32 a;
	InitializeLib(image, systab);
#ifdef SET_STATE
	const char *v = SET_STATE; UINTN l = 0; while (v[l]) l++;
	uefi_call_wrapper(RT->SetVariable, 5, L"ClawGfxTrial", &Vendor, EFI_VARIABLE_NON_VOLATILE | EFI_VARIABLE_BOOTSERVICE_ACCESS | EFI_VARIABLE_RUNTIME_ACCESS, l, (VOID *)v);
#endif
	if (EFI_ERROR(uefi_call_wrapper(RT->GetVariable, 5, L"ClawGfxTrial", &Vendor, &a, &n, b))) n = 0;
	b[n] = 0;
#ifdef NAME
	Print(L"CLAWTEST %s note=%a\n", NAME, n ? (char *)b : "none");
#else
	Print(L"CLAWTEST SET note=%a\n", n ? (char *)b : "none");
#endif
	uefi_call_wrapper(RT->ResetSystem, 4, EfiResetShutdown, EFI_SUCCESS, 0, NULL);
	return EFI_SUCCESS;
}
