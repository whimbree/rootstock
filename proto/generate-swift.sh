#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Regenerates the agent's Swift control messages from proto/lsm.proto. The output is committed, because the guest
# has no protoc. protoc-gen-swift's version must equal the SwiftProtobuf version pinned in guest/agent/Package.swift.
#   nix shell nixpkgs#protobuf nixpkgs#protoc-gen-swift --command proto/generate-swift.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=$here/../guest/agent/Sources/LSMProto
protoc --proto_path="$here" --swift_out="$out" --swift_opt=Visibility=Public "$here/lsm.proto"
# protoc copies lsm.proto's leading comment, SPDX line included, into the output.
protoc-gen-swift --version
