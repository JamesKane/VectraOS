// SPDX-License-Identifier: BSD-3-Clause

// The record of a program's libraries (linkmap(6), processargs.h), frozen.
// The starter writes it and the floor inside the program reads it, and a
// program on a volume may be older or newer than its starter: a field that
// moves without a new version is read as another. A change here is a new
// CROI_LINK_MAP_VERSION, which a floor that doesn't know it refuses.

import CroiAbi
import Testing

@Test func theLinkMapRecordIsVersionOne() {
  #expect(UInt64(CROI_LINK_MAP_MAGIC) == 0x0050_414d_4b4e_494c)  // "LINKMAP" and a NUL
  #expect(UInt64(CROI_LINK_MAP_VERSION) == 1)

  let header: [(PartialKeyPath<croi_link_map_t>, Int)] = [
    (\.magic, 0), (\.version, 8), (\.count, 16), (\.tls_align, 24), (\.tls_below, 32), (\.tls_above, 40),
  ]
  for (field, offset) in header { #expect(MemoryLayout<croi_link_map_t>.offset(of: field) == offset) }
  #expect(MemoryLayout<croi_link_map_t>.size == 48)
  #expect(MemoryLayout<croi_link_map_t>.alignment == 8)

  // Entries follow the header, one after another.
  let object: [(PartialKeyPath<croi_link_object_t>, Int)] = [
    (\.base, 0), (\.phdr, 8), (\.phnum, 16), (\.dynamic, 24), (\.name, 32), (\.tls_image, 40),
    (\.tls_file_size, 48), (\.tls_size, 56), (\.tls_offset, 64), (\.`init`, 72), (\.init_array, 80),
    (\.init_array_count, 88), (\.init_rank, 96),
  ]
  for (field, offset) in object { #expect(MemoryLayout<croi_link_object_t>.offset(of: field) == offset) }
  #expect(MemoryLayout<croi_link_object_t>.stride == 104)
  #expect(MemoryLayout<croi_link_object_t>.alignment == 8)
}
