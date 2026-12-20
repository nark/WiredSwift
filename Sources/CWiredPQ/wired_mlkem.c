/* ML-KEM-768: the vendored library as one unit, then Wired's fixed surface over it. */
#define MLK_CONFIG_FILE "wired_mlkem_config.h"
#include "vendor/mlkem-native/mlkem/mlkem_native.c"
#include "vendor/mlkem-native/mlkem/mlkem_native.h"
#include "CWiredPQ.h"

#if MLKEM768_PUBLICKEYBYTES != WIRED_MLKEM768_PUBLICKEYBYTES || \
    MLKEM768_SECRETKEYBYTES != WIRED_MLKEM768_SECRETKEYBYTES || \
    MLKEM768_CIPHERTEXTBYTES != WIRED_MLKEM768_CIPHERTEXTBYTES || \
    MLKEM_BYTES != WIRED_MLKEM768_SHAREDSECRETBYTES
#error "ML-KEM-768 sizes differ from the ones Wired publishes"
#endif

int wired_mlkem768_keypair(uint8_t *pk, uint8_t *sk) { return wiredpq_mlkem_keypair(pk, sk); }
int wired_mlkem768_enc(uint8_t *ct, uint8_t *ss, const uint8_t *pk) { return wiredpq_mlkem_enc(ct, ss, pk); }
int wired_mlkem768_dec(uint8_t *ss, const uint8_t *ct, const uint8_t *sk) { return wiredpq_mlkem_dec(ss, ct, sk); }
int wired_mlkem768_check_pk(const uint8_t *pk) { return wiredpq_mlkem_check_pk(pk); }
int wired_mlkem768_keypair_derand(uint8_t *pk, uint8_t *sk, const uint8_t *coins) { return wiredpq_mlkem_keypair_derand(pk, sk, coins); }
int wired_mlkem768_enc_derand(uint8_t *ct, uint8_t *ss, const uint8_t *pk, const uint8_t *coins) { return wiredpq_mlkem_enc_derand(ct, ss, pk, coins); }
