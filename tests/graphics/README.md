# Graphics comparisons on a disposable Wayland guest

Use a powered-off **test image** with Plasma, GNOME or Hyprland, automatic
Wayland login as UID 1000, a systemd user session, Python 3, GTK3 and the
current kit. The harness detects the Wayland socket. Place
the base metadata containing `arguments=` beside it as `disk.img.conf`.
Use the same signed VMM, kit, kernel and disk for all variants.

```sh
for variant in host guest hotspot full; do
    python3 tests/graphics/compare.py --variant "$variant" \
        --base "$FIXTURE/disk.img" --kit "$APP/Contents/Resources/kit" \
        --vmm "$APP/Contents/Helpers/underlayd" --kernel "$IMAGE" \
        --cli "$APP/Contents/Helpers/underlay" --out "$RUN/$variant"
done
python3 tests/graphics/report.py "$RUN"/{host,guest,hotspot,full}
cargo test --release -p underlayd alternating_damage -- --ignored --nocapture
```

Each run gets a separate APFS clone, four vCPUs, 4 GiB RAM and one virtual
1920×1080 display at 60 Hz or 120 Hz (add `--hz 120`). No network is configured. A Mach receiver
timestamps frame messages and acknowledges the newest completed frame
at each simulated vsync. The optional display clock below substitutes
the Mac's refresh timeline. Neither path presents a window or measures
physical input or panel scanout.

The GTK3 client changes the same 64×64 patch of a 960×540 window over
240 frame callbacks. It requests a small repaint in the baseline. Each
variant changes one setting relative to `host`.

| Run | host_vblank | cursor_hotspot | GTK repaint |
| --- | --- | --- | --- |
| host | 1 | 0 | 64×64 |
| guest | 0 | 0 | 64×64 |
| hotspot | 1 | 1 | 64×64 |
| full | 1 | 0 | Whole window |

The daemon's presentation feedback stays enabled even when the kernel
does not wait for it. After the animation, the harness waits two seconds for window effects,
counts idle frames for 1.4 seconds and sends 120 absolute
pointer reports to the guest at roughly 10 ms intervals, without clicks.
`planes.txt` lists the visible DRM planes for an atomic client, then
the result after requesting hotspot support. An errno of 95 means the
second capability is unsupported.

`trace.json` contains host records beginning with event name and receive
time in CLOCK_UPTIME_RAW nanoseconds. Frame fields then follow
`crates/underlayd/src/mach.rs` through the release reason. Vsync rows end
in generation, sequence and scheduled tick. `ticks.txt` logs guest
monotonic ns and GDK frame time in µs. The report compares intervals
within each clock domain, skipping initial client ticks and window
transitions. Flush to receive includes the Metal copy and Mach delivery.
Neither measure establishes when pixels were visible on a panel.

`empty_slots` counts scheduled ticks between consecutive acknowledgements
that had no new frame. A frame can also be replaced before acknowledgement.
`unacknowledged` counts steady frames whose generation and sequence were
never reported, including checks outside the steady window. Check `dropped`
separately. This is
the change in the VMM surface starvation counter within the steady window.
The 25 ms counters are retained for older runs. At 120 Hz a single empty
slot already produces a 16.67 ms interval. `atomic.txt` records KWin messages
mentioning atomic modesetting, if any.

## Input to a matching frame

Add `--latency --hz 120` to the same command with a fresh output directory.
This replaces the animation with a fullscreen GTK3 test. Only this test
maps the disposable guest's IOSurfaces. It reads a single pixel within the
64×64 marker, away from the pointer. The receiver timestamps each frame
before reading the marker. Vsync rows append the observed marker color and
that frame's receipt time. The runner injects a space press, primary click
and high-resolution wheel step in sequence, waiting for the opposite color
on an acknowledged frame before proceeding. A timeout fails the run.
A seeded pause of 41–81 ms between actions varies their phase.

After four warmup cycles the report includes 80 samples per action.
`receive_ms` runs from the control send to the receipt of the matching
acknowledged frame. `tick_ms` ends at its scheduled synthetic refresh.
`handler_to_draw_ms` measures GTK event handling to entry into the draw
callback on the guest clock. All three arrays give median, p95, p99 and
maximum in milliseconds. At 80 samples nearest-rank p99 equals the maximum.
The test excludes capture, AppKit, WindowServer and the panel. It exercises
discrete inputs, with no simulation of sustained scrolling or momentum.

## Findings on 15 December 2026

Two passes on Debian Plasma produced GTK callback p95 of 19.15–19.24 ms
with host pacing and 17.72–18.28 ms with guest pacing. Neither had
intervals above 25 ms after warmup. This small, synthetic sample cannot
justify changing kernel defaults. The atomic client saw two planes by
default. With hotspot negotiation required it saw one until opt-in. Both
settings produced framebuffer updates and zero cursor move messages during
the pointer sweep. Check other compositors before drawing conclusions about
the cursor plane. The two hotspot runs overlapped during startup, so their
timings are excluded.

Every observed steady-state frame had full-screen damage, including with
small GTK repaints. The standalone Metal test therefore compares the two
copy paths directly. It alternates two 3840×2160 buffers, checks pixels
at three rows after every copy, and prints 240 raw durations per pass after
16 warmup frames. Clipped copies measured 161 µs median in both passes,
against 643 and 645 µs for full copies. Investigate where damage becomes
full in the compositor and kernel before claiming that gain on the desktop.

## Zink texture borders on a disposable Debian guest

Run `python3 border.py` inside a logged-in Debian GNOME guest with Python
3, libEGL, libGL, Mesa llvmpipe and Zink/Venus. The test uses private
surfaceless EGL contexts and needs no compiler or Python packages. It
rejects renderer fallback and exits with status 1 on pixel differences.
The current driver can fail the custom-border checks. Run this explicitly
when evaluating changes to sampler support.

The three RGBA8 output pixels sample the left border, the center of a
1×1 texture and the right border. The probe checks standard and custom
colors, red-channel gather, RGBA16F and RGBA8UI textures, and LEQUAL
comparison sampling of a DEPTH_COMPONENT32F texture. Both shadow
references must pass for the interior depth of 0.9. Only 0.125 should
pass for the custom border depth of 64/255. The opaque-black shadow
control catches regressions when custom border support is enabled.

Use `python3 border.py --time` to also measure batches of 32 blended
512×512 RGBA8 draws on Zink. It discards five warmup batches and reports
the median and p95 of 30 batches per color, measured in guest wall time
through `glFinish`. This includes submission and synchronization.

## Host layer cost

```sh
swiftc -O host/Sources/Underlay/Tiles.swift tests/graphics/layers.swift -o /tmp/layers
/tmp/layers
```

This times 2,000 calls after 100 warmup iterations per case on detached
Core Animation layers. It excludes WindowServer, GPU work and display time.

## 0.3.0 desktop comparison on 16 December 2026

On one M4 Pro, the 120 Hz marker probe gave the following pooled results
using the candidate helpers from defc557. Each boot contributed 80 presses,
80 clicks and 80 wheel steps after warmup. Two runs concurrent with another
guest installation are excluded. Compare desktop and distro pairs cautiously.
A controlled compositor comparison would use the same underlying image.

| Fixture | Boots | Input to simulated refresh p50 / p95 (ms) | Partial / steady animation frames |
| --- | ---: | ---: | ---: |
| Arch Hyprland | 2 | 8.59 / 12.52 | 94 / 94 |
| Debian 13 Plasma | 2 | 17.54 / 23.20 | 0 / 113 |
| Fedora 45 Plasma | 3 | 17.47 / 22.69 | 0 / 111 |
| Ubuntu 26.04 GNOME | 2 | 17.74 / 21.21 | 0 / 110 |

The animation column comes from a separate run per desktop. All four had
zero empty slots in the short steady windows. Ten Arch frames were replaced
before acknowledgement. These results cannot establish sustained smoothness.

Both Plasma fixtures produced 120 full frames and zero cursor moves in
the pointer sweep. GNOME sent 19 full frames against 15 at idle. Hyprland
sent 120 cursor moves **and** 120 full frames. Requiring hotspot negotiation
on Arch reduced the full frames to two and eliminated separate cursor moves.
Repeat the sweep with input latency and primary plane tracing before
changing defaults.

On Fedora with the current settings KWin reported disabling atomic mode
setting. In two separate 3024×1964 traces the kernel reported zero clips
on all 478 calls per run and 239 full flushes per run. See KWin 6.8.4's
[capability check](https://github.com/KDE/kwin/blob/v6.8.4/src/backends/drm/drm_gpu.cpp#L194-L201)
and [damage property](https://github.com/KDE/kwin/blob/v6.8.4/src/backends/drm/drm_pipeline.cpp#L294-L296).
Two A–B–B–A comparisons at 120 Hz (one per Plasma fixture) found no
partial frames with either setting. The four hotspot runs had 23 empty
refresh slots in total against zero in the controls.

## Sustained scrolling

Use `--motion 1440 --hz 120` for a 12-second nominal sweep, or
`--motion 7440 --hz 120` for about a minute. Add `--panel retina` to
pass the 3024×1964, 301×196 mm display profile to the guest. The default
1920×1080 mode omits physical dimensions. Check the compositor's actual
scale before comparing runs. Keep other guest sessions and builds stopped.

A fullscreen GTK3 client repaints a scrolling list on each frame callback.
The receiver reads one pixel of a 16-shade marker from each completed
surface. The report counts changes at each refresh, including
refreshes with no frame in the denominator. A repeated shade counts as
a repeat, so advancing by a multiple of 16 frames can undercount changes.
A missing marker invalidates the run. The list is drawn with Cairo. It
measures software repaint and compositor throughput in addition to the
VMM's presentation work. It excludes physical input, a real browser,
WindowServer and actual panel scanout.

`partial` counts nonempty subrectangles. `unchanged` and
`pointer_unchanged` count zero-area damage separately. A verified
unchanged frame still gets a presentation acknowledgement.

Add `--patch` to a motion run to animate only the 128×128 logical-pixel
marker. This holds the display mode, window size and measurement point
constant while changing how much the client repaints.

For a second full-screen client, add `--gl` to a motion run instead of
`--patch`. It needs GTK3 with GtkGLArea, libGL and a working desktop
OpenGL 3.2 context. The harness combines `opengl.py` and `animate.py`
before sending the script to the guest. The GL variant draws the same
stripes and marker with one fullscreen triangle and a fragment shader.
Check `renderer.txt` for the renderer string. The run fails if the
renderer does not report Venus.

Use `--egl` in place of `--gl` to run the same shader on a Wayland EGL
window. This variant needs libEGL and libwayland-egl. GTK sets up the
fullscreen window. The client then submits with `eglSwapBuffers` and
swap interval one, without the GTK frame clock or the GL widget. The
EGL client logs only the monotonic start of each draw in `ticks.txt`.
The GTK clients log the GDK frame time in microseconds and the previous
timing record's completion flag and refresh interval in microseconds.
An incomplete record with interval zero and steps of 16,667 µs means
GDK is falling back to its own clock. Older two-column logs still work.

The EGL client services GTK events between swaps. Otherwise it can
miss shell pings and trigger a compositor's unresponsive-window prompt.
Check `trailing_unchanged_ms` alongside the longest completed gap.
The latter cannot capture an image that stays frozen until the end.

The comparison includes the application's buffer management and
presentation path. It cannot isolate shader time or predict direct
scanout, Vulkan, browser or video performance. All three paths use
the same guest desktop and the same Metal copy into the IOSurface.

During the absolute pointer sweep, `pointer_shapes` counts cursor images
and hide requests. `pointer_moves` counts position messages. A compositor
can issue more than one message for a single pointer report.

## Built-in display clock

```sh
xcrun swiftc -O tests/graphics/clock.swift -o target/display-clock
```

Add `--display-clock "$PWD/target/display-clock"` to the comparison
command. The helper requests the selected rate with a CADisplayLink on
the built-in screen. Keep the screen awake. Each `link` record contains
the receiver time, vsync, target vsync and callback time in nanoseconds.
The receiver acknowledges only the newest frame received by the vsync,
even if another frame arrived before the callback. Check `link_hz` in
the motion report against the requested rate. Empty slots are relative
to the requested rate. These timestamps measure availability at the
receiver and exclude Underlay's layer transaction and WindowServer.

## Applications and pointer movement

Use the same comparison command with a fresh output directory for each
run. For the built-in panel add `--panel retina --hz 120 --display-clock
"$PWD/target/display-clock"`. Run one VM at a time.

- `--app browser --motion 720` opens Firefox, Firefox ESR or Chromium
  in kiosk mode with a disposable profile. A loopback server inside the
  guest serves the document and receives the browser's animation timestamps
  and final scroll offset. Each callback scrolls eight CSS pixels. A strip
  in the document moves with the text. The receiver checks the two end
  markers and counts changes in the strip during scrolling. Compare
  `changed_fps` with `tick_ms_p50_p95` to distinguish new pixels from
  JavaScript callbacks. This measures scripted scrolling, excluding the
  path from a trackpad to the browser. The browser may choose its own
  rendering backend.
- `--app editor` starts Vim or a Vim-compatible vi in Kitty, Konsole or
  GNOME Terminal. It injects alternating X and Backspace keys. The receiver
  samples a band through the middle of the screen away from the caret,
  checks for the same two alternating pixel hashes and verifies the saved
  document in the guest. The first eight actions warm up the test.
  `receive_ms` and `tick_ms` give the median, p95, p99 and maximum delay
  for the remaining 80 edits. The former ends at the matching Mach frame,
  the latter at its scheduled refresh. A timeout can mean missing damage,
  unexpected focus, layout or other animations in the sampled band.
  Inspect the failed run before drawing conclusions about latency.
- `--sweeps 8` extends the pointer phase of a GTK or EGL run to 960
  events, reversing direction at each endpoint. Use up to 16 sweeps.
  `pointer_distinct` counts unique output and coordinate combinations
  across the whole run. The same coordinates recur on the return trip.
  Compare `pointer_moves` and `pointer_full` against the input count.
  A full damage rectangle alone cannot establish that the compositor
  rendered new content.

The application runs end after the workload and omit the pointer phase.
Use the same browser, terminal, screen scale and session when comparing
changes. The receiver's pixel sampling runs only in the harness.

## Wayland resize and presentation stress

Use `--egl --motion 720 --swap-stress sync` with the same base and kit
as a control. Repeat on a separate clone with `--swap-stress auto`.
The first sets `VN_PERF=no_async_present` in the test client. The
second removes that variable and leaves presentation to Mesa. Neither
changes the compositor or the installed session. The test alternates
the requested swap interval every seven frames and changes the native
window width every eleven, checking the EGL surface size after swaps.
The driver may clamp interval zero.

Compare completed swaps, timeouts and marker progress. A blocked client
is a failure. Keep the trace and check the last change of the marker.
A timeout alone cannot distinguish a lock inversion from a compositor
or queue stall. These changing sizes are unsuitable for comparing fps.
