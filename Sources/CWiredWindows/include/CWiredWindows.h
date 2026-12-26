/*
 * What Wired needs from Windows, behind plain C types.
 *
 * Swift code never sees <windows.h> or <winsock2.h>: everything specific to the platform is here,
 * where it can be compiled and tried without a Swift toolchain (see Scripts/check-windows-shim.sh).
 * This target is only part of the package on Windows.
 *
 * Paths are UTF-16, ended by a zero.
 */
#ifndef CWIRED_WINDOWS_H
#define CWIRED_WINDOWS_H

#include <stddef.h>
#include <stdint.h>

/* MARK: Sockets
 *
 * Every function returns zero or a positive value on success, and on failure the negative of an
 * errno value (ECONNREFUSED, ETIMEDOUT...), never a Winsock code: callers compare with the same
 * names as on the other platforms. Winsock is started on first use.
 */

typedef intptr_t wired_win_socket;

typedef struct {
  uint8_t bytes[128];
  int32_t length;
} wired_win_address;

/* Values of <winsock2.h>, checked against it when sockets.c is compiled. */
#define WIRED_WIN_AF_UNIX 1
#define WIRED_WIN_AF_INET 2
#define WIRED_WIN_AF_INET6 23
#define WIRED_WIN_SOCK_STREAM 1
#define WIRED_WIN_SOCK_DGRAM 2
#define WIRED_WIN_SOCK_RAW 3
#define WIRED_WIN_SOCK_RDM 4
#define WIRED_WIN_SOCK_SEQPACKET 5
#define WIRED_WIN_IPPROTO_TCP 6
#define WIRED_WIN_IPPROTO_UDP 17
#define WIRED_WIN_SOMAXCONN 0x7fffffff
#define WIRED_WIN_SO_DEBUG 0x0001
#define WIRED_WIN_SO_KEEPALIVE 0x0008
#define WIRED_WIN_SO_DONTROUTE 0x0010
#define WIRED_WIN_SO_BROADCAST 0x0020
#define WIRED_WIN_SO_EXCLUSIVEADDRUSE (-5)
#define WIRED_WIN_SO_SNDBUF 0x1001
#define WIRED_WIN_SO_RCVBUF 0x1002
#define WIRED_WIN_SO_SNDTIMEO 0x1005
#define WIRED_WIN_SO_RCVTIMEO 0x1006

/* The socket is not inherited by the processes this one starts. */
intptr_t wired_win_socket_open(int32_t family, int32_t type, int32_t protocol);
int32_t wired_win_socket_close(wired_win_socket s);
/* Ends the connection in both directions; the socket stays to be closed. */
int32_t wired_win_socket_shutdown(wired_win_socket s);
/* 0 when the peer closed, or after wired_win_socket_shutdown. */
intptr_t wired_win_socket_receive(wired_win_socket s, void *buffer, size_t size);
intptr_t wired_win_socket_send(wired_win_socket s, const void *buffer, size_t size);

/* Sets an option of the socket level. */
int32_t wired_win_socket_set_option(wired_win_socket s, int32_t option, int32_t value);
int32_t wired_win_socket_set_no_delay(wired_win_socket s, int32_t enabled);
/* Seconds before the first probe, seconds between two, and how many go unanswered. */
int32_t wired_win_socket_set_keepalive(wired_win_socket s, int32_t idle, int32_t interval, int32_t count);

/* Makes closing the socket end the connection at once: what waits to leave is dropped. */
int32_t wired_win_socket_drop_unsent(wired_win_socket s);
/*
 * How many bytes left this computer since the connection opened, each counted once however often it was
 * sent. Fails before Windows 10 1703, and once the connection is over.
 */
int32_t wired_win_socket_sent(wired_win_socket s, uint64_t *sent);

/* Waits until one of the asked conditions is true. 1: ready, 0: timed out. Negative timeout: no limit. */
int32_t wired_win_socket_wait(wired_win_socket s, int32_t for_read, int32_t for_write, int32_t timeout_ms);

int32_t wired_win_socket_connect(wired_win_socket s, const wired_win_address *address);
int32_t wired_win_socket_connect_timeout(wired_win_socket s, const wired_win_address *address, int32_t timeout_ms);
int32_t wired_win_socket_bind(wired_win_socket s, const wired_win_address *address);
int32_t wired_win_socket_listen(wired_win_socket s, int32_t backlog);
intptr_t wired_win_socket_accept(wired_win_socket s);
/* The local port, in host order. */
int32_t wired_win_socket_port(wired_win_socket s);

/* An IPv4 address; `ip` may be NULL for any address. */
int32_t wired_win_address_ipv4(wired_win_address *address, const char *ip, uint16_t port);
/* IPv4 addresses of a host. Returns how many were written. */
int32_t wired_win_resolve(const uint16_t *host, uint16_t port, wired_win_address *addresses, int32_t capacity);
/* Numeric addresses, at most 46 bytes with the final zero. */
int32_t wired_win_socket_peer_ip(wired_win_socket s, char *text, size_t size);
int32_t wired_win_socket_local_ip(wired_win_socket s, char *text, size_t size);

/* MARK: Files
 *
 * Every function returns 0, or the code of the Windows error.
 */

/*
 * Writes a whole file that only the current user may open, the equivalent of mode 0600.
 *
 * The file is created beside its final place with an access list of one entry, which inherits
 * nothing from the folder. That list is read back before any content is written, and the call fails
 * on a volume that keeps no access lists (FAT, exFAT). The file then takes its name in one step.
 *
 * Without `replace`, an existing file is left as it is and the call fails with ERROR_ALREADY_EXISTS.
 */
uint32_t wired_win_write_private_file(const uint16_t *path, const uint8_t *bytes, size_t count, int32_t replace);
/* Creates one folder that only the current user may open, and what it will contain. */
uint32_t wired_win_create_private_directory(const uint16_t *path);
/* Whether the access list of a file or folder names nobody but the current user and the system. */
uint32_t wired_win_is_private(const uint16_t *path, int32_t *is_private);
/* Adds bytes at the end of a file, created if missing. Others may read, rename or remove it meanwhile. */
uint32_t wired_win_append_file(const uint16_t *path, const uint8_t *bytes, size_t count);
/* The system's text for an error, always ended by a zero. Returns its length, 0 when it has none. */
uint32_t wired_win_error_text(uint32_t code, uint16_t *text, uint32_t capacity);

/* 1 when the processor is an ARM64 one (whatever this program was built for), 0 for x86_64, -1 otherwise. */
int32_t wired_win_native_arm64(void);
/* How many files, sockets, threads... this program holds, to look for leaks. -1 on failure. */
int32_t wired_win_handle_count(void);

#endif
