#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <aclapi.h>
#include <bcrypt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "CWiredWindows.h"

/*
 * The full form of a path, with the \\?\ prefix that lifts the limit of 260 characters.
 * To be freed. NULL on failure, with the last error set.
 */
static wchar_t *extended_path(const uint16_t *path, size_t extra)
{
  static const wchar_t prefix[] = L"\\\\?\\", network[] = L"\\\\?\\UNC\\";
  const wchar_t *given = (const wchar_t *)path;
  DWORD size = GetFullPathNameW(given, 0, NULL, NULL);
  if (size == 0) return NULL;
  size_t capacity = (size_t)size + 16 + extra;
  wchar_t *full = malloc(size * sizeof(wchar_t)), *result = malloc(capacity * sizeof(wchar_t));
  DWORD length = full && result ? GetFullPathNameW(given, size, full, NULL) : 0;
  if (length == 0 || length >= size) {
    DWORD error = full && result ? GetLastError() : ERROR_NOT_ENOUGH_MEMORY;
    free(full);
    free(result);
    SetLastError(error ? error : ERROR_INVALID_NAME);
    return NULL;
  }
  if (wcsncmp(full, L"\\\\?\\", 4) == 0 || wcsncmp(full, L"\\\\.\\", 4) == 0) {
    wcscpy(result, full);
  } else if (wcsncmp(full, L"\\\\", 2) == 0) {
    wcscpy(result, network);
    wcscat(result, full + 2);
  } else {
    wcscpy(result, prefix);
    wcscat(result, full);
  }
  free(full);
  return result;
}

/* The identifier of the user running this program. To be freed. */
static TOKEN_USER *current_user(void)
{
  HANDLE token;
  DWORD size = 0;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return NULL;
  GetTokenInformation(token, TokenUser, NULL, 0, &size);
  TOKEN_USER *user = size ? malloc(size) : NULL;
  if (user == NULL || !GetTokenInformation(token, TokenUser, user, size, &size)) {
    DWORD error = user ? GetLastError() : ERROR_NOT_ENOUGH_MEMORY;
    free(user);
    CloseHandle(token);
    SetLastError(error);
    return NULL;
  }
  CloseHandle(token);
  return user;
}

typedef struct {
  SECURITY_ATTRIBUTES attributes;
  SECURITY_DESCRIPTOR descriptor;
  TOKEN_USER *user;
  ACL *list;
} private_access;

static void private_access_free(private_access *access)
{
  free(access->list);
  free(access->user);
}

/* Full access for the current user, nothing for anyone else and nothing inherited. */
static DWORD private_access_init(private_access *access, DWORD inheritance)
{
  memset(access, 0, sizeof(*access));
  access->user = current_user();
  if (access->user == NULL) return GetLastError();
  PSID sid = access->user->User.Sid;
  DWORD size = sizeof(ACL) + sizeof(ACCESS_ALLOWED_ACE) + GetLengthSid(sid);
  size = (size + 3) & ~3u;
  access->list = malloc(size);
  if (access->list == NULL) {
    private_access_free(access);
    return ERROR_NOT_ENOUGH_MEMORY;
  }
  if (!InitializeAcl(access->list, size, ACL_REVISION)
      || !AddAccessAllowedAceEx(access->list, ACL_REVISION, inheritance, FILE_ALL_ACCESS, sid)
      || !InitializeSecurityDescriptor(&access->descriptor, SECURITY_DESCRIPTOR_REVISION)
      || !SetSecurityDescriptorOwner(&access->descriptor, sid, FALSE)
      || !SetSecurityDescriptorDacl(&access->descriptor, TRUE, access->list, FALSE)
      || !SetSecurityDescriptorControl(&access->descriptor, SE_DACL_PROTECTED, SE_DACL_PROTECTED)) {
    DWORD error = GetLastError();
    private_access_free(access);
    return error;
  }
  access->attributes.nLength = sizeof(access->attributes);
  access->attributes.lpSecurityDescriptor = &access->descriptor;
  access->attributes.bInheritHandle = FALSE;
  return ERROR_SUCCESS;
}

/* The user, or the system itself, which no access list can keep out (it is what root is elsewhere). */
static int is_allowed(PSID sid, PSID user)
{
  return EqualSid(sid, user) || IsWellKnownSid(sid, WinLocalSystemSid);
}

/* Reads back what the volume kept. ERROR_NOT_SUPPORTED when it keeps no access lists. */
static DWORD check_private(HANDLE file, int32_t *is_private)
{
  DWORD flags = 0;
  *is_private = 0;
  if (!GetVolumeInformationByHandleW(file, NULL, 0, NULL, NULL, &flags, NULL, 0)) return GetLastError();
  if ((flags & FILE_PERSISTENT_ACLS) == 0) return ERROR_NOT_SUPPORTED;

  TOKEN_USER *user = current_user();
  if (user == NULL) return GetLastError();
  PSECURITY_DESCRIPTOR descriptor = NULL;
  PACL list = NULL;
  DWORD error = GetSecurityInfo(file, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, NULL, NULL, &list, NULL, &descriptor);
  if (error == ERROR_SUCCESS && list != NULL) { /* no list at all: open to everyone */
    int only_user = list->AceCount > 0;
    for (DWORD i = 0; i < list->AceCount && only_user; i++) {
      ACE_HEADER *entry = NULL;
      only_user = GetAce(list, i, (void **)&entry) && entry->AceType == ACCESS_ALLOWED_ACE_TYPE
          && is_allowed((PSID)&((ACCESS_ALLOWED_ACE *)entry)->SidStart, user->User.Sid);
    }
    *is_private = only_user;
  }
  LocalFree(descriptor);
  free(user);
  return error;
}

static DWORD write_all(HANDLE file, const uint8_t *bytes, size_t count)
{
  while (count > 0) {
    DWORD written = 0, chunk = count > 0x40000000 ? 0x40000000 : (DWORD)count;
    if (!WriteFile(file, bytes, chunk, &written, NULL)) return GetLastError();
    if (written == 0) return ERROR_WRITE_FAULT;
    bytes += written;
    count -= written;
  }
  return ERROR_SUCCESS;
}

/* Another program (an antivirus, a backup) may hold the file for an instant. */
static DWORD take_name(const wchar_t *from, const wchar_t *to, int32_t replace)
{
  DWORD flags = MOVEFILE_WRITE_THROUGH | (replace ? MOVEFILE_REPLACE_EXISTING : 0);
  DWORD error = ERROR_SUCCESS;
  for (int attempt = 0; attempt < 10; attempt++) {
    if (MoveFileExW(from, to, flags)) return ERROR_SUCCESS;
    error = GetLastError();
    if (error != ERROR_ACCESS_DENIED && error != ERROR_SHARING_VIOLATION) return error;
    Sleep(20);
  }
  return error;
}

uint32_t wired_win_write_private_file(const uint16_t *path, const uint8_t *bytes, size_t count, int32_t replace)
{
  private_access access;
  uint64_t random = 0;
  int32_t is_private = 0;
  if (BCryptGenRandom(NULL, (PUCHAR)&random, sizeof(random), BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) return ERROR_GEN_FAILURE;

  wchar_t *final_path = extended_path(path, 0), *temporary = extended_path(path, 32);
  if (final_path == NULL || temporary == NULL) {
    DWORD error = GetLastError();
    free(final_path);
    free(temporary);
    return error;
  }
  static const wchar_t digits[] = L"0123456789abcdef";
  size_t end = wcslen(temporary);
  temporary[end++] = L'.';
  for (int i = 0; i < 16; i++, random >>= 4) temporary[end++] = digits[random & 15];
  wcscpy(temporary + end, L".tmp");

  DWORD error = private_access_init(&access, 0);
  if (error == ERROR_SUCCESS) {
    HANDLE file = CreateFileW(temporary, GENERIC_WRITE | READ_CONTROL, 0, &access.attributes, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) {
      error = GetLastError();
    } else {
      error = check_private(file, &is_private);
      if (error == ERROR_SUCCESS && !is_private) error = ERROR_INVALID_ACL;
      if (error == ERROR_SUCCESS) error = write_all(file, bytes, count);
      if (error == ERROR_SUCCESS && !FlushFileBuffers(file)) error = GetLastError();
      if (!CloseHandle(file) && error == ERROR_SUCCESS) error = GetLastError();
      if (error == ERROR_SUCCESS) error = take_name(temporary, final_path, replace);
      if (error != ERROR_SUCCESS) DeleteFileW(temporary);
    }
    private_access_free(&access);
  }
  free(final_path);
  free(temporary);
  return error == ERROR_FILE_EXISTS ? ERROR_ALREADY_EXISTS : error;
}

static DWORD path_is_private(const wchar_t *path, int32_t *is_private)
{
  HANDLE file = CreateFileW(path, READ_CONTROL | FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                            OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
  if (file == INVALID_HANDLE_VALUE) return GetLastError();
  DWORD error = check_private(file, is_private);
  CloseHandle(file);
  return error;
}

uint32_t wired_win_create_private_directory(const uint16_t *path)
{
  private_access access;
  int32_t is_private = 0;
  wchar_t *full = extended_path(path, 0);
  if (full == NULL) return GetLastError();
  DWORD error = private_access_init(&access, OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE);
  if (error == ERROR_SUCCESS) {
    if (!CreateDirectoryW(full, &access.attributes)) {
      error = GetLastError();
    } else {
      error = path_is_private(full, &is_private);
      if (error == ERROR_SUCCESS && !is_private) error = ERROR_INVALID_ACL;
      if (error != ERROR_SUCCESS) RemoveDirectoryW(full);
    }
    private_access_free(&access);
  }
  free(full);
  return error;
}

uint32_t wired_win_is_private(const uint16_t *path, int32_t *is_private)
{
  *is_private = 0;
  wchar_t *full = extended_path(path, 0);
  if (full == NULL) return GetLastError();
  DWORD error = path_is_private(full, is_private);
  free(full);
  return error;
}

uint32_t wired_win_append_file(const uint16_t *path, const uint8_t *bytes, size_t count)
{
  wchar_t *full = extended_path(path, 0);
  if (full == NULL) return GetLastError();
  /* Without FILE_WRITE_DATA, each write goes to the end, whatever other programs add. */
  HANDLE file = CreateFileW(full, FILE_APPEND_DATA | SYNCHRONIZE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                            OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
  DWORD error = file == INVALID_HANDLE_VALUE ? GetLastError() : write_all(file, bytes, count);
  if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
  free(full);
  return error;
}

uint32_t wired_win_error_text(uint32_t code, uint16_t *text, uint32_t capacity)
{
  if (capacity == 0) return 0;
  DWORD length = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, NULL, code, 0, (wchar_t *)text, capacity, NULL);
  while (length > 0 && (text[length - 1] == '\r' || text[length - 1] == '\n' || text[length - 1] == ' ')) length--;
  text[length] = 0;
  return length;
}

int32_t wired_win_native_arm64(void)
{
  USHORT process = 0, native = 0;
  if (!IsWow64Process2(GetCurrentProcess(), &process, &native)) return -1;
  return native == IMAGE_FILE_MACHINE_ARM64 ? 1 : native == IMAGE_FILE_MACHINE_AMD64 ? 0 : -1;
}

int32_t wired_win_handle_count(void)
{
  DWORD count = 0;
  return GetProcessHandleCount(GetCurrentProcess(), &count) ? (int32_t)count : -1;
}
#endif
