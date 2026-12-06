# guest/agent

The macOS guest agent (SwiftPM). Builds and runs **inside the macOS 26 VM** with the Command Line Tools (no Xcode).

- Build: `swift build -c release`. Test: `./test.sh`, not `swift test`: the Command Line Tools have Swift Testing but
  no XCTest, and SwiftPM doesn't find Testing.framework or `lib_TestingInterop.dylib` there without the paths
  `test.sh` passes.
- `Sources/LSMProto/lsm.pb.swift` is generated on the host (`proto/generate-swift.sh`) and committed: the guest has no
  protoc. The SwiftProtobuf version in `Package.swift` must equal the generator's (`protoc-gen-swift --version`), or
  the generated code may not compile against the runtime.
- No C targets: Darwin already exposes what C would be used for (`sockaddr_vm`, `AF_VSOCK`).
- Running needs Screen Recording and Accessibility for the process. Started from Terminal it inherits Terminal's
  grants; over SSH it has neither (ScreenCaptureKit fails with "The user declined TCCs").
- A command-line tool must touch `NSApplication.shared` before ScreenCaptureKit, or it asserts in
  `CGS_REQUIRE_INIT`.
