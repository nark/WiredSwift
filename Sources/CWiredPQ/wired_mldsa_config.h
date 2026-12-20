/* Build settings of the vendored mldsa-native for Wired: one level, C only, one unit. */
#ifndef WIRED_MLDSA_CONFIG_H
#define WIRED_MLDSA_CONFIG_H

#define MLD_CONFIG_PARAMETER_SET 65
#define MLD_CONFIG_NAMESPACE_PREFIX wiredpq_mldsa
#define MLD_CONFIG_INTERNAL_API_QUALIFIER static

#define MLD_CONFIG_CUSTOM_RANDOMBYTES
#if !defined(__ASSEMBLER__)
#include <stddef.h>
#include <stdint.h>
#include "vendor/mldsa-native/mldsa/src/sys.h"
int wired_pq_randombytes(uint8_t *out, size_t outlen);
static MLD_INLINE int mld_randombytes(uint8_t *ptr, size_t len)
{
  return wired_pq_randombytes(ptr, len);
}
#endif

#endif
