// swift-tools-version:5.9
// SPDX-License-Identifier: GPL-2.0-or-later
//
// The LSM guest agent (docs/decisions/0003-window-model.md) and its protocol codec (proto/spec.md).
import PackageDescription

let package = Package(
	name: "lsm-agent",
	// LSM targets macOS 26 (ROADMAP.md, engine 1); newer ScreenCaptureKit options need it.
	platforms: [.macOS("26.0")],
	dependencies: [
		// Must equal protoc-gen-swift's version used by proto/generate-swift.sh.
		.package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.41.0")
	],
	targets: [
		.target(name: "LSMProto", dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]),
		.executableTarget(name: "lsm-agent", dependencies: ["LSMProto"]),
		.testTarget(name: "LSMProtoTests", dependencies: ["LSMProto"]),
	]
)
