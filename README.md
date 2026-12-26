# WiredSwift

[![CI](https://github.com/nark/WiredSwift/actions/workflows/swift.yml/badge.svg)](https://github.com/nark/WiredSwift/actions/workflows/swift.yml)
[![Swift](https://img.shields.io/badge/swift-6.0-orange.svg)](https://www.swift.org)
[![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Linux%20%7C%20Windows-lightgrey)](https://github.com/nark/WiredSwift)
[![Version](https://img.shields.io/github/v/tag/nark/WiredSwift?sort=semver)](https://github.com/nark/WiredSwift/tags)
[![License](https://img.shields.io/badge/license-BSD-blue.svg)](https://github.com/nark/WiredSwift/blob/main/LICENSE)
[![Coverage](https://img.shields.io/badge/coverage-CI%20summary-informational)](https://github.com/nark/WiredSwift/actions/workflows/swift.yml)
[![Documentation](https://img.shields.io/badge/docs-DocC-blue)](https://nark.github.io/WiredSwift/documentation/wiredswift/)

**Wired** is a bulletin board system (BBS) for group chat, private messaging, file sharing, and community administration. Originally created in 2003 by Axel Andersson at Zanka Software as a modern alternative to Hotline, it has been maintained as open-source software ever since.

A Wired server lets you host a private community where users can join public or private chat rooms, exchange messages on discussion boards, share files, and manage accounts with fine-grained permissions. Everything between a client and the server travels encrypted and authenticated. Chats and boards are not end-to-end encrypted: the server relays and stores them. Messages left for someone who is away are the exception: they are sealed for the recipient.

This repository contains the **Wired 3.0** implementation in Swift:

- **WiredSwift** — reusable Swift library for building Wired clients, on macOS, iOS, Linux and [Windows](WINDOWS.md)
- **wired3** — server daemon (macOS and Linux)
- **Wired Server** — macOS application for local server administration (SwiftPM target `WiredServerApp`)

The other applications of the suite live in their own repositories:

- **Wired Client** — for the Mac: https://github.com/nark/Wired-macOS, and for Windows: https://github.com/nark/Wired-Windows
- **Wired Bot** — a bot for your server: https://github.com/nark/WiredBot
- **wire** — terminal client for Linux, the BSDs, macOS and Windows: https://github.com/nark/wire3

The project is currently in beta. It is already usable, but it is still evolving quickly. If you want the latest version, always download the newest beta build from the project's GitHub Releases.

Releases: https://github.com/nark/WiredSwift/releases

Downloads, documentation and release notes: https://wired.read-write.fr

User documentation: https://wired.read-write.fr/docs/server/

> **Client compatibility:** Wired 3.0 uses a new version of the P7 protocol and is **not compatible** with older Wired 2.x clients (including Zankasoftware-era clients). Only Wired 3.x clients can connect to a Wired 3.0 server.

> **Upgrading:** servers up to beta 23 only accept clients of the very same protocol version. Upgrade a server to beta 24 or later before its users move to beta 25 clients. See [Upgrading](https://wired.read-write.fr/docs/server/upgrading/).

---

## Table of Contents

- [User documentation](https://wired.read-write.fr/docs/server/)
- [What changed in Wired 3.0](#what-changed-in-wired-30)
  - [Features](#features)
  - [Security](#security)
  - [Comparison table](#comparison-table)
- [Getting Started as a Server Administrator](#getting-started-as-a-server-administrator)
  - [macOS with Wired Server app](#macos-with-wired-server-app)
  - [Linux with a DEB package](#linux-with-a-deb-package)
  - [Linux with an RPM package](#linux-with-an-rpm-package)
  - [Docker](#docker)
  - [Building from source on Linux](#building-from-source-on-linux)
  - [First boot and runtime layout](#first-boot-and-runtime-layout)
  - [Running as a systemd service](#running-as-a-systemd-service)
  - [Attachment behavior and quotas](#attachment-behavior-and-quotas)
  - [Securing your server](#securing-your-server)
- [Integrating WiredSwift in Your App](#integrating-wiredswift-in-your-app)
  - [Documentation hub](#documentation-hub)
- [Protocol Overview](#protocol-overview)
- [Contributing](#contributing)
  - [Local setup](#local-setup)
  - [Project layout](#project-layout)
  - [Build and test status](#build-and-test-status)
  - [Contribution priorities](#contribution-priorities)
  - [Typical workflow](#typical-workflow)
- [License](#license)

---

## What Changed in Wired 3.0

Wired 3.0 brings both major functional additions and a full overhaul of the protocol's security model.

### Features

Compared to classic Wired 2.0 deployments and clients, Wired 3.0 adds a broader set of collaborative and search capabilities:

- **Multiple public chats** instead of a single default public room, with protocol support for listing, creating, and deleting public chats
- **Live typing indicator** in chat conversations, including protocol-level typing state broadcasts
- **Offline private messaging** so clients can send encrypted private messages to disconnected users and have them delivered when the recipient next logs in
- **Board reactions** on posts, with dedicated account privilege support for adding reactions
- **Chat reactions** on public-chat messages (Wired 3.2), with server-assigned message identifiers and a `wired.account.chat.add_reactions` privilege
- **Continuous folder sync** with a dedicated sync daemon (`wiredsyncd`, part of [Wired Client](https://github.com/nark/Wired-macOS)) for keeping local folders and remote Wired shares aligned
- **Remote board search** so clients can query discussions server-side and jump directly to matching threads or snippets
- **FTS5-backed file search** on supported SQLite builds, with automatic fallback to `LIKE` queries when FTS5 is unavailable
- **Expanded search privileges** for boards and files, making search a first-class capability in the protocol and server permission model
- **Post-quantum protection** (Wired 3.4): session keys are agreed with a hybrid exchange, ECDH on P-521 together with ML-KEM-768, and the server also proves its identity with an ML-DSA-65 signature
- **A more modern platform foundation** for current Swift clients, server tooling, and GUI-based administration around the same Wired 3.0 protocol stack

#### Feature comparison (Wired 2.0 vs Wired 3.0)

| Feature | Wired 2.0 | Wired 3.0 |
|---|---|---|
| Public chats | ⚠️ Single default public room | ✅ Multiple public chats (list/create/delete) |
| Live typing indicator | ❌ Not available | ✅ Available |
| Offline private messaging | ❌ Not available | ✅ Available (encrypted, privilege-gated, delivered on login) |
| Board reactions | ❌ Not available | ✅ Available (with privilege gating) |
| Continuous folder sync | ❌ Not available | ✅ Available via `wiredsyncd` (part of Wired Client) |
| Remote board search | ⚠️ Limited / client-side patterns | ✅ Server-side remote search |
| File search | ⚠️ Basic listing/search | ✅ FTS5-backed search with `LIKE` fallback |
| Server settings (admin) | ✅ Available | ✅ Available |
| Logs (admin) | ✅ Available | ✅ Available |
| Events (admin/audit) | ✅ Available | ✅ Available (including subscription and cleanup) |
| Accounts (admin) | ✅ Available | ✅ Available (list/read/create/edit/delete users/groups, subscribe changes) |
| Banlist (admin) | ✅ Available | ✅ Available |
| Tracker (admin/discovery) | ✅ Available | ✅ Available |
| Monitor (admin) | ✅ Available | ✅ Available |

### Security

Wired 3.0 is also a complete rewrite of the protocol's security layer. Here is what changed and why it matters.

#### Encryption

Wired 2.0 used **RSA key exchange** with a choice of symmetric ciphers: AES (128/192/256-bit), Blowfish-128, and 3DES-192, each combined with SHA-1, SHA-256, or SHA-512 for key derivation — 15 cipher suites total. The RSA public key was sent in the clear during the handshake.

Wired 3 replaces RSA with an **ECDH key exchange on P-521**. Since beta 25 the exchange is hybrid: ECDH and ML-KEM-768 together, so that both would have to be broken. Each direction of a session has its own keys. Wired 3 offers five modern cipher suites: AES-256-CBC, AES-128-GCM, AES-256-GCM, ChaCha20-Poly1305, and XChaCha20-Poly1305. The last four provide **authenticated encryption** (AEAD), meaning tampered data is detected and rejected automatically. Legacy ciphers (Blowfish, 3DES) are dropped entirely.

The default, `cipher = SECURE_ONLY`, accepts authenticated ciphers only. The server never accepts a connection without encryption.

#### Integrity checksums

Wired 2.0 supported three checksum algorithms: SHA-1, SHA-256, and SHA-512. Wired 3.0 keeps SHA2-256 and adds SHA2-384, SHA3-256, SHA3-384, and **HMAC variants** (HMAC-SHA256, HMAC-SHA384) for authenticated integrity checking — seven options total. SHA-1 is dropped. AEAD ciphers already include built-in integrity, so the checksum layer acts as defense in depth.

#### Compression

Wired 2.0 supported **DEFLATE** (zlib) compression. Wired 3.0 keeps DEFLATE and adds **LZ4** (fast, cross-platform) and **LZFSE** (high compression ratio with very good performance). LZFSE is only available on macOS servers — Linux servers fall back to DEFLATE or LZ4. Compression is applied before encryption (standard ordering to avoid CRIME/BREACH class issues).

#### Passwords

Wired 2.0 stored passwords as **unsalted SHA-1 hashes** and sent them directly over the wire, making them vulnerable to rainbow tables, GPU brute-force, and pass-the-hash attacks.

Wired 3.0 stores passwords as **SHA-256 hashes with a per-user random salt**. Authentication uses a **challenge-response protocol with ECDSA proofs**: the client proves it knows the password without ever transmitting the hash. Session salts prevent replay attacks, and a dummy hash is computed on invalid usernames to block timing-based user enumeration.

#### Offline messaging

Wired 3.0 can store **private messages for offline users** and deliver them the next time they log in. The server acts as a **mailbox**: the sender's client **encrypts the message for the recipient** before the server queues it. When the recipient's client has published a post-quantum key, the message is sealed with ML-KEM-768 as well.

The server stores only the **encrypted payload** plus basic delivery metadata, then removes messages after **successful delivery**. If delivery is interrupted, remaining messages stay queued for the next login. Offline messaging and offline-user discovery are **privilege-gated**, with **per-recipient queue limits** to reduce storage-abuse risk.

#### Admin password

Wired 2.0 shipped with a well-known default `admin / admin` password. Wired 3.0 **auto-generates a random 16-character password** on first boot and writes it once to the log. There is no hardcoded default to forget about.

#### Server identity (TOFU)

Wired 2.0 had no mechanism to verify that you were connecting to the right server. A DNS spoof or network-level MITM attack could go undetected.

Wired 3.0 implements **Trust On First Use** (TOFU), similar to SSH known hosts. The server creates two persistent identity keys at first start, a **P-256 ECDSA** key and an **ML-DSA-65** key, and proves its identity with both at every connection. Clients store the server's fingerprint on first connection. If the fingerprint changes later (possible MITM), the client warns the user and can reject the connection. Strict mode (`strict_identity = yes`, the default) announces to clients that the identity must not change. Wired Client then warns its user and asks before going further; Wired Bot refuses to connect.

#### Rate limiting

Wired 2.0 had no protection against brute-force login attempts. Wired 3.0 enforces **per-IP rate limiting** (5 failed attempts trigger a 60-second lockout), per-user chat broadcast limits (5 messages/minute), and a cap of 100 concurrent connections to prevent resource exhaustion.

### Comparison table

| | Wired 2.0 | Wired 3.0 |
|---|---|---|
| **Key exchange** | RSA | ECDH (P-521) + ML-KEM-768 |
| **Ciphers** | RSA + AES/Blowfish/3DES (15 suites) | ECDH + AES-GCM/ChaCha20-Poly1305 (5 suites, 4 AEAD) |
| **Password storage** | SHA-1, no salt | SHA-256, per-user salt |
| **Authentication** | Hash sent directly | Challenge-response, ECDSA proof |
| **Checksums** | SHA-1, SHA-256, SHA-512 | SHA2, SHA3, HMAC (7 options, SHA-1 dropped) |
| **Compression** | DEFLATE | DEFLATE, LZ4, LZFSE |
| **Server identity** | None | P-256 ECDSA + ML-DSA-65, trust on first use |
| **Rate limiting** | None | Per-IP login, per-user chat, connection cap |
| **Default admin password** | `admin` | Random, auto-generated |

---

## Getting Started as a Server Administrator

### macOS with Wired Server app

This is the recommended way to run a Wired server on a Mac. Wired Server is a native macOS application around `wired3`.

Requirements: macOS 14+

1. Download `Wired-Server.app.zip` from [Releases](https://github.com/nark/WiredSwift/releases)
2. Unzip and move `Wired Server.app` to `/Applications`
3. Launch the app
4. In the **General** tab, click **Install** then **Start**

Default runtime paths:

- Working directory: `~/Library/Application Support/Wired3`
- Binary: `~/Library/Application Support/Wired3/bin/wired3`
- Config: `~/Library/Application Support/Wired3/etc/config.ini`
- Database: `~/Library/Application Support/Wired3/wired3.db`
- Log file: `~/Library/Application Support/Wired3/wired.log`
- Shared files root: `~/Library/Application Support/Wired3/files`

What you can manage in the app: **Dashboard** (state of the server), **General** (install, start and stop, start at login), **Network** (port, and a check that it is reachable from the Internet), **Files** (shared folder, index), **Database** (snapshots, event retention, migration from Wired 2.5), **Security** (admin password, ciphers, server identity), **Logs**.

More: https://wired.read-write.fr/docs/server/macos/

### Linux with a DEB package

Requirements: Debian/Ubuntu-compatible distro, matching architecture (`amd64` or `arm64`).

```bash
sudo apt update
sudo apt install ./wired3_<version>_<arch>.deb
```

The package does not start the server. Enable and start it, then read the administrator password:

```bash
sudo systemctl enable --now wired3
sudo journalctl -u wired3 | grep "INITIAL ADMIN PASSWORD"
```

See [On Linux](https://wired.read-write.fr/docs/server/linux/) for what the package installs and where the data is.

Verify:

```bash
wired3 --version
wired3 --help
```

### Linux with an RPM package

RPM packages are not built for every release: use this section when one is published.

Requirements: RPM-based distro (Fedora, RHEL, Rocky, Alma, etc.), matching architecture (`x86_64` or `aarch64`).

```bash
sudo dnf install ./wired3-<version>-<release>.<arch>.rpm
```

If your distro does not use `dnf`:

```bash
sudo rpm -Uvh wired3-<version>-<release>.<arch>.rpm
```

As with the Debian package, the server is not started: run `sudo systemctl enable --now wired3`. See [On Linux](https://wired.read-write.fr/docs/server/linux/) for what the package installs and where the data is.

Verify:

```bash
wired3 --version
wired3 --help
```

### Docker

```bash
docker pull ghcr.io/nark/wired3:<tag>

docker run -d \
  --name wired3 \
  -p 4871:4871 \
  -v wired3-data:/var/lib/wired3 \
  ghcr.io/nark/wired3:<tag>
```

Notes:

- Always mount a volume on `/var/lib/wired3`: it holds the database and the server's identity keys.
- The container bootstraps `wired.xml`, `banner.png`, and `config.ini` automatically on first run.
- To run a specific architecture locally, add `--platform linux/amd64` or `--platform linux/arm64`.
- Release automation publishes multiple tags (version/build, release tag, commit, and optionally `latest` on stable).

Verify:

```bash
docker logs -f wired3
docker exec wired3 wired3 --version
```

More: https://wired.read-write.fr/docs/server/docker/

### Building from source on Linux

Install dependencies (Debian/Ubuntu):

```bash
sudo apt update
sudo apt install -y liblz4-dev libsqlite3-dev libssl-dev zlib1g-dev

curl -O https://download.swift.org/swiftly/linux/swiftly-$(uname -m).tar.gz && \
tar zxf swiftly-$(uname -m).tar.gz && \
./swiftly init --quiet-shell-followup && \
. "${SWIFTLY_HOME_DIR:-$HOME/.local/share/swiftly}/env.sh" && \
hash -r
```

Build:

```bash
git clone https://github.com/nark/WiredSwift.git
cd WiredSwift
swift build -c release --product wired3 -Xswiftc -DGRDBCUSTOMSQLITE
```

Run binary:

```bash
.build/release/wired3 --version
```

Optional install:

```bash
sudo install -m 755 .build/release/wired3 /usr/local/bin/wired3
```

### First boot and runtime layout

`wired3` needs a runtime directory. At first start, it creates defaults such as config, logs, DB, and files root.

Typical runtime content:

- `etc/config.ini`
- `wired3.db`
- `wired.log`
- `files/`
- `wired.xml` (protocol spec)

With the packages, everything is in place: data in `/var/lib/wired3`, configuration in `/etc/wired3/config.ini`. Running the binary by hand only needs a folder:

```bash
wired3 --working-directory /srv/wired3
```

### Running as a systemd service

The packages install this unit (`Scripts/debian/wired3.service`):

```ini
[Unit]
Description=Wired 3 server
After=network.target

[Service]
Type=simple
User=wired3
Group=wired3
WorkingDirectory=/var/lib/wired3
StateDirectory=wired3
StateDirectoryMode=0750
ExecStart=/usr/local/bin/wired3 --working-directory /var/lib/wired3 --config /etc/wired3/config.ini --spec /var/lib/wired3/wired.xml
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
```

Enable and run:

```bash
sudo systemctl daemon-reload
sudo systemctl enable wired3
sudo systemctl start wired3
```

Operate:

```bash
sudo systemctl status wired3
sudo journalctl -u wired3 -f
sudo systemctl restart wired3
```

Reload the configuration without stopping the server:

```bash
sudo systemctl kill -s HUP wired3
```

More: https://wired.read-write.fr/docs/server/linux/

### Attachment behavior and quotas

The server enforces the following limits on attachments:

- **Maximum attachment size**: 16 MB per file
- **Maximum preview size**: 1 MB (for inline previews)
- **Maximum attachments per message**: 8 files
- **Maximum total attachment bytes per message**: 32 MB
- **Maximum persistent board storage**: 512 MB (shared across all boards)
- **Chunk size limit**: 256 KB per upload/download chunk
- **Staging TTL**: 10 minutes (for incomplete uploads)
- **Chat ephemeral TTL**: 10 minutes (for chat attachments)
- **Direct message ephemeral TTL**: 30 days (for direct message attachments)

Attachments are stored in different locations depending on their scope:

- **Staging**: Temporary storage for incomplete uploads (`attachments/staging/`)
- **Ephemeral**: Short-lived attachments for chats and direct messages (`attachments/ephemeral/`)
- **Persistent**: Long-lived attachments for boards (`attachments/store/`)

The server automatically cleans up expired attachments every 30 seconds.


### Securing your server

The user documentation covers this in full: [Identity and security](https://wired.read-write.fr/docs/server/security/) and [Accounts](https://wired.read-write.fr/docs/server/accounts/). The essentials follow.

#### Admin password

At database bootstrap (first start), two default accounts are created automatically:

| Login | Default password | Role |
|-------|-----------------|------|
| `admin` | *random, written to the log* | Full privileges |
| `guest` | *(empty)* | Visitors; set its privileges from Wired Client |

On first boot the server generates a random 16-character admin password and writes it to the log (look for `INITIAL ADMIN PASSWORD` in the log). It is written once, at the first start, and stays in the log file: change it right away.

You can change the admin password at any time:

- **Wired Server** → **Security** → *Admin account* → type a new password → **Set Password**
- **CLI / Linux**: connect with any Wired 3 client, log in as `admin` with the generated password, open the admin panel and change it

The server stores passwords as SHA-256 hashes with a per-user salt. There is no plain-text recovery — if you lose the admin password you must reset it via direct database access:

```bash
# Replace <hash> with SHA-256 of your new password
sqlite3 wired3.db "UPDATE users SET password = '<sha256_of_password>' WHERE username = 'admin';"
```

This is what the **Set Password** button of the Mac app does.

#### Server identity and TOFU

Starting from P7 protocol v1.3, the server generates a **persistent identity key** (P-256 ECDSA) used for Trust On First Use (TOFU) protection against man-in-the-middle attacks. From P7 1.5 it also holds a post-quantum identity key (ML-DSA-65), in `wired-identity-pq.key`.

**How it works:**

1. On first start, `wired3` generates its private keys, stored in `<working-dir>/wired-identity.key` and `<working-dir>/wired-identity-pq.key`. Keep both secret and back both up.
2. On every connection, the server signs the ephemeral session key with its identity keys
3. Clients receive the identity public key and its fingerprint
4. On first connection to a server, clients store the fingerprint
5. On subsequent connections, clients compare the received fingerprint to the stored one
   - If it matches, the connection goes on.
   - If it differs, the client stops and shows both fingerprints. The user chooses to disconnect or to trust the new identity.

**Viewing the fingerprint (Wired Server):**

1. Open **Wired Server** → **Security**
2. The "Server Identity (TOFU)" section shows:
   - A green dot and the `SHA256:xx:xx:...` fingerprint if the key exists
   - A red dot and a help message if the server has not been started yet

**Exporting the public key:**

Use the **Export Public Key** button to save a Base64-encoded copy of the server's identity public key. Distribute this file out-of-band (e.g., via your website or email) so users can verify they are connecting to the right server.

**Rotating the identity key:**

If the server is compromised or you intentionally rotate the key:

1. Stop the server
2. Delete `wired-identity.key` and `wired-identity-pq.key` in the working directory
3. Start the server — new keys are generated automatically
4. Notify your users: they will see a "key changed" warning on next connection and must re-trust the new fingerprint

**Linux / CLI — view the fingerprint:**

The fingerprint is written in the log at each start:

```
Server identity fingerprint: SHA256:…
```

#### Hardening checklist

1. Change the admin password (see above)
2. Restrict network exposure (firewall, private interfaces)
3. Run the service as a dedicated non-root user (`wired3` on Linux)
4. Keep `strict_identity = yes` in `config.ini`
5. Distribute the server identity fingerprint to users out-of-band
6. Once every user runs a current client, set `allow_older_clients = no` and `require_post_quantum = yes` in the `[security]` section. See [Identity and security](https://wired.read-write.fr/docs/server/security/).

---

## Integrating WiredSwift in Your App

The full integration guide has moved to DocC and is now the source of truth for API usage and code examples.

### Documentation hub

- Main DocC portal: https://nark.github.io/WiredSwift/documentation/wiredswift/
- Getting started guide: https://nark.github.io/WiredSwift/documentation/wiredswift/gettingstarted/
- Connection patterns: https://nark.github.io/WiredSwift/documentation/wiredswift/connectionpatterns/
- Operations and Docker: https://nark.github.io/WiredSwift/documentation/wiredswift/operations/
- Protocol and security: https://nark.github.io/WiredSwift/documentation/wiredswift/protocolandsecurity/

---

## Protocol Overview

Wired is built on **P7**, a custom binary protocol designed for low-overhead, structured messaging over TCP. All communication between clients and the server uses P7 messages.

**Message format:** each P7 message is a binary frame consisting of a 4-byte message ID (big-endian), a 4-byte total length, and a sequence of TLV (type-length-value) fields. Each field carries a 4-byte field ID, a 4-byte value length, and the raw value bytes. This compact encoding avoids the overhead of text-based formats like XML or JSON while remaining easy to parse.

**Protocol specification:** the full catalog of messages, fields, and data types is declared in `wired.xml`, a machine-readable XML file shipped with every server. Clients load this spec at connection time to know which messages exist and how to encode/decode them. When the protocol evolves, only `wired.xml` needs to be updated — the parser, serializer, and network layer adapt automatically.

**Cross-version interoperability:** clients and servers running different *minor* versions of Wired interoperate. During the handshake, peers exchange their full specs (`p7.compatibility_check.specification`) and compute a diff; senders automatically skip messages or fields the peer doesn't know about, and receivers tolerate unknown items rather than dropping the session. Only major-version mismatches (incompatible wire format) are refused. This holds from beta 24 on. Servers up to beta 23 only accept clients of the very same protocol version. The full policy and the rules for adding new fields/messages live in [COMPATIBILITY.md](COMPATIBILITY.md).

**Session lifecycle:** a typical session flows through handshake (version and capability negotiation), key exchange (ECDH, with ML-KEM-768 from P7 1.5, and identity verification), authentication (challenge-response), and then enters steady-state messaging (chat, file transfers, board operations, admin commands). Each phase is a well-defined sequence of P7 messages documented in `wired.xml`.

For implementation details, see `Sources/WiredSwift/P7/` (parser, socket, spec loader) and `Sources/wired3/` (server-side message handlers).

---

## Contributing

### Local setup

```bash
git clone https://github.com/nark/WiredSwift.git
cd WiredSwift
swift build -v
```

### Project layout

- `Sources/WiredSwift`: library implementation
- `Sources/wired3`: server daemon
- `Sources/WiredServerApp`: Wired Server, the macOS application
- `Scripts/package-linux.sh`: Debian and RPM packages, from a release build
- `Scripts/debian`: maintainer scripts and systemd unit, for both kinds of package
- `Scripts/build-wired-server-app.sh`: macOS app packaging script
- `.github/workflows/build-linux-deb-packages.yml`: CI workflow for the Linux packages (amd64/arm64)

### Build and test status

As of March 2026:

- `swift build -c release --product wired3` succeeds locally
- Linux CI build command: `swift build -c release --product wired3 -Xswiftc -DGRDBCUSTOMSQLITE`
- Some tests still target an older `Connection.connect` API shape and currently fail to compile

If you submit a PR touching networking APIs, include test updates when signatures change.

### Contribution priorities

- Protocol correctness and compatibility
- Socket I/O reliability
- Multi-thread/concurrency robustness
- Regression-resistant test coverage
- Server operational stability

### Typical workflow

1. Open an issue describing bug/feature scope
2. Submit a focused PR
3. Add/update tests and docs for behavior changes
4. Include migration notes if public API changed

---

## License

BSD 2-Clause license, free for personal and commercial use. See [LICENSE](LICENSE).

- Copyright (c) 2003-2009 Axel Andersson
- Copyright (c) 2011-2026 Rafaël Warnault
