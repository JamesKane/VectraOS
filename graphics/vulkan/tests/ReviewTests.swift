// SPDX-License-Identifier: BSD-3-Clause

// Checks of the loader's generated dispatch.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Testing
import VulkanGen

/// The device extensions Venus's driver lists (venus/driver/Driver.swift: `forwardedExtensions`, `clientExtensions`). The
/// layer's are checked from its own lists (drivers/core/tests/LoaderListTests.swift).
private let advertised = ["VK_EXT_custom_border_color", "VK_FUCHSIA_external_memory"]

private func loaderOutput() throws -> (VulkanRegistry, String) {
  let registry = try VulkanRegistry(try String(contentsOfFile: "\(root)/data/vulkan/vk.xml", encoding: .utf8))
  let header = try CHeaderGenerator(registry, loinnirSelection)
  return (registry, try LoaderGenerator(header).generate(source: "vk.xml"))
}

/// Nothing else checks that the loader's generated file is in step with vk.xml.
@Test func theLoadersDispatchIsInStepWithVkXML() throws {
  let (_, text) = try loaderOutput()
  #expect(text == (try String(contentsOfFile: "\(root)/graphics/vulkan/loader/generated/Dispatch.swift", encoding: .utf8)))
}

/// A program that enables one of them gets its commands.
@Test func theLoaderHasEveryCommandOfTheExtensionsVenusLists() throws {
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
