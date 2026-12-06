// SPDX-License-Identifier: GPL-2.0-or-later
//
// vsock echo server for the macOS guest: listens on AF_VSOCK port 5000 (any CID), answers each connection by
// echoing what it reads until EOF, then exits after one connection. The host side is socat:
//   echo hello | socat - VSOCK-CONNECT:3:5000      (3 = the guest-cid given to vhost-vsock-pci)
// Build in the guest: clang -O2 -o vsock-echo vsock-echo.c
//
// AF_VSOCK and struct sockaddr_vm come from macOS's <sys/vsock.h> (the same layout as Linux's: svm_port, svm_cid;
// VMADDR_CID_ANY). If the header or the socket family is missing, this fails to build or socket() fails, and says so.

#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/vsock.h>
#include <unistd.h>

int main(void)
{
	int s = socket(AF_VSOCK, SOCK_STREAM, 0);
	if (s < 0) {
		fprintf(stderr, "vsock-echo: socket(AF_VSOCK): %s\n", strerror(errno));
		return 1;
	}
	struct sockaddr_vm addr = { 0 };
	addr.svm_len = sizeof addr;
	addr.svm_family = AF_VSOCK;
	addr.svm_cid = VMADDR_CID_ANY;
	addr.svm_port = 5000;
	if (bind(s, (struct sockaddr *)&addr, sizeof addr) < 0 || listen(s, 1) < 0) {
		fprintf(stderr, "vsock-echo: bind/listen port 5000: %s\n", strerror(errno));
		return 1;
	}
	fprintf(stderr, "vsock-echo: listening on port 5000\n");
	int c = accept(s, NULL, NULL);
	if (c < 0) {
		fprintf(stderr, "vsock-echo: accept: %s\n", strerror(errno));
		return 1;
	}
	char buf[4096];
	ssize_t n;
	while ((n = read(c, buf, sizeof buf)) > 0) {
		if (write(c, buf, (size_t)n) != n) {
			fprintf(stderr, "vsock-echo: write: %s\n", strerror(errno));
			return 1;
		}
	}
	if (n < 0) {
		fprintf(stderr, "vsock-echo: read: %s\n", strerror(errno));
		return 1;
	}
	close(c);
	close(s);
	return 0;
}
