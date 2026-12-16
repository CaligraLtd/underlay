//! cargo test --release -p underlayd mixed_refresh -- --ignored --nocapture
//!
//! Offscreen replay of co-phased 60 and 120 Hz full-frame requests on
//! the VMM's single worker. Real Metal conversion, blits and IOSurface
//! ownership, synthetic request times. This excludes guest rendering,
//! Mach messaging, Core Animation, and the panel's own refresh policy.
use super::*;

const MODES: [(u32, u32, u32, u32); 2] = [
    (3840, 2160, 60, krun::DISPLAY_FORMAT_R8G8B8X8_UNORM),
    (2560, 1440, 120, krun::DISPLAY_FORMAT_B8G8R8X8_UNORM),
];
const SECONDS: u32 = 3;

#[derive(Clone)]
#[repr(C, align(16384))]
struct Page([u32; 4096]);

#[derive(Default)]
struct Samples {
    work: Vec<Duration>,
    latency: Vec<Duration>,
    late: usize,
}

fn print_stats(id: usize, mut samples: Samples, s: &Scanout, initial: (u64, u64)) {
    let (width, height, hz, _) = MODES[id];
    let (frames, drops) = (s.seq - initial.0, s.dropped - initial.1);
    let count = samples.work.len();
    assert_eq!(frames + drops, count as u64);
    assert_eq!(count as u32, hz * SECONDS);
    samples.work.sort_unstable();
    samples.latency.sort_unstable();
    let at = |v: &[Duration], percentile: usize| v[(count * percentile).div_ceil(100) - 1].as_micros();
    eprintln!(
        "{width}x{height}@{hz} copied={frames} dropped={drops} late={}/{} work_us(p50,p95,p99)={},{},{} scheduled_to_done_us(p95,p99)={},{}",
        samples.late,
        count,
        at(&samples.work, 50),
        at(&samples.work, 95),
        at(&samples.work, 99),
        at(&samples.latency, 95),
        at(&samples.latency, 99)
    );
}

#[test]
#[ignore = "uses a Metal device for a timed two-screen workload"]
fn mixed_refresh() {
    // Mappings outlive the display and all its autoreleased Metal objects.
    let mut memory = MODES.map(|(w, h, _, _)| vec![Page([0xff334455; 4096]); (w * h).div_ceil(4096) as usize]);
    objc2::rc::autoreleasepool(|_| {
        let displays = Box::leak(Box::new(Displays::new(vec![]).unwrap()));
        let mut display = Display::new(displays, None, None).unwrap();
        let blobs = [0, 1].map(|i| {
            let (width, height, _, format) = MODES[i];
            let blob = krun_display_blob {
                resource_id: i as u32 + 1,
                format,
                width,
                height,
                stride: width * 4,
                offset: 0,
                host_ptr: memory[i].as_mut_ptr().cast(),
                size: (memory[i].len() * size_of::<Page>()) as u64,
            };
            display.configure(i as u32, width, height, format).unwrap();
            for _ in 0..RING {
                display.present_blob(i as u32, &blob, None).unwrap();
            }
            blob
        });
        for (blocked, wait) in [
            (None, BLOB_SURFACE_WAIT),
            (Some(0), Duration::from_millis(12)), // Previous blob wait budget.
            (Some(0), BLOB_SURFACE_WAIT),
            (Some(1), BLOB_SURFACE_WAIT),
        ] {
            eprintln!("blocked={blocked:?} wait_us={}", wait.as_micros());
            let mut stats = [Samples::default(), Samples::default()];
            let initial = [0, 1].map(|id| {
                let s = display.scanout(id).unwrap();
                if blocked == Some(id as usize) {
                    for slot in &s.ring {
                        slot.surface.increment_use_count();
                    }
                }
                (s.seq, s.dropped)
            });
            let start = Instant::now();
            for tick in 0..120 * SECONDS {
                let scheduled = start + Duration::from_nanos(u64::from(tick) * 1_000_000_000 / 120);
                std::thread::sleep(scheduled.saturating_duration_since(Instant::now()));
                // Worst ordering: a stalled output gets the worker first.
                let first = blocked.unwrap_or(0);
                for i in [first, 1 - first] {
                    let hz = MODES[i].2;
                    if tick % (120 / hz) != 0 {
                        continue;
                    }
                    // Change a source row each frame; guest damage unknown,
                    // so the entire source is read even when mostly static.
                    memory[i][0].0[..MODES[i].0 as usize].fill(0xff000000 | tick);
                    let begin = Instant::now();
                    objc2::rc::autoreleasepool(|_| {
                        display.present_blob_with_wait(i as u32, &blobs[i], None, wait).unwrap();
                    });
                    let done = Instant::now();
                    stats[i].work.push(done - begin);
                    stats[i].latency.push(done - scheduled);
                    if done - scheduled > Duration::from_secs_f64(1.0 / hz as f64) {
                        stats[i].late += 1;
                    }
                }
            }
            for (i, samples) in stats.into_iter().enumerate() {
                let s = display.scanout(i as u32).unwrap();
                if blocked == Some(i) {
                    for slot in &s.ring {
                        slot.surface.decrement_use_count();
                    }
                    assert_eq!(s.seq, initial[i].0);
                } else {
                    assert_eq!(s.dropped, initial[i].1);
                }
                print_stats(i, samples, s, initial[i]);
                if blocked != Some(i) {
                    let tick = 120 * SECONDS - 120 / MODES[i].2;
                    let expected = if i == 0 {
                        (tick & 255) << 16 | (tick & 0xff00)
                    } else {
                        tick
                    };
                    assert_eq!(pixel(&mut display, i as u32, 0), 0xff000000 | expected);
                }
            }
        }
    });
}

/// Same two guest buffers and 64x64 animation, changing only the damage
/// metadata. Run separately from mixed_refresh to avoid GPU contention.
#[test]
#[ignore = "uses a Metal device for a timed damage workload"]
fn alternating_damage() {
    const WIDTH: usize = 3840;
    const HEIGHT: usize = 2160;
    const STATIC: u32 = 0xff334455;
    let mut memory = [0, 1].map(|_| vec![Page([STATIC; 4096]); (WIDTH * HEIGHT).div_ceil(4096)]);
    objc2::rc::autoreleasepool(|_| {
        let displays = Box::leak(Box::new(Displays::new(vec![]).unwrap()));
        let mut display = Display::new(displays, None, None).unwrap();
        let format = krun::DISPLAY_FORMAT_B8G8R8X8_UNORM;
        let blobs = [0, 1].map(|i| krun_display_blob {
            resource_id: i as u32 + 1,
            format,
            width: WIDTH as u32,
            height: HEIGHT as u32,
            stride: (WIDTH * 4) as u32,
            offset: 0,
            host_ptr: memory[i].as_mut_ptr().cast(),
            size: (memory[i].len() * size_of::<Page>()) as u64,
        });
        let clip = krun_rect {
            x: 0,
            y: 0,
            width: 64,
            height: 64,
        };
        display.configure(0, WIDTH as u32, HEIGHT as u32, format).unwrap();
        // Alternate ordering across repetitions. Verify both the updated
        // area and an untouched row in every destination surface.
        for partial in [true, false, false, true] {
            let mut work = Vec::new();
            for frame in 0..256 {
                let index = frame % 2;
                let color = 0xff112200 | frame as u32;
                for y in 0..64 {
                    let offset = y * WIDTH;
                    memory[index][offset / 4096].0[offset % 4096..offset % 4096 + 64].fill(color);
                }
                let start = Instant::now();
                objc2::rc::autoreleasepool(|_| {
                    display
                        .present_blob(0, &blobs[index], partial.then_some(&clip))
                        .unwrap();
                });
                if frame >= 16 {
                    work.push(start.elapsed().as_nanos());
                }
                assert_eq!(pixel(&mut display, 0, 0), color);
                assert_eq!(pixel(&mut display, 0, 63), color);
                assert_eq!(pixel(&mut display, 0, HEIGHT - 1), STATIC);
            }
            eprintln!("partial={partial} work_ns={work:?}");
            work.sort_unstable();
            eprintln!(
                "partial={partial} work_us(p50,p95,p99)={},{},{}",
                work[119] / 1000,
                work[227] / 1000,
                work[237] / 1000
            );
        }
    });
}

/// Replay the backing size in #19, the panel cap, then rotation and return
/// on the same external output. A full-size blit and an RGBA conversion
/// must both reach the last row after changing pitch and reusing a blob.
#[test]
#[ignore = "requires a Metal device and a 6400x3600 IOSurface ring"]
fn scaled_external_scanout() {
    let mut memory = vec![Page([0; 4096]); (6400u32 * 3600).div_ceil(4096) as usize];
    objc2::rc::autoreleasepool(|_| {
        let displays = Box::leak(Box::new(Displays::new(vec![]).unwrap()));
        let mut display = Display::new(displays, None, None).unwrap();
        for (width, height) in [(6400u32, 3600u32), (3840, 2160), (2160, 3840), (3840, 2160)] {
            let pitch = width.next_multiple_of(64);
            let last = ((height - 1) * pitch) as usize;
            for (format, expected) in [
                (krun::DISPLAY_FORMAT_B8G8R8X8_UNORM, 0xff123456),
                (krun::DISPLAY_FORMAT_R8G8B8X8_UNORM, 0xff563412),
            ] {
                display.configure(1, width, height, format).unwrap();
                memory[last / 4096].0[last % 4096] = 0xff123456;
                let blob = krun_display_blob {
                    resource_id: 1,
                    format,
                    width,
                    height,
                    stride: pitch * 4,
                    offset: 0,
                    host_ptr: memory.as_mut_ptr().cast(),
                    size: (memory.len() * size_of::<Page>()) as u64,
                };
                display.present_blob(1, &blob, None).unwrap();
                assert_eq!(pixel(&mut display, 1, height as usize - 1), expected, "{width}x{height}");
                memory[last / 4096].0[last % 4096] = 0;
            }
        }
    });
}
