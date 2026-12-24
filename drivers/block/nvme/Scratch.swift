// SPDX-License-Identifier: BSD-3-Clause

/// Whether this build of the driver may write QEMU's scratch disk
/// (lib/Writable.swift says which that is). The driver of every image
/// writes no disk; scratch/Scratch.swift is the one test image's.
let writesScratch = false
