# KosmicKrisp regression tests

After building the Mesa series on Apple silicon, run
`tests/mesa/run.sh`. Pass a different Meson build directory as the first
argument when testing a private checkout. The script uses Homebrew Vulkan
headers, the Vulkan loader and glslang.

The test checks the private Venus import path with two padded row pitches
for the same 740 × 930 Chromium window. Memory queries and the image
layout must agree. Missing, short, misaligned and overflowing pitches
must fail image creation.

It then records two draws on each of eight threads sharing one graphics
pipeline, with a separate command pool per thread. It submits one of those
command buffers and checks every pixel of a 32 × 32 RGBA readback. It
runs once each with synchronous compilation, one worker and four workers.

For the failure case, use a **disposable** Mesa checkout with the full
patch series applied. In `src/kosmickrisp/vulkan/kk_shader.c`, insert
`os_time_sleep(100000);` followed by `return NULL;` immediately inside
`kk_compile_render_pipeline`. Rebuild that checkout and run
`tests/mesa/run.sh /path/to/private/build fail`. Expect one failed pipeline
diagnostic and eight command buffers rejected at `vkEndCommandBuffer`.
The test never submits the failed recordings. Discard the injected change,
rebuild and rerun the normal pixel test before using that build again.

## Push descriptors across internal transfers

Patch 0013 adapts [Steamac's fix](https://github.com/fxgl/steamac/blob/82976cf1ccc9bc8444e8c585bbbd5fc8dadd029c/host/kosmickrisp/patches/0122-kk-isolate-meta-push-descriptors.patch).
Use the matching [Steamac source archive](https://github.com/fxgl/steamac/archive/82976cf1ccc9bc8444e8c585bbbd5fc8dadd029c.tar.gz)
for its Vulkan pixel test. Extract the archive and run
`tests/mesa/meta.sh /path/to/extracted-steamac [mesa-build]`. The script
checks the three inputs by SHA-256 before compiling and runs offline. It
removes the harness's unrelated requirement for geometry shaders.

A red blit or 4× resolve must preserve the application's green texture
whether the push is pending or already uploaded. The shader adds blue,
so expect cyan on a red background in all four cases. A magenta triangle
means the internal transfer replaced the application's texture.
