// [BM] The one name the virtio library takes from croi's MMIO header: the barrier between a ring's entry and the index that publishes it.
import Sys

public func croi_dma_barrier() { ath_dma_barrier() }
