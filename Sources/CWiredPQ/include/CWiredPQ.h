/*
 * Post-quantum primitives for Wired: ML-KEM-768 (FIPS 203) and ML-DSA-65 (FIPS 204).
 *
 * A thin, fixed surface over the vendored mlkem-native and mldsa-native (see vendor/README.md).
 * Every function returns 0 on success and a negative value on failure.
 */
#ifndef CWIRED_PQ_H
#define CWIRED_PQ_H

#include <stddef.h>
#include <stdint.h>

#define WIRED_MLKEM768_PUBLICKEYBYTES 1184
#define WIRED_MLKEM768_SECRETKEYBYTES 2400
#define WIRED_MLKEM768_CIPHERTEXTBYTES 1088
#define WIRED_MLKEM768_SHAREDSECRETBYTES 32
#define WIRED_MLKEM768_KEYPAIRCOINBYTES 64
#define WIRED_MLKEM768_ENCCOINBYTES 32

#define WIRED_MLDSA65_PUBLICKEYBYTES 1952
#define WIRED_MLDSA65_SECRETKEYBYTES 4032
#define WIRED_MLDSA65_SIGNATUREBYTES 3309
#define WIRED_MLDSA65_SEEDBYTES 32

/* Fills `out` from the system's generator. */
int wired_pq_randombytes(uint8_t *out, size_t outlen);

int wired_mlkem768_keypair(uint8_t *pk, uint8_t *sk);
int wired_mlkem768_enc(uint8_t *ct, uint8_t *ss, const uint8_t *pk);
int wired_mlkem768_dec(uint8_t *ss, const uint8_t *ct, const uint8_t *sk);
/* Checks that a public key received from a peer is well formed. */
int wired_mlkem768_check_pk(const uint8_t *pk);
/* Deterministic forms, for known-answer tests only. */
int wired_mlkem768_keypair_derand(uint8_t *pk, uint8_t *sk, const uint8_t *coins);
int wired_mlkem768_enc_derand(uint8_t *ct, uint8_t *ss, const uint8_t *pk, const uint8_t *coins);

int wired_mldsa65_keypair(uint8_t *pk, uint8_t *sk);
int wired_mldsa65_sign(uint8_t *sig, const uint8_t *msg, size_t msglen,
                       const uint8_t *ctx, size_t ctxlen, const uint8_t *sk);
int wired_mldsa65_verify(const uint8_t *sig, const uint8_t *msg, size_t msglen,
                         const uint8_t *ctx, size_t ctxlen, const uint8_t *pk);
/* Deterministic form, for known-answer tests only. */
int wired_mldsa65_keypair_derand(uint8_t *pk, uint8_t *sk, const uint8_t *seed);

#endif
