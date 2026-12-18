// [BM] radharc: the compositor (services/radharc), being ported: this stub links the library so its build can be measured.
import Radharc
import Sys

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    Process.exit(0)
}
