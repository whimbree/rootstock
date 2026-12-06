// SPDX-License-Identifier: GPL-2.0-or-later
//! proto/keymap.tsv's Linux columns agree with the kernel's input-event-codes.h ($LINUX_INPUT_EVENT_CODES, set by
//! host/shell.nix); its macOS columns are checked in the guest (KeymapTests.swift).
use lsm_proto::keymap::{KEYS, mac_key};
use std::collections::{HashMap, HashSet};

#[test]
fn linux_codes_match_the_kernel_header() {
    let path = std::env::var("LINUX_INPUT_EVENT_CODES").expect("LINUX_INPUT_EVENT_CODES (run in host/shell.nix)");
    let header = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
    let defs: HashMap<&str, u32> = header
        .lines()
        .filter_map(|l| {
            let mut f = l.split_whitespace();
            (f.next()? == "#define").then_some(())?;
            let name = f.next()?;
            let v = f.next()?;
            let n = if let Some(h) = v.strip_prefix("0x") { u32::from_str_radix(h, 16).ok()? } else { v.parse().ok()? };
            Some((name, n))
        })
        .collect();
    for k in KEYS.iter() {
        assert_eq!(defs.get(k.linux_name), Some(&k.linux), "{} in {path}", k.linux_name);
    }
}

#[test]
fn table_is_one_to_one() {
    let linux: HashSet<u32> = KEYS.iter().map(|k| k.linux).collect();
    let mac: HashSet<u16> = KEYS.iter().map(|k| k.mac).collect();
    assert_eq!(linux.len(), KEYS.len(), "a Linux key appears twice");
    assert_eq!(mac.len(), KEYS.len(), "a macOS key appears twice");
    assert_eq!(mac_key(30), Some(0x00), "KEY_A → kVK_ANSI_A");
}
