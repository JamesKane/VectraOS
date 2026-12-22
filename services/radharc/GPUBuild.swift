// SPDX-License-Identifier: BSD-3-Clause

// The GPU's renderer (services/radharc/gpu) in the whole program: a build with the GPU stack compiles this file, one without it
// compiles cpu/GPURenderer.swift instead, and then the CPU composes every frame.

@_exported import RadharcGPU
