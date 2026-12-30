/*
 * CWiredWindows over POSIX, for Scripts/simulate-windows.sh only: it lets the Swift code written for
 * Windows be compiled and tried on Linux. Never part of the package.
 */
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <linux/tcp.h>
#include <poll.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include "CWiredWindows.h"

#define RESULT(call) ((call) < 0 ? -errno : 0)

intptr_t wired_win_socket_open(int32_t family, int32_t type, int32_t protocol)
{
  int s = family == WIRED_WIN_AF_INET && type == WIRED_WIN_SOCK_STREAM ? socket(AF_INET, SOCK_STREAM, protocol) : (errno = EINVAL, -1);
  return s < 0 ? -errno : s;
}
int32_t wired_win_socket_close(wired_win_socket s) { return RESULT(close((int)s)); }
int32_t wired_win_socket_shutdown(wired_win_socket s) { return RESULT(shutdown((int)s, SHUT_RDWR)); }
int32_t wired_win_socket_drop_unsent(wired_win_socket s)
{
  struct linger at_once = {1, 0};
  return RESULT(setsockopt((int)s, SOL_SOCKET, SO_LINGER, &at_once, sizeof(at_once)));
}
int32_t wired_win_socket_sent(wired_win_socket s, uint64_t *sent)
{
  struct tcp_info info = {0};
  socklen_t length = sizeof(info);
  if (getsockopt((int)s, IPPROTO_TCP, TCP_INFO, &info, &length) < 0) return -errno;
  if (length < offsetof(struct tcp_info, tcpi_bytes_retrans) + sizeof(info.tcpi_bytes_retrans)) return -ENOTSUP;
  /* TCP_ESTABLISHED, and TCP_CLOSE_WAIT: the peer has closed its side alone. */
  if (info.tcpi_state != 1 && info.tcpi_state != 8) return -ENOTCONN;
  *sent = info.tcpi_bytes_sent > info.tcpi_bytes_retrans ? info.tcpi_bytes_sent - info.tcpi_bytes_retrans : 0;
  return 0;
}
intptr_t wired_win_socket_receive(wired_win_socket s, void *buffer, size_t size)
{
  ssize_t count = recv((int)s, buffer, size, 0);
  return count < 0 ? -errno : count;
}
intptr_t wired_win_socket_send(wired_win_socket s, const void *buffer, size_t size)
{
  ssize_t count = send((int)s, buffer, size, MSG_NOSIGNAL);
  return count < 0 ? -errno : count;
}
int32_t wired_win_socket_set_option(wired_win_socket s, int32_t option, int32_t value)
{
  struct timeval limit = {value / 1000, value % 1000 * 1000};
  int on = value;
  switch (option) {
    case WIRED_WIN_SO_RCVTIMEO: return RESULT(setsockopt((int)s, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit)));
    case WIRED_WIN_SO_SNDTIMEO: return RESULT(setsockopt((int)s, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof(limit)));
    case WIRED_WIN_SO_RCVBUF: return RESULT(setsockopt((int)s, SOL_SOCKET, SO_RCVBUF, &on, sizeof(on)));
    case WIRED_WIN_SO_SNDBUF: return RESULT(setsockopt((int)s, SOL_SOCKET, SO_SNDBUF, &on, sizeof(on)));
    case WIRED_WIN_SO_EXCLUSIVEADDRUSE: return 0;
    default: return -ENOPROTOOPT;
  }
}
int32_t wired_win_socket_set_no_delay(wired_win_socket s, int32_t enabled)
{
  return RESULT(setsockopt((int)s, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled)));
}
int32_t wired_win_socket_set_keepalive(wired_win_socket s, int32_t idle, int32_t interval, int32_t count)
{
  (void)idle; (void)interval; (void)count;
  int on = 1;
  return RESULT(setsockopt((int)s, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof(on)));
}
int32_t wired_win_socket_wait(wired_win_socket s, int32_t for_read, int32_t for_write, int32_t timeout_ms)
{
  struct pollfd item = {(int)s, (short)((for_read ? POLLIN : 0) | (for_write ? POLLOUT : 0)), 0};
  int count = poll(&item, 1, timeout_ms);
  if (count < 0) return -errno;
  /* As on Windows, a thread is not told that another one shut the socket down. */
  if (count > 0 && for_read && (item.revents & POLLHUP)) { usleep(timeout_ms > 0 ? (useconds_t)timeout_ms * 1000 : 0); }
  return count > 0;
}
int32_t wired_win_socket_connect(wired_win_socket s, const wired_win_address *address)
{
  return RESULT(connect((int)s, (const struct sockaddr *)address->bytes, (socklen_t)address->length));
}
int32_t wired_win_socket_connect_timeout(wired_win_socket s, const wired_win_address *address, int32_t timeout_ms)
{
  int flags = fcntl((int)s, F_GETFL), pending = 0;
  socklen_t length = sizeof(pending);
  fcntl((int)s, F_SETFL, flags | O_NONBLOCK);
  int result = wired_win_socket_connect(s, address);
  if (result == -EINPROGRESS) {
    struct pollfd item = {(int)s, POLLOUT, 0};
    int ready = poll(&item, 1, timeout_ms);
    if (ready > 0) getsockopt((int)s, SOL_SOCKET, SO_ERROR, &pending, &length);
    result = ready == 0 ? -ETIMEDOUT : ready < 0 ? -errno : -pending;
  }
  fcntl((int)s, F_SETFL, flags);
  return result;
}
int32_t wired_win_socket_bind(wired_win_socket s, const wired_win_address *address)
{
  return RESULT(bind((int)s, (const struct sockaddr *)address->bytes, (socklen_t)address->length));
}
int32_t wired_win_socket_listen(wired_win_socket s, int32_t backlog) { return RESULT(listen((int)s, backlog)); }
intptr_t wired_win_socket_accept(wired_win_socket s)
{
  int client = accept((int)s, NULL, NULL);
  return client < 0 ? -errno : client;
}
int32_t wired_win_socket_port(wired_win_socket s)
{
  struct sockaddr_in address;
  socklen_t length = sizeof(address);
  return getsockname((int)s, (struct sockaddr *)&address, &length) < 0 ? -errno : ntohs(address.sin_port);
}
int32_t wired_win_address_ipv4(wired_win_address *address, const char *ip, uint16_t port)
{
  struct sockaddr_in ipv4 = {0};
  ipv4.sin_family = AF_INET;
  ipv4.sin_port = htons(port);
  if (ip != NULL && inet_pton(AF_INET, ip, &ipv4.sin_addr) != 1) return -EINVAL;
  memset(address, 0, sizeof(*address));
  memcpy(address->bytes, &ipv4, sizeof(ipv4));
  address->length = sizeof(ipv4);
  return 0;
}

static void utf8_from(const uint16_t *text, char *result, size_t size)
{
  size_t n = 0;
  for (; *text && n + 4 < size; text++) {
    if (*text < 0x80) result[n++] = (char)*text;
    else if (*text < 0x800) { result[n++] = (char)(0xc0 | *text >> 6); result[n++] = (char)(0x80 | (*text & 63)); }
    else { result[n++] = (char)(0xe0 | *text >> 12); result[n++] = (char)(0x80 | (*text >> 6 & 63)); result[n++] = (char)(0x80 | (*text & 63)); }
  }
  result[n] = 0;
}

int32_t wired_win_resolve(const uint16_t *host, uint16_t port, wired_win_address *addresses, int32_t capacity)
{
  char name[1024];
  struct addrinfo hints = {0}, *found;
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  utf8_from(host, name, sizeof(name));
  if (capacity < 1 || getaddrinfo(name, NULL, &hints, &found) != 0) return -EAGAIN;
  char ip[64];
  inet_ntop(AF_INET, &((struct sockaddr_in *)found->ai_addr)->sin_addr, ip, sizeof(ip));
  freeaddrinfo(found);
  return wired_win_address_ipv4(addresses, ip, port) == 0 ? 1 : -EAGAIN;
}
static int32_t ip_of(struct sockaddr_in *address, int result, char *text, size_t size)
{
  return result < 0 || !inet_ntop(AF_INET, &address->sin_addr, text, (socklen_t)size) ? -errno : 0;
}
int32_t wired_win_socket_peer_ip(wired_win_socket s, char *text, size_t size)
{
  struct sockaddr_in address;
  socklen_t length = sizeof(address);
  return ip_of(&address, getpeername((int)s, (struct sockaddr *)&address, &length), text, size);
}
int32_t wired_win_socket_local_ip(wired_win_socket s, char *text, size_t size)
{
  struct sockaddr_in address;
  socklen_t length = sizeof(address);
  return ip_of(&address, getsockname((int)s, (struct sockaddr *)&address, &length), text, size);
}

uint32_t wired_win_write_private_file(const uint16_t *path, const uint8_t *bytes, size_t count, int32_t replace)
{
  char name[4096], temporary[4200];
  utf8_from(path, name, sizeof(name));
  snprintf(temporary, sizeof(temporary), "%s.tmp", name);
  int file = open(temporary, O_WRONLY | O_CREAT | O_EXCL, 0600);
  if (file < 0) return (uint32_t)errno;
  int written = write(file, bytes, count) == (ssize_t)count;
  close(file);
  if (written && (replace ? rename(temporary, name) : link(temporary, name)) == 0) { unlink(temporary); return 0; }
  uint32_t error = (uint32_t)errno;
  unlink(temporary);
  return error;
}
uint32_t wired_win_create_private_directory(const uint16_t *path)
{
  char name[4096];
  utf8_from(path, name, sizeof(name));
  return mkdir(name, 0700) < 0 ? (uint32_t)errno : 0;
}
uint32_t wired_win_is_private(const uint16_t *path, int32_t *is_private)
{
  char name[4096];
  struct stat info;
  utf8_from(path, name, sizeof(name));
  if (stat(name, &info) < 0) return (uint32_t)errno;
  *is_private = (info.st_mode & 077) == 0;
  return 0;
}
uint32_t wired_win_append_file(const uint16_t *path, const uint8_t *bytes, size_t count)
{
  char name[4096];
  utf8_from(path, name, sizeof(name));
  int file = open(name, O_WRONLY | O_CREAT | O_APPEND, 0644);
  if (file < 0) return (uint32_t)errno;
  int complete = write(file, bytes, count) == (ssize_t)count;
  close(file);
  return complete ? 0 : EIO;
}
uint32_t wired_win_error_text(uint32_t code, uint16_t *text, uint32_t capacity)
{
  const char *message = strerror((int)code);
  uint32_t length = 0;
  while (message[length] && length + 1 < capacity) { text[length] = (uint8_t)message[length]; length++; }
  text[length] = 0;
  return length;
}
int32_t wired_win_native_arm64(void)
{
#ifdef __aarch64__
  return 1;
#else
  return 0;
#endif
}
int32_t wired_win_handle_count(void)
{
  int32_t count = 0;
  DIR *folder = opendir("/proc/self/fd");
  if (folder == NULL) return -1;
  while (readdir(folder)) count++;
  closedir(folder);
  return count;
}
