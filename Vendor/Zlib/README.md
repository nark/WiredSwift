# Vendored zlib

Used on Windows only, which has no zlib of its own. The other platforms use theirs.

| What | Value |
|---|---|
| Copied from | swift-nio-extras 1.35.1, `Sources/CNIOExtrasZlib`, commit `41449336c8ecfadac6b4b5be75f9c3c306e61ced` |
| zlib version | 1.3.2.1-motley, see `vendored-zlib.version` |
| Licence | zlib, at the top of `include/nioextras-zlib.h`; `include/CNIOExtrasZlib.h` is Apache-2.0 (Apple) |

This is an altered version of zlib: the SwiftNIO project prefixes its names with `cnioextras_z_` and
leaves out the `gz*` functions. Wired changes one line, marked "changed by Wired" in
`include/nioextras-zconf.h`: the copy was configured on a system that has `<unistd.h>`, which Windows
has not. No build setting can undo it, since Swift reads that header too. Every other file but this
one is identical to the one of that commit.

To update: copy the same folder from a newer tag, make the same change, update this table, and run the tests
(`BoundedDecompressionTests`).
