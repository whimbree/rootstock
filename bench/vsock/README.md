<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
# vsock integrity check

Guest → host vsock stream with a byte-exact comparison (docs/notebook/2026-12-07.md, "Root cause").

    # guest (over SSH): build once, then listen and send 1 GiB, keeping a copy
    swiftc -O -o /tmp/vsocktest send.swift
    /tmp/vsocktest 1024 /tmp/vs-guest.bin [write-size]
    # host: receive (guest CID 3, port 6200), fetch the guest's copy, compare
    nix shell nixpkgs#python3 --command python3 -I recv.py 3 6200 /tmp/vs-host.bin 0
    ssh -p 2222 rootstock@127.0.0.1 'cat /tmp/vs-guest.bin' > /tmp/vs-guest.bin
    nix shell nixpkgs#python3 --command python3 -I gaps.py /tmp/vs-guest.bin /tmp/vs-host.bin

`recv.py` takes a read rate in MB/s (0 = unlimited) and an optional socket buffer size.
