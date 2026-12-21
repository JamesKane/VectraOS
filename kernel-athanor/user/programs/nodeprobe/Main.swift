import IPC
import Node
@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) { Process.exit(code: 0) }
