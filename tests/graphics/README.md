# Graphics comparisons on a disposable Plasma guest

Use a powered-off **test image** with Debian 13, Plasma Wayland automatic
login as UID 1000 on wayland-0, Python 3, GTK3 and the current kit. Place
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
1920×1080 display at 60 Hz. No network is configured. A Mach receiver
discards surface rights, timestamps frame messages and acknowledges the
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
does not wait for it. After the animation, the harness sends 120 absolute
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
