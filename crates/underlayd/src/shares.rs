//! Parse once for virtiofs, the CLI and Finder. Duplicate device tags must
//! not let a writable share shadow a read-only one (or vice versa).
pub mod live;

use anyhow::{Context, Result, ensure};
use std::collections::HashSet;
use std::path::Path;
use std::sync::Mutex;

pub const OWNER_TOPIC: &str = "share-owner-v1";

static CURRENT_OWNER: Mutex<Option<(u32, u32)>> = Mutex::new(None);

pub fn parse_live_owner(raw: &str) -> Option<(u32, u32)> {
    let (uid, gid) = raw.trim().split_once(':')?;
    let uid: u32 = uid.parse().ok()?;
    let gid: u32 = gid.parse().ok()?;
    ((1000..=60513).contains(&uid) && (1..=60513).contains(&gid)).then_some((uid, gid))
}

pub fn init_owner(uid: u32, gid: u32) -> Result<()> {
    let mut current = CURRENT_OWNER.lock().unwrap();
    // SAFETY: krun_set_virtiofs_simplified_owner stores an atomic u64.
    let ret = unsafe { crate::krun::krun_set_virtiofs_simplified_owner(uid, gid) };
    crate::krun::check("krun_set_virtiofs_simplified_owner", ret)?;
    *current = Some((uid, gid));
    Ok(())
}

pub fn update_owner(b: &underlay_proto::Bridge) -> Option<(u32, u32)> {
    let raw = std::str::from_utf8(&b.data).ok()?;
    let (uid, gid) = parse_live_owner(raw)?;
    let mut current = CURRENT_OWNER.lock().unwrap();
    if *current == Some((uid, gid)) {
        return Some((uid, gid));
    }
    // SAFETY: krun_set_virtiofs_simplified_owner stores an atomic u64 read by
    // libkrun's virtio-fs passthrough fstat/lstat handlers.
    let ret = unsafe { crate::krun::krun_set_virtiofs_simplified_owner(uid, gid) };
    if ret == 0 {
        *current = Some((uid, gid));
        log::info!("shares: updated guest owner to {uid}:{gid}");
        Some((uid, gid))
    } else {
        log::warn!("shares: failed to update guest owner to {uid}:{gid}: {ret}");
        None
    }
}

pub struct Share<'a> {
    pub tag: &'a str,
    pub path: &'a Path,
    pub read_only: bool,
}

pub fn parse<'a>(writable: &'a [String], readonly: &'a [String]) -> Result<Vec<Share<'a>>> {
    let mut tags = HashSet::new();
    writable
        .iter()
        .map(|s| (s, false))
        .chain(readonly.iter().map(|s| (s, true)))
        .map(|(arg, read_only)| {
            let (tag, path) = arg.split_once('=').context("expected a TAG=PATH folder share")?;
            // libkrun copies the tag into the 36-byte device config.
            ensure!(
                !tag.is_empty() && tag.len() <= 36 && !path.is_empty(),
                "invalid folder share {arg:?}"
            );
            ensure!(tags.insert(tag), "duplicate shared folder tag {tag:?}");
            if let Some(name) = tag.strip_prefix("mac-") {
                ensure!(
                    !name.is_empty()
                        && name
                            .bytes()
                            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-')),
                    "invalid shared folder name {name:?}"
                );
            }
            Ok(Share {
                tag,
                path: Path::new(path),
                read_only,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_aliases_and_invalid_tags_before_device_creation() {
        let rw = ["mac-Data=/a=b".to_owned()];
        assert!(parse(&rw, &["mac-Data=/b".into()]).is_err());
        for bad in [
            "mac-../outside=/b",
            "mac-=/b",
            "mac-x=",
            "mac-123456789012345678901234567890123=/b",
        ] {
            assert!(parse(&[], &[bad.to_owned()]).is_err());
        }
        let ro = ["mac-Data_2=/b".to_owned()];
        let shares = parse(&rw, &ro).unwrap();
        assert_eq!(shares[0].path, Path::new("/a=b"));
        assert!(!shares[0].read_only);
        assert!(shares[1].read_only);
    }

    #[test]
    fn live_owner_rejects_root_system_and_nobody_uids() {
        assert_eq!(parse_live_owner("1000:1000"), Some((1000, 1000)));
        assert_eq!(parse_live_owner("60091:60091\n"), Some((60091, 60091)));
        assert_eq!(parse_live_owner("60513:100"), Some((60513, 100)));
        for bad in [
            "0:0",
            "999:999",
            "1000:0",
            "1000:60514",
            "1000:65534",
            "1000:4294967295",
            "60514:60514",
            "65534:65534",
            "1000",
            "a:b",
            "",
        ] {
            assert_eq!(parse_live_owner(bad), None, "{bad:?}");
        }
    }
}
