# WiredSwift on Windows

**State: written, never built on Windows.** No Windows machine has compiled or run this code yet.
The workflow `.github/workflows/windows.yml` is there to do it. What was checked, and how, is
[below](#what-was-checked).

## What the package contains there

`WiredSwift`, `SocketSwift` and their tests. The server (`wired3`) and its application are left out by
`Package.swift`. The bytes exchanged with other Wired programs are the same as on every platform.

| | macOS, iOS | Linux | Windows |
|---|---|---|---|
| Sockets | POSIX | POSIX | Winsock, by way of `CWiredWindows` |
| Random numbers of the post-quantum code | `arc4random_buf` | `getrandom` | `BCryptGenRandom` |
| DEFLATE | Compression | system zlib | vendored zlib, `Vendor/Zlib` |
| LZ4 | Compression | system liblz4 | `LZ4Decoder`, in Swift |
| LZFSE | Compression | liblzfse when installed | never offered to the peer |
| Files for the user alone | mode 0600 | mode 0600 | access list of one entry |
| Finder information and tags | macOS | no | no |

## Building

- Windows 10 1809 or later. `CWiredWindows` itself needs Windows 10 1709.
- The Swift toolchain for Windows and what its installer asks for (Visual Studio Build Tools with the
  MSVC compiler and a Windows SDK).
- `git config --global core.longpaths true`, for the paths of swift-crypto.

```powershell
swift build
swift test
```

## Where the differences are

- `Sources/CWiredWindows`: every call to Windows, behind plain C functions. Nothing else includes
  `<windows.h>`, except the random generator of `CWiredPQ`.
- `Vendor/SocketSwift/Sources/OS+Windows.swift`: the counterpart of `OS+POSIX.swift`.
- `Sources/WiredSwift/Core/PrivateFile.swift`: private keys and known identities.
- `Sources/WiredSwift/Data/LocalFileName.swift`: which names received from the network can be used.

Write new differences there, with a positive test (`#if os(Windows)`, `canImport`): `#if !os(Linux)`
does not mean Apple.

## Rules

**What is missing fails, it is never ignored.**

- A private key or the file of known identities is written with an access list that names the
  current user alone and inherits nothing. The list is read back before any content is written. On a
  volume that keeps no such lists (FAT, exFAT), the call fails: no key is created there.
  `FileManager` accepts `posixPermissions` on Windows and protects nothing: use `PrivateFile`.
- `FileManager.set(mode:toPath:)` and `File.set(executable:path:)` return `false`.
- Options of sockets without an equivalent do not exist (`reuseAddress`, `reusePort`...). A listening
  socket asks for `SO_EXCLUSIVEADDRUSE`: `SO_REUSEADDR` would let another program take the port.

**Names received from the network.** `NUL`, `COM1.txt`, `a.txt:stream`, `name.` or `..\x` do not name
an ordinary file on Windows. A client must pass each name through `LocalFileName` before it writes:
`refusal(of:)` tells why a name cannot be used, `usable(for:)` gives one that can.
`File.isValid(path:)` applies the same rules on Windows.

**Files are bytes.** Do not use `open`, `read` or `fopen` of the C library: they translate line ends.

## Limits

- IPv4 only, as on the other platforms.
- A thread that waits on a socket is not woken up when another one shuts it down. `OS.wait` looks
  every 250 ms.
- A refused connection to this same machine takes about two seconds: Windows tries again by itself.
- LZFSE is not available. A session with a program that prefers it uses another compression.

## What was checked

- `Scripts/check-windows-shim.sh` compiles the C code with MinGW-w64 and runs its test under Wine.
- `Scripts/simulate-windows.sh` compiles the Swift branches for Windows on Linux, over a stand-in of
  `CWiredWindows`, and runs the tests of the library.

Neither is Windows: not the same compiler, headers, C library, Foundation, nor file system.

## Porting the server

Not started. The main pieces, from the sources:

- `TransfersController`, `FilesController`: descriptors, `pread`/`write`, extended attributes that
  mark partial uploads (an alternate data stream could replace them), free space.
- `FilesystemMonitor`: inotify or FSEvents, to be written with `ReadDirectoryChangesW`.
- `FileMetadataStore`, `FilePathResolver`: extended attributes, symbolic links and junctions, names
  without case (`/Uploads` and `/uploads` are the same folder: privileges must be checked on the real name).
- `main.swift`, `AppController`: signals, running as a service, where the data goes, the installer.
- SQLite, which Windows does not provide to programs: GRDB 6 does not support Windows.
