/* Build settings of the vendored mlkem-native for Wired: one level, C only, one unit. */
#ifndef WIRED_MLKEM_CONFIG_H
#define WIRED_MLKEM_CONFIG_H

#define MLK_CONFIG_PARAMETER_SET 768
#define MLK_CONFIG_NAMESPACE_PREFIX wiredpq_mlkem
#define MLK_CONFIG_INTERNAL_API_QUALIFIER static

#define MLK_CONFIG_CUSTOM_RANDOMBYTES
#if !defined(__ASSEMBLER__)
#include <stddef.h>
#include <stdint.h>
#include "vendor/mlkem-native/mlkem/src/sys.h"
int wired_pq_randombytes(uint8_t *out, size_t outlen);
static MLK_INLINE int mlk_randombytes(uint8_t *ptr, size_t len)
{
  return wired_pq_randombytes(ptr, len);
}
#endif

#endif
