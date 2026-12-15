//! Parse once for virtiofs, the CLI and Finder. Duplicate device tags must
//! not let a writable share shadow a read-only one (or vice versa).
pub mod live;

use anyhow::{Context, Result, ensure};
use std::collections::HashSet;
use std::path::Path;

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
}
