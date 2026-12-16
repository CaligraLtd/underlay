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
timestamps frame messages and acknowledges the
newest completed frame at each simulated vsync. It does not involve AppKit,
WindowServer presentation, physical input or a real display clock.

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
