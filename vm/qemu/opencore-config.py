# SPDX-License-Identifier: GPL-2.0-or-later
#
# Edits OSX-KVM's OpenCore config.plist for opencore.sh (which documents the why of each change).
# Usage: opencore-config.py CONFIG.plist SET.toml OUT.plist  — prints the kext bundles to copy, one per line.

import plistlib
import sys
import tomllib

config_path, set_path, out_path = sys.argv[1:4]

with open(config_path, "rb") as f:
    config = plistlib.load(f)
with open(set_path, "rb") as f:
    kext_set = tomllib.load(f)

if kext_set.get("format") != 1:
    sys.exit(f"opencore-config.py: {set_path} has format {kext_set.get('format')!r}, expected 1")

security = config["Misc"]["Security"]
if security["ScanPolicy"] != 0:
    sys.exit(f"opencore-config.py: ScanPolicy is {security['ScanPolicy']}, expected upstream's 0")
security["ScanPolicy"] = 0x301

add = config["Kernel"]["Add"]
present = {k["BundlePath"] for k in add}
bundles = []
for k in kext_set["kext"]:
    if k["BundlePath"] in present:
        sys.exit(f"opencore-config.py: {k['BundlePath']} is already in Kernel/Add")
    if k["Arch"] != "x86_64":
        sys.exit(f"opencore-config.py: {k['BundlePath']} is for {k['Arch']}, not x86_64")
    # OpenCore's Kernel/Add entry keys (OpenCore Configuration.pdf, "Add Properties"); set.toml uses the same names.
    add.append({
        "Arch": k["Arch"],
        "BundlePath": k["BundlePath"],
        "Comment": k["Comment"],
        "Enabled": True,
        "ExecutablePath": k["ExecutablePath"],
        "MaxKernel": k["MaxKernel"],
        "MinKernel": k["MinKernel"],
        "PlistPath": k["PlistPath"],
    })
    # Only the top-level bundle is copied; an entry naming a plug-in inside one would point into it.
    if "/" not in k["BundlePath"]:
        bundles.append(k["BundlePath"])

with open(out_path, "wb") as f:
    plistlib.dump(config, f)
print("\n".join(bundles))
