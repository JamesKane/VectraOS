// SPDX-License-Identifier: BSD-2-Clause
// Our own fixtures for lib/aml's host test, in the shapes the Orange Pi 6
// Plus's and QEMU's tables use. fixtures/make.sh compiles this.
DefinitionBlock ("", "DSDT", 2, "VECTRA", "FIXTURE", 1)
{
    If (Zero)
    {
        External (\_SB.NOPE, MethodObj)
    }

    Scope (\_SB)
    {
        External (\_SB.I2C0.UXC0, UnknownObj)
        Name (GNVA, 0xFFFE0000)
        Name (GLOB, Buffer (4) {})
        Name (KEEP, Zero)

        Method (GETV, 1, Serialized)
        {
            Local0 = (Arg0 + GNVA)
            OperationRegion (GPNV, SystemMemory, Local0, One)
            Field (GPNV, ByteAcc, NoLock, Preserve)
            {
                VARV, 8
            }
            ToInteger (VARV, Local0)
            Return (Local0)
        }

        Device (PCI0)
        {
            Name (_HID, EisaId ("PNP0A08"))
            Name (_CID, EisaId ("PNP0A03"))
            Name (_SEG, Zero)
            Name (_BBN, 0xC0)
            Name (_CCA, One)
            Method (_STA, 0, Serialized)
            {
                If (GETV (0x0D))
                {
                    Return (0x0F)
                }
                Return (Zero)
            }
            Method (_CRS, 0, Serialized)
            {
                Name (RBUF, ResourceTemplate ()
                {
                    WordBusNumber (ResourceProducer, MinFixed, MaxFixed, PosDecode,
                        0, 0xC0, 0xFF, 0, 0x40)
                    DWordMemory (ResourceProducer, PosDecode, MinFixed, MaxFixed,
                        NonCacheable, ReadWrite, 0, 0x60000000, 0x7FFFFFFF, 0, 0x20000000)
                    QWordMemory (ResourceProducer, PosDecode, MinFixed, MaxFixed,
                        NonCacheable, ReadWrite, 0, 0x1800000000, 0x1BFFFFFFFF, 0, 0x400000000)
                })
                Return (RBUF)
            }
        }

        // The EDK2 shape: a template at the device's scope, patched on each call.
        Device (PCI1)
        {
            Name (_HID, "PNP0A08")
            Name (_UID, One)
            Name (RBUF, ResourceTemplate ()
            {
                DWordMemory (ResourceProducer, PosDecode, MinFixed, MaxFixed,
                    NonCacheable, ReadWrite, 0, 0x10000000, 0x1FFFFFFF, 0, 0x10000000, , , MEM0)
                Interrupt (ResourceConsumer, Level, ActiveHigh, Exclusive) { 0x1B7 }
                Memory32Fixed (ReadWrite, 0x0B010000, 0x1000)
            })
            Method (_CRS, 0, Serialized)
            {
                CreateDWordField (RBUF, ^MEM0._MIN, LOW)
                LOW = 0x11000000
                Return (RBUF)
            }
            Name (_DSD, Package ()
            {
                ToUUID ("daffd814-6eba-4d8c-8a91-bc9bbf4aa301"),
                Package ()
                {
                    Package () { "compatible", "vectra,fixture" },
                    Package () { "count", 5 },
                    Package () { "later", LATE },
                    Package () { "never", \_SB.I2C0.UXC0 },
                    Package () { "list", Package () { 1, "two", \_SB.PCI0 } }
                }
            })
        }

        Device (LATE)
        {
            Name (_HID, "VCTR0001")
        }

        // What a battery's _STA does: a write through a controller.
        Device (EC0)
        {
            Name (_HID, "VCTR0002")
            OperationRegion (ECR, SystemMemory, 0x1000, 0x10)
            Field (ECR, ByteAcc, NoLock, Preserve)
            {
                CMD, 8,
                DAT, 8
            }
            Method (_STA, 0, Serialized)
            {
                CMD = One
                Return (DAT)
            }
        }

        Method (LOOP, 0) { While (One) {} }
        Method (SELF, 0) { Return (SELF ()) }
        Method (HUGE, 0) { Name (B, Buffer (0xFFFFFFF0) {}) Return (B) }
        Method (MANY, 0) { Local1 = 0x100000 Local0 = Package (Local1) {} Return (Local0) }
        Method (DEEP, 0)
        {
            Name (P, Package (1) {})
            Local0 = 100
            While (Local0)
            {
                P [Zero] = P
                Local0--
            }
            Return (P)
        }
        Method (CYCL, 0) { Local0 = RefOf (Local0) Local1 = DerefOf (Local0) Return (One) }
        Method (ESCR, 0) { Local0 = 5 Return (RefOf (Local0)) }
        Method (ESCS, 0) { Local0 = 5 KEEP = RefOf (Local0) Return (Zero) }
        Method (STOR, 1)
        {
            Local0 = Buffer (4) { 0, 0, 0, 0 }
            CreateDWordField (Local0, Zero, V)
            V = Arg0
            GLOB = Local0
            Return (GLOB)
        }
        Method (FLT, 1)
        {
            Name (TMPN, 7)
            If (Arg0)
            {
                \_SB.NOPE ()
            }
            Return (TMPN)
        }
        Method (SKIP, 1)
        {
            If (Arg0)
            {
                \_SB.NOPE ()
            }
            Return (One)
        }
        Method (MATH, 0)
        {
            Local0 = Package () { 10, 20, 30, 40 }
            Local1 = Match (Local0, MEQ, 30, MTR, Zero, Zero)
            Local2 = Zero
            Local3 = Zero
            While (Local2 < SizeOf (Local0))
            {
                Local3 += DerefOf (Local0 [Local2])
                Local2++
            }
            Divide (Local3, 7, Local4, Local5)
            Concatenate ("sum=", ToDecimalString (Local3), Local6)
            If (Local6 == "sum=100")
            {
                Return ((Local1 * 1000) + (Local5 * 10) + Local4)
            }
            Return (Zero)
        }
    }
}
