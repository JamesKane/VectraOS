// [BM] tests/call-statuses.txt, the statuses each call can return, kept true from three sides: every ATH_CALL_ of abi.h has its row under its own
// number and the core's `Call` names it the same, every status it names is one of abi.h's, and each man/2 ath-* page's DIAGNOSTICS says the same
// for the calls the page names. The fourth side is a boot's: athanor-uefi-boot holds what the calls returned against the table
// (tools/check-call-statuses.sh).
import Foundation
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct CallStatusesTests {
        static var root: String { #filePath.split(separator: "/", omittingEmptySubsequences: false).dropLast(4).joined(separator: "/") }

        /// name -> (number, statuses)
        static func table() throws -> [String: (UInt64, [String])] {
            let text = try String(contentsOfFile: root + "/kernel-athanor/kernel/tests/call-statuses.txt", encoding: .utf8)
            var out: [String: (UInt64, [String])] = [:]
            for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
                let w = line.split(separator: " ").map(String.init)
                guard w.count >= 2, let n = UInt64(w[0]), w[1].hasSuffix(":") else { Issue.record("a row that is not NUMBER NAME: ...: \(line)"); continue }
                out[String(w[1].dropLast())] = (n, Array(w.dropFirst(2)))
            }
            return out
        }

        static func camel(_ snake: String) -> String {
            let parts = snake.split(separator: "_")
            return parts.enumerated().map { $0.offset == 0 ? String($0.element) : $0.element.prefix(1).uppercased() + $0.element.dropFirst() }.joined()
        }

        @Test func everyCallHasItsRow() throws {
            let h = try AbiTests.header(), t = try Self.table()
            let calls = h.filter { $0.key.hasPrefix("ATH_CALL_") && $0.key != "ATH_CALL_LIMIT" }
            #expect(calls.count == t.count, "abi.h has \(calls.count) calls, the table \(t.count) rows")
            for (key, number) in calls {
                let name = String(key.dropFirst(9)).lowercased()
                guard let row = t[name] else { Issue.record("no row for \(name)"); continue }
                #expect(row.0 == number, "\(name) is \(number) in abi.h, \(row.0) in the table")
                #expect(Call(rawValue: UInt32(number)).map { String(describing: $0) } == Self.camel(name), "the core's Call does not name \(number) \(name)")
            }
        }

        @Test func everyStatusIsTheAbis() throws {
            let h = try AbiTests.header()
            for (name, row) in try Self.table() {
                for s in row.1 {
                    let v = h["ATH_" + s.uppercased()]
                    #expect(v != nil && Status(rawValue: UInt32(v!)) != nil, "\(name): \(s) is not a status of abi.h")
                }
                #expect(Set(row.1).count == row.1.count, "\(name) names a status twice")
            }
        }

        @Test func theManualSaysTheSame() throws {
            let t = try Self.table()
            var covered = Set<String>()
            let dir = Self.root + "/man/2"
            for file in try FileManager.default.contentsOfDirectory(atPath: dir) where file.hasPrefix("ath-") {
                let text = try String(contentsOfFile: dir + "/" + file, encoding: .utf8)
                let lines = text.split(whereSeparator: \.isNewline).map(String.init)
                let names = lines.first { $0.hasPrefix("names ") }.map { $0.split(separator: " ").dropFirst(2).map(String.init) } ?? []
                guard !names.isEmpty else { continue }
                var said: [String: [String]] = [:]
                var inside = false
                for l in lines {
                    if l.hasPrefix("# ") { inside = l == "# DIAGNOSTICS"; continue }
                    guard inside, l.hasPrefix("- `") else { continue }
                    let ticks = l.split(separator: "`", omittingEmptySubsequences: false)
                    guard ticks.count >= 2 else { continue }
                    var statuses: [String] = []
                    var i = 3
                    while i < ticks.count { if ticks[i].hasPrefix("ATH_") { statuses.append(ticks[i].dropFirst(4).lowercased()) }; i += 2 }
                    said[String(ticks[1])] = statuses
                }
                for n in names {
                    let call = n.hasPrefix("ath_") ? String(n.dropFirst(4)) : n                  // a name another page of section 2 has (sched) takes ath_
                    covered.insert(call)
                    #expect(said[n] == t[call]?.1, "man/2/\(file): DIAGNOSTICS for \(n) says \(said[n] ?? []), the table \(t[call]?.1 ?? [])")
                }
            }
            #expect(covered == Set(t.keys), "calls without a page's DIAGNOSTICS: \(Set(t.keys).subtracting(covered).sorted())")
        }
    }
}
