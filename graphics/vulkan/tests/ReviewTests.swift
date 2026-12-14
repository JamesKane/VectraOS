// SPDX-License-Identifier: BSD-3-Clause

// Component review, graphics batch 2: checks of the loader's generated dispatch.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Testing
import VulkanGen

/// The extensions our drivers list: the layer's (drivers/core/lib/Instance.swift `extensions(of:)`, Presentation.swift
/// `instanceExtensions`, without our own VK_VECTRA_window_surface) and Venus's (venus/driver/Driver.swift).
private let advertised = [
  "VK_KHR_surface", "VK_EXT_headless_surface", "VK_EXT_descriptor_buffer", "VK_KHR_swapchain", "VK_EXT_private_data",
  "VK_EXT_custom_border_color", "VK_EXT_extended_dynamic_state", "VK_EXT_extended_dynamic_state2",
  "VK_EXT_extended_dynamic_state3", "VK_KHR_global_priority", "VK_EXT_global_priority", "VK_FUCHSIA_external_memory",
]

private func loaderOutput() throws -> (VulkanRegistry, String) {
  let registry = try VulkanRegistry(try String(contentsOfFile: "\(root)/data/vulkan/vk.xml", encoding: .utf8))
  let header = try CHeaderGenerator(registry, loinnirSelection)
  return (registry, try LoaderGenerator(header).generate(source: "vk.xml"))
}

/// Passes today: nothing else checks that the loader's generated file is in step with vk.xml.
@Test func theLoadersDispatchIsInStepWithVkXML() throws {
  let (_, text) = try loaderOutput()
  #expect(text == (try String(contentsOfFile: "\(root)/graphics/vulkan/loader/generated/Dispatch.swift", encoding: .utf8)))
}

/// FAILS (review finding 1): the loader has no entry for VK_EXT_private_data's four commands, so a program that enables
/// the extension the layer lists gets NULL from vkGetDeviceProcAddr for each.
@Test func theLoaderHasEveryCommandOfTheExtensionsOurDriversList() throws {
  let (registry, text) = try loaderOutput()
  var missing: [String] = []
  for name in advertised {
    let e = try #require(registry.extensions[name], "\(name) is not in vk.xml")
    for req in e.elements("require") where VulkanRegistry.forVulkan(req) {
      for c in req.elements("command") {
        guard let command = c.attribute("name") else { continue }
        if !text.contains("(\"\(command)\", ") { missing.append("\(name): \(command)") }
      }
    }
  }
  #expect(missing.isEmpty, "\(missing)")
}
