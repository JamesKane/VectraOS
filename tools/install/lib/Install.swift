// SPDX-License-Identifier: BSD-3-Clause

// vx install's pure parts (vx-install(1)): what names an app may have,
// the manifest it is given, the rc commands a cpu session runs on the
// node, and the reading of the launcher's files and the log that come back.
// The session itself is tools/vx/InstallCommand.swift's.

public enum Install {
  /// A name that is one path component of `apps/` and one word of rc and of
  /// the launcher's ctl: letters, digits, `.`, `_` and `-`, not starting
  /// with `.`.
  public static func validName(_ name: String) -> Bool {
    guard let first = name.utf8.first, first != UInt8(ascii: "."), name.utf8.count <= 64 else { return false }
    return name.utf8.allSatisfy {
      ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
        || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-")
    }
  }

  /// An argument the launcher's ctl can carry: `start` splits at spaces and
  /// tabs with no quoting, and a line ends at a newline.
  public static func validArgument(_ word: String) -> Bool {
    !word.isEmpty && word.utf8.allSatisfy { $0 > 0x20 && $0 != 0x7F && $0 != UInt8(ascii: "'") }
  }

  /// The manifest an app gets when none is given and the volume has none:
  /// an app of that name running that program, with nothing granted.
  public static func defaultManifest(name: String, program: String) -> String {
    "service \(name)\nprogram \(program)\napp \(name)\n"
  }

  /// Why `text` can't be the manifest of app `name` whose program file is
  /// `program` (the launcher checks the rest, launcher(8)), or nil.
  public static func manifestProblem(_ text: String, name: String, program: String) -> String? {
    var service: String?, prog: String?, app = false
    for raw in text.split(whereSeparator: \.isNewline) {
      var line = Substring(raw)
      if let hash = line.firstIndex(of: "#") { line = line[..<hash] }
      let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
      guard let head = words.first else { continue }
      switch head {
      case "service": service = words.dropFirst().first.map(String.init)
      case "program": prog = words.dropFirst().first.map(String.init)
      case "app": app = true
      default: break
      }
    }
    if service != name { return "its `service` is \(service.map { "`\($0)`" } ?? "missing"), not `\(name)`" }
    if prog != program { return "its `program` is \(prog.map { "`\($0)`" } ?? "missing"), not `\(program)`" }
    if !app { return "it has no `app` line" }
    if let icon = iconFile(text), !validName(icon) || icon == program || icon == "manifest" || icon == "bin" {
      return "its `icon` file `\(icon)` isn't a plain file name for the app's directory"
    }
    return nil
  }

  /// The icon file a manifest names (`icon FILE`), or nil: the file is copied to the app's directory beside the
  /// manifest, which is where the launcher lists it from (manifest(6)).
  public static func iconFile(_ manifest: String) -> String? {
    for raw in manifest.split(whereSeparator: \.isNewline) {
      var line = Substring(raw)
      if let hash = line.firstIndex(of: "#") { line = line[..<hash] }
      let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
      if words.first == "icon", words.count == 2 { return String(words[1]) }
    }
    return nil
  }

  /// One line of the launcher's `apps`: service, name, `running` or
  /// `stopped`, kind (and, after an empty field, the icon file's path).
  public struct AppLine: Equatable {
    public var service: String, name: String, running: Bool, kind: String
    public init(service: String, name: String, running: Bool, kind: String) {
      self.service = service
      self.name = name
      self.running = running
      self.kind = kind
    }
  }

  public static func parseApps(_ text: String) -> [AppLine] {
    text.split(whereSeparator: \.isNewline).compactMap { line in
      let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
      guard f.count == 4 || f.count == 6 else { return nil }
      return AppLine(service: f[0], name: f[1], running: f[2] == "running", kind: f[3])
    }
  }

  /// A service's line of the launcher's `status`: `<name> <state> restarts
  /// <n> [pushed|volume]`, the state one word, `not started`, or `exited
  /// <code>`.
  public struct Status: Equatable {
    public var state: String, restarts: Int, volume: Bool
    /// The line, as the launcher wrote it.
    public var line: String
    public init(state: String, restarts: Int, volume: Bool, line: String) {
      self.state = state
      self.restarts = restarts
      self.volume = volume
      self.line = line
    }
    /// Alive: started and not ended.
    public var live: Bool { state == "running" || state == "starting" }
  }

  /// The launcher refused the app's start for the libraries it was linked
  /// against (launcher(8), D202): its state says `rebuild needed: ...`.
  public static func needsRebuild(_ s: Status) -> Bool { s.state.hasPrefix("rebuild needed") }

  public static func status(of name: String, in text: String) -> Status? {
    for raw in text.split(whereSeparator: \.isNewline) {
      let line = String(raw.filter { $0 != "\r" })
      let words = line.split(separator: " ").map(String.init)
      guard words.first == name, let at = words.firstIndex(of: "restarts"), at >= 2 else { continue }
      let restarts = at + 1 < words.count ? Int(words[at + 1]) ?? 0 : 0
      return Status(state: words[1..<at].joined(separator: " "), restarts: restarts,
                    volume: words.last == "volume", line: line)
    }
    return nil
  }

  /// The rc command that puts the program, and the manifest if there is
  /// one, in `apps/<name>/` of the node's volume and marks the program
  /// (launcher(8)); the files are in the session's `/mnt/term/root`.
  public static func putCommand(name: String, program: String, manifest: Bool, icon: String? = nil, grants: Bool = false) -> String {
    let dir = "/data/apps/\(name)"
    var steps = ["mkdir -p \(dir)/bin",
                 "cp /mnt/term/root/\(program) \(dir)/bin/\(program)"]
    if manifest { steps.append("cp /mnt/term/root/manifest \(dir)/manifest") }
    if let icon { steps.append("cp /mnt/term/root/\(icon) \(dir)/\(icon)") }
    if grants { steps.append("cp /mnt/term/root/grants \(dir)/grants") }
    steps.append("attr \(dir)/bin/\(program) Program:Executable true")
    return steps.joined(separator: " && ")
  }

  /// The rc command that puts a hot image, `name` in the session's
  /// `/mnt/term/root`, at `to`: copied beside it under another name, then
  /// renamed over (hotreload(2)). An app of the volume (`/data/apps/...`,
  /// D195) is offered images by the launcher only if they are marked
  /// `Program:Executable`, so the new build is marked before it is renamed
  /// in, and its directory is made if it isn't there.
  public static func reloadCommand(name: String, to: String) -> String {
    let app = to.hasPrefix("/data/apps/")
    let directory = String(to[..<(to.lastIndex(of: "/") ?? to.endIndex)])
    return (app ? "mkdir -p \(directory) && " : "") + "cp /mnt/term/root/\(name) \(to).new"
      + (app ? " && attr \(to).new Program:Executable true" : "") + " && mv \(to).new \(to)"
  }

  /// A line for the launcher's ctl.
  public static func ctl(_ line: String) -> String { "echo \(line) >/svc/launcher/ctl" }

  /// The log's time of its last record, `[sssss.mmm]`, in ms, or -1 for none.
  public static func lastTime(_ log: String) -> Int {
    var last = -1
    for line in log.split(whereSeparator: \.isNewline) {
      if let t = time(of: line), t > last { last = t }
    }
    return last
  }

  /// The log's records after time `t` (ms), as the console shows them, without
  /// the cpu server's lines for the sessions that read it.
  public static func lines(after t: Int, in log: String) -> [String] {
    log.split(whereSeparator: \.isNewline).compactMap { line in
      guard let at = time(of: line), at > t, !line.contains("> cpu: session ") else { return nil }
      return String(line.filter { $0 != "\r" })
    }
  }

  static func time(of line: Substring) -> Int? {
    guard line.first == "[", let close = line.firstIndex(of: "]") else { return nil }
    let parts = line[line.index(after: line.startIndex)..<close].split(separator: ".")
    guard parts.count == 2,
      let s = Int(parts[0].filter { $0 != " " }), let ms = Int(parts[1].filter { $0 != " " })
    else { return nil }
    return s * 1000 + ms
  }
}
