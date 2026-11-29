// SPDX-License-Identifier: BSD-3-Clause

// What devmgr registers for the panic quiesce list (D196): a PCI function's key,
// the physical address of its command register, and the one step that clears bus mastering.

import PCI
import Testing

@testable import DevMgr

@Test func aFunctionsKeyIsItsAddressUnderATag() {
  #expect(PanicList.key(FunctionAddress(bus: 0, device: 0, function: 0)) == 0x1000_0000)
  #expect(PanicList.key(FunctionAddress(bus: 3, device: 2, function: 1)) == 0x1000_0000 | 3 << 8 | 2 << 3 | 1)
  let a = FunctionAddress(bus: 0x61, device: 0x1F, function: 7)
  #expect(PanicList.key(a) & 0xFF == 0xFF && PanicList.key(a) >> 8 & 0xFF == 0x61)
}

@Test func theCommandRegisterIsInTheFunctionsConfigPage() {
  let a = FunctionAddress(bus: 2, device: 3, function: 1)
  let register = PanicList.commandRegister(base: 0x4000_0000, a)
  #expect(register == 0x4000_0000 + (2 << 20) + (3 << 15) + (1 << 12) + 4)
  #expect(PanicList.page(of: register) == register - 4)
}

@Test func theStepClearsOnlyBusMasterEnable() {
  let steps = PanicList.busMasterOff(register: 0x4000_0004)
  #expect(steps.count == 1)
  #expect(steps[0].kind == .update && steps[0].width == 2)
  #expect(steps[0].mask == 4 && steps[0].value == 0 && steps[0].address == 0x4000_0004)
}
