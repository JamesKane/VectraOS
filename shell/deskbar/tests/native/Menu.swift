// SPDX-License-Identifier: BSD-3-Clause

// Deskbar's menu as its tests see it: its status' lines, its popups in Radharc's, and whether the pixels composed over
// its rows show anything (deskbar-test here; menutest, user/test/swift/MenuTest.swift, on a board's GPU).

import Node
import Sys

/// Deskbar's status lines.
func status(_ ns: Namespace) -> [String] {
  (ns.readText("/svc/deskbar/status") ?? "").split(separator: "\n").map(String.init)
}

/// A status line's numbers after `word` (and any words between).
func numbers(_ ns: Namespace, _ word: String) -> [Int] {
  (status(ns).first { $0.hasPrefix(word + " ") } ?? "").split(separator: " ").compactMap { Int($0) }
}

/// Radharc's popups, a line each (`popup <owner> <x> <y> <w> <h>`, bottom to top): the places of a menu's levels.
func popups(_ ns: Namespace) -> [[Int]] {
  (ns.readText("/svc/windows/status") ?? "").split(separator: "\n").filter { $0.hasPrefix("popup ") }
    .map { $0.split(separator: " ").dropFirst().compactMap { Int($0) } }
}

/// Whether every row of the open menu shows something in its popup: the pixels composed over each row, not all of one colour.
/// The rows that show nothing, or nil where the menu, its rows or its one popup is not there.
func emptyRows(_ ns: Namespace) -> [String]? {
  let rows = status(ns).filter { $0.hasPrefix("item ") }
  guard !rows.isEmpty, !popups(ns).isEmpty else { return nil }
  var empty: [String] = []
  for r in rows {
    let n = r.split(separator: " ", maxSplits: 5).dropFirst().prefix(4).compactMap { Int($0) }
    guard n.count == 4, n[2] > 8, n[3] > 6, var p = try? ns.open("/svc/windows/pixel"),
      (try? p.writeText("\(n[0] + 4) \(n[1] + 2) \(n[2] - 8) \(n[3] - 4) \(min(n[2] - 8, 96)) \(min(n[3] - 4, 8))")) != nil,
      let text = try? p.readText()
    else { return nil }
    let colours = text.split(separator: "\n").dropFirst().map { Array($0.utf8) }
    guard let first = colours.first?.prefix(6) else { return nil }
    let ground = Array(first)
    var shown = false
    for line in colours {
      var i = 0
      while i + 6 <= line.count {
        for k in 0..<6 where line[i + k] != ground[k] { shown = true }
        i += 6
      }
    }
    if !shown { empty.append(r) }
  }
  return empty
}

