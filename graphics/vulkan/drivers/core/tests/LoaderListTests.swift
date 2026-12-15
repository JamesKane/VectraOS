// SPDX-License-Identifier: BSD-3-Clause

// The loader has an entry for every command of the extensions the layer lists, as the layer lists them
// (vulkanloader(2)): a program that enables one and asks for its commands gets them.

import Foundation
import GPUCoreMali
import MaliFakeTransport
import TDVulkan
import Testing
import VulkanGen

@testable import VulkanCoreDriver

private let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().path.components(separatedBy: "/graphics/vulkan/")[0]

extension VulkanCoreDriverTests {
  @Test func theLoaderHasEveryCommandOfTheExtensionsTheLayerLists() throws {
    let registry = try VulkanRegistry(try String(contentsOfFile: "\(root)/data/vulkan/vk.xml", encoding: .utf8))
    let dispatch = try String(contentsOfFile: "\(root)/graphics/vulkan/loader/generated/Dispatch.swift", encoding: .utf8)
    // A window system, so the layer lists its window surface too; ours is not in vk.xml.
    CoreDriver.windowSystem = FakeWindowSystem()
    defer { CoreDriver.windowSystem = nil }
    let mali = try MaliDevice(transport: FakeTransport())
    let listed = (extensions(of: mali) + instanceExtensions()).map(\.name).filter { $0 != "VK_VECTRA_window_surface" }
    #expect(listed.contains("VK_EXT_private_data"))
    var missing: [String] = []
    for name in listed {
      let e = try #require(registry.extensions[name], "\(name) is not in vk.xml")
      for req in e.elements("require") where VulkanRegistry.forVulkan(req) {
        for c in req.elements("command") {
          guard let command = c.attribute("name") else { continue }
          if !dispatch.contains("(\"\(command)\", ") { missing.append("\(name): \(command)") }
        }
      }
    }
    #expect(missing.isEmpty, "\(missing)")
  }
}
