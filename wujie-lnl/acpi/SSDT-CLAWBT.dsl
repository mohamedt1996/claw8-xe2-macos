/*
 * SSDT-CLAWBT: a hard reset of the Claw's Bluetooth controller for clawpower (claw8-xe2-macos, wujie-lnl), macOS only.
 * When the controller hangs during its firmware download it ignores Intel's reset command, so this switches its power
 * line off for 160 ms and on again, as Linux's btusb does through the port's _PRR (WDISABLE2 reset) and as the Claw's
 * own firmware does around a Wi-Fi product reset (CNVW's WRST._RST: GBTR, BTRK (Zero), Sleep (0xA0), BTRK (One)).
 * It takes the same lock (CNMT) as WRST, so it can't run inside a Wi-Fi product reset, and only toggles when GBTR
 * reads One, as WRST does. Nothing is written to the controller; the board's own methods do the switching.
 * BRST returns 0xFF if a method or the lock is missing, 0xFE if the lock was busy for 1 s, otherwise:
 * bits 0-3 GBTR before, bits 4-7 GBTR while off (0xF: not switched), bits 8-11 GBTR after, bit 12 set if switched.
 */
DefinitionBlock ("", "SSDT", 2, "CLAW", "CLAWBT", 0x00001000)
{
    External (_SB_.BTRK, MethodObj)    // 1 Arguments
    External (_SB_.GBTR, MethodObj)    // 0 Arguments
    External (CNMT, MutexObj)

    Device (\_SB.CLBT)
    {
        Name (_HID, "CLAW0B70")  // _HID: Hardware ID
        Method (_STA, 0, NotSerialized)  // _STA: Status
        {
            If (_OSI ("Darwin"))
            {
                Return (0x0F)
            }

            Return (Zero)
        }

        Method (HAVE, 0, NotSerialized)
        {
            Local0 = Zero
            If (CondRefOf (\_SB.BTRK))
            {
                Local0 |= One
            }

            If (CondRefOf (\_SB.GBTR))
            {
                Local0 |= 0x02
            }

            If (CondRefOf (\CNMT))
            {
                Local0 |= 0x04
            }

            Return (Local0)
        }

        Method (GBT, 0, NotSerialized)
        {
            If (CondRefOf (\_SB.GBTR))
            {
                Return (\_SB.GBTR ())
            }

            Return (0xFF)
        }

        Method (BRST, 0, Serialized)
        {
            If ((HAVE () != 0x07))
            {
                Return (0xFF)
            }

            If (Acquire (\CNMT, 0x03E8))
            {
                Return (0xFE)
            }

            Local0 = \_SB.GBTR ()
            Local1 = 0x0F
            Local3 = Zero
            If ((Local0 == One))
            {
                \_SB.BTRK (Zero)
                Sleep (0xA0)
                Local1 = \_SB.GBTR ()
                \_SB.BTRK (One)
                Sleep (0xA0)
                Local3 = One
            }

            Local2 = \_SB.GBTR ()
            Release (\CNMT)
            Return ((((Local0 & 0x0F) | ((Local1 & 0x0F) << 0x04)) | (((Local2 & 0x0F) << 0x08) | (Local3 << 0x0C))))
        }
    }
}
