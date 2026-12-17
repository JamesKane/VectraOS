// [BM] The dispatcher on the host: the same register-level view the trap entry gives it.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct SyscallTests {
        static func call(_ n: UInt64, _ a0: UInt64 = 0, _ a1: UInt64 = 0, _ a2: UInt64 = 0) -> SyscallResult {
            Syscall.dispatch(table: CapTableTests.tableAt, arena: CapTableTests.arena, number: n, a0, a1, a2)
        }

        @Test func theFourCallsThroughRegisters() {
            CapTableTests.world()
            let (h, _, _) = CapTableTests.newCap(rights: Rights(bits: Rights.grant.bits | Rights.inspect.bits))
            let info = Self.call(UInt64(Call.capInfo.rawValue), h.raw)
            #expect(info.status == .ok && info.r1 == UInt64(Kind.endpoint.rawValue) && info.r2 == 5)
            let copy = Self.call(UInt64(Call.capCopy.rawValue), h.raw, UInt64(Rights.inspect.bits))
            #expect(copy.status == .ok && copy.r1 != 0 && copy.r1 != h.raw)
            #expect(Self.call(UInt64(Call.capAttenuate.rawValue), h.raw, UInt64(Rights.grant.bits)).status == .ok)
            #expect(Self.call(UInt64(Call.capInfo.rawValue), h.raw).r2 == UInt64(Rights.grant.bits))
            #expect(Self.call(UInt64(Call.capClose.rawValue), copy.r1).status == .ok)
            #expect(Self.call(UInt64(Call.capClose.rawValue), copy.r1).status == .revoked)
        }

        @Test func aNumberThatIsNotACallIsUnsupported() {
            CapTableTests.world()
            #expect(Self.call(0).status == .unsupported)
            #expect(Self.call(99).status == .unsupported)
            #expect(Self.call(1 << 32 | 1).status == .unsupported)                       // high bits are not ignored
        }

        @Test func aRightsRegisterWithHighBitsIsInvalid() {
            CapTableTests.world()
            let (h, _, _) = CapTableTests.newCap()
            #expect(Self.call(UInt64(Call.capAttenuate.rawValue), h.raw, 1 << 32).status == .invalid)
            #expect(Self.call(UInt64(Call.capCopy.rawValue), h.raw, 1 << 32 | 1).status == .invalid)
        }
    }
}
