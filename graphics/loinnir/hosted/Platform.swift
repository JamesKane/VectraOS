// SPDX-License-Identifier: BSD-3-Clause

// Loinnir hosted (D121): the host's Vulkan, or ours through
// TODHCHAI_VULKAN_LIBRARY, with nothing to set up first. There is no
// hosted window here (D107: no hosted SDK in V5), so Loinnir's hosted use
// is offscreen: its tests. The core's Vulkan backend is the only one here.

import GPUCore
import GPUCoreVulkan

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

func loinnirPlatformSetup() {}

/// The device Loinnir draws with: the first discrete GPU, else the first one.
func loinnirOpenDevice() throws(GPUError) -> any GPUDevice { try VulkanDevice() }

/// The calling thread, as a number (Loinnir's debug check that an instance is used from one thread).
func loinnirThreadID() -> UInt { unsafe unsafeBitCast(pthread_self(), to: UInt.self) }

/// The size of the VMO behind a handle: nil here, where an import has no VMO to ask.
func loinnirVmoSize(_ vmo: UInt64) -> Int? { nil }
