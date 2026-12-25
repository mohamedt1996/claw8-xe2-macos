/*
 * SSDT-PTSWAK: lets the Claw power off after macOS shuts down (claw8-xe2-macos, wujie-lnl).
 * macOS leaves the USB controller's PME (wake) enable set, so the board wakes at once from S5 and stays on with a
 * black screen. Before S5 in macOS, this clears PME_En in the XHCI's power-management register (PCI 0x74, bit 8),
 * then runs the firmware's own _PTS (renamed ZPTS by the config's "_PTS to ZPTS" patch). Other OSes and sleep states
 * are unchanged. If the rename is missing, this table does not load (a second _PTS) and nothing changes.
 */
DefinitionBlock ("", "SSDT", 2, "CLAW", "PTSWAK", 0x00001000)
{
    External (_SB_.PC00.XHCI, DeviceObj)
    External (ZPTS, MethodObj)

    Scope (\_SB.PC00.XHCI)
    {
        OperationRegion (CLPM, PCI_Config, 0x74, 0x02)
        Field (CLPM, WordAcc, NoLock, Preserve)
        {
                ,   8,
            CPME,   1,
                ,   6,
            CPMS,   1
        }
    }

    Method (_PTS, 1, NotSerialized)
    {
        If (_OSI ("Darwin"))
        {
            If ((Arg0 == 0x05))
            {
                \_SB.PC00.XHCI.CPMS = One       // write 1 clears a pending PME status
                \_SB.PC00.XHCI.CPME = Zero      // no wake from S5
            }
        }
        ZPTS (Arg0)
    }
}
