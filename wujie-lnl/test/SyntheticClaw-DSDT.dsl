/*
 * SyntheticClaw-DSDT: a stand-in for the Claw's DSDT in CI (the real one comes from windows/Dump-ClawAcpi.ps1).
 * It has the Lunar Lake reference-code shapes the adapter looks for: 48 processor devices (the MADT enables 8),
 * GPI0 _STA returning GSTA, PC00.LPCB with an EC named EC (as on many MSI boards), SBUS, STAS and _OSI.
 */
DefinitionBlock ("", "DSDT", 2, "MSI_NB", "MEGABOOK", 0x01072009)
{
    Name (STAS, Zero)
    Name (GSTA, 0x0F)
    Scope (\_SB)
    {
        Device (PR00)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 0)
        }
        Device (PR01)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 1)
        }
        Device (PR02)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 2)
        }
        Device (PR03)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 3)
        }
        Device (PR04)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 4)
        }
        Device (PR05)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 5)
        }
        Device (PR06)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 6)
        }
        Device (PR07)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 7)
        }
        Device (PR08)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 8)
        }
        Device (PR09)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 9)
        }
        Device (PR10)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 10)
        }
        Device (PR11)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 11)
        }
        Device (PR12)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 12)
        }
        Device (PR13)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 13)
        }
        Device (PR14)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 14)
        }
        Device (PR15)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 15)
        }
        Device (PR16)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 16)
        }
        Device (PR17)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 17)
        }
        Device (PR18)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 18)
        }
        Device (PR19)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 19)
        }
        Device (PR20)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 20)
        }
        Device (PR21)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 21)
        }
        Device (PR22)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 22)
        }
        Device (PR23)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 23)
        }
        Device (PR24)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 24)
        }
        Device (PR25)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 25)
        }
        Device (PR26)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 26)
        }
        Device (PR27)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 27)
        }
        Device (PR28)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 28)
        }
        Device (PR29)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 29)
        }
        Device (PR30)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 30)
        }
        Device (PR31)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 31)
        }
        Device (PR32)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 32)
        }
        Device (PR33)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 33)
        }
        Device (PR34)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 34)
        }
        Device (PR35)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 35)
        }
        Device (PR36)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 36)
        }
        Device (PR37)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 37)
        }
        Device (PR38)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 38)
        }
        Device (PR39)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 39)
        }
        Device (PR40)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 40)
        }
        Device (PR41)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 41)
        }
        Device (PR42)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 42)
        }
        Device (PR43)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 43)
        }
        Device (PR44)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 44)
        }
        Device (PR45)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 45)
        }
        Device (PR46)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 46)
        }
        Device (PR47)
        {
            Name (_HID, "ACPI0007")
            Name (_UID, 47)
        }
        Device (GPI0)
        {
            Name (_HID, "INTC105E")
            Method (_STA, 0, NotSerialized) { Return (GSTA) }
            Name (_UID, Zero)
        }
        Device (PC00)
        {
            Name (_HID, EisaId ("PNP0A08"))
            Device (LPCB)
            {
                Name (_ADR, 0x001F0000)
                Device (EC)
                {
                    Name (_HID, EisaId ("PNP0C09"))
                    Method (_STA, 0, NotSerialized)
                    {
                        If (_OSI ("Windows 2015")) { Return (0x0F) }
                        Return (0x0F)
                    }
                }
            }
            Device (SBUS) { Name (_ADR, 0x001F0004) }
            Device (XHCI) { Name (_ADR, 0x00140000) Method (_PRW, 0, NotSerialized) { Return (GPRW (0x6D, 0x04)) } }
        }
        Device (PEPD) { Name (_HID, "INT33A1") Name (_CID, EisaId ("PNP0D80")) }
    }
    Name (SLPT, Zero)
    Method (_PTS, 1, NotSerialized) { SLPT = Arg0 }
    Name (PRWP, Package (0x02) { Zero, Zero })
    Method (GPRW, 2, NotSerialized) { PRWP [Zero] = Arg0  PRWP [One] = Arg1  Return (PRWP) }   // as the Claw's (shared PME wake)
    // as the Claw's: CNVW's WRST._RST switches Bluetooth's line with BTRK under the CNMT lock (here defined, there in an SSDT)
    Mutex (CNMT, 0)
    Name (BTLN, One)
    Method (\_SB.BTRK, 1, Serialized) { BTLN = Arg0 }
    Method (\_SB.GBTR, 0, Serialized) { Return (BTLN) }
    Method (CBTX, 0, Serialized) { If (!Acquire (CNMT, 0x03E8)) { If ((\_SB.GBTR () == One)) { \_SB.BTRK (Zero)  Sleep (0xA0)  \_SB.BTRK (One) }  Release (CNMT) } }
}
