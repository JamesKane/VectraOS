// SPDX-License-Identifier: BSD-3-Clause

// libsec_oracle.h over 9front's libsec, beside it unchanged (D89). In C
// because libsec is; linked only into the crypto tests (D4).

#include "os.h"
#include <libsec.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#ifndef __APPLE__
#include <sys/random.h>
#endif

#include "include/libsec_oracle.h"

// libsec calls it for a bad key or IV length, which the oracle never passes.
void sysfatal(char *format, ...) {
  va_list args;
  va_start(args, format);
  fputs("libsec: ", stderr);
  vfprintf(stderr, format, args);
  fputc('\n', stderr);
  va_end(args);
  abort();
}

// curve25519_dh_new's randomness, which the oracle never asks for.
void genrandom(uchar *p, int n) {
#ifdef __APPLE__
  arc4random_buf(p, n);  // macOS has no getrandom
#else
  while (n > 0) {
    ssize_t got = getrandom(p, n, 0);
    if (got <= 0) sysfatal("getrandom");
    p += got;
    n -= got;
  }
#endif
}

int libsec_sha256(const uint8_t *in, size_t n, uint8_t *out) {
  sha2_256((uchar *)in, n, out, nil);
  return 0;
}

int libsec_sha512(const uint8_t *in, size_t n, uint8_t *out) {
  sha2_512((uchar *)in, n, out, nil);
  return 0;
}

int libsec_hmac_sha256(const uint8_t *key, size_t keyLength, const uint8_t *in, size_t n, uint8_t *out) {
  hmac_sha2_256((uchar *)in, n, (uchar *)key, keyLength, out, nil);
  return 0;
}

int libsec_pbkdf2_sha256(const uint8_t *password, size_t passwordLength, const uint8_t *salt, size_t saltLength,
                         int iterations, uint8_t *out, size_t length) {
  pbkdf2_x((uchar *)password, passwordLength, (uchar *)salt, saltLength, iterations, out, length, hmac_sha2_256,
           SHA2_256dlen);
  return 0;
}

int libsec_hkdf_sha256(const uint8_t *salt, size_t saltLength, const uint8_t *info, size_t infoLength,
                       const uint8_t *key, size_t keyLength, uint8_t *out, size_t length) {
  hkdf_x((uchar *)salt, saltLength, (uchar *)info, infoLength, (uchar *)key, keyLength, out, length, hmac_sha2_256,
         SHA2_256dlen);
  return 0;
}

int libsec_chacha20(const uint8_t key[32], const uint8_t iv[16], size_t nonceLength, const uint8_t *in, size_t n,
                    uint8_t *out) {
  if (nonceLength != 12 && nonceLength != 8) return -1;
  Chachastate s;
  // The counter is the IV's first 16 - nonceLength bytes, little-endian.
  u64int counter = 0;
  for (size_t i = 0; i < 16 - nonceLength; i++) counter |= (u64int)iv[i] << (8 * i);
  setupChachastate(&s, (uchar *)key, 32, (uchar *)iv + 16 - nonceLength, nonceLength, 20);
  chacha_setblock(&s, counter);
  memmove(out, in, n);
  chacha_encrypt(out, n, &s);
  return 0;
}

int libsec_poly1305(const uint8_t key[32], const uint8_t *in, size_t n, uint8_t out[16]) {
  poly1305((uchar *)in, n, (uchar *)key, 32, out, nil);
  return 0;
}

int libsec_chacha20_poly1305_seal(const uint8_t key[32], const uint8_t nonce[12], const uint8_t *aad, size_t aadLength,
                                  const uint8_t *in, size_t n, uint8_t *out) {
  Chachastate s;
  setupChachastate(&s, (uchar *)key, 32, (uchar *)nonce, 12, 20);
  memmove(out, in, n);
  ccpoly_encrypt(out, n, (uchar *)aad, aadLength, out + n, &s);
  return 0;
}

int libsec_x25519(const uint8_t privateKey[32], const uint8_t peer[32], uint8_t out[32]) {
  // x25519 clamps its arguments in place, then puts them back.
  uchar s[32], u[32];
  memcpy(s, privateKey, 32);
  memcpy(u, peer, 32);
  return x25519(out, s, u) ? 0 : -1;
}

// setupAESstate asks for aesni.c's schedule first, which the oracle
// leaves out: libsec's portable AES is the one compared.
void *aesni_init(void) { return nil; }

int libsec_aes_encrypt(const uint8_t *key, size_t keyLength, const uint8_t in[16], uint8_t out[16]) {
  AESstate s;
  setupAESstate(&s, (uchar *)key, keyLength, nil);
  aes_encrypt(s.ekey, s.rounds, (uchar *)in, out);
  return 0;
}

int libsec_aes_decrypt(const uint8_t *key, size_t keyLength, const uint8_t in[16], uint8_t out[16]) {
  AESstate s;
  setupAESstate(&s, (uchar *)key, keyLength, nil);
  aes_decrypt(s.dkey, s.rounds, (uchar *)in, out);
  return 0;
}

int libsec_aes_xts(const uint8_t key[64], uint64_t unit, int decrypt, const uint8_t *in, size_t n, uint8_t *out) {
  AESstate data, tweak;
  setupAESstate(&data, (uchar *)key, 32, nil);
  setupAESstate(&tweak, (uchar *)key + 32, 32, nil);
  if (decrypt)
    aes_xts_decrypt(&tweak, &data, unit, (uchar *)in, out, n);
  else
    aes_xts_encrypt(&tweak, &data, unit, (uchar *)in, out, n);
  return 0;
}

int libsec_sha384(const uint8_t *in, size_t n, uint8_t *out) {
  sha2_384((uchar *)in, n, out, nil);
  return 0;
}

// AESGCMstate holds a 128 KiB table: off the stack.
int libsec_aes_gcm_seal(const uint8_t *key, size_t keyLength, const uint8_t nonce[12], const uint8_t *aad,
                        size_t aadLength, const uint8_t *in, size_t n, uint8_t *out) {
  AESGCMstate *s = malloc(sizeof *s);
  if (s == nil) return -1;
  setupAESGCMstate(s, (uchar *)key, keyLength, (uchar *)nonce, 12);
  if (n > 0) memmove(out, in, n);
  aesgcm_encrypt(out, n, (uchar *)aad, aadLength, out + n, s);
  free(s);
  return 0;
}

int libsec_aes_gcm_open(const uint8_t *key, size_t keyLength, const uint8_t nonce[12], const uint8_t *aad,
                        size_t aadLength, const uint8_t *in, size_t n, uint8_t *out) {
  AESGCMstate *s = malloc(sizeof *s);
  if (s == nil) return -1;
  setupAESGCMstate(s, (uchar *)key, keyLength, (uchar *)nonce, 12);
  if (n > 0) memmove(out, in, n);
  uchar tag[16];
  memmove(tag, in + n, 16);
  int r = aesgcm_decrypt(out, n, (uchar *)aad, aadLength, tag, s);
  free(s);
  return r;
}
