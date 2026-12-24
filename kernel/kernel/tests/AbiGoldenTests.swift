// [BM] The ABI's numbers are frozen in a file the header is compared against: a changed value, a removed name or a new one fails until the golden is
// regenerated on purpose (ATHANOR_REGENERATE_ABI=1 swift test --filter AbiGoldenTests) and the diff is reviewed. No two calls share a number.
import Foundation
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct AbiGoldenTests {
        static var goldenPath: String {
            #filePath.split(separator: "/", omittingEmptySubsequences: false).dropLast(3).joined(separator: "/") + "/tests/abi-golden.txt"
        }

        static func render(_ h: [String: UInt64]) -> String {
            h.keys.sorted().map { "\($0) \(h[$0]!)" }.joined(separator: "\n") + "\n"
        }

        @Test func theHeaderIsTheGolden() throws {
            let now = Self.render(try AbiTests.header())
            if ProcessInfo.processInfo.environment["ATHANOR_REGENERATE_ABI"] != nil {
                try now.write(toFile: Self.goldenPath, atomically: true, encoding: .utf8)
                return
            }
            let golden = try String(contentsOfFile: Self.goldenPath, encoding: .utf8)
            let was = Set(golden.split(separator: "\n").map(String.init)), is_ = Set(now.split(separator: "\n").map(String.init))
            let changed = was.symmetricDifference(is_).sorted()
            #expect(changed.isEmpty, "abi.h differs from tests/abi-golden.txt in: \(changed.joined(separator: "; ")). Regenerate it on purpose and review the diff.")
        }

        @Test func noTwoCallsShareANumber() throws {
            let h = try AbiTests.header()
            let calls = h.filter { $0.key.hasPrefix("ATH_CALL_") && $0.key != "ATH_CALL_LIMIT" }
            #expect(Set(calls.values).count == calls.count)
            #expect(calls.values.allSatisfy { $0 >= 1 && $0 < (h["ATH_CALL_LIMIT"] ?? 0) })
        }
    }
}
