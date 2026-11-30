// SPDX-License-Identifier: BSD-3-Clause

// iconsgen: the storyboard's icons as UICore's table, or one icon as an icon file (ui/icons/gen).
//
//   .build/debug/iconsgen ui/core/lib/generated/IconSheet.swift docs/design/shell-storyboard.html
//   .build/debug/iconsgen --icon NAME OUTPUT.icon SHEET

import Foundation
import IconGen

let args = CommandLine.arguments
let usage = "usage: iconsgen OUTPUT.swift docs/design/shell-storyboard.html\n       iconsgen --icon NAME OUTPUT.icon SHEET\n"
guard args.count == 3 || (args.count == 5 && args[1] == "--icon") else {
  FileHandle.standardError.write(Data(usage.utf8))
  exit(2)
}
do {
  if args.count == 5 {
    let icons = try readIcons(storyboard: String(contentsOfFile: args[4], encoding: .utf8))
    guard let icon = icons.first(where: { $0.name == args[2] }) else {
      FileHandle.standardError.write(Data("iconsgen: no icon '\(args[2])' in \(args[4])\n".utf8))
      exit(1)
    }
    try iconFile(icon).write(toFile: args[3], atomically: true, encoding: .utf8)
    print("iconsgen: \(icon.name), \(icon.elements.count) elements")
  } else {
    let icons = try readIcons(storyboard: String(contentsOfFile: args[2], encoding: .utf8))
    try swiftTable(icons).write(toFile: args[1], atomically: true, encoding: .utf8)
    print("iconsgen: \(icons.count) icons, \(icons.reduce(0) { $0 + $1.elements.count }) elements")
  }
} catch {
  FileHandle.standardError.write(Data("iconsgen: \(error)\n".utf8))
  exit(1)
}
