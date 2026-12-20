/* ML-DSA-65: the vendored library as one unit, then Wired's fixed surface over it. */
#define MLD_CONFIG_FILE "wired_mldsa_config.h"
#include "vendor/mldsa-native/mldsa/mldsa_native.c"
#include "vendor/mldsa-native/mldsa/mldsa_native.h"
#include "CWiredPQ.h"

#if MLDSA65_PUBLICKEYBYTES != WIRED_MLDSA65_PUBLICKEYBYTES || \
    MLDSA65_SECRETKEYBYTES != WIRED_MLDSA65_SECRETKEYBYTES || \
    MLDSA65_BYTES != WIRED_MLDSA65_SIGNATUREBYTES
#error "ML-DSA-65 sizes differ from the ones Wired publishes"
#endif

int wired_mldsa65_keypair(uint8_t *pk, uint8_t *sk) { return wiredpq_mldsa_keypair(pk, sk); }
int wired_mldsa65_keypair_derand(uint8_t *pk, uint8_t *sk, const uint8_t *seed) { return wiredpq_mldsa_keypair_internal(pk, sk, seed); }
int wired_mldsa65_sign(uint8_t *sig, const uint8_t *msg, size_t msglen, const uint8_t *ctx, size_t ctxlen, const uint8_t *sk)
{
  return wiredpq_mldsa_signature(sig, msg, msglen, ctx, ctxlen, sk);
}
int wired_mldsa65_verify(const uint8_t *sig, const uint8_t *msg, size_t msglen, const uint8_t *ctx, size_t ctxlen, const uint8_t *pk)
{
  return wiredpq_mldsa_verify(sig, msg, msglen, ctx, ctxlen, pk);
}
