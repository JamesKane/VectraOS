// [BM] update (update(8)): the installed system's files replaced on its ESP, which fatfs serves at /mnt/esp; Update.swift is the work.
import FDIO
import Node
import Sys

@main struct UpdateProgram {
  static func main() {
    do throws(Failure) { try Update.run(Array(Startup.current.args.dropFirst()), Namespace.process ?? Namespace()) } catch {
      say("FAILED: " + error.text)
      Process.exit(code: 1)
    }
    Process.exit(code: 0)
  }
}
