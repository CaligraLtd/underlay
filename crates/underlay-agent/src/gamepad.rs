//! A gamepad lives for one host connection. The Mac sends complete snapshots
//! so a reconnect or return to Linux restores the current state. Only the
//! axes and buttons below can be reported, never arbitrary input events.

use std::fs::File;
use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;

const SLOTS: usize = 4;
const UINPUT: u32 = b'U' as u32;
// South, east, west, north, bumpers, select, start, mode and thumb clicks.
const BUTTONS: [u16; 11] = [304, 305, 308, 307, 310, 311, 314, 315, 316, 317, 318];
// Linux ABS_X/Y, ABS_RX/RY, ABS_Z/RZ and ABS_HAT0X/Y. Up is negative.
const AXES: [(u16, i32, i32); 8] = [
    (0, -32767, 32767),
    (1, -32767, 32767),
    (3, -32767, 32767),
    (4, -32767, 32767),
    (2, 0, 255),
    (5, 0, 255),
    (16, -1, 1),
    (17, -1, 1),
];

#[derive(Default, Debug, PartialEq)]
struct State {
    buttons: u16,
    axes: [i32; AXES.len()],
}

fn parse(data: &[u8]) -> Option<(usize, Option<State>)> {
    let mut fields = std::str::from_utf8(data).ok()?.split('\0');
    let slot = fields.next()?.parse::<usize>().ok().filter(|n| *n < SLOTS)?;
    let Some(mask) = fields.next() else {
        return Some((slot, None));
    };
    let buttons = mask.parse::<u16>().ok().filter(|n| *n < 1 << BUTTONS.len())?;
    let mut state = State {
        buttons,
        ..State::default()
    };
    for (axis, (_, min, max)) in state.axes.iter_mut().zip(AXES) {
        *axis = fields.next()?.parse().ok().filter(|n| (min..=max).contains(n))?;
    }
    fields.next().is_none().then_some((slot, Some(state)))
}

#[derive(Default)]
pub struct Gamepads {
    devices: [Option<Pad>; SLOTS],
    retry_after: Option<std::time::Instant>,
}

impl Gamepads {
    pub fn receive(&mut self, data: &[u8]) {
        let Some((slot, state)) = parse(data) else { return };
        let device = &mut self.devices[slot];
        let Some(state) = state else {
            *device = None; // Last close removes the virtual device.
            return;
        };
        if device.is_none() {
            // An unavailable uinput device must not turn every thumbstick
            // movement into an open attempt and a log message.
            if self.retry_after.is_some_and(|at| std::time::Instant::now() < at) {
                return;
            }
            match Pad::create() {
                Ok(pad) => *device = Some(pad),
                Err(e) => {
                    self.retry_after = Some(std::time::Instant::now() + std::time::Duration::from_secs(5));
                    eprintln!("gamepad: cannot create controller: {e}");
                    return;
                }
            }
        }
        if let Some(pad) = device
            && let Err(e) = pad.update(state)
        {
            eprintln!("gamepad: input failed: {e}");
            *device = None;
        }
    }
}

struct Pad {
    file: File,
    previous: State,
}

fn check(result: i32) -> io::Result<()> {
    if result < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

impl Pad {
    fn create() -> io::Result<Self> {
        let file = File::options()
            .write(true)
            .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
            .open("/dev/uinput")?;
        let fd = file.as_raw_fd();
        // SAFETY: Linux uinput.h. SET_EVBIT and SET_KEYBIT take integer
        // values, DEV_SETUP and ABS_SETUP copy the named structs. No ioctl
        // retains a pointer. ABS_SETUP also enables the corresponding bit.
        unsafe {
            let set_event = libc::_IOW::<i32>(UINPUT, 100);
            check(libc::ioctl(fd, set_event, 1))?;
            check(libc::ioctl(fd, set_event, 3))?;
            for key in BUTTONS {
                check(libc::ioctl(fd, libc::_IOW::<i32>(UINPUT, 101), i32::from(key)))?;
            }
            for (code, minimum, maximum) in AXES {
                let mut axis: libc::uinput_abs_setup = std::mem::zeroed();
                axis.code = code;
                axis.absinfo.minimum = minimum;
                axis.absinfo.maximum = maximum;
                check(libc::ioctl(fd, libc::_IOW::<libc::uinput_abs_setup>(UINPUT, 4), &axis))?;
            }
            let mut setup: libc::uinput_setup = std::mem::zeroed();
            setup.id.bustype = 6; // BUS_VIRTUAL
            setup.id.version = 1;
            for (dst, src) in setup.name.iter_mut().zip(b"Underlay Gamepad") {
                *dst = *src as libc::c_char;
            }
            check(libc::ioctl(fd, libc::_IOW::<libc::uinput_setup>(UINPUT, 3), &setup))?;
            check(libc::ioctl(fd, libc::_IO(UINPUT, 1)))?;
        }
        Ok(Self {
            file,
            previous: State::default(),
        })
    }

    fn update(&mut self, state: State) -> io::Result<()> {
        // The guest is 64-bit. Leave the input_event timeval zero for the
        // kernel to timestamp the whole report, ending with SYN_REPORT.
        const EVENT: usize = size_of::<libc::input_event>();
        const _: () = assert!(EVENT == 24);
        let mut bytes = [0; EVENT * (BUTTONS.len() + AXES.len() + 1)];
        let mut used = 0;
        let mut emit = |kind: u16, code: u16, value: i32| {
            bytes[used + 16..used + 18].copy_from_slice(&kind.to_ne_bytes());
            bytes[used + 18..used + 20].copy_from_slice(&code.to_ne_bytes());
            bytes[used + 20..used + EVENT].copy_from_slice(&value.to_ne_bytes());
            used += EVENT;
        };
        for (i, code) in BUTTONS.into_iter().enumerate() {
            if (self.previous.buttons ^ state.buttons) & (1 << i) != 0 {
                emit(1, code, i32::from((state.buttons >> i) & 1));
            }
        }
        for (i, (code, ..)) in AXES.into_iter().enumerate() {
            if self.previous.axes[i] != state.axes[i] {
                emit(3, code, state.axes[i]);
            }
        }
        emit(0, 0, 0);
        if used > EVENT {
            self.file.write_all(&bytes[..used])?;
        }
        self.previous = state;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_valid_snapshots_or_removals_reach_uinput() {
        let bytes = |s: &str| s.replace(',', "\0").into_bytes();
        assert_eq!(parse(b"3"), Some((3, None)));
        let full = bytes("1,2047,-32767,32767,0,0,255,0,1,-1");
        assert_eq!(
            parse(&full),
            Some((
                1,
                Some(State {
                    buttons: 2047,
                    axes: [-32767, 32767, 0, 0, 255, 0, 1, -1]
                })
            ))
        );
        for bad in [
            "4",
            "-1",
            "1,",
            "1,3",
            "0,2048,0,0,0,0,0,0,0,0",
            "0,1,32768,0,0,0,0,0,0,0",
            "0,1,0,0,0,0,256,0,0,0",
            "0,1,0,0,0,0,0,0,-2,0",
            "0,1,0,0,0,0,0,0,0,0,0",
        ] {
            assert_eq!(parse(&bytes(bad)), None);
        }
    }
}
