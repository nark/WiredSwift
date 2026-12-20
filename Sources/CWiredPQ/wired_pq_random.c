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
#else
#error "No system random generator known for this platform"
#endif
