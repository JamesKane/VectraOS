// SPDX-License-Identifier: BSD-3-Clause

// Who reads the screen (radharc(4)): Radharc serves `pixel` only to a client whose manifest says `grant windows capture`, so a
// program that names the file, run without the grant, reads nothing and fails only in a boot.

import Foundation
import Testing

/// The programs that read Radharc's `pixel`, and the sources that name it.
private let screenReaders: [(program: String, sources: [String])] = [
  ("compose-test", ["services/radharc/tests/gpu/LoinnirPresent.swift", "services/radharc/tests/gpu/Main.swift"]),
  ("desktop-test", ["services/radharc/tests/native/Main.swift", "kernel-athanor/user/programs/desktop-test/Main.swift",
                    "kernel-athanor/user/programs/desktop-test/ScreenChecks.swift"]),
  ("deskbar-test", ["shell/deskbar/tests/native/Main.swift", "shell/deskbar/tests/native/Menu.swift"]),
  ("display-test", ["drivers/display/tests/native/Main.swift"]),
  ("kit-test", ["ui/kit/tests/native/Main.swift"]),
  ("kit-gpu-test", ["ui/kit/tests/native-gpu/Main.swift"]),
  ("menutest", ["user/test/swift/MenuTest.swift"]),
  ("sdk-test", ["sdk/tests/native/Main.swift"]),
  ("vulkan-present", ["user/tier1/vulkan-present.c"]),
]

@Test func everyProgramThatReadsTheScreenIsGrantedCapture() throws {
  var root = URL(filePath: #filePath)
  for _ in 0..<4 { root.deleteLastPathComponent() }
  var named: [String] = []
  var manifests: [(path: String, lines: [String])] = []
  guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { Issue.record("no tree"); return }
  for case let url as URL in walk {
    let path = String(url.path.dropFirst(root.path.count + 1))
    // (Not this file's directory, which names `pixel` to look for it.)
    if [".build", "build", ".cache", ".git", ".swiftpm", ".claude", "docs"].contains(path) {
      if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { walk.skipDescendants() }
      continue
    }
    let source = (path.hasSuffix(".swift") || path.hasSuffix(".c")) && !path.hasSuffix("/ScreenReaderTests.swift")
    let manifest = path.hasSuffix(".manifest") || path.hasPrefix("kernel-athanor/manifests-test/")
    guard source || manifest, let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
    if source {
      if text.contains("svc/windows/pixel") { named.append(path) }
    } else {
      manifests.append((path, text.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }))
    }
  }
  #expect(named.sorted() == screenReaders.flatMap { $0.sources }.sorted(), "a program that names Radharc's pixel is in screenReaders")
  for reader in screenReaders {
    // A manifest without `use windows` runs the program with no Radharc (compose-test's board run).
    let used = manifests.filter { m in
      m.lines.contains("program \(reader.program)") && m.lines.contains { $0 == "use windows" || $0.hasPrefix("use windows ") }
    }
    #expect(!used.isEmpty, "\(reader.program) has a manifest that uses windows")
    for m in used {
      #expect(m.lines.contains("grant windows capture"),
              "\(m.path): \(reader.program) reads pixel, and its manifest doesn't say 'grant windows capture'")
    }
  }
}
