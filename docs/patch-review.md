# Platform patch review

Reviewed against the 0.2.0 baseline (`4744a9d`). This is a source review.
The failure cases below are test targets unless identified as observed.
The local results below are separate from the baseline findings.

**Keep the platform.** The split between a native window, a VMM owning the
guest and Linux drivers is useful. Direct scanout from shared guest memory
avoids a second CPU upload, the kernel's cursor option keeps pointer movement
independent of most desktop redraws, and the original guest timer remains
available for comparison. The main cost is keeping the contracts between
these components consistent. Make those contracts testable before changing
the graphics stack or reducing safety margins.

## What was checked at 0.2.0

| Component | Evidence |
| --- | --- |
| libkrun | Pinned `9624b41`, 19 patches. The local vendor stamp matches the concatenated series and commit patch IDs match the checked-in diffs. |
| virglrenderer | Pinned `b3a13ac`, two patches. Both local commit patch IDs match. The local stamp differs from the current patch-byte digest. Run the normal vendor build before comparing release binaries. |
| Mesa | Pinned `fec8830`, nine patches. Local HEAD and the series stamp match. Inspected the patched KosmicKrisp sources. |
| Linux | `7.3.8-13`, five distribution and seven Underlay patches. All seven Underlay patch files match their recipe checksums. Inspected the patches and recipe only. |

See the [patch inventory](patches.md) for individual changes.
A matching patch ID establishes matching diff content, never binary provenance.
Record the base, series digest, toolchain, kernel release, SDK, and built
library hashes with each benchmark run.

## Implemented and exercised locally

The [updated series](patches.md) carries 22 libkrun patches, two
virglrenderer patches, ten Mesa patches and seven Underlay kernel patches.
The optional camera module has its own patch and builds against the headers
from the same kernel build. No change to the Linux kernel was needed here.

* The VMM now batches overlapping reconnects, retaining the latest request
  for each port. In a disposable Debian guest the previous VMM left the
  first connector disconnected on the first change. The new one passed six
  successive pairs of mode changes at 120 and 60 Hz. The test probes Linux
  DRM connector modes. It does not measure a compositor or physical panel.
* The VMM checks presentation generations, resets timing on ring replacement
  and disable, and accepts a report that arrives before fence registration.
  The Mac requests the screen's rate and limits oversized external backing
  dimensions when Core Graphics reports a native mode. The benchmark uses
  elapsed intervals, handles sequence resets and scales its 9.5 ms at 120 Hz
  budget to each measured cadence.
* Metal copies now validate the whole mapping, commit damage after successful
  completion and request a full redraw after failure. The pixel test passed
  for a 3420-wide console, changed offset and stride on a reused resource,
  channel conversion and invalid pitch. Forced GPU failure remains untested.
* In an offscreen Metal test on an M4 Pro, a stalled 3840 × 2160 output
  at 60 Hz forced every one of its frames to drop. On the other output
  (2560 × 1440 at 120 Hz), shortening the busy-buffer wait from 12 ms to
  500 µs reduced missed deadlines from 591/1080 to 21/1080. The median of
  three runs’ p95 times from scheduled start to completion fell from
  14.585 ms to 4.976 ms. Each phase ran for three seconds per run. With
  both outputs available the test missed 1/1080 and 0/540 deadlines.
  This measures contention in a synthetic copy workload. Guest rendering,
  the compositor, physical panels and input latency need separate tests.
* The Mesa draw test checked pixels from concurrent recordings. Core Audio
  tests included silent playback and simulated loss of a device. See the
  [sound test instructions](peripherals.md#sound) for the upstream test
  exclusions and remaining checks.
* A disposable Debian guest installed the bundled kit, loaded the camera
  module, retried an unmounted share and completed two simulated USB
  attach and release cycles. A TCP echo service became reachable again
  after restarting gvproxy. A separate boot delivered an Ethernet frame
  to an isolated socket in place of socket_vmnet. With nested virtualization
  enabled Linux created a KVM VM with a 36-bit IPA. The same probe passed
  with an Arch disk and its own /boot/Image loaded directly. The Arch EFI
  boot stalled with nesting enabled and booted normally with it disabled.
  Underlay now boots every kernel directly and builds libkrun without EFI. The probe stops at VM creation.
* Machine-specific sharing and resources can be edited while a different
  machine runs. Access changes take effect at the next boot. Guest writes
  reached a private writable host folder and failed on the read-only one.
* Free-page replacement is automatic when supported. In one paired sample
  with four vCPUs and 4096 MiB of RAM, three 1 GiB tmpfs writes took
  240/230/224 ms with replacement and 237/194/147 ms with the diagnostic
  override. These times include guest command overhead. Nine seconds after
  unlink, vmmap reported 706/703/712 MiB versus 1.7/2.3/2.3 GiB. Measure
  interactive workloads before drawing a conclusion about desktop latency.

Run `dist/dev-build.sh`, then `python3 tests/platform.py --memory` on a Mac
with a cached Debian base and matching kernel and kit. The script clones
the base and tests only the disposable VMs. Run
`cargo test -p underlayd metal_scanout_pixels -- --ignored` for Metal and
`cargo test --release -p underlayd mixed_refresh -- --ignored --nocapture`
for the two-output timing test. Run `bash tests/mesa/run.sh` for Mesa.
Use `--check-kit --network` with the platform test for proxy recovery.
For an isolated bridge and nested VM test, build `tests/kvm.c` with an
arm64 Linux compiler and pass `--check-kit --bridge --kvm-probe PATH`.
The bridge fixture serves DHCP, ARP and two DNS lookups over a private
Unix socket. It replaces the socket between lookups and checks that a guest
localhost service stays private. Use the same kernel image and kit as the
app under test.

## Public issue triage

The [fork's memory report](https://github.com/ratchethq/underlay/issues/1)
motivated the comparison above. The [USB tracker](https://github.com/ratchethq/underlay/issues/10)
describes that fork's implementation. The [USB picker](peripherals.md)
now offers a specific device for one session. Verify actual exclusive
capture, removal during I/O and release with a storage device and a
[security key](https://github.com/ratchethq/underlay/issues/7). Fedora
compatibility still needs testing. [Camera and audio](https://github.com/ratchethq/underlay/issues/13)
use separate paths. Test live capture and revocation, microphone denial,
Bluetooth route changes, sleep and wake on hardware. Check physical LAN
connectivity separately with an administrator-provided bridge.

## Baseline findings and remaining checks

The following analysis records the original failure modes and proposed
acceptance tests. The results above cover only the cases exercised so far.

### 1. Match a presentation to its original display

In the baseline, `Pacer.tick` sends generation and sequence. The
`Frame::Shown` handler in `crates/underlayd/src/control.rs` passes only
scanout, sequence and timing to `Presents::shown`. Meanwhile
`Display::configure` starts sequence numbering over on a size change.
A delayed report for frame 500 of a previous generation can satisfy frame 1
of the next one and supply the wrong refresh period. `release_now` releases
pending work but leaves the vsync timeline intact for up to 250 ms.

Carry generation through the last comparison. Retire the old pending fence
exactly once and clear the timeline on disable, resize, refresh change and
physical display replacement. Test a late old-generation report both before
and after the new frame is pending. Exercise a 120 Hz to 60 Hz transition
at identical resolution, which can retain the same surface generation.
Also check the 120 Hz preference in `Pacer.attach` against actual 60, 120
and higher-rate external display callbacks.

There is a second, lower-level identity loss in libkrun 0006.
`virtio_gpu.rs` iterates the enabled scanouts of a flushed resource,
but `present_blob` resets a single `pending_present: Option<u32>` on every
iteration. Only the last output determines whether the command waits.
`worker.rs` completes by scanout bit and replaces a previous pending entry.
For a resource shared by mirrored outputs, track one command with a set of
pending outputs or explicitly choose a pacing master. Test reversed output
order, one hidden output, replacement before the event fd is drained and
disconnect during a pending flush. Assert one response per descriptor.

### 2. Make display copies transactional

The baseline `Display::blob_texture` looks up a cached texture by resource,
dimensions and pixel format before checking the layout. A texture view also
depends on offset and row pitch. Validate each layout, then reuse only a
matching mapping and view. Test a resource reused with changed layout and
the same dimensions. In virglrenderer 0001 the explicit LINEAR modifier
path checks one plane and zero offset, then strips the modifier description.
Compare the requested row pitch with the actual linear subresource layout
and reject unsupported combinations explicitly.

`Display::present_blob` records damage history with `wrote` before obtaining
a command buffer or encoder. It waits for completion but does not check the
Metal command's outcome. On failure, leave the slot invalid, carry a full
repaint into the next successful frame, and count the error. A forced
encoder failure followed by a one-pixel update should recover a complete
image. Include a same-size BGRA/RGBA change and the padded 3420-pixel
console path. Linux 0104 and 0105 make damage and channel ordering part of
the same end-to-end test.

### 3. Bound interference between outputs

The baseline `free_slot` can sleep for 12 ms in 500 µs increments. The
same GPU worker services control and cursor work. That wait alone exceeds
one 120 Hz interval (8.33 ms). The subsequent Metal completion wait adds
another synchronous dependency. Measure wait time by output and correlate
it with pointer latency on the other output. First test a short bounded
wait and existing dropped-damage accumulation on blob frames. Keep the
guest source alive through GPU completion. An asynchronous copy needs
explicit source ownership and fence completion before guest reuse.

At 6400 × 3600, four BGRA surfaces alone need about 352 MiB. A full
60 Hz copy moves 5.53 GB/s of pixel payload before accounting for source
reads, compositing or additional buffers. At 3840 × 2160 it moves
1.99 GB/s. These are arithmetic estimates. Validate automatic native
sizing on rotated and scaled panels and report actual copied pixels.
The VMM now allocates padded-row scratch space lazily for 2D use. Large
surfaces alone do not establish the cause of the reported pink frames.

### 4. Fail visibly when a graphics pipeline cannot compile

Mesa 0006 returns success when the render compile is queued.
`kk_shader_render_pipeline` can later return NULL. In `kk_cmd_draw.c` the
dirty vertex path then skips setting the render pipeline and continues.
Propagate failure into command-buffer error handling, report a single
diagnostic per pipeline and distinguish warm-up from live compilation.
Check a forced compile failure against a known-good draw in the same pass.
Compare the default pool with `MESA_KK_COMPILE_THREADS=0`. The process-wide
`kk_compile_pool_device` is assigned before every `call_once`. Use a
device-owned pool or pass immutable initialization data once. Concurrent
pipeline creation must not depend on unsynchronized writes to a global.

Mesa 0002 hoists direct unrolls into pre-render compute work. 0003 omits
barriers for those unrolls. Direct arguments alone do not establish that
index data is independent of earlier GPU writes. Check generated indices,
primitive restart, tessellation mixed with unrolls, and consecutive render
passes against a build without 0002–0003. Verify identical output hashes
before using throughput gains as a release criterion. Test virglrenderer
0002 with browser startup and repeated map/unmap on Debian and Arch.
The guest's GL version overrides in `50-underlay-mesa.conf` are compatibility
choices. Track feature tests separately from the reported GL version.

## Kernel decisions

* **0101 and 0107** keep the optional host-paced path. One callback and
  event live on each output. Validate serialization across modesets and
  unplug under a delayed fence with a debug kernel. Assert no duplicate
  events, leaked callbacks or backwards timestamps. The timestamp is
  guest callback time. The VMM can release 2 ms before predicted vsync
  or after a 50 ms fallback. A release therefore cannot certify a visible
  frame. Compare timed, reported, unshown and deadline releases separately.
  Capture guest commit, host copy, layer update and display-link timestamps
  on a common trace before tuning the lead.
* **0102** keep the opt-out for compositors that lack hotspot support.
  Verify negative cursor coordinates, high-DPI themes and the transition
  between outputs with different scales. Compare cursor position with
  visible click targets at all four edges.
* **0103** verify that AC, battery, lid and clock recover after wake,
  including desktop Macs with no battery. Count power notifications and
  idle wakeups before changing the reporting cadence.
* **0104–0105** compare incremental damage with forced full-frame copies
  across alternating buffers and direct scanout. Check output orientation,
  channel order and opacity using a deterministic pattern.
* **0106** keep compatibility for older Mesa. Add checked rounding and a
  size-limit check before allocation. Test the 16 KiB boundary on both
  sides, already-aligned sizes and rejected out-of-range requests.

Run kernel variants on the Linux build host with distinct package releases.
Pair the kernel, builder modules and kit from the same build. Start with
the existing `host_vblank` toggle before paying for another kernel build.

## Peripherals and storage

| Path | Baseline finding | Change and acceptance test |
| --- | --- | --- |
| Playback and microphone, libkrun 0012–0013 and 0018 | Both Core Audio callbacks take the streams write lock and touch guest queues under another lock. Output start can log an error and return success. Input changes the stream state before opening the device. | Roll back failed starts, expose failures to the guest, track underruns and callback time. Move queue access to a worker using bounded preallocated audio buffers. Test denied capture, Bluetooth switching, sleep, rapid start/stop and a late buffer followed by a successful new stream. |
| Networking, 0009 and 0011 | Reconnect is triggered on transmit and limited to once a second. A listening guest may have no outgoing traffic. | Restart the proxy with an idle guest, immediately try a forwarded connection, then verify DNS and traffic in both directions. If recovery needs outbound traffic, re-register on proxy readiness and replay port forwarding. |
| Shared folders, 0017 | `underlayd` defaults to UID/GID 1000. Simplified ownership and one-second attribute caching support faster lookups. The guest mount script enumerates tags once per boot and returns success even if individual mounts fail. | Distinguish saved, attached and mounted folders in the UI. Report mount results. Test a guest with another UID, host atomic saves, already-open guest files, rename, read-only access and reboot. Live removal needs a mount-drain and detach protocol. Preserve the restart requirement until both sides acknowledge detach. |
| Keyboard, trackpad and mouse | The Mac supplies the input stream. A working USB mouse alongside a stalled internal pointer warrants isolating source selection before changing the guest driver. | Trace contact counts and cancellation across focus loss, lid sleep and wake. Test one finger after two-finger scroll, click-drag during unplug and a switch between mixed-DPI displays. Record event counts without recording keystrokes. |

## Release evidence

Use the [benchmark harness](benchmarking.md) for controlled comparisons.
Hold hardware, resolution, refresh, power source, guest versions and workload
constant. Run cold and warm starts separately and repeat each configuration
three times. Include one display, mixed 60/120 Hz, mirrored, scaled external,
lid closed and hidden-window cases. Collect per-output p50/p95/p99 frame
interval, missed refreshes, dropped and deadline frames, copy bytes, CPU,
memory, wakeups and audio discontinuities. Capture failures before averaging.

Block a release on a lost fence, stale image after recovery, stuck input,
unexpected writable share or unrecoverable audio loss. Compare performance
to the previous release on the same machine and publish the spread. Choose
thresholds from repeatability data. A fast single-display average can hide a
consistent hitch on a second output.

### Verification commands

Run `guest/tests/kernel.sh` for an offline check of recipe order, complete
patch coverage, checksums of local inputs and the format of upstream pins.
Pass a makepkg source cache as its first argument to verify both upstream
archives and apply the incremental patch and every local patch in a
temporary tree. For 7.3.8 that directory must contain `linux-7.3.tar.xz`
and `patch-7.3.8.xz`. Allow room for the extracted source tree. The full
AArch64 build still checks the effective kernel configuration.

Run `guest/tests/kit.sh` on macOS with bsdtar and shasum. It makes small
packages, rejects duplicate candidates and a mismatched boot image, and
exercises updates, interrupted installs, damaged archives and rollback
without modifying a guest. Boot a real imported guest to verify depmod,
SELinux policy and systemd ordering. Check `systemctl status underlay-kit`
and compare `uname -r` with the release in `/etc/underlay/kit-version`.

Release builds transfer `SHA256SUMS` alongside Image, builder.img and the
packages. The kit has its own manifest checked when installing or repairing
modules. These checks detect mixed or damaged artifacts. Trust still comes
from the app and its read-only share. An interrupted install retries at next
boot. Files already unpacked can remain on disk until then.

For comparisons set `UNDERLAY_BENCH_APP` to the exact app bundle being
tested, for example `UNDERLAY_BENCH_APP=/Applications/Underlay.app cargo run
-p underlay-bench -- meta`. The JSON field `bundled_kit` records the release,
package filenames and kit digest. It stays null for an unspecified or
inconsistent kit. Record the active guest separately, especially for Arch
machines which install packages on disk.

## Where to spend the next performance pass

The 0.3.0 candidate uses the same direct-boot kernel and guest kit on all
four distributions. Keep that control for the following experiments. Use
a pinned guest filesystem and the same Mac power state. Change one thing
at a time and record p50, p95 and p99 alongside wrong pixels, missed
deadlines, idle power and memory use. A faster frame that arrives too late
doesn't help.

1. **Find where damage becomes a full frame.** In two Debian Plasma runs
   per clock source, all 672 steady frames were full-screen for a 64 × 64
   GTK repaint. The [test](../tests/graphics/README.md) sees the rectangle
   published to the host. It cannot say which component enlarged it. On
   the M4 Pro, the standalone 4K Metal test at the candidate revision took
   165–169 µs median for clipped copies and 692–704 µs for full copies.
   This measures one stage of a synthetic workload.

   Compare the compositor's atomic FB_DAMAGE_CLIPS, the rectangle after
   Linux 0104, libkrun's RESOURCE_FLUSH, and the actual region copied by
   Display::present_blob. Record the scanout, buffer ID and sequence
   with each area. Repeat for GNOME, Plasma and Hyprland with a blinking
   caret, pointer motion, scrolling and fullscreen video. Fix the first
   stage that discards valid damage. If clips survive but two distant
   updates become one large rectangle in Region::union, test a small
   bounded list of rectangles against the current single blit. Require
   identical output after dropped frames, buffer reuse and mode changes.
2. **Measure queue blocking separately from GPU time.** The VMM waits for
   Metal completion before returning a guest buffer. Profile queue delay,
   execution and wakeup separately. If the wait blocks cursor work or the
   other display, prototype completion-driven release with bounded
   in-flight frames per screen. Keep the guest resource pinned and prevent
   reuse until the GPU has finished reading. Handle unmap, mode changes
   and failures. Recheck a stalled secondary display with the mixed-refresh
   test and then real panels. Keep presentation feedback distinct from
   safe source reuse.
3. **Fix rendering before advertising additional driver capabilities.**
   The [border probe](../tests/graphics/border.py) reproduced incorrect
   color samples on Debian. KosmicKrisp's experimental custom borders
   improved color sampling but broke standard shadow comparisons in three
   trials. Preserve native comparison samplers and cover filtered shadows,
   gathers and swizzled views before considering an extension change.
4. **Protect the ordinary desktop from optional costs.** On this M4 Pro
   running 240 short processes with nested virtualization enabled took
   22–27% longer on Arch and Fedora. Keep KVM opt-in. Keep memory
   reclamation enabled. In the Debian memory test, nine seconds after the
   third 1 GiB write and delete the process used about 913 MiB with
   reclamation and 2.4 GiB without. Measure allocation latency too before
   changing the batching policy. For development workloads, compare an
   incremental build on the guest disk and a shared tree, separating
   metadata round trips from compiler time before extending cache lifetimes.
