#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Runs the agent's tests with the Command Line Tools (no Xcode). They ship Swift Testing (Testing.framework) but
# SwiftPM doesn't search their directories, so pass the framework directory to the compiler and linker, and it plus
# the directory of lib_TestingInterop.dylib as runtime paths.
set -eu
cd "$(dirname "$0")"
dev=$(xcode-select -p)/Library/Developer
fw=$dev/Frameworks lib=$dev/usr/lib
[ -d "$fw/Testing.framework" ] || { echo "test.sh: no Testing.framework in $fw" >&2; exit 1; }
exec swift test -Xswiftc -F"$fw" -Xlinker -F"$fw" -Xlinker -rpath -Xlinker "$fw" \
	-Xlinker -rpath -Xlinker "$lib" "$@"
