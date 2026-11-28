/*
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * Derived from wmcc-fixed.asl in nimo-axis-linux-fixes
 * (github.com/Andycodeman/nimo-axis-linux-fixes, GPL-2.0-or-later).
 *
 * A fixed copy of \_SB.EWMI.WMCC ("SetOemPowerSwitch", GUID
 * ABBC0FB8-8EA1-11D1-A000-C90629100000) from the N161L DSDT, loaded by
 * emdoor-wmi as an SSDT under the new name \_SB.EWMI.EPWR. The firmware's
 * own WMCC is left alone.
 *
 * Two intentional differences from WMCC:
 *
 *  - CreateField (Local0, 0x20, 0x3F, RES3) is 0x20 bits long. The original
 *    declares 63 bits at bit offset 32 of an 8-byte buffer, so it runs 31
 *    bits past the end. Linux ACPICA rejects the whole method with
 *    AE_AML_BUFFER_LIMIT before any case body runs, which is why ECPM can
 *    never be written from Linux. RES3 is dead code in both copies; the
 *    length is corrected so the method parses, not because it is used.
 *
 *  - The "Debug = ..." assignment is dropped. It writes to the ACPI debug
 *    object on every call, and this driver calls the method on every
 *    platform_profile read.
 *
 * Names are fully qualified because an SSDT loaded at runtime has no
 * enclosing scope to inherit them from.
 *
 * Arg1 = 1: set mode Arg2 (1 Quiet, 2 Balanced, 3 Performance)
 * Arg1 = 2: get mode (returned in bytes 2-3)
 *
 * After editing, run ./build.sh to regenerate ../epwr-fixed.h.
 */
DefinitionBlock ("", "SSDT", 2, "EMDWMI", "EPWR", 0x00000001)
{
    External (\_SB.CMSW, MethodObj)
    External (\_SB.PCI0.SBRG.H_EC.ECPM, IntObj)
    External (\_SB.PCI0.SBRG.H_EC.E004, MethodObj)
    External (\_SB.EWMI, DeviceObj)

    Method (\_SB.EWMI.EPWR, 3, Serialized)
    {
        Local0 = Buffer (0x08){}
        CreateWordField (Local0, Zero, RTNC)
        CreateWordField (Local0, 0x02, WMPM)
        CreateField (Local0, 0x20, 0x20, RES3)
        RTNC = One
        Switch (ToInteger (Arg1))
        {
            Case (One)
            {
                \_SB.CMSW (0x86, Arg1)
                If ((ToInteger (Arg2) == One))
                {
                    \_SB.CMSW (0x87, Arg2)
                    \_SB.PCI0.SBRG.H_EC.ECPM = Arg2
                    WMPM = Arg2
                    \_SB.PCI0.SBRG.H_EC.E004 ()
                    RTNC = Zero
                    Return (Local0)
                }

                If ((ToInteger (Arg2) == 0x02))
                {
                    \_SB.CMSW (0x87, Arg2)
                    \_SB.PCI0.SBRG.H_EC.ECPM = Arg2
                    WMPM = Arg2
                    \_SB.PCI0.SBRG.H_EC.E004 ()
                    RTNC = Zero
                    Return (Local0)
                }

                If ((ToInteger (Arg2) == 0x03))
                {
                    \_SB.CMSW (0x87, Arg2)
                    \_SB.PCI0.SBRG.H_EC.ECPM = Arg2
                    WMPM = Arg2
                    \_SB.PCI0.SBRG.H_EC.E004 ()
                    RTNC = Zero
                    Return (Local0)
                }
            }

            Case (0x02)
            {
                WMPM = \_SB.PCI0.SBRG.H_EC.ECPM
                RTNC = Zero
                Return (Local0)
            }
        }

        Return (Local0)
    }
}
