// Adapted from ratchethq/underlay 475bbc57 (Michael Kuehl), GPL-3.0-only.
//! A USB device of the Mac's, given to the guest: the Mac's `underlay-usb`
//! and the agent.
//!
//! The guest's kernel has a virtual USB host controller, `vhci_hcd`, whose
//! ports take a device from a stream socket that speaks USB/IP. The agent
//! listens on vsock port [`PORT`]; libkrun gives the host a Unix socket
//! whose connections arrive there. One connection is one device.
//!
//! The host sends an [`Offer`] first. The agent answers with one byte,
//! [`TAKEN`] or [`REFUSED`], and hands a taken connection to the kernel:
//! from then on it carries USB/IP's requests from the guest's kernel and
//! the host's answers, and its end is the device's unplugging.

/// The vsock port the agent listens on for devices.
pub const PORT: u32 = 1104;

/// The agent's answer to an offer it attaches.
pub const TAKEN: u8 = 0;
/// And to one it cannot: no port left, or no `vhci_hcd`.
pub const REFUSED: u8 = 1;

/// What the kernel needs to know of a device before it asks the device
/// anything.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Offer {
    /// The device's speed as Linux numbers them (`enum usb_device_speed`):
    /// 1 low, 2 full, 3 high, 5 super, 6 super plus.
    pub speed: u32,
    /// A number the host knows the device by, which the kernel sends back
    /// with each request.
    pub devid: u32,
}

impl Offer {
    const MAGIC: [u8; 4] = *b"ULU1";
    /// An offer's length on the wire.
    pub const LEN: usize = 12;

    pub fn encode(&self) -> [u8; Self::LEN] {
        let mut b = [0u8; Self::LEN];
        b[..4].copy_from_slice(&Self::MAGIC);
        b[4..8].copy_from_slice(&self.speed.to_be_bytes());
        b[8..].copy_from_slice(&self.devid.to_be_bytes());
        b
    }

    pub fn decode(b: &[u8; Self::LEN]) -> Option<Offer> {
        if b[..4] != Self::MAGIC {
            return None;
        }
        let word = |at: usize| u32::from_be_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]);
        let speed = word(4);
        matches!(speed, 1..=3 | 5..=6).then(|| Offer { speed, devid: word(8) })
    }

    /// Whether the device goes on the controller's SuperSpeed hub; any
    /// slower one goes on its high-speed hub.
    pub fn super_speed(&self) -> bool {
        self.speed >= 5
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_offer_survives_the_wire() {
        let offer = Offer {
            speed: 3,
            devid: 0x0001_0002,
        };
        assert_eq!(Offer::decode(&offer.encode()), Some(offer));
        assert_eq!(offer.encode(), *b"ULU1\0\0\0\x03\0\x01\0\x02");
        assert_eq!(Offer::decode(b"nope\0\0\0\x03\0\x01\0\x02"), None);
        assert_eq!(Offer::decode(&Offer { speed: 4, ..offer }.encode()), None);
        assert!(!offer.super_speed());
        assert!(Offer { speed: 5, devid: 1 }.super_speed());
    }
}
