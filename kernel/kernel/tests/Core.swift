// [BM] The core's tests share the host Crucible's one memory, so they run one after another: this suite is `.serialized`,
// and the files' suites nest in it.
import Testing

@Suite(.serialized) enum Core {}
