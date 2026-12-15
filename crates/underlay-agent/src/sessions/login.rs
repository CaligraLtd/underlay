//! Only the currently active local login may exchange data with the host.
//! A greeter also has a compositor, a session bus and sometimes a high UID.
use std::ffi::{CStr, CString, c_char, c_int, c_uint, c_void};
use std::path::Path;
use std::ptr;

#[link(name = "libsystemd.so.0", kind = "dylib", modifiers = "+verbatim")]
unsafe extern "C" {
    fn sd_seat_get_active(seat: *const c_char, id: *mut *mut c_char, uid: *mut c_uint) -> c_int;
    fn sd_session_get_class(id: *const c_char, class: *mut *mut c_char) -> c_int;
    fn sd_session_is_active(id: *const c_char) -> c_int;
    fn sd_session_is_remote(id: *const c_char) -> c_int;
    fn free(ptr: *mut c_void);
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct Login {
    id: CString,
    pub uid: u32,
}

impl Login {
    pub fn current() -> Option<Self> {
        let mut uid = 0;
        // SAFETY: sd-login returns malloc-owned strings on success. The
        // session ID stays valid for each call and all out pointers are valid.
        unsafe {
            let mut id = ptr::null_mut();
            if sd_seat_get_active(c"seat0".as_ptr(), &mut id, &mut uid) < 0 {
                return None;
            }
            let login = Self {
                id: CStr::from_ptr(id).to_owned(),
                uid,
            };
            free(id.cast());
            let mut class = ptr::null_mut();
            let id = login.id.as_ptr();
            if sd_session_get_class(id, &mut class) < 0 {
                return None;
            }
            let user = is_user(uid, CStr::from_ptr(class).to_bytes());
            free(class.cast());
            (user && sd_session_is_remote(id) == 0 && sd_session_is_active(id) > 0).then_some(login)
        }
    }

    pub fn owns(&self, path: &Path, uid: u32, listeners: &str) -> bool {
        self.uid == uid
            && path.parent() == Some(Path::new(&format!("/run/user/{uid}")))
            && listeners.lines().any(|line| {
                // /proc/net/unix: flags, type, state and path distinguish a
                // listening stream from a connected peer or a stale socket.
                let mut fields = line.split_ascii_whitespace().skip(3);
                fields.next() == Some("00010000")
                    && fields.next() == Some("0001")
                    && fields.next() == Some("01")
                    && fields.nth(1).is_some_and(|p| Path::new(p) == path)
            })
    }
}

// Allow tty logins too: Plasma can be launched directly from the console.
fn is_user(uid: u32, class: &[u8]) -> bool {
    uid != 0 && matches!(class, b"user" | b"user-early" | b"user-light" | b"user-early-light")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn greeters_are_not_users_regardless_of_uid() {
        for uid in [112, 60578] {
            assert!(!is_user(uid, b"greeter"));
            assert!(!is_user(uid, b"manager"));
            assert!(!is_user(uid, b"background"));
        }
        assert!(!is_user(0, b"user"));
        assert!(is_user(60578, b"user"));
        assert!(is_user(1000, b"user"));
    }

    #[test]
    fn login_identity_includes_session_id() {
        let first = Login {
            id: c"1".into(),
            uid: 1000,
        };
        assert_ne!(
            first,
            Login {
                id: c"2".into(),
                uid: 1000
            }
        );
        assert_ne!(
            first,
            Login {
                id: c"1".into(),
                uid: 1001
            }
        );
    }

    #[test]
    fn only_live_listeners_in_the_active_users_runtime_directory() {
        let login = Login {
            id: c"1".into(),
            uid: 1000,
        };
        let path = Path::new("/run/user/1000/wayland-0");
        let listeners = "000: 00000002 00000000 00010000 0001 01 22 /run/user/1000/wayland-0\n\
                         000: 00000002 00000000 00010000 0001 01 33 /run/user/1001/wayland-0";
        assert!(login.owns(path, 1000, listeners));
        assert!(!login.owns(path, 1001, listeners));
        assert!(!login.owns(Path::new("/run/user/1001/wayland-0"), 1000, listeners));
        assert!(!login.owns(path, 1000, ""));
        assert!(!login.owns(path, 1000, &listeners.replace("00010000", "00000000")));
    }
}
