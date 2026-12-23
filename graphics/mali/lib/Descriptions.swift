// SPDX-License-Identifier: BSD-3-Clause

// What messages call the recipes' refusals: Embedded Swift prints an enum only by a description of its own.

extension CSBuildError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .overflow(let words, let capacity): "a stream of \(words) words in a space of \(capacity)"
    case .empty: "an empty stream"
    case .misaligned: "a stream off a 64-byte boundary"
    case .register(let r): "register \(r), which a stream may not name"
    }
  }
}

extension DescriptorError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .misaligned: "a descriptor's address is misaligned"
    case .outOfRange: "a descriptor's value is out of range"
    }
  }
}

extension DispatchError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .descriptor(let e): e.description
    case .stream(let e): e.description
    case .noRoom(let needed, let capacity): "\(needed) bytes needed of a block of \(capacity)"
    case .emptyShader: "an empty shader"
    case .fauTooShort: "fewer push constants than the shader reads"
    case .badGrid: "a grid with a zero axis, or past the workgroup limits"
    case .needsLimits: "a shader with stack or workgroup memory, and none given"
    case .storageMisaligned: "thread or workgroup memory off a 4096-byte boundary"
    case .arch(let a): "arch \(a)"
    }
  }
}

extension RenderError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .descriptor(let e): e.description
    case .stream(let e): e.description
    case .noRoom(let needed, let capacity): "\(needed) bytes needed of a block of \(capacity)"
    case .badRequest: "a request the hardware can't take"
    case .arch(let a): "arch \(a)"
    case .needsThreadStorage: "a shader with a stack, and no thread storage given"
    }
  }
}
