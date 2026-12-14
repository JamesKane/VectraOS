// SPDX-License-Identifier: BSD-3-Clause

// Review checks (docs/review.md, drivers/bus): a tree whose numbers don't
// fit. The loader hands on the firmware's own tree where ours doesn't
// match (D154 item 7), so devmgr can't count on them.

import DeviceTreeBus
import Testing

@Test func aGicInterruptNumberPastItsRangeDoesNotTrap() async {
  await #expect(processExitsWith: .success) {
    let tree = try dtb(
      """
      / {
        #address-cells = <1>; #size-cells = <1>; interrupt-parent = <&gic>;
        gic: interrupt-controller@8000 {
          compatible = "arm,gic-v3"; reg = <0x8000 0x1000>;
          interrupt-controller; #interrupt-cells = <3>;
        };
        dev@1000 { compatible = "x,dev"; reg = <0x1000 0x100>; interrupts = <0 0xfffffff0 4>; };
      };
      """)
    _ = devices(tree)
  }
}

@Test func aRangeTranslatedPastTheTopDoesNotTrap() async {
  await #expect(processExitsWith: .success) {
    let tree = try dtb(
      """
      / {
        #address-cells = <2>; #size-cells = <2>;
        bus {
          compatible = "simple-bus"; #address-cells = <2>; #size-cells = <2>;
          ranges = <0 0  0xffffffff 0xfffff000  0 0x10000>;
          dev@2000 { compatible = "x,dev"; reg = <0 0x2000 0 0x100>; };
        };
      };
      """)
    _ = devices(tree)
  }
}

@Test func aCPUWithATwoCellRegIsListed() throws {
  // /cpus with #address-cells = <2>, as several arm64 trees have it.
  let tree = try dtb(
    """
    / {
      #address-cells = <2>; #size-cells = <2>;
      cpus {
        #address-cells = <2>; #size-cells = <0>;
        cpu@0 { device_type = "cpu"; compatible = "arm,cortex-a76"; reg = <0 0>; };
      };
    };
    """)
  #expect(cpus(tree).count == 1)
}
