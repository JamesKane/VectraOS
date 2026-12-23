// SPDX-License-Identifier: BSD-3-Clause

// The machine's capability (launcher(8), reboot(8)): a manifest that says
// `machine` gets the launcher's second tree at /svc/machine, whose `ctl`
// takes `reboot` and `poweroff` (and what the backing adds: Athanor's warm
// boot, native/Power.swift). Holding it is the right to ask; the
// launcher's own tree (`kill`, `restart`, `start`) doesn't carry it.
//
// A request is the launcher's stop without the end: each running service's
// `shutdown` line is written, the last started first and each waited for
// (fs commits its volume; devmgr quiesces the devices, while every service
// still runs), and then the backing's PowerSwitch asks for the reset.

import Directives
import IPC
import Node

extension Launcher {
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
            guard PowerSwitch.present(self) else { throw .notFound }
            if let run = machineCommand(words) {
              _ = try? Worker(run)
              continue
            }
            guard words.count == 1, let command = Self.powerCommand(words[0]) else { throw .invalid }
            // Off this thread: the request ends with the machine.
            _ = try? Worker { [self] in
              do throws(LaunchError) { try powerDown(command) } catch { log?("\(command) failed: \(error.description)") }
            }
          }
        })
      ] + machineNodes(tree)
      let thread = try Worker { _ = try? dispatcher.run() }
      locked { machine = (dispatcher, tree, nodes, thread) }
    }
    guard let serving = locked({ machine?.dispatcher }) else { throw .badHandle }
    let ends = try serving.pair()
    try tree.serve(ends.b)
    return ends.a
  }

  /// `reboot` or `poweroff`, as PowerSwitch takes them.
  static func powerCommand(_ word: String) -> String? {
    if NodeIPC.same(word, "reboot") { return "reboot" }
    if NodeIPC.same(word, "poweroff") { return "poweroff" }
    return nil
  }

  /// Tells the services, then restarts (`reboot`) or powers off
  /// (`poweroff`) the machine; returns only if the machine refused, or
  /// one was asked already. A restart is refused where a device may not have
  /// stopped, such as a GPU whose firmware a reset doesn't reach.
  public func powerDown(_ word: String) throws(LaunchError) {
    guard let command = Self.powerCommand(word) else { throw LaunchError("no command '\(word)'") }
    let first = locked { () -> Bool in
      defer { machineAsked = true }
      return !machineAsked
    }
    guard first else { return }
    do throws(LaunchError) {
      // Refused before any service is told: with nothing to take it, a
      // request that ends in a refusal would have quiesced and committed for nothing.
      let power = try PowerSwitch(self, command)
      log?("\(command): telling the services")
      let untaken = announceShutdown()
      for name in untaken { log?("\(command): \(name) didn't take its shutdown line") }
      // Off, no next system finds a device at work; after a restart it might.
      if NodeIPC.same(command, "reboot"), let why = unquiet(untaken) {
        throw LaunchError("\(why): one may run on in the next system's memory; turn the power off")
      }
      try power.fire(command)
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
    m.thread.join()
    m.dispatcher.removeAll()
    locked { machine = nil }
  }
}
