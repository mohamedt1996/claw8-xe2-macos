/*
 * SSDT-USBX: USB power properties only (claw8-xe2-macos, wujie-lnl).
 * Used in place of the Wujie SSDT-EC-USBX when the Claw's own DSDT already has a device named EC (or no LPCB),
 * so no second EC device is created. Same USBX values as the Wujie table.
 */
DefinitionBlock ("", "SSDT", 2, "CLAW", "USBX", 0x00001000)
{
    Scope (\_SB)
    {
        Device (USBX)
        {
            Name (_ADR, Zero)
            Method (_DSM, 4, NotSerialized)
            {
                If ((Arg2 == Zero))
                {
                    Return (Buffer (One) { 0x03 })
                }
                Return (Package (0x08)
                {
                    "kUSBSleepPowerSupply", 0x13EC,
                    "kUSBSleepPortCurrentLimit", 0x0BB8,
                    "kUSBWakePowerSupply", 0x13EC,
                    "kUSBWakePortCurrentLimit", 0x0BB8
                })
            }
            Method (_STA, 0, NotSerialized)
            {
                If (_OSI ("Darwin"))
                {
                    Return (0x0F)
                }
                Return (Zero)
            }
        }
    }
}
