// SPDX-License-Identifier: BSD-3-Clause

// One connection to a display's driver host (`DisplayDeviceIPC.Display`).
// Its images are its own, at most six at once: only it detaches, flushes or shows them. The
// first connection to show, present or set a mode on an output holds that
// output until it closes, and the others' calls that would change it are
// refused; what only reads is open to all. Closing it detaches its images,
// which the engine lets go of before they are unpinned, and frees its
// outputs.

import IPC

/// A display's driver: what every connection's session calls.
public protocol DisplayEngine: AnyObject, DisplayDeviceIPC.DisplayHandler {
  var holders: Holders { get set }
}

extension DisplayEngine {
  /// Never called: the session answers it.
  public func attach(vmo: consuming Handle, width: UInt32, height: UInt32) throws(DisplayDeviceIPC.DisplayError) -> UInt32 {
    throw .unavailable
  }
}

/// The bytes from one row of an image `width` pixels wide to the next: a
/// multiple of 64, which every GPU that draws into it or samples it reads.
public func imageRowBytes(width: UInt32) -> UInt32 { (width * 4 + 63) & ~63 }

public final class DisplaySession<Engine: DisplayEngine>: DisplayDeviceIPC.DisplayHandler {
  public private(set) var engine: Engine
  public let client: UInt32
  var images: [UInt32] = []
  let closing: (UInt32) -> Void

  /// `closing` runs once the connection has closed and its images are
  /// detached, told the client's number.
  public init(_ engine: Engine, closing: @escaping (UInt32) -> Void = { _ in }) {
    self.engine = engine
    client = engine.holders.newClient()
    self.closing = closing
  }

  deinit {
    for image in images { engine.detach(image: image) }
    engine.holders.release(client)
    closing(client)
  }

  func claim(_ output: UInt32) throws(DisplayDeviceIPC.DisplayError) {
    guard output < UInt32(engine.holders.count) else { throw .notFound }
    guard engine.holders.claim(Int(output), client) else { throw .unavailable }
  }

  func own(_ image: UInt32) throws(DisplayDeviceIPC.DisplayError) {
    guard images.contains(image) else { throw .notFound }
  }

  public func outputs() -> [DisplayDeviceIPC.Output] { engine.outputs() }

  public func edid(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> [UInt8] { try engine.edid(output: output) }

  public func modes(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> [DisplayDeviceIPC.Mode] {
    try engine.modes(output: output)
  }

  public func latched(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> Int64 {
    try engine.latched(output: output)
  }

  /// No driver takes a client's memory.
  public func attach(vmo: consuming Handle, width: UInt32, height: UInt32) throws(DisplayDeviceIPC.DisplayError) -> UInt32 {
    throw .unavailable
  }

  /// The images a connection may have at once: two an output for three
  /// outputs, or for one with what a frame handed over and a resize add.
  static var imageLimit: Int { 6 }

  public func makeImage(width: UInt32, height: UInt32) throws(DisplayDeviceIPC.DisplayError) -> DisplayDeviceIPC.Image {
    guard width > 0, height > 0 else { throw .invalid }
    guard images.count < Self.imageLimit else { throw .unavailable }
    let made = try engine.makeImage(width: width, height: height)
    images.append(made.id)
    return made
  }

  public func detach(image: UInt32) {
    guard let i = images.firstIndex(of: image) else { return }
    images.remove(at: i)
    engine.detach(image: image)
  }

  public func setMode(output: UInt32, mode: DisplayDeviceIPC.Mode) throws(DisplayDeviceIPC.DisplayError) {
    try claim(output)
    try engine.setMode(output: output, mode: mode)
  }

  public func show(output: UInt32, image: UInt32) throws(DisplayDeviceIPC.DisplayError) {
    try claim(output)
    if image != 0 { try own(image) }
    try engine.show(output: output, image: image)
  }

  public func flush(image: UInt32, damage: [DisplayDeviceIPC.Area]) throws(DisplayDeviceIPC.DisplayError) {
    try own(image)
    try engine.flush(image: image, damage: damage)
  }

  public func present(output: UInt32, image: UInt32, damage: [DisplayDeviceIPC.Area]) throws(DisplayDeviceIPC.DisplayError) {
    try claim(output)
    try own(image)
    try engine.present(output: output, image: image, damage: damage)
  }
}
