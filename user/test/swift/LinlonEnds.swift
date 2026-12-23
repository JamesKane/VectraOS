// SPDX-License-Identifier: BSD-3-Clause

/// In the place of drivers/display/linlon/Ends.swift, for the gpumodeback image alone: its linlon, the first time it is started, takes the
/// path down for a mode even where the timing runs already, and ends itself before `ip_reset` is pulsed, when the stream, the path, the
/// timing and the global control unit are off and the pixel clock has been set. The one started after it doesn't, and has the output to bring back.
let endsAt: ModeStep? = .reset
