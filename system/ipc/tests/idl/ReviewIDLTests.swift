// SPDX-License-Identifier: BSD-3-Clause

// Checks from the component review of system/ipc (wave 5 of docs/review.md).

import IDL
import IPCModel
import Testing

/// A method's own error codes are part of its wire contract: a client built
/// against the recorded baseline reads code 1 as one thing, so renumbering
/// or removing a case breaks it, as changing a struct does.
@Test func errorCodesAreInTheBaseline() throws {
  let types = "enum E: Int32, IPCErrorCode { case a = 1, b }"
  let old = try baseline("func f() throws(E)", version: 1, types: types)
  for changed in [
    types.replacing("case a = 1, b", with: "case a = 2, b"),  // renumbered
    types.replacing("case a = 1, b", with: "case b = 2"),  // removed, the other kept
    types.replacing("case a = 1, b", with: "case b = 1, a"),  // swapped
  ] {
    let problems = compatibility(old: old, new: try baseline("func f() throws(E)", version: 1, types: changed))
    #expect(!problems.isEmpty, "\(changed): a client's error code now means something else, and nothing says so")
  }
}

/// A decoder is recursive over the types, so a type that holds itself makes
/// the depth of the recursion the peer's choice: from a 64 KiB message, a
/// thousand levels or more, on a user stack. The model refuses such a
/// library (or the decoders cap their depth).
@Test func aTypeThatHoldsItselfIsRefused() {
  let bodies: [(types: String, name: String)] = [
    ("enum Tree { case leaf\ncase node([Tree]) }", "Tree"),
    ("enum Tree { case leaf\ncase node(Box) }\nstruct Box { var inner: Tree? }", "Tree"),
    ("struct Dir { var children: [Dir] }", "Dir"),
  ]
  for (types, name) in bodies {
    let source = "@IPCLibrary(id: \"t\", version: 1)\nenum L {\n\(types)\nprotocol P { func f(_ t: \(name)) }\n}"
    var refused = false
    do throws(IDLError) { _ = try scan([("L.swift", source)]) } catch { refused = true }
    #expect(refused, "accepted: \(types)")
  }
}
