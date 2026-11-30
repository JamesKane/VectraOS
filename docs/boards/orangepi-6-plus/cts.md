# The Vulkan CTS, as a report

The Khronos Vulkan CTS (vulkan-cts-1.4.5.5) run against our Vulkan layer over the core
(D174 §4: conformance is a report, not a claim; D205). The cases are a thinned subset of
the mustpass lists: `info`, `api`, `memory`, `compute`, `pipeline.monolithic`,
`renderpasses.dynamic_rendering` and `synchronization.basic`, 1361 cases in 12 shards
(`ports/vk-cts/cases.sh`). How to run it is vk-cts(8); the counts below are
`ports/vk-cts/report.sh`'s.

- **Not supported** is a case whose feature, format or extension the layer doesn't
  report: most of the subset, as the layer lists what it leaves out (vulkancore(2)).
- **Crash** is a `deqp-vk` that faulted in the case; **timeout** one still running
  after 30 s by itself. Under TCG a timeout may be the emulator's speed, not a hang.

## The board (Mali-G720, 2026-11-30)

On the Orange Pi 6 Plus, the layer over the core's Mali backend: 12 boots from its FreeBSD
(`ports/vk-cts/board-shards.sh`), 90 to 142 s each, the runner pausing after each process so
the 115200-baud console loses no record (none was dropped). The board hung once in its
reboot between shards (the known reboot hang, a power cycle); no shard was run twice.

Against Venus the board passes fewer (383 against 449) and fails more (150 against 100), and
times nothing out. Where it differs:

- **`memory.pipeline_barrier`** (46 failures): `vkCreateGraphicsPipelines` refuses the
  pipelines the cases draw with, and `vkDeviceWaitIdle` returns `VK_ERROR_UNKNOWN` after
  some of their submissions.
- **Format features** (`api.format_feature_flags2`, 52 failures): Mali's backend reports
  fewer `FLAGS2` bits for buffers and linear tiling than the CTS expects, beside the bits
  Venus also misses.
- **The rest is the layer's, as under Venus:** device groups (12 crashes), `api.external`
  (9), image granularity, tooling info, mandatory features and limits, descriptor pools,
  the pipelines and images refused (`VK_ERROR_FEATURE_NOT_PRESENT`).

### Totals by group

| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| api | 853 | 249 | 80 | 501 | 7 | 16 | 0 | 0 |
| compute | 111 | 10 | 1 | 98 | 0 | 2 | 0 | 0 |
| info | 19 | 13 | 3 | 1 | 0 | 2 | 0 | 0 |
| memory | 238 | 80 | 52 | 96 | 0 | 10 | 0 | 0 |
| pipeline | 100 | 13 | 13 | 74 | 0 | 0 | 0 | 0 |
| renderpasses | 20 | 0 | 1 | 19 | 0 | 0 | 0 | 0 |
| synchronization | 20 | 18 | 0 | 2 | 0 | 0 | 0 | 0 |
| **all** | 1361 | 383 | 150 | 791 | 7 | 30 | 0 | 0 |

### By group of two names

| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| api.buffer | 18 | 13 | 0 | 4 | 0 | 1 | 0 | 0 |
| api.buffer_marker | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.buffer_memory_requirements | 30 | 3 | 0 | 27 | 0 | 0 | 0 | 0 |
| api.buffer_view | 10 | 1 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.command_buffers | 100 | 37 | 4 | 59 | 0 | 0 | 0 | 0 |
| api.copy_and_blit | 40 | 4 | 1 | 35 | 0 | 0 | 0 | 0 |
| api.debug_utils | 3 | 0 | 0 | 3 | 0 | 0 | 0 | 0 |
| api.descriptor_pool | 6 | 2 | 4 | 0 | 0 | 0 | 0 | 0 |
| api.descriptor_set | 6 | 3 | 2 | 1 | 0 | 0 | 0 | 0 |
| api.device_drm_properties | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.device_init | 30 | 20 | 1 | 9 | 0 | 0 | 0 | 0 |
| api.driver_properties | 5 | 1 | 4 | 0 | 0 | 0 | 0 | 0 |
| api.ds_color_copy | 100 | 0 | 0 | 100 | 0 | 0 | 0 | 0 |
| api.extension_duplicates | 4 | 4 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.external | 15 | 1 | 0 | 5 | 0 | 9 | 0 | 0 |
| api.fill_and_update_buffer | 15 | 10 | 0 | 5 | 0 | 0 | 0 | 0 |
| api.format_feature_flags2 | 100 | 48 | 52 | 0 | 0 | 0 | 0 | 0 |
| api.fragment_shader_output | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.frame_boundary | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.get_device_proc_addr | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| api.get_memory_commitment | 2 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.granularity | 25 | 0 | 0 | 25 | 0 | 0 | 0 | 0 |
| api.image_clearing | 10 | 2 | 0 | 8 | 0 | 0 | 0 | 0 |
| api.image_compression_control | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.info | 57 | 31 | 7 | 19 | 0 | 0 | 0 | 0 |
| api.invariance | 3 | 1 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.maintenance3_check | 100 | 0 | 0 | 99 | 0 | 1 | 0 | 0 |
| api.maintenance5 | 9 | 0 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.maintenance6_check | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.maintenance7 | 2 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.null_handle | 24 | 23 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.object_management | 55 | 32 | 2 | 11 | 7 | 3 | 0 | 0 |
| api.performance_counters_by_region | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.pipeline | 9 | 6 | 1 | 2 | 0 | 0 | 0 | 0 |
| api.smoke | 6 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.tooling_info | 2 | 0 | 0 | 0 | 0 | 2 | 0 | 0 |
| api.version_check | 3 | 1 | 1 | 1 | 0 | 0 | 0 | 0 |
| compute.pipeline | 37 | 10 | 1 | 24 | 0 | 2 | 0 | 0 |
| compute.shader_object_binary | 37 | 0 | 0 | 37 | 0 | 0 | 0 | 0 |
| compute.shader_object_spirv | 37 | 0 | 0 | 37 | 0 | 0 | 0 | 0 |
| info.build | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_features | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_group_peer_memory_features | 1 | 0 | 0 | 0 | 0 | 1 | 0 | 0 |
| info.device_layers | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_mandatory_features | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_memory_budget | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| info.device_memory_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_no_khx_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_properties | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_queue_family_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_extension_device_functions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_layers | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.memory_limits | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.physical_device_groups | 1 | 0 | 0 | 0 | 0 | 1 | 0 | 0 |
| info.physical_devices | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.platform | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.address_binding_report | 5 | 0 | 0 | 5 | 0 | 0 | 0 | 0 |
| memory.allocation | 10 | 10 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.binding | 25 | 7 | 3 | 15 | 0 | 0 | 0 | 0 |
| memory.concurrent_access | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.decompression | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.device_group_allocation | 10 | 0 | 0 | 0 | 0 | 10 | 0 | 0 |
| memory.device_memory_report | 11 | 0 | 0 | 11 | 0 | 0 | 0 | 0 |
| memory.external_memory_acquire_unmodified | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.external_memory_host | 8 | 0 | 0 | 8 | 0 | 0 | 0 | 0 |
| memory.mapping | 10 | 6 | 0 | 4 | 0 | 0 | 0 | 0 |
| memory.pageable_allocation | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.pipeline_barrier | 92 | 46 | 46 | 0 | 0 | 0 | 0 | 0 |
| memory.requirements | 26 | 10 | 3 | 13 | 0 | 0 | 0 | 0 |
| memory.zero_initialize_device_memory | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| pipeline.monolithic | 100 | 13 | 13 | 74 | 0 | 0 | 0 | 0 |
| renderpasses.dynamic_rendering | 20 | 0 | 1 | 19 | 0 | 0 | 0 | 0 |
| synchronization.basic | 20 | 18 | 0 | 2 | 0 | 0 | 0 | 0 |
| **all** | 1361 | 383 | 150 | 791 | 7 | 30 | 0 | 0 |

### Cases that did not pass

Failed, errored, crashed or timed out (what the console said, and for a crash or timeout where the process ended):

- `dEQP-VK.api.buffer.basic.size_max_uint64` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.command_buffers.record_many_draws_primary_2` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.api.command_buffers.record_many_draws_secondary_1` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.api.command_buffers.record_many_draws_secondary_2` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.api.command_buffers.render_pass_continue_no_fb` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.api.copy_and_blit.dedicated_allocation.image_to_image.all_formats.color.2d_to_2d.bc7_unorm_block.r32g32b32a32_uint.general_optimal` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.api.descriptor_pool.repeated_free_reset_long` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_free_reset_short` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_reset_long` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_reset_short` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_set.descriptor_set_layout_binding.layout_binding_order` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/api/descriptor_set/descriptor_set_layout_binding/layout_binding_order.amber' at tcuResource.cpp:51
- `dEQP-VK.api.descriptor_set.descriptor_set_layout_lifetime.graphics` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.device_init.create_instance_layer_name_abuse.basic` Fail: Runtime check failed: '!gotInstance' at vktApiDeviceInitializationTests.cpp:568
- `dEQP-VK.api.driver_properties.conformance_version` Fail: Wrong driver conformance version (not known) at vktApiDriverPropertiesTests.cpp:117
- `dEQP-VK.api.driver_properties.driver_id_match` Fail: Driver ID did not match any known driver at vktApiDriverPropertiesTests.cpp:74
- `dEQP-VK.api.driver_properties.info_zero_terminated` Fail: Driver info is not a null-terminated string at vktApiDriverPropertiesTests.cpp:92
- `dEQP-VK.api.driver_properties.name_zero_terminated` Fail: Driver name is not a null-terminated string at vktApiDriverPropertiesTests.cpp:86
- `dEQP-VK.api.external.fence.opaque_fd.dup2_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_fd.reset_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_win32_kmt.signal_wait_import_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_win32.import_multiple_times_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_fd.dup2_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_fd.signal_export_import_wait_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_win32_kmt.reimport_temporary` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_win32.signal_export_import_wait_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.sync_fd.transference_temporary` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.format_feature_flags2.astc_10x10_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_10x5_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_10x6_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_10x8_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_12x10_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_12x12_srgb_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_4x4_srgb_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_5x4_srgb_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_5x4_unorm_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_5x5_unorm_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_6x5_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_6x6_unorm_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_8x5_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_8x6_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.astc_8x8_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.b10g11r11_ufloat_pack32` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.b8g8r8a8_srgb` Fail: Linear tiling features: missing flags 0x0000000000008101 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc1_rgb_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc1_rgba_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc2_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc3_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc4_snorm_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc5_snorm_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc6h_sfloat_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc7_srgb_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc7_unorm_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.d32_sfloat` Fail: Linear tiling features: missing flags 0x000000020000ca01 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.e5b9g9r9_ufloat_pack32` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.eac_r11_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.eac_r11g11_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.etc2_r8g8b8_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.etc2_r8g8b8a1_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.etc2_r8g8b8a8_srgb_block` Fail: Linear tiling features: missing flags 0x000000000000c001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16b16a16_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32b32a32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32b32a32_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8_snorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8_unorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_snorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_unorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_srgb` Fail: Linear tiling features: missing flags 0x0000000000008001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.get_device_proc_addr.non_enabled` Fail: Fail
- `dEQP-VK.api.info.format_properties.a1r5g5b5_unorm_pack16` Fail: optimalTilingFeatures: required: VK_FORMAT_FEATURE_BLIT_DST_BIT|VK_FORMAT_FEATURE_BLIT_SRC_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT|VK_FORMAT_FEATURE_SAMPLED_IMA
- `dEQP-VK.api.info.get_physical_device_properties2.features.16_bit_storage_features` Fail: Mismatch between VkPhysicalDevice16BitStorageFeatures at vkDeviceFeatures2.inl:43
- `dEQP-VK.api.info.vulkan1p2_limits_validation.khr_maintenance_3` Fail: fail
- `dEQP-VK.api.info.vulkan1p2.properties` Fail: VkPhysicalDeviceVulkan11Properties initialization failure
- `dEQP-VK.api.info.vulkan1p2.property_extensions_consistency` Fail: Mismatch between VkPhysicalDeviceMaintenance3Properties and VkPhysicalDeviceVulkan11Properties at vktApiFeatureInfo.cpp:7440
- `dEQP-VK.api.info.vulkan1p3_limits_validation.max_inline_uniform_total_size` Fail: fail
- `dEQP-VK.api.info.vulkan1p3.properties` Fail: VkPhysicalDeviceVulkan13Properties initialization failure
- `dEQP-VK.api.maintenance3_check.descriptor_set` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.descriptor_set` Fail: Got invalid error code: VK_ERROR_OUT_OF_POOL_MEMORY
- `dEQP-VK.api.object_management.max_concurrent.image_view_2d` Fail: vk.createImageView(device, pCreateInfo, pAllocator, &object): VK_ERROR_UNKNOWN at vkRefUtilImpl.inl:404
- `dEQP-VK.api.object_management.multithreaded_per_thread_resources.image_view_2d` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.object_management.multithreaded_shared_resources.descriptor_pool` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.object_management.multithreaded_shared_resources.image_view_2d` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.pipeline.pipeline_invalid_pointers_unused_structs.graphics` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.tooling_info.validate_getter` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.tooling_info.validate_tools_properties` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.version_check.entry_points` Fail: Fail
- `dEQP-VK.compute.pipeline.basic.atomic_barrier_sum_small` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/compute/atomic_barrier_sum_small.amber' at tcuResource.cpp:51
- `dEQP-VK.compute.pipeline.device_group.device_index` Crash: process ended (252) with the case unfinished
- `dEQP-VK.compute.pipeline.device_group.dispatch_base` Crash: process ended (252) with the case unfinished
- `dEQP-VK.info.device_features` Fail: robustBufferAccess is not supported
- `dEQP-VK.info.device_group_peer_memory_features` Crash: process ended (252) with the case unfinished
- `dEQP-VK.info.device_mandatory_features` Fail: Not all mandatory features are supported, see log and vkspec.html#features-requirements
- `dEQP-VK.info.device_properties` Fail: deviceProperties - feature limits failed
- `dEQP-VK.info.physical_device_groups` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.binding.aliasing.suballocated.image_257_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.binding.aliasing.suballocated.image_33_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.binding.aliasing.suballocated.image_8_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.device_group_allocation.basic.percent_1.forward.count_12` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_1KiB.mixed.count_100` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_256.mixed.count_10` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_4KiB.reverse.count_4000` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_64.mixed.count_1000` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.0` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.27` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.45` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.63` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.81` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.pipeline_barrier.all_device.1024_vertex_buffer_stride_2` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.1048576_vertex_buffer_stride_2` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.65536_vertex_buffer_stride_2` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.65536_vertex_buffer_stride_4` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.8192_vertex_buffer_stride_4` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_index_buffer.1048576` Fail: 11:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.host_write_index_buffer.65536` Fail: 11:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.host_write_storage_buffer.1048576` Fail: 13:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.host_write_storage_texel_buffer.1024` Fail: 10:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_storage_texel_buffer.1048576` Fail: 10:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_storage_texel_buffer.65536` Fail: 10:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_storage_texel_buffer.8192` Fail: 10:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_buffer.1048576` Fail: 13:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_texel_buffer.1024` Fail: 10:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_texel_buffer.1048576` Fail: 10:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_texel_buffer.65536` Fail: 10:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_texel_buffer.8192` Fail: 10:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.1024_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.1048576_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.65536_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.65536_vertex_buffer_stride_4` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.8192_vertex_buffer_stride_4` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_image_sampled.1024` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_image_sampled.1048576` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_image_sampled.65536` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_image_sampled.8192` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_index_buffer.1048576` Fail: 3:QueuetWaitIdle failed to execute, got exception: vkd.queueWaitIdle(queue): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1862
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_buffer.1048576` Fail: 6:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_image.1024` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_image.1048576` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_image.65536` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_image.8192` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_texel_buffer.1024` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_texel_buffer.1048576` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_texel_buffer.65536` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_texel_buffer.8192` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_uniform_buffer.1048576` Fail: 8:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_uniform_texel_buffer.1024` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_uniform_texel_buffer.1048576` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_uniform_texel_buffer.65536` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_uniform_texel_buffer.8192` Fail: 5:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.1024_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.1048576_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.65536_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.65536_vertex_buffer_stride_4` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.8192_vertex_buffer_stride_4` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.requirements.dedicated_allocation.buffer.regular` Fail: Runtime check failed: 'validValueVkBool32(m_allUsageFlagsPrefersDedicatedAllocation)' at vktMemoryRequirementsTests.cpp:618
- `dEQP-VK.memory.requirements.dedicated_allocation.buffer.sparse_residency` Fail: Runtime check failed: 'validValueVkBool32(m_allUsageFlagsPrefersDedicatedAllocation)' at vktMemoryRequirementsTests.cpp:618
- `dEQP-VK.memory.requirements.dedicated_allocation.image.regular_tiling_optimal` Fail: Some memory requirements were incorrect
- `dEQP-VK.pipeline.monolithic.early_destroy.no_cache` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.empty_fs.masked_samples` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.empty_fs.vert_no_fs` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.extended_dynamic_state.before_good_static.stencil_state_extra_pipeline_face_both_dual_lt_dec_wrap_clear_1_ref_0_pass` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.framebuffer_attachment.diff_attachments_2d_32x32_48x48` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.pipeline.monolithic.image.suballocation.sampling_type.separate.view_type.1d_array.format.r16g16_uint.count_1.size.13x1_array_of_3` Fail: Image mismatch
- `dEQP-VK.pipeline.monolithic.input_assembly.primitive_restart.index_type_uint16.restart_disabled_triangle_list` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/pipeline/input_assembly/primitive_restart/restart_disabled_triangle_list_uint16.amber' at tcuResource.cpp:51
- `dEQP-VK.pipeline.monolithic.misc.array_of_structs_interface` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.misc.no_rendering` Fail: retcode: VK_ERROR_INITIALIZATION_FAILED at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.multisample_interpolation.centroid_interpolation_consistency.all_components.128_128_1.samples_16` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.multisample_interpolation.sample_interpolate_at_distinct_values.128_128_1.samples_16` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.render_to_image.dedicated_allocation.3d.mipmap.r16g16_sint` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.pipeline.monolithic.sampler.view_type.2d_array.format.astc_6x5_unorm_block.mipmap.linear.lod.select_bias_2_5` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.renderpasses.dynamic_rendering.primary_cmd_buff.basic.2_cmdbuffers_resuming` Fail: Rendered color image is not correct at vktDynamicRenderingTests.cpp:1205

### Quality warnings

- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.compute_pipeline`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.graphics_pipeline`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.buffer_storage_large`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.descriptor_pool`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.fence_signaled`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.image_view_2d_arr`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.pipeline_cache`: Allocation callbacks not called

### The consoles

No debuglog record was dropped while the cases ran.

## Venus (2026-11-30)

On brimstone: arm64 under QEMU's TCG, the layer over the core's Vulkan backend through
Venus, rendered by RADV on the AMD Ryzen 7 9700X's iGPU. 12 boots, four at once, the
longest 252 s; 8.5 minutes in all. The runs were at `vk-cts` aa67d6a1, shards 3 and 4
again at 14135221 (case names over 256 bytes).

### What the failures are

- **Device groups** (12 crashes: `info.physical_device_groups`,
  `info.device_group_peer_memory_features`, `memory.device_group_allocation`): each
  `deqp-vk` faults at address 0 in the device-group queries (Vulkan 1.1), a null pointer
  to find from crashd's backtrace.
- **External memory and fences** (`api.external`, 9 crashes), **image granularity**
  (`api.granularity`, 6 crashes), **tooling info** (2): faults to look into, each with
  crashd's backtrace on the console.
- **Mandatory features and limits** (`info.device_features`,
  `info.device_mandatory_features`, `info.device_properties`, `api.info`): the layer
  reports `robustBufferAccess` off, which Vulkan 1.0 requires; the limits check fails; and
  its Vulkan 1.1, 1.2 and 1.3 property and feature structures disagree with the structures
  they repeat (16-bit storage, 64-bit atomics, maintenance 3).
- **Format features** (`api.format_feature_flags2`, 32 failures): the `FLAGS2` bits
  the layer reports for buffers and linear tiling lack bits the CTS expects.
- **Pipelines the layer refuses** (`memory.pipeline_barrier`, `pipeline.monolithic`,
  `api.command_buffers`): `VK_ERROR_FEATURE_NOT_PRESENT` or `VK_ERROR_UNKNOWN` from
  `vkCreateGraphicsPipelines` or `vkCreateImage`, where a case expected them made.
- **Descriptor pools** (`api.descriptor_pool`, 4): `vkAllocateDescriptorSets` returns
  `VK_ERROR_OUT_OF_POOL_MEMORY` where the cases expect sets.
- **Image results** (`memory.pipeline_barrier` blits and copies, one
  `renderpasses.dynamic_rendering`): wrong pixels.
- **The port's own gaps:** two Amber cases need `.amber` files the image doesn't carry.

### Totals by group

| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| api | 853 | 284 | 61 | 480 | 7 | 20 | 1 | 0 |
| compute | 111 | 10 | 1 | 98 | 0 | 2 | 0 | 0 |
| info | 19 | 13 | 3 | 1 | 0 | 2 | 0 | 0 |
| memory | 238 | 107 | 22 | 93 | 0 | 10 | 6 | 0 |
| pipeline | 100 | 18 | 11 | 71 | 0 | 0 | 0 | 0 |
| renderpasses | 20 | 1 | 1 | 18 | 0 | 0 | 0 | 0 |
| synchronization | 20 | 16 | 1 | 2 | 0 | 0 | 1 | 0 |
| **all** | 1361 | 449 | 100 | 763 | 7 | 34 | 8 | 0 |

### By group of two names

| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| api.buffer | 18 | 15 | 0 | 2 | 0 | 1 | 0 | 0 |
| api.buffer_marker | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.buffer_memory_requirements | 30 | 5 | 0 | 25 | 0 | 0 | 0 | 0 |
| api.buffer_view | 10 | 1 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.command_buffers | 100 | 37 | 4 | 59 | 0 | 0 | 0 | 0 |
| api.copy_and_blit | 40 | 5 | 1 | 34 | 0 | 0 | 0 | 0 |
| api.debug_utils | 3 | 0 | 0 | 3 | 0 | 0 | 0 | 0 |
| api.descriptor_pool | 6 | 2 | 4 | 0 | 0 | 0 | 0 | 0 |
| api.descriptor_set | 6 | 3 | 2 | 1 | 0 | 0 | 0 | 0 |
| api.device_drm_properties | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.device_init | 30 | 17 | 1 | 12 | 0 | 0 | 0 | 0 |
| api.driver_properties | 5 | 1 | 4 | 0 | 0 | 0 | 0 | 0 |
| api.ds_color_copy | 100 | 0 | 0 | 100 | 0 | 0 | 0 | 0 |
| api.extension_duplicates | 4 | 4 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.external | 15 | 1 | 0 | 5 | 0 | 9 | 0 | 0 |
| api.fill_and_update_buffer | 15 | 10 | 0 | 5 | 0 | 0 | 0 | 0 |
| api.format_feature_flags2 | 100 | 68 | 32 | 0 | 0 | 0 | 0 | 0 |
| api.fragment_shader_output | 15 | 15 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.frame_boundary | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.get_device_proc_addr | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| api.get_memory_commitment | 2 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.granularity | 25 | 0 | 0 | 19 | 0 | 6 | 0 | 0 |
| api.image_clearing | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| api.image_compression_control | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.info | 57 | 30 | 8 | 19 | 0 | 0 | 0 | 0 |
| api.invariance | 3 | 0 | 0 | 2 | 0 | 0 | 1 | 0 |
| api.maintenance3_check | 100 | 0 | 0 | 99 | 0 | 1 | 0 | 0 |
| api.maintenance5 | 9 | 0 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.maintenance6_check | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.maintenance7 | 2 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.null_handle | 24 | 23 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.object_management | 55 | 34 | 2 | 11 | 7 | 1 | 0 | 0 |
| api.performance_counters_by_region | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.pipeline | 9 | 6 | 1 | 2 | 0 | 0 | 0 | 0 |
| api.smoke | 6 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.tooling_info | 2 | 0 | 0 | 0 | 0 | 2 | 0 | 0 |
| api.version_check | 3 | 1 | 1 | 1 | 0 | 0 | 0 | 0 |
| compute.pipeline | 37 | 10 | 1 | 24 | 0 | 2 | 0 | 0 |
| compute.shader_object_binary | 37 | 0 | 0 | 37 | 0 | 0 | 0 | 0 |
| compute.shader_object_spirv | 37 | 0 | 0 | 37 | 0 | 0 | 0 | 0 |
| info.build | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_features | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_group_peer_memory_features | 1 | 0 | 0 | 0 | 0 | 1 | 0 | 0 |
| info.device_layers | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_mandatory_features | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_memory_budget | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| info.device_memory_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_no_khx_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_properties | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_queue_family_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_extension_device_functions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_layers | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.memory_limits | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.physical_device_groups | 1 | 0 | 0 | 0 | 0 | 1 | 0 | 0 |
| info.physical_devices | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.platform | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.address_binding_report | 5 | 0 | 0 | 5 | 0 | 0 | 0 | 0 |
| memory.allocation | 10 | 8 | 0 | 0 | 0 | 0 | 2 | 0 |
| memory.binding | 25 | 7 | 3 | 15 | 0 | 0 | 0 | 0 |
| memory.concurrent_access | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.decompression | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.device_group_allocation | 10 | 0 | 0 | 0 | 0 | 10 | 0 | 0 |
| memory.device_memory_report | 11 | 0 | 0 | 11 | 0 | 0 | 0 | 0 |
| memory.external_memory_acquire_unmodified | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.external_memory_host | 8 | 0 | 0 | 8 | 0 | 0 | 0 | 0 |
| memory.mapping | 10 | 6 | 0 | 4 | 0 | 0 | 0 | 0 |
| memory.pageable_allocation | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.pipeline_barrier | 92 | 74 | 17 | 0 | 0 | 0 | 1 | 0 |
| memory.requirements | 26 | 11 | 2 | 10 | 0 | 0 | 3 | 0 |
| memory.zero_initialize_device_memory | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| pipeline.monolithic | 100 | 18 | 11 | 71 | 0 | 0 | 0 | 0 |
| renderpasses.dynamic_rendering | 20 | 1 | 1 | 18 | 0 | 0 | 0 | 0 |
| synchronization.basic | 20 | 16 | 1 | 2 | 0 | 0 | 1 | 0 |
| **all** | 1361 | 449 | 100 | 763 | 7 | 34 | 8 | 0 |

### Cases that did not pass

Failed, errored, crashed or timed out (what the console said, and for a crash or timeout where the process ended):

- `dEQP-VK.api.buffer.basic.size_max_uint64` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.command_buffers.record_many_draws_primary_2` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.command_buffers.record_many_draws_secondary_1` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.command_buffers.record_many_draws_secondary_2` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.command_buffers.render_pass_continue_no_fb` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.api.copy_and_blit.dedicated_allocation.image_to_image.all_formats.color.2d_to_2d.bc7_unorm_block.r32g32b32a32_uint.general_optimal` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.api.descriptor_pool.repeated_free_reset_long` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_free_reset_short` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_reset_long` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_reset_short` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_set.descriptor_set_layout_binding.layout_binding_order` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/api/descriptor_set/descriptor_set_layout_binding/layout_binding_order.amber' at tcuResource.cpp:51
- `dEQP-VK.api.descriptor_set.descriptor_set_layout_lifetime.graphics` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.device_init.create_instance_layer_name_abuse.basic` Fail: Runtime check failed: '!gotInstance' at vktApiDeviceInitializationTests.cpp:568
- `dEQP-VK.api.driver_properties.conformance_version` Fail: Wrong driver conformance version (not known) at vktApiDriverPropertiesTests.cpp:117
- `dEQP-VK.api.driver_properties.driver_id_match` Fail: Driver ID did not match any known driver at vktApiDriverPropertiesTests.cpp:74
- `dEQP-VK.api.driver_properties.info_zero_terminated` Fail: Driver info is not a null-terminated string at vktApiDriverPropertiesTests.cpp:92
- `dEQP-VK.api.driver_properties.name_zero_terminated` Fail: Driver name is not a null-terminated string at vktApiDriverPropertiesTests.cpp:86
- `dEQP-VK.api.external.fence.opaque_fd.dup2_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_fd.reset_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_win32_kmt.signal_wait_import_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_win32.import_multiple_times_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_fd.dup2_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_fd.signal_export_import_wait_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_win32_kmt.reimport_temporary` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_win32.signal_export_import_wait_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.sync_fd.transference_temporary` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.format_feature_flags2.b10g11r11_ufloat_pack32` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.b8g8r8a8_srgb` Fail: Buffer features: missing flags 0x0000000000000010 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc1_rgb_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000001401 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc1_rgba_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc2_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000001401 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc3_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc4_snorm_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc5_snorm_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc6h_sfloat_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc7_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc7_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.d32_sfloat` Fail: Linear tiling features: missing flags 0x0000000200004801 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.e5b9g9r9_ufloat_pack32` Fail: Linear tiling features: missing flags 0x0000000000004803 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16b16a16_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32b32a32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32b32a32_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8_snorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8_unorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_snorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_unorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_srgb` Fail: Buffer features: missing flags 0x0000000000000010 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.get_device_proc_addr.non_enabled` Fail: Fail
- `dEQP-VK.api.granularity.in_render_pass.r16g16_sint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.in_render_pass.r8_uint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.multi.r16g16_sint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.multi.r8_uint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.single.r16g16_sint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.single.r8_uint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.info.format_properties.a1r5g5b5_unorm_pack16` Fail: optimalTilingFeatures: required: VK_FORMAT_FEATURE_BLIT_DST_BIT|VK_FORMAT_FEATURE_BLIT_SRC_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT|VK_FORMAT_FEATURE_SAMPLED_IMA
- `dEQP-VK.api.info.get_physical_device_properties2.features.16_bit_storage_features` Fail: Mismatch between VkPhysicalDevice16BitStorageFeatures at vkDeviceFeatures2.inl:43
- `dEQP-VK.api.info.vulkan1p2_limits_validation.khr_maintenance_3` Fail: fail
- `dEQP-VK.api.info.vulkan1p2.feature_extensions_consistency` Fail: Mismatch between VkPhysicalDeviceShaderAtomicInt64Features and VkPhysicalDeviceVulkan12Features at vktApiFeatureInfo.cpp:6987
- `dEQP-VK.api.info.vulkan1p2.properties` Fail: VkPhysicalDeviceVulkan11Properties initialization failure
- `dEQP-VK.api.info.vulkan1p2.property_extensions_consistency` Fail: Mismatch between VkPhysicalDeviceMaintenance3Properties and VkPhysicalDeviceVulkan11Properties at vktApiFeatureInfo.cpp:7440
- `dEQP-VK.api.info.vulkan1p3_limits_validation.max_inline_uniform_total_size` Fail: fail
- `dEQP-VK.api.info.vulkan1p3.properties` Fail: VkPhysicalDeviceVulkan13Properties initialization failure
- `dEQP-VK.api.invariance.random` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.api.maintenance3_check.descriptor_set` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.descriptor_set` Fail: Got invalid error code: VK_ERROR_OUT_OF_POOL_MEMORY
- `dEQP-VK.api.object_management.max_concurrent.image_view_2d` ResourceError: vk.createImageView(device, pCreateInfo, pAllocator, &object): VK_ERROR_OUT_OF_DEVICE_MEMORY at vkRefUtilImpl.inl:404
- `dEQP-VK.api.object_management.multithreaded_per_thread_resources.compute_pipeline` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.pipeline.pipeline_invalid_pointers_unused_structs.graphics` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.tooling_info.validate_getter` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.tooling_info.validate_tools_properties` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.version_check.entry_points` Fail: Fail
- `dEQP-VK.compute.pipeline.basic.atomic_barrier_sum_small` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/compute/atomic_barrier_sum_small.amber' at tcuResource.cpp:51
- `dEQP-VK.compute.pipeline.device_group.device_index` Crash: process ended (252) with the case unfinished
- `dEQP-VK.compute.pipeline.device_group.dispatch_base` Crash: process ended (252) with the case unfinished
- `dEQP-VK.info.device_features` Fail: robustBufferAccess is not supported
- `dEQP-VK.info.device_group_peer_memory_features` Crash: process ended (252) with the case unfinished
- `dEQP-VK.info.device_mandatory_features` Fail: Not all mandatory features are supported, see log and vkspec.html#features-requirements
- `dEQP-VK.info.device_properties` Fail: deviceProperties - feature limits failed
- `dEQP-VK.info.physical_device_groups` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.allocation.basic.size_4KiB.reverse.count_4000` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.allocation.basic.size_64.mixed.count_1000` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.binding.aliasing.suballocated.image_257_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.binding.aliasing.suballocated.image_33_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.binding.aliasing.suballocated.image_8_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.device_group_allocation.basic.percent_1.forward.count_12` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_1KiB.mixed.count_100` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_256.mixed.count_10` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_4KiB.reverse.count_4000` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_64.mixed.count_1000` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.0` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.27` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.45` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.63` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.81` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.pipeline_barrier.all_device.1024_vertex_buffer_stride_2` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.1048576_vertex_buffer_stride_2` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.65536_vertex_buffer_stride_2` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.65536_vertex_buffer_stride_4` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.8192_vertex_buffer_stride_4` Fail: 12:ImageCopyToImage Image comparison failed
- `dEQP-VK.memory.pipeline_barrier.all.8192_vertex_buffer_stride_4` Fail: 2:ImageBlitToImage Image comparison failed
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_buffer.1048576` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.1024_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.1048576_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.65536_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.65536_vertex_buffer_stride_4` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.8192_vertex_buffer_stride_4` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.1024_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.1048576_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.65536_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.65536_vertex_buffer_stride_4` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.8192_vertex_buffer_stride_4` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_src_transfer_dst.8192` Fail: 3:ImageBlitToImage Image comparison failed
- `dEQP-VK.memory.requirements.core.image.regular_tiling_optimal` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.requirements.dedicated_allocation.buffer.regular` Fail: Runtime check failed: 'validValueVkBool32(m_allUsageFlagsPrefersDedicatedAllocation)' at vktMemoryRequirementsTests.cpp:618
- `dEQP-VK.memory.requirements.dedicated_allocation.buffer.sparse_residency` Fail: Runtime check failed: 'validValueVkBool32(m_allUsageFlagsPrefersDedicatedAllocation)' at vktMemoryRequirementsTests.cpp:618
- `dEQP-VK.memory.requirements.dedicated_allocation.image.regular_tiling_optimal` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.requirements.extended.image.regular_tiling_optimal` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.pipeline.monolithic.depth.nocolor.format.d32_sfloat.compare_ops.point_list_always_never_equal_less_depth_bounds_test` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.early_destroy.no_cache` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.empty_fs.masked_samples` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.empty_fs.vert_no_fs` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_UNKNOWN at vkRefUtilImpl.inl:390
- `dEQP-VK.pipeline.monolithic.extended_dynamic_state.before_good_static.stencil_state_extra_pipeline_face_both_dual_lt_dec_wrap_clear_1_ref_0_pass` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.framebuffer_attachment.diff_attachments_2d_32x32_48x48` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.pipeline.monolithic.input_assembly.primitive_restart.index_type_uint16.restart_disabled_triangle_list` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/pipeline/input_assembly/primitive_restart/restart_disabled_triangle_list_uint16.amber' at tcuResource.cpp:51
- `dEQP-VK.pipeline.monolithic.max_varyings.test_fragment_io_between_geometry_fragment` Fail: retcode: VK_ERROR_UNKNOWN at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.misc.no_rendering` Fail: retcode: VK_ERROR_INITIALIZATION_FAILED at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.no_position.explicit_declarations.basic.multiview.v0` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_UNKNOWN at vkRefUtilImpl.inl:390
- `dEQP-VK.pipeline.monolithic.render_to_image.dedicated_allocation.3d.mipmap.r16g16_sint` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.renderpasses.dynamic_rendering.primary_cmd_buff.basic.2_cmdbuffers_resuming` Fail: Rendered color image is not correct at vktDynamicRenderingTests.cpp:1205
- `dEQP-VK.synchronization.basic.binary_semaphore.chain` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.synchronization.basic.fence.multi_waitall_false` Fail: vk.queueSubmit(queue, 1u, &submitInfo, fence[SECOND_FENCE]): VK_ERROR_UNKNOWN at vktSynchronizationBasicFenceTests.cpp:320

### Quality warnings

- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.compute_pipeline`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.graphics_pipeline`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.buffer_storage_large`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.descriptor_pool`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.fence_signaled`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.image_view_2d_arr`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.pipeline_cache`: Allocation callbacks not called
