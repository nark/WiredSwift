# Vendored post-quantum code

| Library | Version | Commit | Provides |
|---|---|---|---|
| mlkem-native | v2.1.0 | 4d69d6b0358e678e3a694ea1bb8404a41770f68e | ML-KEM-768 (FIPS 203) |
| mldsa-native | v2.1.0 | c9999d77599a9f0f0281ad745ad59a83f177b22c | ML-DSA-65 (FIPS 204) |

Source: https://github.com/pq-code-package. Licence: Apache-2.0 OR ISC OR MIT, see each `LICENSE`.

The `mlkem/` and `mldsa/` trees are copied unchanged from the tagged release, minus what Wired
does not build: the `native/` directories (assembly back ends) and the top-level `*_asm.S`.
No vendored file is edited. Wired's build settings are in `../wired_mlkem_config.h` and
`../wired_mldsa_config.h`; its fixed surface is `../include/CWiredPQ.h`.

To update: replace both trees from a newer tag, remove the same directories, update this table,
and run the known-answer tests (`PostQuantumTests`).
