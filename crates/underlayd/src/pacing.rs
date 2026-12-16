//! Pacing the guest from the Mac's display.
//!
//! A guest booted with `virtio_gpu.host_vblank=1` fences each flush of its
//! screen and sends its compositor the page flip event only when that fence
//! signals. libkrun holds the fence while `present_blob` says the frame is
//! pending; this releases it in step with the vsync of the Mac's screen that
//! will show the frame, so the guest draws one frame per vsync of the Mac's
//! instead of on a timer of its own that drifts against it.
//!
//! The app reports each frame it has seen shown, with the vsync's time and
//! the refresh period, from its display link. That gives the screen's vsync
//! timeline, and a timer here releases each frame on it, a little before
//! the vsync that shows it so the guest has most of a period to draw the
//! next. For a quick guest, shorten this head start so it is less likely
//! to replace the first frame before the vsync. With
//! no recent timeline (the display link was idle) a frame is released when
//! the app reports it, and one never reported (the window is hidden, the
//! app is gone) after [`DEADLINE`].

use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Condvar, Mutex};
use std::time::Duration;

const MAX_SCANOUTS: usize = underlay_proto::MAX_SCANOUTS as usize;

pub const DEADLINE: Duration = Duration::from_millis(50);

/// How long a timeline stays good without a fresh vsync from the app.
const TIMELINE_FRESH_NS: u64 = 250_000_000;

/// A frame must reach the app this long before a vsync to count as shown
/// at it (the Mach message and the layer transaction).
const DEFAULT_LEAD_NS: u64 = 500_000;

/// How long before that vsync the guest is let go. The guest's round trip
/// (interrupt, page flip, compositing through Venus, the blit) takes about
/// 5 ms; released at the vsync, it missed the next one up to 71 times in
/// 30 s. Released 2 ms early its frames land 6–7 ms before their vsync and
/// none missed.
const DEFAULT_EARLY_NS: u64 = 2_000_000;

/// Now on `CLOCK_UPTIME_RAW`, the clock of Core Animation's timestamps.
pub fn now_ns() -> u64 {
    unsafe extern "C" {
        fn clock_gettime_nsec_np(clock: libc::clockid_t) -> u64;
    }
    // SAFETY: a libSystem call with a valid clock id.
    unsafe { clock_gettime_nsec_np(libc::CLOCK_UPTIME_RAW) }
}

/// A non-blocking, close-on-exec pipe: (read end, write end).
pub fn wake_pipe() -> anyhow::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0; 2];
    // SAFETY: room for the two descriptors pipe() writes.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    for fd in fds {
        // SAFETY: fcntl on descriptors we just made.
        unsafe {
            libc::fcntl(fd, libc::F_SETFL, libc::O_NONBLOCK);
            libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        }
    }
    // SAFETY: pipe() gave us these to own.
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
}

pub fn wake(fd: &OwnedFd) {
    // SAFETY: a one-byte write to our own non-blocking pipe; a full pipe is
    // already a wakeup.
    unsafe { libc::write(fd.as_raw_fd(), [1u8].as_ptr().cast(), 1) };
}

#[derive(Clone, Copy)]
struct Pending {
    seq: u64,
    /// When to let the flush go, on `CLOCK_UPTIME_RAW`.
    release_ns: u64,
    /// Released on the timeline rather than on the app's report or the
    /// deadline.
    timed: bool,
}

#[derive(Clone, Copy, Default)]
struct Scanout {
    generation: Option<u32>,
    last_shown: u64,
    /// Host changes do not always recreate the guest's surface ring.
    changed_ns: u64,
    disconnected: bool,
    pending: Option<Pending>,
    /// A recent vsync and the refresh period, in ns.
    vsync: Option<(u64, u64)>,
    /// A fast guest can finish a second frame before the same refresh.
    /// Keep a shorter head start until rendering needs more time again.
    fast_frames: u8,
    /// When the last flush was let go and why (a `RELEASED_*`); the guest's
    /// next frame starts there.
    released: (u64, u32),
}

impl Scanout {
    fn head_start(&mut self, now: u64, period: u64, early: u64) -> u64 {
        // Only use feedback from this output. A quick turnaround means a
        // full 2 ms head start can replace a frame before it is shown.
        // Leave hysteresis so small changes in render time don't turn into
        // an alternating pair of long and short frame intervals.
        let elapsed = now.saturating_sub(self.released.0);
        if !matches!(self.released.1, RELEASED_TIMED | RELEASED_REPORTED) || elapsed >= period / 2 {
            self.fast_frames = 0;
        } else if elapsed < early.saturating_add(DEFAULT_LEAD_NS) {
            self.fast_frames = self.fast_frames.saturating_add(1);
        } else if self.fast_frames < 2 {
            self.fast_frames = 0;
        }
        // A single short frame is common after a late one. Wait for
        // consecutive fast frames before changing the next deadline.
        if self.fast_frames >= 2 { early.min(DEFAULT_LEAD_NS) } else { early }
    }
}

/// Why a flush was let go: on the vsync timeline, on the app's report that
/// its frame was shown, at the deadline, or because nothing would show it.
pub const RELEASED_TIMED: u32 = 1;
pub const RELEASED_REPORTED: u32 = 2;
pub const RELEASED_DEADLINE: u32 = 3;
pub const RELEASED_UNSHOWN: u32 = 4;

#[derive(Default)]
struct Counts {
    on_time: u64,
    reported: u64,
    deadline: u64,
}

pub struct Presents {
    scanouts: Mutex<([Scanout; MAX_SCANOUTS], Counts)>,
    changed: Condvar,
    shown: AtomicU32,
    lead_ns: u64,
    /// How long before the vsync that shows a frame its flush is let go,
    /// so the guest's next frame has more than what is left of the period.
    early_ns: u64,
    wake_rx: OwnedFd,
    wake_tx: OwnedFd,
}

/// The first vsync at or after `t`, given a vsync at `v` and the period `p`.
fn next_vsync(t: u64, v: u64, p: u64) -> u64 {
    if t <= v { v } else { v + (t - v).div_ceil(p) * p }
}

impl Presents {
    pub fn new() -> anyhow::Result<&'static Presents> {
        let (wake_rx, wake_tx) = wake_pipe()?;
        let lead_ns = std::env::var("UNDERLAY_PACE_LEAD_US")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .map_or(DEFAULT_LEAD_NS, |us| us * 1000);
        let early_ns = std::env::var("UNDERLAY_PACE_EARLY_US")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .map_or(DEFAULT_EARLY_NS, |us| us * 1000);
        let p: &'static Presents = Box::leak(Box::new(Presents {
            scanouts: Mutex::new(([Scanout::default(); MAX_SCANOUTS], Counts::default())),
            changed: Condvar::new(),
            shown: AtomicU32::new(0),
            lead_ns,
            early_ns,
            wake_rx,
            wake_tx,
        }));
        std::thread::Builder::new()
            .name("present timer".into())
            .spawn(move || p.timer())?;
        Ok(p)
    }

    pub fn fd(&self) -> RawFd {
        self.wake_rx.as_raw_fd()
    }

    /// Frame `seq` of `scanout` went to the app; its flush waits for it.
    pub fn pending(&self, scanout: u32, seq: u64) -> bool {
        let now = now_ns();
        let mut guard = self.scanouts.lock().unwrap();
        let Some(s) = guard.0.get_mut(scanout as usize) else {
            return false;
        };
        // The control thread can receive a report between sending the
        // Mach message and registering the fence on the GPU thread.
        if s.disconnected || seq <= s.last_shown {
            return false;
        }
        let pending = match s.vsync {
            Some((v, p)) if v <= now && now - v < TIMELINE_FRESH_NS => Pending {
                seq,
                release_ns: next_vsync(now + self.lead_ns, v, p)
                    .saturating_sub(s.head_start(now, p, self.early_ns)),
                timed: true,
            },
            _ => Pending {
                seq,
                release_ns: now + DEADLINE.as_nanos() as u64,
                timed: false,
            },
        };
        // The GPU worker supersedes the older flush for this output when
        // we return true. A wakeup it hasn't drained yet must not release
        // the new flush. Reports and timer releases take this same lock.
        self.shown.fetch_and(!(1 << scanout), Ordering::AcqRel);
        s.pending = Some(pending);
        self.changed.notify_one();
        true
    }

    /// The app saw `scanout`'s frames up to `seq` shown at the vsync at
    /// `vsync_ns`, with `period_ns` between vsyncs.
    pub fn shown(&self, scanout: u32, generation: u32, seq: u64, vsync_ns: u64, period_ns: u32) {
        let mut guard = self.scanouts.lock().unwrap();
        let (scanouts, counts) = &mut *guard;
        let Some(s) = scanouts.get_mut(scanout as usize) else {
            return;
        };
        if s.disconnected || vsync_ns < s.changed_ns || s.generation != Some(generation) || seq <= s.last_shown {
            return;
        }
        s.last_shown = seq;
        if (4_000_000..=50_000_000).contains(&period_ns) {
            s.vsync = Some((vsync_ns, period_ns.into()));
        }
        if let Some(p) = s.pending
            && p.seq <= seq
        {
            counts.reported += 1;
            s.pending = None;
            s.released = (now_ns(), RELEASED_REPORTED);
            self.release(scanout);
        }
    }

    /// The app changed the monitor or its mode. Do not wait for a guest
    /// modeset: a mirrored output may still be flushing to a closed window,
    /// and a refresh-only change can keep the same generation indefinitely.
    pub fn output_changed(&self, scanout: u32, enabled: bool) {
        let mut guard = self.scanouts.lock().unwrap();
        if let Some(s) = guard.0.get_mut(scanout as usize) {
            s.disconnected = !enabled;
            s.changed_ns = now_ns();
            s.fast_frames = 0;
            s.released = (0, 0);
            s.vsync = None;
            if let Some(pending) = s.pending.take() {
                s.last_shown = s.last_shown.max(pending.seq);
                s.released = (s.changed_ns, RELEASED_UNSHOWN);
                self.release(scanout);
            }
        }
    }

    /// Replacing the surface ring restarts sequence numbers. Release any
    /// held flush and forget both the old clock and outstanding reports.
    pub fn reset(&self, scanout: u32, generation: Option<u32>) {
        let mut guard = self.scanouts.lock().unwrap();
        if let Some(s) = guard.0.get_mut(scanout as usize) {
            let pending = s.pending.is_some();
            *s = Scanout {
                generation,
                disconnected: s.disconnected,
                changed_ns: s.changed_ns,
                ..Scanout::default()
            };
            if pending {
                s.released = (now_ns(), RELEASED_UNSHOWN);
                self.release(scanout);
            }
        }
    }

    /// When the scanout's last flush was let go and why; `(0, 0)` before
    /// the first.
    pub fn released(&self, scanout: u32) -> (u64, u32) {
        self.scanouts.lock().unwrap().0.get(scanout as usize).map_or((0, 0), |s| s.released)
    }

    /// The scanouts released since the last call, as a bit mask.
    pub fn take(&self) -> u32 {
        self.shown.swap(0, Ordering::AcqRel)
    }

    fn release(&self, scanout: u32) {
        self.shown.fetch_or(1 << scanout, Ordering::AcqRel);
        wake(&self.wake_tx);
    }

    fn timer(&self) {
        // SAFETY: sets this thread's own QoS class.
        unsafe {
            libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE, 0);
        }
        let mut guard = self.scanouts.lock().unwrap();
        loop {
            let now = now_ns();
            let (scanouts, counts) = &mut *guard;
            for (id, s) in scanouts.iter_mut().enumerate() {
                if let Some(p) = s.pending
                    && p.release_ns <= now
                {
                    s.pending = None;
                    s.released = (now, if p.timed { RELEASED_TIMED } else { RELEASED_DEADLINE });
                    if p.timed {
                        counts.on_time += 1;
                    } else {
                        counts.deadline += 1;
                        if counts.deadline.is_power_of_two() {
                            log::info!(
                                "scanout {id}: frame {} not shown in time; {} so far",
                                p.seq,
                                counts.deadline
                            );
                        }
                    }
                    self.release(id as u32);
                }
            }
            let total = counts.on_time + counts.reported + counts.deadline;
            if total > 0 && total.is_multiple_of(1 << 14) {
                log::info!(
                    "pacing: {} frames released on the vsync timeline, {} on the app's report, {} at the deadline",
                    counts.on_time,
                    counts.reported,
                    counts.deadline
                );
            }
            let next = scanouts.iter().filter_map(|s| s.pending).map(|p| p.release_ns).min();
            guard = match next {
                Some(t) => {
                    let wait = Duration::from_nanos(t.saturating_sub(now_ns()));
                    self.changed.wait_timeout(guard, wait).unwrap().0
                }
                None => self.changed.wait(guard).unwrap(),
            };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stopped() -> Presents {
        let (wake_rx, wake_tx) = wake_pipe().unwrap();
        // Keep the timer stopped for deterministic interleaving.
        Presents {
            scanouts: Mutex::new(([Scanout::default(); MAX_SCANOUTS], Counts::default())),
            changed: Condvar::new(),
            shown: AtomicU32::new(0),
            lead_ns: DEFAULT_LEAD_NS,
            early_ns: DEFAULT_EARLY_NS,
            wake_rx,
            wake_tx,
        }
    }

    #[test]
    fn fast_frames_leave_room_for_the_previous_refresh() {
        let mut s = Scanout::default();
        let hz120 = 8_333_333;
        let early = 2_000_000;
        assert_eq!(s.head_start(1, hz120, early), early);
        s.released = (10_000_000, RELEASED_TIMED);
        assert_eq!(s.head_start(11_500_000, hz120, early), early);
        s.released = (15_000_000, RELEASED_TIMED);
        assert_eq!(s.head_start(16_500_000, hz120, early), 500_000);
        s.released = (20_000_000, RELEASED_REPORTED);
        assert_eq!(s.head_start(23_000_000, hz120, early), 500_000);
        assert_eq!(s.head_start(25_000_000, hz120, early), early);
        s.released = (26_000_000, RELEASED_TIMED);
        assert_eq!(s.head_start(27_100_000, hz120, early), early);
        s.released = (28_000_000, RELEASED_TIMED);
        assert_eq!(s.head_start(29_100_000, hz120, early), 500_000);
        s.released = (30_000_000, RELEASED_DEADLINE);
        assert_eq!(s.head_start(30_100_000, hz120, early), early);
        assert_eq!(s.head_start(31_100_000, hz120, 0), 0);
    }

    #[test]
    fn undrained_wake_does_not_release_a_replacement() {
        let p = stopped();
        for id in 0..2 {
            p.reset(id, Some(1));
            assert!(p.pending(id, 1));
            p.shown(id, 1, 1, now_ns(), 8_333_333);
        }
        assert!(p.pending(0, 2));
        assert_eq!(p.take(), 2);
        p.shown(0, 1, 2, now_ns(), 8_333_333);
        assert_eq!(p.take(), 1);
        assert_eq!(p.take(), 0);

        assert!(p.pending(0, 3));
        p.reset(0, Some(2));
        assert!(p.pending(0, 1));
        assert_eq!(p.take(), 0);
        // A report before registration needs no new fence. The previous
        // fence still belongs to the worker and needs its wakeup.
        p.shown(0, 2, 2, now_ns(), 8_333_333);
        assert!(!p.pending(0, 2));
        assert_eq!(p.take(), 1);
    }

    #[test]
    fn future_timeline_falls_back_to_the_deadline() {
        let p = stopped();
        p.reset(0, Some(1));
        p.shown(0, 1, 1, u64::MAX, 8_333_333);
        assert!(p.pending(0, 2));
        assert!(!p.scanouts.lock().unwrap().0[0].pending.unwrap().timed);
    }

    #[test]
    fn rate_change_retires_old_clock_without_reallocating_surfaces() {
        let p = stopped();
        p.reset(0, Some(1));
        let old = now_ns().saturating_sub(1);
        p.shown(0, 1, 1, old, 8_333_333);
        assert!(p.pending(0, 2));
        p.output_changed(0, true);
        assert_eq!(p.take(), 1);
        assert!(p.pending(0, 3));
        p.shown(0, 1, 3, old, 8_333_333);
        assert_eq!(p.take(), 0);
        assert!(p.scanouts.lock().unwrap().0[0].vsync.is_none());
        p.shown(0, 1, 3, now_ns(), 16_666_667);
        assert_eq!(p.take(), 1);
        assert_eq!(p.scanouts.lock().unwrap().0[0].vsync.unwrap().1, 16_666_667);
    }

    #[test]
    fn disconnected_mirror_cannot_hold_up_remaining_output() {
        let p = stopped();
        for id in 0..2 {
            p.reset(id, Some(1));
            assert!(p.pending(id, 1));
        }
        p.output_changed(1, false);
        assert_eq!(p.take(), 2);
        assert!(!p.pending(1, 2));
        p.reset(1, Some(2));
        assert!(!p.pending(1, 1));
        p.shown(0, 1, 1, now_ns(), 8_333_333);
        assert_eq!(p.take(), 1);
        p.output_changed(1, true);
        assert!(p.pending(1, 2));
        p.shown(1, 2, 2, now_ns(), 16_666_667);
        assert_eq!(p.take(), 2);
    }

    #[test]
    fn replug_rejects_old_reports_and_resets_the_clock() {
        let p = stopped();
        p.reset(1, Some(7));
        p.shown(1, 7, 100, now_ns(), 8_333_333);
        assert!(p.pending(1, 101));
        p.reset(1, None);
        assert_eq!(p.take(), 2);
        p.reset(1, Some(8));
        assert!(p.pending(1, 1));
        p.shown(1, 7, 101, now_ns(), 8_333_333);
        assert_eq!(p.take(), 0);
        assert!(p.scanouts.lock().unwrap().0[1].vsync.is_none());
        p.shown(1, 8, 1, now_ns(), 16_666_667);
        assert_eq!(p.take(), 2);
        p.shown(1, 8, 2, now_ns(), 16_666_667);
        assert!(!p.pending(1, 2));
    }

    #[test]
    fn next_vsync_rounds_up_to_the_timeline() {
        let p = 8_333_333;
        assert_eq!(next_vsync(100, 100, p), 100);
        assert_eq!(next_vsync(50, 100, p), 100);
        assert_eq!(next_vsync(101, 100, p), 100 + p);
        assert_eq!(next_vsync(100 + 3 * p, 100, p), 100 + 3 * p);
        assert_eq!(next_vsync(100 + 3 * p + 1, 100, p), 100 + 4 * p);
    }
}
