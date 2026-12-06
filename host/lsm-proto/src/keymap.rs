// SPDX-License-Identifier: GPL-2.0-or-later
//! Linux key codes → macOS virtual key codes (docs/decisions/0003-window-model.md, section 5: keys, not
//! characters; the guest's own layout makes the characters). The table is proto/keymap.tsv, checked against both
//! platforms' headers by tests on each side.

use std::sync::LazyLock;

pub struct Key {
    pub linux_name: &'static str,
    pub linux: u32,
    pub mac_name: &'static str,
    pub mac: u16,
}

pub static KEYS: LazyLock<Vec<Key>> = LazyLock::new(|| {
    include_str!("../../../proto/keymap.tsv")
        .lines()
        .filter(|l| !l.starts_with('#') && !l.is_empty())
        .map(|l| {
            let f: Vec<&str> = l.split('\t').collect();
            assert_eq!(f.len(), 4, "proto/keymap.tsv: bad line {l:?}");
            Key {
                linux_name: f[0],
                linux: f[1].parse().expect("Linux code"),
                mac_name: f[2],
                mac: u16::from_str_radix(f[3].trim_start_matches("0x"), 16).expect("macOS code"),
            }
        })
        .collect()
});

/// The macOS key at the same physical position as Linux key `code`.
pub fn mac_key(code: u32) -> Option<u16> {
    KEYS.iter().find(|k| k.linux == code).map(|k| k.mac)
}
