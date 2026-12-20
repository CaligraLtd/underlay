//! Hyprland's logical pointer position, for the Mac's return handoff.
//! Aquamarine positions the DRM cursor plane by its top-left corner without
//! the hotspot, so the cursor plane alone is short by the sprite's hotspot.

use crate::prefs::{hyprland_instances, hyprland_request};
use std::path::{Path, PathBuf};
use std::time::Duration;
use underlay_proto::Bridge;

pub(super) const TOPIC: &str = "pointer-position-v1";
const INTERVAL: Duration = Duration::from_millis(50);
const RETRY: Duration = Duration::from_millis(500);

fn parse_repl(response: &str) -> Option<(f64, f64)> {
    let mut fields = response.split_whitespace();
    let x: f64 = fields.next()?.parse().ok()?;
    let y: f64 = fields.next()?.parse().ok()?;
    (fields.next().is_none() && x.is_finite() && y.is_finite()).then_some((x, y))
}

fn parse_cursorpos(response: &str) -> Option<(f64, f64)> {
    let (x, y) = response.trim().split_once(',')?;
    let x: f64 = x.trim().parse().ok()?;
    let y: f64 = y.trim().parse().ok()?;
    (x.is_finite() && y.is_finite()).then_some((x, y))
}

fn query(sock: &Path) -> Option<(f64, f64)> {
    let lua = r#"repl local p=hl.get_cursor_pos(); return string.format("%.6f %.6f", p.x, p.y)"#;
    hyprland_request(sock, lua, RETRY)
        .and_then(|r| parse_repl(&r))
        .or_else(|| hyprland_request(sock, "cursorpos", RETRY).and_then(|r| parse_cursorpos(&r)))
}

pub(super) fn watch() {
    let Some(runtime) = std::env::var_os("XDG_RUNTIME_DIR") else { return };
    let mut last = String::new();
    let mut active: Option<PathBuf> = None;
    loop {
        // Only rescan on startup or disconnect. Ignore stale sockets from old sessions.
        let position = if let Some(sock) = &active {
            query(sock)
        } else {
            hyprland_instances(runtime.clone().into()).find_map(|sock| {
                let point = query(&sock)?;
                active = Some(sock);
                Some(point)
            })
        };
        if let Some((x, y)) = position {
            let now = format!("{x}\0{y}");
            if now != last {
                super::say(Bridge::new(TOPIC, now.clone()));
                last = now;
            }
            std::thread::sleep(INTERVAL);
            continue;
        }
        active = None;
        if !last.is_empty() {
            super::say(Bridge::new(TOPIC, ""));
            last.clear();
        }
        std::thread::sleep(RETRY);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_hyprland_pointer_position() {
        assert_eq!(parse_repl("855.000000 553.500000\n"), Some((855.0, 553.5)));
        assert_eq!(parse_cursorpos("855, 553"), Some((855.0, 553.0)));
        assert_eq!(parse_repl("error: unsupported"), None);
        assert_eq!(parse_repl("inf 42"), None);
        assert_eq!(parse_cursorpos("0, NaN"), None);
    }
}
