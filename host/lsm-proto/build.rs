// SPDX-License-Identifier: GPL-2.0-or-later
// Generates the control messages from proto/lsm.proto (needs $PROTOC: host/shell.nix sets it).
fn main() -> std::io::Result<()> {
    let proto = concat!(env!("CARGO_MANIFEST_DIR"), "/../../proto/lsm.proto");
    println!("cargo:rerun-if-changed={proto}");
    prost_build::compile_protos(&[proto], &[concat!(env!("CARGO_MANIFEST_DIR"), "/../../proto")])
}
