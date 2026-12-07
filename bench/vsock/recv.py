# SPDX-License-Identifier: GPL-2.0-or-later
# Receives the vsock test stream: argv = cid port out-file rate-MB/s (0 = as fast as possible) [buffer-bytes]
import socket, sys, time
cid, port, out, rate = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], float(sys.argv[4])
s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
if len(sys.argv) > 5:
    b = int(sys.argv[5])
    s.setsockopt(socket.AF_VSOCK, socket.SO_VM_SOCKETS_BUFFER_MAX_SIZE, b)
    s.setsockopt(socket.AF_VSOCK, socket.SO_VM_SOCKETS_BUFFER_SIZE, b)
print("buffer", s.getsockopt(socket.AF_VSOCK, socket.SO_VM_SOCKETS_BUFFER_SIZE), file=sys.stderr)
s.connect((cid, port))
t0 = time.monotonic(); n = 0
with open(out, 'wb') as f:
    while True:
        d = s.recv(1 << 16)
        if not d: break
        f.write(d); n += len(d)
        if rate:
            ahead = n / (rate * 1e6) - (time.monotonic() - t0)
            if ahead > 0: time.sleep(ahead)
print("received", n, "in", round(time.monotonic() - t0, 2), "s", file=sys.stderr)
