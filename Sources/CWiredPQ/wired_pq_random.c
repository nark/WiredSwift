#include "CWiredPQ.h"

#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__)
#include <stdlib.h>
int wired_pq_randombytes(uint8_t *out, size_t outlen)
{
  arc4random_buf(out, outlen);
  return 0;
}
#elif defined(__linux__)
#include <errno.h>
#include <sys/random.h>
int wired_pq_randombytes(uint8_t *out, size_t outlen)
{
  while (outlen > 0) {
    ssize_t got = getrandom(out, outlen, 0);
    if (got < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    out += got;
    outlen -= (size_t)got;
  }
  return 0;
}
#elif defined(_WIN32)
#include <windows.h>
#include <bcrypt.h>
int wired_pq_randombytes(uint8_t *out, size_t outlen)
{
  while (outlen > 0) {
    ULONG chunk = outlen > 0x40000000 ? 0x40000000 : (ULONG)outlen;
    if (BCryptGenRandom(NULL, out, chunk, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) return -1;
    out += chunk;
    outlen -= chunk;
  }
  return 0;
}
#else
#error "No system random generator known for this platform"
#endif
