/*
 * Cuts the MX250's power in Deep Idle sleep. macOS has no D3cold support for the dGPU's PC05 power resource.
 * PascalGPU calls PGAR (1) once its VRAM backup is complete; RP13._PS3 runs after the GPU's drivers are down,
 * RP13._PS0 before its config space is restored. Not armed: both do nothing.
 * Needs the OpenCore rename RP13 _PS0/_PS3 -> XPS0/XPS3 in SSDT "NvdTable" (both are empty there).
 * PGOF/PGON follow the firmware's HGOF/HGON with every wait bounded. The EC flag VGC6 (GPU off) is set from
 * PGAR, which the driver calls while the EC is certainly up.
 */
DefinitionBlock ("", "SSDT", 2, "PSCL", "RP13PWR", 0x00000000)
{
    External (_SB_.SGOV, MethodObj)
    External (_SB_.GGIV, MethodObj)
    External (_SB_.PCI0.LPCB.H_EC.VGC6, FieldUnitObj)
    External (_SB_.PCI0.RP13, DeviceObj)
    External (_SB_.PCI0.RP13.LNKD, FieldUnitObj)
    External (_SB_.PCI0.RP13.RTLK, FieldUnitObj)
    External (_SB_.PCI0.RP13.LNKS, FieldUnitObj)
    External (_SB_.PCI0.RP13.D0ST, FieldUnitObj)
    External (_SB_.PCI0.RP13.PXSX, DeviceObj)
    External (_SB_.PCI0.RP13.PXSX.HDAE, FieldUnitObj)

    Scope (_SB.PCI0.RP13.PXSX)
    {
        Name (PGEN, Zero)   // armed
        Name (PGDN, Zero)   // power is off
        Name (PGER, Zero)   // last error
        Name (PGN3, Zero)   // RP13._PS3 calls
        Name (PGN0, Zero)   // RP13._PS0 calls
        Method (PGAR, 1, Serialized)
        {
            PGEN = Arg0
            \_SB.PCI0.LPCB.H_EC.VGC6 = Arg0
            Return (Zero)
        }
        Method (PGQY, 0, Serialized)
        {
            Return ((((PGN3 & 0xFF) << 0x18) | ((PGN0 & 0xFF) << 0x10)) | ((PGER << 0x08) | ((PGDN << One) | PGEN)))
        }
        Method (PGOF, 0, Serialized)
        {
            If (PGDN) { Return (Zero) }
            PGER = Zero
            \_SB.PCI0.RP13.LNKD = One
            Local0 = 0x64
            While (Local0 && (\_SB.PCI0.RP13.LNKS != Zero)) { Sleep (One) Local0-- }
            If (!Local0) { PGER = One }    // link still up: cut the power anyway, as the backup is complete
            \_SB.SGOV (0x0402000D, Zero)   // HLRS
            \_SB.SGOV (0x0402000C, Zero)   // PWEN
            PGDN = One
            Sleep (0x32)
            Return (PGER)
        }
        Method (PGON, 0, Serialized)
        {
            If (!PGDN) { Return (Zero) }
            PGER = Zero
            \_SB.PCI0.RP13.D0ST = Zero
            \_SB.PCI0.RP13.LNKD = One
            Sleep (0x06)
            \_SB.SGOV (0x0402000D, Zero)
            \_SB.SGOV (0x0402000C, One)
            PGDN = Zero
            Local0 = 0x01F4
            While (Local0 && (\_SB.GGIV (0x0402000E) != One)) { Sleep (One) Local0-- }   // PWOK
            If (!Local0) { PGER = 0x02 }
            Sleep (0x02)
            \_SB.SGOV (0x0402000D, One)
            Sleep (0x10)
            \_SB.PCI0.RP13.LNKD = Zero
            Local0 = 0x01F4
            While (Local0 && (\_SB.PCI0.RP13.LNKS < 0x07))
            {
                Sleep (One)
                Local0--
                If (!(Local0 % 0x0A)) { \_SB.PCI0.RP13.RTLK = One }
            }
            If (!Local0) { PGER = 0x03 Return (PGER) }
            Sleep (0xC8)
            \_SB.PCI0.RP13.PXSX.HDAE = Zero
            Return (PGER)
        }
    }

    Scope (_SB.PCI0.RP13)
    {
        Method (_PS0, 0, Serialized)  // _PS0: Power State 0
        {
            ^PXSX.PGN0++
            ^PXSX.PGON ()
        }
        Method (_PS3, 0, Serialized)  // _PS3: Power State 3
        {
            ^PXSX.PGN3++
            If (^PXSX.PGEN) { ^PXSX.PGOF () }
        }
    }
}
