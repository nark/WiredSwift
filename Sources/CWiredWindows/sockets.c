#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <mstcpip.h>
#include <windows.h>
#include <errno.h>
#include <string.h>
#include <limits.h>
#include "CWiredWindows.h"

#define CHECK(name) _Static_assert(WIRED_WIN_##name == (int)(name), #name)
CHECK(AF_UNIX);
CHECK(AF_INET);
CHECK(AF_INET6);
CHECK(SOCK_STREAM);
CHECK(SOCK_DGRAM);
CHECK(SOCK_RAW);
CHECK(SOCK_RDM);
CHECK(SOCK_SEQPACKET);
CHECK(IPPROTO_TCP);
CHECK(IPPROTO_UDP);
CHECK(SOMAXCONN);
CHECK(SO_DEBUG);
CHECK(SO_KEEPALIVE);
CHECK(SO_DONTROUTE);
CHECK(SO_BROADCAST);
CHECK(SO_EXCLUSIVEADDRUSE);
CHECK(SO_SNDBUF);
CHECK(SO_RCVBUF);
CHECK(SO_SNDTIMEO);
CHECK(SO_RCVTIMEO);
_Static_assert(sizeof(wired_win_socket) == sizeof(SOCKET), "SOCKET");
_Static_assert(sizeof(((wired_win_address *)0)->bytes) == sizeof(SOCKADDR_STORAGE), "SOCKADDR_STORAGE");

/* Options of Windows 10 1709 and later, absent from older headers. */
#ifndef TCP_KEEPIDLE
#define TCP_KEEPIDLE 3
#endif
#ifndef TCP_KEEPCNT
#define TCP_KEEPCNT 16
#endif
#ifndef TCP_KEEPINTVL
#define TCP_KEEPINTVL 17
#endif

static int errno_from(int code)
{
  switch (code) {
    case WSAEINTR: return EINTR;
    case WSAEBADF: return EBADF;
    case WSAEACCES: return EACCES;
    case WSAEFAULT: return EFAULT;
    case WSAEINVAL: return EINVAL;
    case WSAEMFILE: return EMFILE;
    case WSAEWOULDBLOCK: return EWOULDBLOCK;
    case WSAEINPROGRESS: return EINPROGRESS;
    case WSAEALREADY: return EALREADY;
    case WSAENOTSOCK: return ENOTSOCK;
    case WSAEDESTADDRREQ: return EDESTADDRREQ;
    case WSAEMSGSIZE: return EMSGSIZE;
    case WSAEPROTOTYPE: return EPROTOTYPE;
    case WSAENOPROTOOPT: return ENOPROTOOPT;
    case WSAEPROTONOSUPPORT: return EPROTONOSUPPORT;
    case WSAEOPNOTSUPP: return EOPNOTSUPP;
    case WSAEAFNOSUPPORT: return EAFNOSUPPORT;
    case WSAEADDRINUSE: return EADDRINUSE;
    case WSAEADDRNOTAVAIL: return EADDRNOTAVAIL;
    case WSAENETDOWN: return ENETDOWN;
    case WSAENETUNREACH: return ENETUNREACH;
    case WSAENETRESET: return ENETRESET;
    case WSAECONNABORTED: return ECONNABORTED;
    case WSAECONNRESET: return ECONNRESET;
    case WSAENOBUFS: return ENOBUFS;
    case WSAEISCONN: return EISCONN;
    case WSAENOTCONN: return ENOTCONN;
    case WSAESHUTDOWN: return EPIPE;
    case WSAETIMEDOUT: return ETIMEDOUT;
    case WSAECONNREFUSED: return ECONNREFUSED;
    case WSAEHOSTDOWN:
    case WSAEHOSTUNREACH: return EHOSTUNREACH;
    case WSA_NOT_ENOUGH_MEMORY: return ENOMEM;
    default: return EIO;
  }
}

static int last_failure(void) { return -errno_from(WSAGetLastError()); }

static BOOL CALLBACK start_winsock(PINIT_ONCE once, PVOID parameter, PVOID *context)
{
  WSADATA data;
  (void)once;
  (void)parameter;
  (void)context;
  return WSAStartup(MAKEWORD(2, 2), &data) == 0;
}

/* Never stopped: other code of the process may use Winsock too. */
static int winsock_ready(void)
{
  static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
  return InitOnceExecuteOnce(&once, start_winsock, NULL, NULL) ? 0 : -ENETDOWN;
}

intptr_t wired_win_socket_open(int32_t family, int32_t type, int32_t protocol)
{
  int ready = winsock_ready();
  if (ready < 0) return ready;
  SOCKET s = WSASocketW(family, type, protocol, NULL, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
  return s == INVALID_SOCKET ? last_failure() : (intptr_t)s;
}

int32_t wired_win_socket_close(wired_win_socket s) { return closesocket((SOCKET)s) == 0 ? 0 : last_failure(); }

int32_t wired_win_socket_shutdown(wired_win_socket s)
{
  return shutdown((SOCKET)s, SD_BOTH) == 0 ? 0 : last_failure();
}

intptr_t wired_win_socket_receive(wired_win_socket s, void *buffer, size_t size)
{
  int count = recv((SOCKET)s, buffer, size > INT_MAX ? INT_MAX : (int)size, 0);
  if (count != SOCKET_ERROR) return count;
  int code = WSAGetLastError();
  /* Shut down by another thread of this process: the end of the stream elsewhere, an error here. */
  return code == WSAESHUTDOWN ? 0 : -errno_from(code);
}

intptr_t wired_win_socket_send(wired_win_socket s, const void *buffer, size_t size)
{
  int count = send((SOCKET)s, buffer, size > INT_MAX ? INT_MAX : (int)size, 0);
  return count == SOCKET_ERROR ? last_failure() : count;
}

int32_t wired_win_socket_set_option(wired_win_socket s, int32_t option, int32_t value)
{
  int setting = value;
  return setsockopt((SOCKET)s, SOL_SOCKET, option, (const char *)&setting, sizeof(setting)) == 0 ? 0 : last_failure();
}

int32_t wired_win_socket_set_no_delay(wired_win_socket s, int32_t enabled)
{
  DWORD setting = enabled != 0;
  return setsockopt((SOCKET)s, IPPROTO_TCP, TCP_NODELAY, (const char *)&setting, sizeof(setting)) == 0 ? 0 : last_failure();
}

int32_t wired_win_socket_set_keepalive(wired_win_socket s, int32_t idle, int32_t interval, int32_t count)
{
  DWORD values[3] = {(DWORD)idle, (DWORD)interval, (DWORD)count};
  const int options[3] = {TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT};
  int applied = 1;
  for (int i = 0; i < 3 && applied; i++)
    applied = setsockopt((SOCKET)s, IPPROTO_TCP, options[i], (const char *)&values[i], sizeof(DWORD)) == 0;
  if (applied) return wired_win_socket_set_option(s, SO_KEEPALIVE, 1);

  /* Before Windows 10 1709: the same in one call, with a fixed number of probes. It also turns probes on. */
  struct tcp_keepalive settings;
  DWORD written = 0;
  settings.onoff = 1;
  settings.keepalivetime = (ULONG)idle * 1000;
  settings.keepaliveinterval = (ULONG)interval * 1000;
  return WSAIoctl((SOCKET)s, SIO_KEEPALIVE_VALS, &settings, sizeof(settings), NULL, 0, &written, NULL, NULL) == 0
      ? 0 : last_failure();
}

int32_t wired_win_socket_drop_unsent(wired_win_socket s)
{
  LINGER at_once = {1, 0};
  return setsockopt((SOCKET)s, SOL_SOCKET, SO_LINGER, (const char *)&at_once, sizeof(at_once)) == 0 ? 0 : last_failure();
}

/* SIO_TCP_INFO and the first form of its answer, absent from older headers. */
#define WIRED_SIO_TCP_INFO _WSAIORW(IOC_VENDOR, 39)
typedef struct {
  int32_t state;
  uint32_t mss;
  uint64_t connection_time_ms;
  uint8_t timestamps_enabled;
  uint32_t rtt_us, min_rtt_us, bytes_in_flight, cwnd, snd_wnd, rcv_wnd, rcv_buf;
  uint64_t bytes_out, bytes_in;
  uint32_t bytes_reordered, bytes_retransmitted, fast_retransmissions, duplicate_acks, timeouts;
  uint8_t syn_retransmissions;
} tcp_info;
#ifdef SIO_TCP_INFO
_Static_assert(WIRED_SIO_TCP_INFO == SIO_TCP_INFO, "SIO_TCP_INFO");
_Static_assert(sizeof(tcp_info) == sizeof(TCP_INFO_v0), "TCP_INFO_v0");
_Static_assert(offsetof(tcp_info, bytes_out) == offsetof(TCP_INFO_v0, BytesOut), "BytesOut");
_Static_assert(offsetof(tcp_info, bytes_retransmitted) == offsetof(TCP_INFO_v0, BytesRetrans), "BytesRetrans");
#endif

int32_t wired_win_socket_sent(wired_win_socket s, uint64_t *sent)
{
  DWORD form = 0, written = 0;
  tcp_info info;
  if (WSAIoctl((SOCKET)s, WIRED_SIO_TCP_INFO, &form, sizeof(form), &info, sizeof(info), &written, NULL, NULL) != 0)
    return last_failure();
  /* TCPSTATE_ESTABLISHED, and TCPSTATE_CLOSE_WAIT: the peer has closed its side alone. */
  if (info.state != 4 && info.state != 7) return -ENOTCONN;
  *sent = info.bytes_out > info.bytes_retransmitted ? info.bytes_out - info.bytes_retransmitted : 0;
  return 0;
}

/*
 * select() and not WSAPoll(): before Windows 10 2004, WSAPoll never tells that a connection failed.
 * A set of one socket has no limit on the value of the socket, unlike elsewhere.
 */
int32_t wired_win_socket_wait(wired_win_socket s, int32_t for_read, int32_t for_write, int32_t timeout_ms)
{
  fd_set readable, writable, failed;
  struct timeval limit;
  FD_ZERO(&readable);
  FD_ZERO(&writable);
  FD_ZERO(&failed);
  if (for_read) FD_SET((SOCKET)s, &readable);
  if (for_write) FD_SET((SOCKET)s, &writable);
  if (for_write) FD_SET((SOCKET)s, &failed);
  limit.tv_sec = timeout_ms / 1000;
  limit.tv_usec = (timeout_ms % 1000) * 1000;
  int count = select(0, for_read ? &readable : NULL, for_write ? &writable : NULL, for_write ? &failed : NULL,
                     timeout_ms < 0 ? NULL : &limit);
  if (count == SOCKET_ERROR) return last_failure();
  return count > 0;
}

int32_t wired_win_socket_connect(wired_win_socket s, const wired_win_address *address)
{
  return connect((SOCKET)s, (const struct sockaddr *)address->bytes, address->length) == 0 ? 0 : last_failure();
}

static int set_blocking(wired_win_socket s, int blocking)
{
  u_long nonblocking = !blocking;
  return ioctlsocket((SOCKET)s, FIONBIO, &nonblocking) == 0 ? 0 : last_failure();
}

static int connect_within(wired_win_socket s, const wired_win_address *address, int timeout_ms)
{
  if (connect((SOCKET)s, (const struct sockaddr *)address->bytes, address->length) == 0) return 0;
  if (WSAGetLastError() != WSAEWOULDBLOCK) return last_failure();

  int ready = wired_win_socket_wait(s, 0, 1, timeout_ms);
  if (ready < 0) return ready;
  if (ready == 0) return -ETIMEDOUT;

  int pending = 0, length = sizeof(pending);
  if (getsockopt((SOCKET)s, SOL_SOCKET, SO_ERROR, (char *)&pending, &length) != 0) return last_failure();
  return pending == 0 ? 0 : -errno_from(pending);
}

int32_t wired_win_socket_connect_timeout(wired_win_socket s, const wired_win_address *address, int32_t timeout_ms)
{
  int result = set_blocking(s, 0);
  if (result < 0) return result;
  result = connect_within(s, address, timeout_ms);
  int restored = set_blocking(s, 1);
  return result < 0 ? result : restored;
}

int32_t wired_win_socket_bind(wired_win_socket s, const wired_win_address *address)
{
  return bind((SOCKET)s, (const struct sockaddr *)address->bytes, address->length) == 0 ? 0 : last_failure();
}

int32_t wired_win_socket_listen(wired_win_socket s, int32_t backlog)
{
  return listen((SOCKET)s, backlog) == 0 ? 0 : last_failure();
}

intptr_t wired_win_socket_accept(wired_win_socket s)
{
  SOCKET client = accept((SOCKET)s, NULL, NULL);
  if (client == INVALID_SOCKET) return last_failure();
  SetHandleInformation((HANDLE)client, HANDLE_FLAG_INHERIT, 0);
  return (intptr_t)client;
}

static int name_of(wired_win_socket s, int peer, SOCKADDR_STORAGE *address)
{
  int length = sizeof(*address);
  memset(address, 0, sizeof(*address));
  int result = peer ? getpeername((SOCKET)s, (struct sockaddr *)address, &length)
                    : getsockname((SOCKET)s, (struct sockaddr *)address, &length);
  return result == 0 ? 0 : last_failure();
}

int32_t wired_win_socket_port(wired_win_socket s)
{
  SOCKADDR_STORAGE address;
  int result = name_of(s, 0, &address);
  if (result < 0) return result;
  if (address.ss_family == AF_INET) return ntohs(((struct sockaddr_in *)&address)->sin_port);
  if (address.ss_family == AF_INET6) return ntohs(((struct sockaddr_in6 *)&address)->sin6_port);
  return -EAFNOSUPPORT;
}

static int text_of(wired_win_socket s, int peer, char *text, size_t size)
{
  SOCKADDR_STORAGE address;
  const void *number;
  int result = name_of(s, peer, &address);
  if (result < 0) return result;
  if (address.ss_family == AF_INET) number = &((struct sockaddr_in *)&address)->sin_addr;
  else if (address.ss_family == AF_INET6) number = &((struct sockaddr_in6 *)&address)->sin6_addr;
  else return -EAFNOSUPPORT;
  return inet_ntop(address.ss_family, number, text, size) ? 0 : last_failure();
}

int32_t wired_win_socket_peer_ip(wired_win_socket s, char *text, size_t size) { return text_of(s, 1, text, size); }
int32_t wired_win_socket_local_ip(wired_win_socket s, char *text, size_t size) { return text_of(s, 0, text, size); }

int32_t wired_win_address_ipv4(wired_win_address *address, const char *ip, uint16_t port)
{
  struct sockaddr_in ipv4;
  int ready = winsock_ready();
  if (ready < 0) return ready;
  memset(&ipv4, 0, sizeof(ipv4));
  ipv4.sin_family = AF_INET;
  ipv4.sin_port = htons(port);
  if (ip != NULL && inet_pton(AF_INET, ip, &ipv4.sin_addr) != 1) return -EINVAL;
  memset(address, 0, sizeof(*address));
  memcpy(address->bytes, &ipv4, sizeof(ipv4));
  address->length = sizeof(ipv4);
  return 0;
}

int32_t wired_win_resolve(const uint16_t *host, uint16_t port, wired_win_address *addresses, int32_t capacity)
{
  ADDRINFOW hints, *found = NULL;
  int32_t count = 0;
  int ready = winsock_ready();
  if (ready < 0) return ready;
  memset(&hints, 0, sizeof(hints));
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  hints.ai_protocol = IPPROTO_TCP;
  /* EAGAIN: what the other platforms report for a name that has no address. */
  if (GetAddrInfoW((const wchar_t *)host, NULL, &hints, &found) != 0) return -EAGAIN;
  for (ADDRINFOW *item = found; item != NULL && count < capacity; item = item->ai_next) {
    struct sockaddr_in ipv4;
    if (item->ai_family != AF_INET || item->ai_addrlen < sizeof(ipv4)) continue;
    memcpy(&ipv4, item->ai_addr, sizeof(ipv4));
    ipv4.sin_port = htons(port);
    memset(&addresses[count], 0, sizeof(addresses[count]));
    memcpy(addresses[count].bytes, &ipv4, sizeof(ipv4));
    addresses[count].length = sizeof(ipv4);
    count++;
  }
  FreeAddrInfoW(found);
  return count > 0 ? count : -EAGAIN;
}
#endif
