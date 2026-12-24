// SPDX-License-Identifier: BSD-3-Clause

// What may happen to the machine once the GPU's firmware has run: a reset needn't reset this GPU, so firmware left running goes on
// in memory the next system takes for its own.

public enum Farewell {
  /// Whether the machine may reboot: the MCU has halted, or the GPU's power is off. The power is cut only if the halt failed.
  public static func mayReboot(halted: Bool, powerOff: () -> Bool) -> Bool { halted || powerOff() }
}
