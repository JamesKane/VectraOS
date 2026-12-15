# GLES: how it is made (D183)

OpenGL ES 2.0 (spec 2.0.25) and EGL 1.5 over the GPU core, in `graphics/gles`. The manual's pages are gles(2) and egl(2); this note is why it is shaped as it is. It was written after the component review (docs/review.md), which fixed the bugs listed at the end.

## The parts

- `lib/Context.swift`, `Objects.swift`: one `GLContext` per EGL context: GL's state, and the shared objects (buffers, textures, renderbuffers, shaders and programs) of its share group. Framebuffers and vertex arrays are the context's own.
- `Frame.swift`: the frame. An upload ring (root blocks, uniform blocks, converted vertices and indices), the open command list and open pass, the heap's texture and sampler slots, and submission.
- `Draw.swift`: a draw. Vertex input, the root block, pipelines kept by state, the dynamic state of the pass, clears, `glReadPixels`.
- `MaskedClear.swift`: a clear under a colour mask, a draw of a program of the library's own.
- `Textures.swift`, `Copies.swift`, `Pixels.swift`: texture storage, uploads (converted on the CPU into the ring), copies by a draw where an image cannot be copied, GL's pixel formats.
- `Shaders.swift`, `Programs.swift`, `Spirv.swift`, `GLSLFrontEnd.swift`: shaders and programs. GLSL goes through the front end (glsl(2)); a binary is SPIR-V, reflected by `Spirv.swift` under `SpirvLimits` before anything is expanded.
- `EGL.swift`, `ExportsEGL.swift`, `ExportsGL.swift`: EGL's objects and the C names. `native/Platform.swift` is the device's platform (tier 1); tests give their own.

## The frame and the sync model

A context records into one open list. A pass begins when the first draw needs it, is recorded as it ends (so what it stores is known), and ends at anything that reads what it wrote or writes what it reads. The list is submitted at `glFlush`, `glFinish`, a swap, `glReadPixels` and a fence, signalling the next value of the core's one timeline. A fence (`eglCreateSync`) is that value. `eglClientWaitSync` waits for the core's timeline: forever with `EGL_FOREVER`, otherwise it is `GPUDevice.wait(_:timeoutNanoseconds:)` (Mali's transport wait, `vkWaitSemaphores` on the Vulkan device, the serial gate's; a device with none answers what it has now). `eglWaitSync` returns at once, the work being in order on one queue.

Memory the GPU may read is never written: a buffer's device copy that the open list or a submission uses is replaced and the old one freed when the timeline passes it (`Frame.release`). A re-linked program does the same with its pipelines, whether or not it is the program in use.

## What is current is per thread

EGL says a thread has one current context. `EGL.swift` keeps a table of `ThreadSlot` (thread, EGL context, GL context) under a `Mutex`; a thread is named by `glesThread`, which a platform sets (the native one: the pthread's identity; unset, every caller is one thread). `gl()` (every GL call), `currentContext` and `egl.current` read the calling thread's slot. `eglMakeCurrent` of a context current on another thread is `EGL_BAD_ACCESS`. Making the same context current on another surface releases the first (so `eglDestroySurface` frees it).

The last error is per thread too. The tables of surfaces, contexts and fences, the share group's name tables (buffers, textures, renderbuffers, shaders and programs, which contexts on two threads may use at once) and the links of surface, context and what is current are locked (`HandleTable`, `NameTable`, `EGLState.stateLock`). A context's own state is not: one thread at a time may use it; an application that shares an object between contexts synchronises its use, as GL says.

## Limits

- One viewport number: `maxViewportSize` (the larger of the device's image size and 4096) is what `glViewport` clamps to and `GL_MAX_VIEWPORT_DIMS` says.
- Textures are at most the smaller of the device's image size and 4096.
- A buffer's store is at most 1 GiB (`GLBuffer.maxBytes`): the host allocation cannot fail softly, so a larger one is `GL_OUT_OF_MEMORY`.
- A SPIR-V binary is at most 1 Mi words with an id bound of 1 Mi; arrays in a block or of samplers at most 65536 elements, a block flattens to at most 4096 uniforms and 1 MiB, structures nest 8 deep. Past a limit the link fails with a log.
- Every sum or product of numbers a caller gave is made wide or overflow-checked: a rectangle past an edge, an offset past a buffer or a draw's element offset past its buffer is `INVALID_VALUE` or `INVALID_OPERATION`, never a trap. A float state read as an integer is rounded and clamped (NaN is 0); a float given as an enum that no enum holds is `INVALID_ENUM`.
- A buffer-backed vertex array is bounds-checked where the library reads it (the conversion and misaligned paths, and an unindexed native read): an element past the buffer's end reads as zero. A native array is read in place only where every vertex the draw reaches (for an indexed draw, up to the greatest index, kept with the element buffer until its bytes change) lies in the buffer; the lowering is not robust-buffers and nothing relies on it.
- Render-to-mipmap (`GL_OES_fbo_render_mipmap`) is advertised: a texture's level is an attachment where it exists and the image holds it. `GL_ALPHA`, `GL_LUMINANCE` and `GL_LUMINANCE_ALPHA` textures are not colour-renderable.

## Bugs fixed by the review

Blend factors (`SRC_ALPHA_SATURATE` is a source factor only); `glClear` ignoring the colour mask inside a scissor; the overflows above; float to integer conversions; negative buffer sizes of the info getters; texels given to a level before level 0; a surface left bound after `eglMakeCurrent` to another; pipelines of a re-linked program that was not in use; timed fence waits; `eglTerminate` keeping fences; unchecked buffer vertices and unbounded SPIR-V; every `glGet*` walking the framebuffer's completeness (now only the queries of its bits do, and only when asked).
