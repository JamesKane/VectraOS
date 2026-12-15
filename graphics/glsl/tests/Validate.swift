// SPDX-License-Identifier: BSD-3-Clause

// spirv-val over the modules the front end makes: a module the validator refuses is a bug in the code generator, which the
// layer's lowering might happen to take. Host tools may not be there (the suite runs on a Mac and on Linux, and spirv-val
// is SPIRV-Tools', a host tool only): without it the check is skipped, and says so once.

import Foundation
@testable import GLSL
import Testing

enum SPIRVValidator {
  /// The spirv-val to run: $SPIRV_VAL, then the PATH, Homebrew's and the system's directories, then the repository's
  /// toolchain (.cache/toolchain, if it holds one).
  static let path: String? = {
    var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
    var candidates: [String] = []
    if let e = ProcessInfo.processInfo.environment["SPIRV_VAL"] { candidates.append(e) }
    candidates += dirs.map { $0 + "/spirv-val" }
    var dir = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 {
      dir.deleteLastPathComponent()
      candidates.append(dir.appendingPathComponent(".cache/toolchain/bin/spirv-val").path)
    }
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
  }()

  /// Why the validation is skipped, or nil when it runs.
  static var skipReason: String? { path == nil ? "spirv-val is not on this machine (SPIRV_VAL, PATH, /opt/homebrew/bin, .cache/toolchain)" : nil }

  nonisolated(unsafe) private static var said = false

  /// The validator's complaint about the module, or nil when it is valid (or there is no validator).
  static func complaint(_ words: [UInt32], _ what: String) -> String? {
    guard let exe = path else {
      if !said {
        said = true
        print("note: SPIR-V validation skipped: \(skipReason!)")
      }
      return nil
    }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("glsl-\(ProcessInfo.processInfo.processIdentifier)-\(UInt32.random(in: 0...UInt32.max)).spv")
    var bytes: [UInt8] = []
    bytes.reserveCapacity(words.count * 4)
    for w in words { bytes += [UInt8(w & 255), UInt8((w >> 8) & 255), UInt8((w >> 16) & 255), UInt8(w >> 24)] }
    guard (try? Data(bytes).write(to: file)) != nil else { return "could not write \(file.path)" }
    defer { try? FileManager.default.removeItem(at: file) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = ["--target-env", "vulkan1.0", file.path]
    let out = Pipe()
    p.standardError = out
    p.standardOutput = out
    do { try p.run() } catch { return "could not run \(exe): \(error)" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus == 0 { return nil }
    return "\(what): spirv-val: " + String(decoding: data, as: UTF8.self)
  }
}

/// Records an issue for each stage's module that spirv-val refuses.
func validateModules(_ p: GLSLProgram, sourceLocation: Testing.SourceLocation = #_sourceLocation) {
  for (what, words) in [("vertex", p.vertexSPIRV), ("fragment", p.fragmentSPIRV)] {
    if let c = SPIRVValidator.complaint(words, what) { Issue.record(Comment(rawValue: c), sourceLocation: sourceLocation) }
  }
}
