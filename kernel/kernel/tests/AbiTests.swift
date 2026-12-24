// [BM] The ABI header is the source of the ABI's values; the core keeps copies in Swift. This reads the header and compares
// every value, in both directions, so neither can drift (Q15).
import Foundation
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct AbiTests {
        /// NAME -> value for every `ATH_X = value,` line of the header (decimal, hex, or `1u << n`).
        static func header() throws -> [String: UInt64] {
            let path = #filePath.split(separator: "/", omittingEmptySubsequences: false).dropLast(2).joined(separator: "/") + "/include/athanor/abi.h"
            let text = try String(contentsOfFile: path, encoding: .utf8)
            var out: [String: UInt64] = [:]
            for line in text.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, parts[0].hasPrefix("ATH_") else { continue }
                var v = parts[1]
                if let c = v.firstIndex(where: { $0 == "," || $0 == "/" }) { v = String(v[..<c]) }
                v = v.trimmingCharacters(in: .whitespaces)
                if v.hasPrefix("1ull << ") { out[parts[0]] = 1 << UInt64(v.dropFirst(8))! }
                else if v.hasPrefix("1u << ") { out[parts[0]] = 1 << UInt64(v.dropFirst(6))! }
                else if v.hasPrefix("0x") { out[parts[0]] = UInt64(v.dropFirst(2).replacingOccurrences(of: "ull", with: ""), radix: 16)! }
                else if let n = UInt64(v) { out[parts[0]] = n }
            }
            return out
        }

        @Test func statusMatchesTheHeader() throws {
            let h = try Self.header()
            let swift: [(String, Status)] = [("ATH_OK", .ok), ("ATH_BAD_HANDLE", .badHandle), ("ATH_NO_RIGHTS", .noRights), ("ATH_INVALID", .invalid), ("ATH_WOULD_BLOCK", .wouldBlock), ("ATH_BUSY", .busy), ("ATH_TIMED_OUT", .timedOut),
                ("ATH_NO_MEMORY", .noMemory), ("ATH_UNSUPPORTED", .unsupported), ("ATH_BUDGET_EXCEEDED", .budgetExceeded),
                ("ATH_REVOKED", .revoked), ("ATH_CANCELED", .canceled), ("ATH_STALE", .stale), ("ATH_POISONED", .poisoned), ("ATH_LIMIT", .limit)]
            for (name, s) in swift { #expect(h[name] == UInt64(s.rawValue), "\(name)") }
            #expect(h.keys.filter { $0.hasPrefix("ATH_") && !$0.contains("_KIND_") && !$0.hasPrefix("ATH_RIGHT") && !$0.hasPrefix("ATH_CALL_") && !$0.hasPrefix("ATH_FAULT_") && !$0.hasPrefix("ATH_SUPPORT_") && !$0.hasPrefix("ATH_COUNTER_") && !$0.hasPrefix("ATH_ABI_") && !$0.hasPrefix("ATH_VERDICT_") && !$0.hasPrefix("ATH_TAG_") && !$0.hasPrefix("ATH_HANDLE") && !$0.hasPrefix("ATH_LOG_") }.count == swift.count)
        }

        @Test func kindsMatchTheHeader() throws {
            let h = try Self.header()
            let swift: [(String, Kind)] = [("NONE", .none), ("DOMAIN", .domain), ("THREAD", .thread), ("SCHED_CONTEXT", .schedContext), ("MEMORY", .memory),
                ("ENDPOINT", .endpoint), ("SIGNAL", .signal), ("WAIT_SET", .waitSet), ("DOORBELL", .doorbell), ("WINDOW", .window), ("LINE", .line),
                ("STREAM", .stream), ("TRAP", .trap), ("LEASE", .lease), ("SUPPLY", .supply), ("PART", .part), ("REPLY_TOKEN", .replyToken),
                ("BADGE", .badge), ("STOP", .stop)]
            for (name, k) in swift { #expect(h["ATH_KIND_" + name] == UInt64(k.rawValue), "\(name)") }
            #expect(h.keys.filter { $0.hasPrefix("ATH_KIND_") }.count == swift.count)
        }

        @Test func rightsCallsAndHandleMatchTheHeader() throws {
            let h = try Self.header()
            #expect(h["ATH_RIGHT_GRANT"] == UInt64(Rights.grant.bits)); #expect(h["ATH_RIGHT_DESTROY"] == UInt64(Rights.destroy.bits))
            #expect(h["ATH_RIGHT_INSPECT"] == UInt64(Rights.inspect.bits)); #expect(h["ATH_RIGHT_DEBUG"] == UInt64(Rights.debug.bits))
            #expect(h["ATH_RIGHT_MANAGE"] == UInt64(Rights.manage.bits)); #expect(h["ATH_RIGHTS_COMMON"] == UInt64(Rights.common))
            #expect(h["ATH_CALL_CAP_CLOSE"] == UInt64(Call.capClose.rawValue)); #expect(h["ATH_CALL_CAP_ATTENUATE"] == UInt64(Call.capAttenuate.rawValue))
            #expect(h["ATH_CALL_CAP_COPY"] == UInt64(Call.capCopy.rawValue)); #expect(h["ATH_CALL_CAP_INFO"] == UInt64(Call.capInfo.rawValue))
            #expect(h["ATH_CALL_MEM_CREATE"] == UInt64(Call.memCreate.rawValue)); #expect(h["ATH_CALL_VM_MAP"] == UInt64(Call.vmMap.rawValue))
            #expect(h["ATH_CALL_VM_UNMAP"] == UInt64(Call.vmUnmap.rawValue)); #expect(h["ATH_CALL_VM_PROTECT"] == UInt64(Call.vmProtect.rawValue))
            #expect(h["ATH_RIGHT_MAP_READ"] == UInt64(Rights.mapRead.bits)); #expect(h["ATH_RIGHT_MAP_WRITE"] == UInt64(Rights.mapWrite.bits)); #expect(h["ATH_RIGHT_MAP_EXEC"] == UInt64(Rights.mapExec.bits))
            #expect(h["ATH_CALL_SCHED_CREATE"] == UInt64(Call.schedCreate.rawValue)); #expect(h["ATH_CALL_THREAD_CREATE"] == UInt64(Call.threadCreate.rawValue))
            #expect(h["ATH_CALL_THREAD_START"] == UInt64(Call.threadStart.rawValue)); #expect(h["ATH_CALL_THREAD_EXIT"] == UInt64(Call.threadExit.rawValue))
            #expect(h["ATH_CALL_THREAD_INFO"] == UInt64(Call.threadInfo.rawValue)); #expect(h["ATH_RIGHT_BIND"] == UInt64(Rights.bind.bits)); #expect(h["ATH_RIGHT_START"] == UInt64(Rights.start.bits))
            #expect(h["ATH_CALL_ADDR_WAIT"] == UInt64(Call.addrWait.rawValue)); #expect(h["ATH_CALL_ADDR_WAKE"] == UInt64(Call.addrWake.rawValue))
            for (n, c) in [("IPC_CALL", Call.ipcCall), ("IPC_RECV", .ipcRecv), ("IPC_REPLY", .ipcReply), ("IPC_REPLY_RECV", .ipcReplyRecv), ("ENDPOINT_CREATE", .endpointCreate), ("BADGE_MINT", .badgeMint), ("SIGNAL_CREATE", .signalCreate), ("SIGNAL_RAISE", .signalRaise), ("SIGNAL_WAIT", .signalWait), ("WAITSET_CREATE", .waitsetCreate), ("WAITSET_WATCH", .waitsetWatch), ("WAITSET_WAIT", .waitsetWait), ("DOMAIN_CREATE", .domainCreate), ("DOMAIN_KILL", .domainKill), ("FAULT_BIND", .faultBind), ("DOMAIN_INFO", .domainInfo), ("LOG_WRITE", .logWrite)] { #expect(h["ATH_CALL_" + n] == UInt64(c.rawValue), "\(n)") }
            #expect(h["ATH_FAULT_WORDS"] == Ipc.faultWords && h["ATH_FAULT_KERNEL_ORIGIN"] == Ipc.kernelOrigin)
            #expect(h["ATH_VERDICT_RESUME"] == Ipc.Verdict.resume.rawValue && h["ATH_VERDICT_RESUME_AT"] == Ipc.Verdict.resumeAt.rawValue && h["ATH_VERDICT_KILL_THREAD"] == Ipc.Verdict.killThread.rawValue && h["ATH_VERDICT_KILL_DOMAIN"] == Ipc.Verdict.killDomain.rawValue)
            #expect(h["ATH_RIGHT_RAISE"] == UInt64(Rights.raise.bits)); #expect(h["ATH_RIGHT_WAIT"] == UInt64(Rights.waitFor.bits))
            #expect(h["ATH_RIGHT_KILL"] == UInt64(Syscall.killRight.bits))
            #expect(h["ATH_RIGHT_RING"] == UInt64(Doorbells.ringRight.bits)); #expect(h["ATH_CALL_DOORBELL"] == UInt64(Call.doorbell.rawValue))
            #expect(h["ATH_RIGHT_CALL"] == UInt64(Rights.call.bits)); #expect(h["ATH_RIGHT_REPLY"] == UInt64(Rights.reply.bits))
            #expect(h["ATH_CALL_LIMIT"] == 64)
            #expect(h["ATH_SUPPORT_ADDRESS"] == SupportPage.address)
            #expect(h.keys.filter { $0.hasPrefix("ATH_CALL_") }.count == 39)
            #expect(h["ATH_HANDLE_SLOT_BITS"] == Handle.slotBits); #expect(h["ATH_HANDLE_GENERATION_BITS"] == Handle.generationBits)
        }

        @Test func aHandleHoldsASlotAndAGeneration() {
            let h = Handle(slot: 0xabcdef, generation: 0x12_3456_789a)
            #expect(h.slot == 0xabcdef && h.generation == 0x12_3456_789a)
            #expect(Handle(slot: 1 << 24, generation: 1).slot == 0)            // a slot past 24 bits does not spill into the generation
            #expect(Handle.null.raw == 0 && Handle.maxGeneration == (1 << 40) - 1)
            #expect(Rights(bits: 0b11).contains(.grant) && !Rights.grant.contains(Rights(bits: 0b11)))   // rights only shrink
        }
    }
}
