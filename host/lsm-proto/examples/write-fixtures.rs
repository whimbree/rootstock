// SPDX-License-Identifier: GPL-2.0-or-later
//! Writes proto/fixtures/NAME.bin and NAME.txt (hex dump + values). Run only when a fixture is added or the spec
//! changes; the tests check the committed files, not this program's output.
use std::fs;
use std::path::Path;

fn main() -> std::io::Result<()> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../proto/fixtures");
    fs::create_dir_all(&dir)?;
    for f in lsm_proto::fixtures::all() {
        let bytes = lsm_proto::encode(&f.message);
        fs::write(dir.join(format!("{}.bin", f.name)), &bytes)?;
        let mut txt = format!("{}: {} bytes\n\n", f.name, bytes.len());
        for (i, chunk) in bytes.chunks(16).enumerate() {
            let hex: Vec<String> = chunk.iter().map(|b| format!("{b:02x}")).collect();
            txt += &format!("{:04x}  {}\n", i * 16, hex.join(" "));
        }
        txt += &format!("\n{:#?}\n", f.message);
        fs::write(dir.join(format!("{}.txt", f.name)), txt)?;
        println!("{}", f.name);
    }
    Ok(())
}
