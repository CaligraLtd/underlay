# Translated shader cache

After building the Mesa series on Apple silicon, run
`python3 tests/mesa/cache.py`. Supply a Meson build directory to test a
private driver. The test needs the same tools as `tests/mesa/run.sh`.
Use `--stress` for 100 additional process launches in groups sharing a
cache directory, with up to four clients in flight.

The probe creates a temporary Mesa cache and chooses the multi-file
backend for fault injection. It checks all of the following.

- Compute pipelines can be recreated while the originals are live,
  even with the disk cache disabled. Different specialization constants
  still require compilation. The check requests failure on cache miss.
- Three fresh graphics processes use zero, one and four compiler workers.
  Each records eight command buffers and checks 1,024 pixels. Only the
  first process should translate the shaders.
- Swapping otherwise intact entries across keys and truncating entries
  both trigger retranslation. A subsequent process must reuse the repairs.
- A fresh process with forced robustness misses the original compute
  entries. Returning to the original settings reuses them.

The reported creation times include synchronous Metal work. The separate
`MESA_KK_COMPILE_LOG=1` translation line measures NIR lowering, optimization
and Metal source generation for a pipeline. It excludes SPIR-V ingestion,
disk lookup, Metal compilation and subsequent waits on the render workers.
Run comparisons with Metal's cache warm on both sides. A reduction in
translation time alone does not establish a frame-rate improvement.

## Format and lifetime

Patch 0012 adapts [Steamac's Mesa patches 0054 and 0055](https://github.com/fxgl/steamac/tree/82976cf1ccc9bc8444e8c585bbbd5fc8dadd029c/host/kosmickrisp/patches).
It uses Mesa's weak device cache and disk cache. The existing Underlay
shader log and Metal warmup remain independent. Mesa honors
`MESA_SHADER_CACHE_DIR`, `MESA_SHADER_CACHE_MAX_SIZE` and
`MESA_SHADER_CACHE_DISABLE=true`. The latter disables disk reuse while
live pipelines can still share shaders. Disk eviction targets the
configured size and may temporarily exceed it.

`underlayd` defaults to 256 MiB in the per-user Darwin cache under
`io.github.seg6.underlay`. A test copy with an absolute
`UNDERLAY_SUPPORT` path uses its own `Caches` subdirectory. An explicit
Mesa directory or size takes precedence. If the private directory
cannot be resolved, only the in-memory cache is used.

The cache identity covers the driver build ID, envelope version, GPU
family, MSL target, workarounds and forced robustness. Each entry binds
its serialized metadata and payload to its disk key with BLAKE3. This
extends the integrity idea from Steamac 0076 to both precompiled NIR
and translated shaders. The checksum detects accidental damage and
misplaced files. It cannot authenticate an untrusted cache directory.
Use a private host directory outside guest shares. Application cache
imports and pipeline binaries do not write their raw contents to disk.
