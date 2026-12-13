// SPDX-License-Identifier: BSD-3-Clause

// The machine's capability (launcher(8), reboot(8)): a manifest that says
// `machine` gets the launcher's second tree at /svc/machine, whose `ctl`
// takes `reboot` and `poweroff`. Holding it is the right to ask; the
// launcher's own tree (`kill`, `restart`, `start`) doesn't carry it.
//
// A request is the launcher's stop without the end: each running service's
// `shutdown` line is written, the last started first and each waited for
// (fs commits its volume; devmgr quiesces the devices, while every service
// still runs), and then `reboot` or `poweroff` goes to devmgr's
// `dev/reboot`, the one place that resets or powers the machine off
// (PSCI, ACPI's S5). No service is killed first: what ends is a power cut
// after the volume is clean.

import Directives
import IPC
import Node

extension Launcher {
  /// The service whose `dev/reboot` takes the command.
  static let powerService = "devmgr"

  /// A new channel to the tree `machine` grants, made the first time.
  func machineChannel() throws(Status) -> Handle {
    let made = locked { () -> NodeTree? in machine?.tree }
    let tree: NodeTree
    if let made {
      tree = made
    } else {
      let dispatcher = try IPCDispatcher()
      tree = NodeTree(dispatcher: dispatcher)
      let nodes = [
        tree.text("ctl", read: { "" }, write: { [self] text throws(NodeError) in
          for line in Directives.lines(Array(text.utf8)) {
            let words = Directives.words(line)
            if words.isEmpty { continue }
            guard words.count == 1, let command = Self.powerCommand(words[0]) else { throw .invalid }
            guard service(Self.powerService) != nil else { throw .notFound }
            // Off this thread: the request ends with the machine.
            _ = try? Thread.spawn { [self] in
              do throws(LaunchError) { try powerDown(command) } catch { log?("\(command) failed: \(error.description)") }
            }.release()
          }
        })
      ]
      let thread = try Thread.spawn { try? dispatcher.run() }.release()
      locked { machine = (dispatcher, tree, nodes, thread) }
    }
    let ends = try Channel.create()
    try tree.serve(ends.b)
    return ends.a
  }

  /// `reboot` or `poweroff`, as devmgr's `dev/reboot` takes them.
  static func powerCommand(_ word: String) -> String? {
    if NodeIPC.same(word, "reboot") { return "reboot" }
    if NodeIPC.same(word, "poweroff") { return "poweroff" }
    return nil
  }

  /// Tells the services, then restarts (`reboot`) or powers off
  /// (`poweroff`) the machine; returns only if the machine refused, or
  /// one was asked already.
  public func powerDown(_ word: String) throws(LaunchError) {
    guard let command = Self.powerCommand(word) else { throw LaunchError("no command '\(word)'") }
    let first = locked { () -> Bool in
      defer { machineAsked = true }
      return !machineAsked
    }
    guard first else { return }
    do throws(LaunchError) {
      // Refused before any service is told: with no devmgr to take it, a
      // request that ends in a refusal would have quiesced and committed for nothing.
      var client = try open(Self.powerService)
      log?("\(command): telling the services")
      announceShutdown()
      do throws(NodeIPC.NodeClient.Failure) {
        try client.writeText(command + "\n", "dev/reboot")
      } catch {
        throw LaunchError("\(Self.powerService) refused \(command)")
      }
    } catch {
      locked { machineAsked = false }
      throw error
    }
  }

  /// `stop`'s: the machine tree's thread ends and its leaves go.
  func stopMachineTree() {
    guard let m = locked({ machine }) else { return }
    for n in m.nodes { m.tree.remove(n) }
    m.dispatcher.stop()
    try? Thread.join(Handle(raw: m.thread))
    m.dispatcher.removeAll()
    locked { machine = nil }
  }
}
