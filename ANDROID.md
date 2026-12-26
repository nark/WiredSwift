# WiredSwift on Android

**State: the library builds for Android (arm64 and x86_64, and 32-bit arm) and its 404 tests pass in an
emulator, arm64, Android 14** (26 December 2026; 6 are skipped, which concern other systems). A session with
the server, post-quantum key exchange included, works from there. Nothing was tried on a real device yet.

## What the package contains there

`WiredSwift`, `SocketSwift` and their tests, as on Windows. The bytes exchanged are the same as everywhere.

| | Android |
|---|---|
| Sockets | POSIX, those of Linux |
| Random numbers of the post-quantum code | `getrandom`, there since Android 9 (API 28) |
| DEFLATE | vendored zlib, `Vendor/Zlib`: the one of the system is as old as the device |
| LZ4 | `LZ4Decoder`, in Swift |
| LZFSE | never offered to the peer |
| Files for the user alone | mode 0600, in the folder of the application |

## Building

- An open-source Swift toolchain and the Swift SDK for Android **of the same version** (tried: 6.4.4), and
  the Android NDK this SDK asks for (r30), named by `ANDROID_NDK_HOME`. The Swift of Xcode does not do.
- `WIRED_PLATFORM=android` tells `Package.swift` what is being built: its `#if os(...)` speak of the
  computer that builds.

```sh
WIRED_PLATFORM=android swift build --swift-sdk swift-6.4.4-RELEASE_android \
  --triple aarch64-unknown-linux-android28 --static-swift-stdlib
```

SwiftPM then takes out of `Package.resolved` the packages Android has no use for: do not commit that.

## To know

- `import Foundation` does not bring the C library, as it does elsewhere: a file that calls it needs
  `import Android`.
- An application gives `P7Spec(withPath:)` the path of its own copy of `wired.xml`: it has no bundle.
- Android ends the connections of an application it freezes, soon after it leaves the screen.
- `#if !os(Linux)` does not mean Apple, and `os(Linux)` is false on Android.
