/*
 * Exercises CWiredWindows and the random generator of CWiredPQ, without Swift.
 * Built and run by Scripts/check-windows-shim.sh. Uses the loopback interface and a folder of its own.
 */
#include <winsock2.h>
#include <windows.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>
#include "CWiredPQ.h"
#include "CWiredWindows.h"

static int checks, failures;
#define EXPECT(condition) \
  do { \
    checks++; \
    if (!(condition)) { failures++; printf("FAILED line %d: %s\n", __LINE__, #condition); } \
  } while (0)
#define P(path) ((const uint16_t *)(path))

static intptr_t listener_socket;

static DWORD WINAPI shut_down_later(LPVOID s)
{
  Sleep(300);
  wired_win_socket_shutdown((wired_win_socket)s);
  return 0;
}

static void test_sockets(void)
{
  wired_win_address address, found[8];
  char text[64], buffer[16] = {0};

  EXPECT(wired_win_address_ipv4(&address, "not an address", 1) == -EINVAL);
  EXPECT(wired_win_address_ipv4(&address, "127.0.0.1", 0) == 0);
  listener_socket = wired_win_socket_open(WIRED_WIN_AF_INET, WIRED_WIN_SOCK_STREAM, WIRED_WIN_IPPROTO_TCP);
  EXPECT(listener_socket >= 0);
  EXPECT(wired_win_socket_set_option(listener_socket, WIRED_WIN_SO_EXCLUSIVEADDRUSE, 1) == 0);
  EXPECT(wired_win_socket_bind(listener_socket, &address) == 0);
  EXPECT(wired_win_socket_listen(listener_socket, 8) == 0);
  int port = wired_win_socket_port(listener_socket);
  EXPECT(port > 0 && port < 65536);

  /* A second program must not be able to take the same port. */
  wired_win_address same;
  EXPECT(wired_win_address_ipv4(&same, "127.0.0.1", (uint16_t)port) == 0);
  intptr_t thief = wired_win_socket_open(WIRED_WIN_AF_INET, WIRED_WIN_SOCK_STREAM, WIRED_WIN_IPPROTO_TCP);
  EXPECT(wired_win_socket_bind(thief, &same) < 0);
  wired_win_socket_close(thief);

  EXPECT(wired_win_resolve(P(L"localhost"), (uint16_t)port, found, 8) > 0);
  EXPECT(wired_win_resolve(P(L"no-such-host.invalid"), 1, found, 8) == -EAGAIN);

  /* The count of handles sees a socket that stays open: the tests in Swift rely on it. */
  intptr_t held[20];
  int handles = wired_win_handle_count();
  for (int i = 0; i < 20; i++) held[i] = wired_win_socket_open(WIRED_WIN_AF_INET, WIRED_WIN_SOCK_STREAM, WIRED_WIN_IPPROTO_TCP);
  EXPECT(handles > 0 && wired_win_handle_count() >= handles + 20);
  for (int i = 0; i < 20; i++) wired_win_socket_close(held[i]);
  EXPECT(wired_win_handle_count() < handles + 5);

  intptr_t client = wired_win_socket_open(WIRED_WIN_AF_INET, WIRED_WIN_SOCK_STREAM, WIRED_WIN_IPPROTO_TCP);
  EXPECT(wired_win_socket_set_option(client, WIRED_WIN_SO_RCVTIMEO, 10000) == 0);
  EXPECT(wired_win_socket_set_option(client, WIRED_WIN_SO_SNDTIMEO, 10000) == 0);
  EXPECT(wired_win_socket_set_option(client, WIRED_WIN_SO_RCVBUF, 327680) == 0);
  EXPECT(wired_win_socket_set_no_delay(client, 1) == 0);
  EXPECT(wired_win_socket_set_keepalive(client, 60, 10, 6) == 0);
  EXPECT(wired_win_socket_connect_timeout(client, &same, 3000) == 0);
  EXPECT(wired_win_socket_wait(listener_socket, 1, 0, 3000) == 1);
  intptr_t server = wired_win_socket_accept(listener_socket);
  EXPECT(server >= 0);

  EXPECT(wired_win_socket_peer_ip(server, text, sizeof(text)) == 0 && strcmp(text, "127.0.0.1") == 0);
  EXPECT(wired_win_socket_local_ip(client, text, sizeof(text)) == 0 && strcmp(text, "127.0.0.1") == 0);

  EXPECT(wired_win_socket_wait(server, 1, 0, 50) == 0);
  EXPECT(wired_win_socket_wait(client, 0, 1, 1000) == 1);
  /* Bytes that a text-mode channel would change. */
  EXPECT(wired_win_socket_send(client, "a\r\n\x1a\0b\n", 7) == 7);
  EXPECT(wired_win_socket_wait(server, 1, 0, 3000) == 1);
  EXPECT(wired_win_socket_receive(server, buffer, sizeof(buffer)) == 7 && memcmp(buffer, "a\r\n\x1a\0b\n", 7) == 0);

  uint64_t left = 0;
  if (wired_win_socket_sent(client, &left) == 0) EXPECT(left >= 7 && left < 64);
  else printf("note: this Windows does not tell what was sent\n");

  /* What P7Socket.disconnect() relies on: a thread that waits is told, or at worst times out. */
  HANDLE thread = CreateThread(NULL, 0, shut_down_later, (LPVOID)server, 0, NULL);
  DWORD start = GetTickCount();
  int woken = wired_win_socket_wait(server, 1, 0, 3000);
  printf("note: a wait under way when the socket is shut down returned %d after %lu ms\n", woken, GetTickCount() - start);
  WaitForSingleObject(thread, INFINITE);
  CloseHandle(thread);
  EXPECT(wired_win_socket_receive(server, buffer, sizeof(buffer)) <= 0);
  int sent = (int)wired_win_socket_send(server, "x", 1);
  printf("note: writing after a shutdown returned %d (EPIPE is %d)\n", sent, EPIPE);
  EXPECT(sent < 0);

  EXPECT(wired_win_socket_wait(client, 1, 0, 3000) == 1);
  EXPECT(wired_win_socket_receive(client, buffer, sizeof(buffer)) == 0);
  EXPECT(wired_win_socket_shutdown(client) == 0);
  Sleep(100);
  EXPECT(wired_win_socket_sent(client, &left) < 0);
  EXPECT(wired_win_socket_close(client) == 0);
  EXPECT(wired_win_socket_close(server) == 0);

  /* Given up: the other end sees it at once, not after what waited to leave. */
  client = wired_win_socket_open(WIRED_WIN_AF_INET, WIRED_WIN_SOCK_STREAM, WIRED_WIN_IPPROTO_TCP);
  EXPECT(wired_win_socket_connect_timeout(client, &same, 3000) == 0);
  server = wired_win_socket_accept(listener_socket);
  static char much[4 << 20];
  EXPECT(wired_win_socket_set_option(client, WIRED_WIN_SO_SNDBUF, sizeof(much)) == 0);
  EXPECT(wired_win_socket_send(client, much, sizeof(much)) == sizeof(much));
  EXPECT(wired_win_socket_drop_unsent(client) == 0);
  EXPECT(wired_win_socket_close(client) == 0);
  size_t arrived = 0;
  intptr_t count;
  while ((count = wired_win_socket_receive(server, much, sizeof(much))) > 0) arrived += (size_t)count;
  EXPECT(count == -ECONNRESET && arrived < sizeof(much));
  EXPECT(wired_win_socket_close(server) == 0);

  EXPECT(wired_win_socket_close(listener_socket) == 0);
  EXPECT(wired_win_socket_close(listener_socket) == -ENOTSOCK);

  /* Nobody listens there any more. */
  client = wired_win_socket_open(WIRED_WIN_AF_INET, WIRED_WIN_SOCK_STREAM, WIRED_WIN_IPPROTO_TCP);
  start = GetTickCount();
  EXPECT(wired_win_socket_connect_timeout(client, &same, 10000) == -ECONNREFUSED);
  printf("note: a refused local connection took %lu ms\n", GetTickCount() - start);
  EXPECT(wired_win_socket_close(client) == 0);
}

static size_t read_file(const wchar_t *path, char *buffer, DWORD size)
{
  DWORD count = 0;
  HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
  if (file == INVALID_HANDLE_VALUE) return 0;
  ReadFile(file, buffer, size, &count, NULL);
  CloseHandle(file);
  return count;
}

static int count_items(const wchar_t *folder)
{
  wchar_t pattern[1024];
  WIN32_FIND_DATAW item;
  int count = -2; /* "." and ".." */
  swprintf(pattern, 1024, L"%ls\\*", folder);
  HANDLE search = FindFirstFileW(pattern, &item);
  if (search == INVALID_HANDLE_VALUE) return -1;
  do count++; while (FindNextFileW(search, &item));
  FindClose(search);
  return count;
}

static void test_files(void)
{
  wchar_t folder[MAX_PATH], path[1024];
  char content[64];
  uint16_t text[256];
  int32_t is_private = 0;

  GetTempPathW(MAX_PATH, folder);
  swprintf(folder + wcslen(folder), 64, L"wired-shim-%lu", GetCurrentProcessId());
  uint32_t error = wired_win_create_private_directory(P(folder));
  if (error != 0) {
    wired_win_error_text(error, text, 256);
    printf("private folder: error %u, %ls\n", error, (wchar_t *)text);
  }
  EXPECT(error == 0);
  EXPECT(wired_win_is_private(P(folder), &is_private) == 0 && is_private);
  EXPECT(wired_win_create_private_directory(P(folder)) == ERROR_ALREADY_EXISTS);

  swprintf(path, 1024, L"%ls\\clé.key", folder);
  EXPECT(wired_win_write_private_file(P(path), (const uint8_t *)"\n\x1a\0key", 6, 0) == 0);
  EXPECT(read_file(path, content, sizeof(content)) == 6 && memcmp(content, "\n\x1a\0key", 6) == 0);
  is_private = 0;
  EXPECT(wired_win_is_private(P(path), &is_private) == 0 && is_private);
  EXPECT(wired_win_write_private_file(P(path), (const uint8_t *)"other", 5, 0) == ERROR_ALREADY_EXISTS);
  EXPECT(read_file(path, content, sizeof(content)) == 6);
  EXPECT(wired_win_write_private_file(P(path), (const uint8_t *)"other", 5, 1) == 0);
  EXPECT(read_file(path, content, sizeof(content)) == 5 && memcmp(content, "other", 5) == 0);
  is_private = 0;
  EXPECT(wired_win_is_private(P(path), &is_private) == 0 && is_private);
  EXPECT(count_items(folder) == 1); /* no temporary file left, even after the refusal */
  DeleteFileW(path);

  swprintf(path, 1024, L"%ls\\missing\\file.key", folder);
  EXPECT(wired_win_write_private_file(P(path), (const uint8_t *)"x", 1, 0) == ERROR_PATH_NOT_FOUND);

  swprintf(path, 1024, L"%ls\\ordinary.log", folder);
  EXPECT(wired_win_append_file(P(path), (const uint8_t *)"one\n", 4) == 0);
  EXPECT(wired_win_append_file(P(path), (const uint8_t *)"two\n", 4) == 0);
  EXPECT(read_file(path, content, sizeof(content)) == 8 && memcmp(content, "one\ntwo\n", 8) == 0);
  DeleteFileW(path);

  /* Longer than MAX_PATH. */
  swprintf(path, 1024, L"%ls\\%0200d", folder, 1);
  EXPECT(wired_win_create_private_directory(P(path)) == 0);
  swprintf(path, 1024, L"%ls\\%0200d\\%0200d", folder, 1, 2);
  EXPECT(wired_win_write_private_file(P(path), (const uint8_t *)"far", 3, 0) == 0);
  swprintf(path, 1024, L"\\\\?\\%ls\\%0200d\\%0200d", folder, 1, 2);
  EXPECT(DeleteFileW(path));
  swprintf(path, 1024, L"\\\\?\\%ls\\%0200d", folder, 1);
  EXPECT(RemoveDirectoryW(path));

  /* A file open to everyone is seen as such. */
  SECURITY_DESCRIPTOR open_to_all;
  SECURITY_ATTRIBUTES attributes = {sizeof(attributes), &open_to_all, FALSE};
  InitializeSecurityDescriptor(&open_to_all, SECURITY_DESCRIPTOR_REVISION);
  SetSecurityDescriptorDacl(&open_to_all, TRUE, NULL, FALSE);
  swprintf(path, 1024, L"%ls\\public.txt", folder);
  CloseHandle(CreateFileW(path, GENERIC_WRITE, 0, &attributes, CREATE_NEW, 0, NULL));
  is_private = 1;
  EXPECT(wired_win_is_private(P(path), &is_private) == 0 && !is_private);
  DeleteFileW(path);
  EXPECT(RemoveDirectoryW(folder));

  EXPECT(wired_win_error_text(ERROR_ACCESS_DENIED, text, 256) > 0);
}

static void test_crypto(void)
{
  static uint8_t first[70000], second[70000];
  uint8_t pk[WIRED_MLKEM768_PUBLICKEYBYTES], sk[WIRED_MLKEM768_SECRETKEYBYTES];
  uint8_t ct[WIRED_MLKEM768_CIPHERTEXTBYTES], ours[32], theirs[32];
  static uint8_t signer[WIRED_MLDSA65_SECRETKEYBYTES], verifier[WIRED_MLDSA65_PUBLICKEYBYTES], signature[WIRED_MLDSA65_SIGNATUREBYTES];

  EXPECT(wired_pq_randombytes(first, sizeof(first)) == 0);
  EXPECT(wired_pq_randombytes(second, sizeof(second)) == 0);
  EXPECT(memcmp(first, second, sizeof(first)) != 0);
  int zeroes = 0;
  for (size_t i = 0; i < sizeof(first); i++) zeroes += first[i] == 0;
  EXPECT(zeroes > 100 && zeroes < 500); /* 273 expected */

  EXPECT(wired_mlkem768_keypair(pk, sk) == 0);
  EXPECT(wired_mlkem768_check_pk(pk) == 0);
  EXPECT(wired_mlkem768_enc(ct, ours, pk) == 0);
  EXPECT(wired_mlkem768_dec(theirs, ct, sk) == 0);
  EXPECT(memcmp(ours, theirs, 32) == 0);

  EXPECT(wired_mldsa65_keypair(verifier, signer) == 0);
  EXPECT(wired_mldsa65_sign(signature, first, 1000, second, 8, signer) == 0);
  EXPECT(wired_mldsa65_verify(signature, first, 1000, second, 8, verifier) == 0);
  first[10] ^= 1;
  EXPECT(wired_mldsa65_verify(signature, first, 1000, second, 8, verifier) != 0);
}

int main(void)
{
  test_sockets();
  test_files();
  test_crypto();
  printf("native ARM64: %d\n", wired_win_native_arm64());
  printf("%d checks, %d failed\n", checks, failures);
  return failures != 0;
}
