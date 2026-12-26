/*
 * SSDT-GPRW: no wake from S5 (or sleep) through the PCH's shared PME event in macOS (claw8-xe2-macos, wujie-lnl).
 * The Claw's DSDT gives its USB controllers, CNVi Wi-Fi/Bluetooth and other PCH devices their wake through
 * GPRW (0x6D, 4): macOS arms them before Shut down and one of them wakes the board at once, which stays on with a black
 * screen (Dec 2026: Shut down powers the ports off, the Claw stays on, with SSDT-PTSWAK in place). In macOS this GPRW
 * returns sleep state 0 for GPE 0x6D and 0x0D (no wake), as Dortania's SSDT-GPRW; other GPEs and other OSes go to the
 * firmware's own method (renamed XPRW by the config's "GPRW to XPRW" patch). The power button still wakes and starts it.
 */
DefinitionBlock ("", "SSDT", 2, "CLAW", "GPRW", 0x00001000)
{
    External (XPRW, MethodObj)

    Method (GPRW, 2, NotSerialized)
    {
        If (_OSI ("Darwin"))
        {
            If ((0x6D == Arg0))
            {
                Return (Package (0x02) { 0x6D, Zero })
            }
            If ((0x0D == Arg0))
            {
                Return (Package (0x02) { 0x0D, Zero })
            }
        }
        Return (XPRW (Arg0, Arg1))
    }
}
