// SPDX-License-Identifier: BSD-3-Clause

// A bind's mapping where the tables of an earlier, smaller one are left.
// The builder keeps an emptied table, and a 2 MiB block can't go where one
// is.

#if canImport(PageTables)
  import PageTables
#endif

extension FormattedPageTableBuilder {
  /// `map`, 2 MiB at a time: where a block can't go because a table is
  /// there, its pages are mapped into the table. A page already mapped is
  /// still an overlap.
  public mutating func mapOver(virt: UInt64, phys: UInt64, size: UInt64, _ a: MapAttributes) throws(MapError) {
    let window: UInt64 = 2 << 20
    let page: UInt64 = 4096
    var done: UInt64 = 0
    while done < size {
      let v = virt + done
      let n = min(window - v % window, size - done)
      do throws(MapError) {
        try map(virt: v, phys: phys + done, size: n, a)
      } catch {
        guard case .overlap = error, n == window else { throw error }
        var at: UInt64 = 0
        while at < n {
          try map(virt: v + at, phys: phys + done + at, size: page, a)
          at += page
        }
      }
      done += n
    }
  }
}
