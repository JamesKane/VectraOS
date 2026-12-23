// SPDX-License-Identifier: BSD-3-Clause

// The display class's protocol (D120, after todhchai's): a display's
// driver host serves `Display`, its outputs (a scanout each), images it
// can show (Memory the driver makes for its device to read: 32-bit pixels,
// 0x00RRGGBB little endian), which image each output shows, and the flush of an
// image's damage to the screen. The compositor is its client: Radharc
// composes into an image an output and flushes the damage each frame.
// Version 2: an output's refresh, and `outputsChanged` when a connector
// comes or goes or a mode changes. Version 3 (D146): `present`, which
// shows an image with its damage in one go, so a client drawing into one
// image while another is on the screen never tears. Version 4 (D146): an
// output's modes, and one set. Version 5 (D214): when an output's last
// frame latched. Version 6: `makeImage`, in `attach`'s place: only a
// device's driver can make memory its device reads (contiguous where nothing
// translates its addresses, uncached where it doesn't see the CPUs' caches).

import IPC
import Node

@IPCLibrary(id: "todhchai.display.device", version: 6)
public enum DisplayDeviceIPC {
  public enum DisplayError: Int32, IPCErrorCode, Sendable {
    case invalid = 1
    case notFound
    case unavailable
  }

  public struct Area: Equatable, Sendable {
    public var x: UInt32
    public var y: UInt32
    public var width: UInt32
    public var height: UInt32
    public init(x: UInt32, y: UInt32, width: UInt32, height: UInt32) {
      self.x = x
      self.y = y
      self.width = width
      self.height = height
    }
  }

  /// An output: its size now, whether it is enabled, and its mode's
  /// refresh (millihertz; 0 if the device doesn't say).
  public struct Output: Equatable, Sendable {
    public var id: UInt32
    public var width: UInt32
    public var height: UInt32
    public var enabled: Bool
    public var refresh: UInt32
    public init(id: UInt32, width: UInt32, height: UInt32, enabled: Bool, refresh: UInt32 = 0) {
      self.id = id
      self.width = width
      self.height = height
      self.enabled = enabled
      self.refresh = refresh
    }
  }

  /// A mode an output can run: its size, its refresh (millihertz) and its
  /// pixel clock (kHz).
  public struct Mode: Equatable, Sendable {
    public var width: UInt32
    public var height: UInt32
    public var refresh: UInt32
    public var clock: UInt32
    public init(width: UInt32, height: UInt32, refresh: UInt32, clock: UInt32) {
      self.width = width
      self.height = height
      self.refresh = refresh
      self.clock = clock
    }
  }

  /// An image the driver made: its number, the Memory of its pixels, and the
  /// bytes from one row to the next (a multiple of 64, at least four a pixel).
  /// The Memory may be mapped, read, written and given on; it lives until its
  /// last handle and mapping go, however soon the image does.
  public struct Image: ~Copyable {
    public var id: UInt32
    public var memory: Handle
    public var rowBytes: UInt32
    public init(id: UInt32, memory: consuming Handle, rowBytes: UInt32) {
      self.id = id
      self.memory = memory
      self.rowBytes = rowBytes
    }
    /// Its Memory (a field of another module's ~Copyable struct can't be
    /// consumed alone).
    public consuming func takeMemory() -> Handle { memory }
  }

  public protocol Display {
    func outputs() -> [Output]
    /// The output's EDID, if the device has one (empty otherwise).
    func edid(output: UInt32) throws(DisplayError) -> [UInt8]
    /// Always `unavailable`: `makeImage` makes an image.
    func attach(vmo: consuming Handle, width: UInt32, height: UInt32) throws(DisplayError) -> UInt32
    /// The image is let go, once the device no longer reads it; one that is
    /// shown is taken off its output first.
    func detach(image: UInt32)
    /// The output shows the image (0: what it showed before any image,
    /// nothing or firmware's buffer). The first connection to `show`,
    /// `present` or `setMode` holds the output until it closes; another's
    /// fail, `unavailable`.
    func show(output: UInt32, image: UInt32) throws(DisplayError)
    /// The image's `damage` goes to the screen, when the call returns.
    func flush(image: UInt32, damage: [Area]) throws(DisplayError)
    /// The output shows the image, with `damage` all its client wrote in
    /// it since it was last on the screen (nothing else changed), from the
    /// frame the call returns in: one latch.
    @since(3) func present(output: UInt32, image: UInt32, damage: [Area]) throws(DisplayError)
    /// A connector came or went, or a mode changed: ask `outputs` again.
    @since(2) @event func outputsChanged()
    /// The modes the output can run, the monitor's preferred first; the
    /// one it runs among them.
    @since(4) func modes(output: UInt32) throws(DisplayError) -> [Mode]
    /// The output runs `mode`, one of `modes`'s: from the call's return,
    /// with `outputsChanged` told. An image shown keeps its size, shown
    /// from the top left over black where the two differ.
    @since(4) func setMode(output: UInt32, mode: Mode) throws(DisplayError)
    /// When the output's last flush or present latched, on the monotonic
    /// clock, in nanoseconds: the vblank the call waited for. 0 where the
    /// device can't say.
    @since(5) func latched(output: UInt32) throws(DisplayError) -> Int64
    /// An image of `width` × `height` pixels, zeroed, made as the device reads
    /// it. `invalid`: a zero size, or one past the device's. `unavailable`: no
    /// memory for it, or the connection has six already. The image is this
    /// connection's: another's `detach` of it does nothing, and another's
    /// `flush`, `show` and `present` of it fail, `notFound`.
    @since(6) func makeImage(width: UInt32, height: UInt32) throws(DisplayError) -> Image
  }
}
