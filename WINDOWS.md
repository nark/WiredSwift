# WiredSwift on Windows

**State: the library builds and its tests pass on Windows, x86_64 and arm64**, on the machines of
GitHub (Swift 6.2.4, Windows Server 2022 and Windows 11). The workflow `.github/workflows/windows.yml`
does it again for each change that concerns it. Two programs use it there: Wired Client
([Wired-Windows](https://github.com/nark/Wired-Windows)) and `wire`
([wire3](https://github.com/nark/wire3)), whose workflow runs whole sessions with a published server.
See [what is not covered](#what-is-not-covered).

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

`Package.swift` chooses with `#if os(...)`, which there means the system the package is built on: an iOS
application is built on a Mac, with everything the Mac has.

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
  `FileManager` accepts `posixPermissions` on Windows and protects nothing: use `PrivateFile`, which
  applications can use for their own files.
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
- Windows has no option to limit what was written and has not left yet, and takes a write of any size at once.
  `P7Socket` writes 64 KB at a time, or what leaves in a twentieth of a second when that is more, and asks what has left
  (`SIO_TCP_INFO`, Windows 10 1703): beyond 128 KB, or what the link carries in half a second, it waits. Before 1703 only
  the size of the writes is limited.
- Once a connection was shut down, Windows sends all that waits to leave, whatever `closesocket` is told. An upload that is
  given up is therefore closed without `shutdown` (`Socket.abandon`), and the server knows at once.
- A server that reads slowly is not told apart from one that is gone by us but by Windows, which ends the connection
  after five questions without an answer: from ten seconds to a minute and a half, as its questions become rare.
- LZFSE is not available. A session with a program that prefers it uses another compression.

## What the first builds taught

- `<unistd.h>` was asked for by the vendored zlib: one line of it is changed, see `Vendor/Zlib/README.md`.
- The compiler (6.2.4, with assertions, the default of the installer) stops when a type of one module
  gets `Collection` from an extension of another that only has a plain getter for `subscript`. The
  extension must provide `_read`, as `OptionSet+Collection.swift` does.
- Visual C++ 14.52 refuses the clang of Swift 6.2. Either install an older one (14.44 works), or add
  `-Xcxx -D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH` to `swift build` and `swift test`.

## Checking without Windows

- `Scripts/check-windows-shim.sh` compiles the C code with MinGW-w64 and runs its test under Wine. The
  workflow runs the same test on Windows, for x86_64.
- `Scripts/simulate-windows.sh` compiles the Swift branches for Windows on Linux, over a stand-in of
  `CWiredWindows`, and runs the tests of the library.

Neither replaces the workflow.

## What is not covered

- Sessions through a real network: those of the workflow of `wire` stay inside one machine, between
  Windows and a Linux in WSL.
- An ordinary user account, by the workflow: the machines of GitHub run as an administrator. The tests pass by hand
  from one, on Windows 11 arm64 (24 December 2026).
- Windows 10, network folders, FAT and exFAT volumes, paths longer than 260 characters from Swift.
- Transfers of several gigabytes, sleep and loss of network, several days of running.

## Porting the server

Not started. The main pieces, from the sources:

- `TransfersController`, `FilesController`: descriptors, `pread`/`write`, extended attributes that
  mark partial uploads (an alternate data stream could replace them), free space.
- `FilesystemMonitor`: inotify or FSEvents, to be written with `ReadDirectoryChangesW`.
- `FileMetadataStore`, `FilePathResolver`: extended attributes, symbolic links and junctions, names
  without case (`/Uploads` and `/uploads` are the same folder: privileges must be checked on the real name).
- `main.swift`, `AppController`: signals, running as a service, where the data goes, the installer.
- SQLite, which Windows does not provide to programs: GRDB 6 does not support Windows.
