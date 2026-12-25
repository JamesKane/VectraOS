// SPDX-License-Identifier: BSD-3-Clause

// What feeds a window (M6j part 3e): a thread that reads a folder's watch
// or a query's live changes and delivers them to its window, then wakes
// the loop. It owns its own Volume (its own channel to the volume: a
// channel can't be shared or duplicated), and waits on a port of its own
// for its channel's changes (key 1) or the window's word (key 2): stop,
// or run a query anew. Waiting costs nothing: no wakeups while nothing
// changes.

import Fs
import Node
import Sys
import Tracker

/// A watch, to hand to a thread.
final class WatchBox: @unchecked Sendable {
  var watch: Volume.Watch?
  init(_ w: consuming Volume.Watch) { watch = consume w }
  func take() -> Volume.Watch? { watch.take() }
}

/// A value handed to one thread, which then owns it.
public final class Handed<T>: @unchecked Sendable {
  var value: T?
  public init(_ v: T) { value = v }
  public func take() -> T? {
    defer { value = nil }
    return value
  }
}

public final class Feed: Sendable {
  let stopping = Locked<Bool>(false)
  /// A query's text to run and its generation (the latest asked).
  let wanted = Locked<(text: String, generation: UInt64)?>(nil)
  /// How long the thread waits on its channel before it looks at what the window asked, nanoseconds.
  static let poll: UInt64 = 100_000_000

  init() throws(Status) {}

  /// Waits for the channel's changes, or the poll's end.
  static func wait(_ h: borrowing Handle) {
#if hasFeature(Embedded)
    _ = try? Signal.wait(h, mask: 1, deadline: UInt64(Clock.monotonic()) + poll)
#else
    _ = try? h.wait(for: Signals.readable | Signals.peerClosed, deadline: Clock.monotonic() + Int64(poll))
#endif
  }

  /// What a feed that can't watch its folder fails with.
  static var refused: Status {
#if hasFeature(Embedded)
    .invalid
#else
    .invalidArgs
#endif
  }

  /// Stops the thread (its channel closes with it).
  public func stop() { stopping.withLock { $0 = true } }

  /// A query's text to run (again), its changes tagged `generation`.
  public func run(_ text: String, generation: UInt64) {
    wanted.withLock { $0 = (text, generation) }
  }

  /// A folder's feed: `volume`'s watch on `path`, into `window`.
  public static func folder(_ path: String, volume: Volume, window: FolderWindow,
                            wake: @escaping @Sendable () -> Void) throws(Status) -> Feed
  {
    let feed = try Feed()
    // Watching from now (before the thread runs: a change made meanwhile
    // would be missed), the watch handed to the thread with its volume.
    guard let watch = try? volume.watch(path) else { throw refused }
    let handed = Handed((volume, WatchBox(watch))), shown = Handed(window)
    _ = try Thread.spawn {
      guard let (v, box) = handed.take(), var watch = box.take(), let window = shown.take() else { return }
      _ = v
      while !feed.stopping.withLock({ $0 }) {
        watch.withChannel { h in Feed.wait(h) }
        let changes = watch.changes()
        if !changes.isEmpty {
          window.deliver(changes)
          wake()
        }
      }
    }
    return feed
  }

  /// A query's feed: `volume`'s live query of what `run` asks, into
  /// `window`, each run's changes under its generation.
  public static func query(volume: Volume, window: QueryWindow, wake: @escaping @Sendable () -> Void) throws(Status)
    -> Feed
  {
    let feed = try Feed()
    let handed = Handed(volume), shown = Handed(window)
    _ = try Thread.spawn {
      guard let v = handed.take(), let window = shown.take() else { return }
      var generation: UInt64 = 0
      var live: Volume.LiveQuery? = nil
      while !feed.stopping.withLock({ $0 }) {
        // A new run asked: the old live query goes (its channel closes).
        if let w = feed.wanted.withLock({ $0 }), w.generation != generation {
          generation = w.generation
          live = nil
          do throws(TrackerError) {
            live = try v.live(w.text)
          } catch {
            window.failed(error, generation: generation)
            wake()
          }
        }
        guard var l = live.take() else {
          sleep(until: Clock.monotonic() + Int64(Feed.poll))
          continue
        }
        l.withChannel { h in Feed.wait(h) }
        let changes = l.changes()
        live = consume l
        if !changes.isEmpty {
          window.deliver(changes, generation: generation)
          wake()
        }
      }
    }
    return feed
  }
}
