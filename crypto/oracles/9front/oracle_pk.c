// SPDX-License-Identifier: BSD-3-Clause

// The public-key oracle (D89, D190): 9front's libsec ecc.c, rsaencrypt.c
// and the libmp under them, beside it unchanged, through plain byte
// interfaces for the tests. In C because libsec is; linked only into the
// crypto tests (D4).
//
// libsec builds jacobian.c and secp256r1.c from jacobian.mp and
// secp256r1.mp with Plan 9's `mp` tool. That tool isn't ported, so the two
// are written out here by hand, line for line from the vendored .mp files
// (same formulas, same names), on libmp's modular operations.

#include "os.h"
#include <mp.h>
#include <libsec.h>
#include <pthread.h>
#include <stdint.h>

#include "include/oracle_pk.h"

// MARK: jacobian.mp

typedef struct {
  mpint *v[48];
  int n;
} Temps;

static mpint *tmp(Temps *t) {
  mpint *m = mpnew(0);
  t->v[t->n++] = m;
  return m;
}

static void release(Temps *t) {
  while (t->n > 0) mpfree(t->v[--t->n]);
}

static mpint *mul(Temps *t, mpint *p, mpint *a, mpint *b) {
  mpint *r = tmp(t);
  mpmodmul(a, b, p, r);
  return r;
}

static mpint *add(Temps *t, mpint *p, mpint *a, mpint *b) {
  mpint *r = tmp(t);
  mpmodadd(a, b, p, r);
  return r;
}

static mpint *sub(Temps *t, mpint *p, mpint *a, mpint *b) {
  mpint *r = tmp(t);
  mpmodsub(a, b, p, r);
  return r;
}

static mpint *small(Temps *t, mpint *p, int k, mpint *a) {
  mpint *r = tmp(t), *m;
  uint32_t d = (uint32_t)k;
  m = uitomp(d, nil);
  mpmodmul(a, m, p, r);
  mpfree(m);
  return r;
}

void jacobian_affine(mpint *p, mpint *X, mpint *Y, mpint *Z) {
  if (mpcmp(Z, mpzero) != 0) {
    Temps t = {.n = 0};
    mpint *zz = mul(&t, p, Z, Z), *zzz = mul(&t, p, zz, Z);
    mpint *izz = tmp(&t), *izzz = tmp(&t);
    mpinvert(zz, p, izz);
    mpinvert(zzz, p, izzz);
    mpint *x = mul(&t, p, X, izz), *y = mul(&t, p, Y, izzz);
    mpassign(x, X);
    mpassign(y, Y);
    mpassign(mpone, Z);
    release(&t);
  }
}

void jacobian_dbl(mpint *p, mpint *a, mpint *X1, mpint *Y1, mpint *Z1, mpint *X3, mpint *Y3, mpint *Z3) {
  if (mpcmp(Y1, mpzero) == 0) {
    mpassign(mpzero, X3);
    mpassign(mpone, Y3);
    mpassign(mpzero, Z3);
    return;
  }
  Temps t = {.n = 0};
  mpint *XX = mul(&t, p, X1, X1), *YY = mul(&t, p, Y1, Y1), *YYYY = mul(&t, p, YY, YY), *ZZ = mul(&t, p, Z1, Z1);
  mpint *s0 = add(&t, p, X1, YY);
  mpint *S = small(&t, p, 2, sub(&t, p, sub(&t, p, mul(&t, p, s0, s0), XX), YYYY));
  mpint *M = add(&t, p, small(&t, p, 3, XX), mul(&t, p, a, mul(&t, p, ZZ, ZZ)));
  mpint *y1z1 = add(&t, p, Y1, Z1);
  mpint *z3 = sub(&t, p, sub(&t, p, mul(&t, p, y1z1, y1z1), YY), ZZ);
  mpint *x3 = sub(&t, p, mul(&t, p, M, M), small(&t, p, 2, S));
  mpint *y3 = sub(&t, p, mul(&t, p, M, sub(&t, p, S, x3)), small(&t, p, 8, YYYY));
  mpassign(x3, X3);
  mpassign(y3, Y3);
  mpassign(z3, Z3);
  release(&t);
}

void jacobian_add(mpint *p, mpint *a, mpint *X1, mpint *Y1, mpint *Z1, mpint *X2, mpint *Y2, mpint *Z2, mpint *X3,
                  mpint *Y3, mpint *Z3) {
  Temps t = {.n = 0};
  mpint *Z1Z1 = mul(&t, p, Z1, Z1), *Z2Z2 = mul(&t, p, Z2, Z2);
  mpint *U1 = mul(&t, p, X1, Z2Z2), *U2 = mul(&t, p, X2, Z1Z1);
  mpint *S1 = mul(&t, p, mul(&t, p, Y1, Z2), Z2Z2), *S2 = mul(&t, p, mul(&t, p, Y2, Z1), Z1Z1);
  if (mpcmp(U1, U2) == 0) {
    if (mpcmp(S1, S2) != 0) {
      mpassign(mpzero, X3);
      mpassign(mpone, Y3);
      mpassign(mpzero, Z3);
    } else {
      jacobian_dbl(p, a, X1, Y1, Z1, X3, Y3, Z3);
    }
  } else {
    mpint *H = sub(&t, p, U2, U1);
    mpint *h2 = small(&t, p, 2, H);
    mpint *I = mul(&t, p, h2, h2);
    mpint *J = mul(&t, p, H, I);
    mpint *r = small(&t, p, 2, sub(&t, p, S2, S1));
    mpint *V = mul(&t, p, U1, I);
    mpint *x3 = sub(&t, p, sub(&t, p, mul(&t, p, r, r), J), small(&t, p, 2, V));
    mpint *y3 = sub(&t, p, mul(&t, p, r, sub(&t, p, V, x3)), mul(&t, p, small(&t, p, 2, S1), J));
    mpint *zs = add(&t, p, Z1, Z2);
    mpint *z3 = mul(&t, p, sub(&t, p, sub(&t, p, mul(&t, p, zs, zs), Z1Z1), Z2Z2), H);
    mpassign(x3, X3);
    mpassign(y3, Y3);
    mpassign(z3, Z3);
  }
  release(&t);
}

// MARK: secp256r1.mp

static void secp256r1(mpint *p, mpint *a, mpint *b, mpint *x, mpint *y, mpint *n, mpint *h) {
  mpint *v;
  v = strtomp("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF", nil, 16, nil);
  mpassign(v, p);
  mpfree(v);
  mpint *three = uitomp(3, nil);
  mpsub(p, three, a);
  mpfree(three);
  v = strtomp("5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B", nil, 16, nil);
  mpassign(v, b);
  mpfree(v);
  v = strtomp("6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296", nil, 16, nil);
  mpassign(v, x);
  mpfree(v);
  v = strtomp("4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5", nil, 16, nil);
  mpassign(v, y);
  mpfree(v);
  v = strtomp("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551", nil, 16, nil);
  mpassign(v, n);
  mpfree(v);
  mpassign(mpone, h);
}

// MARK: wrappers

// The tests run in parallel, so the domain is made once under pthread_once: a
// plain flag let two threads make it at once, one reading it while the other
// wrote it (an all-zero product, or an abort in libmp).
static ECdomain dom;
static pthread_once_t domOnce = PTHREAD_ONCE_INIT;

static void makeDomain(void) { ecdominit(&dom, secp256r1); }

static ECdomain *domain(void) {
  pthread_once(&domOnce, makeDomain);
  return &dom;
}

static mpint *scalar(const uint8_t *b, size_t n) { return betomp((uchar *)b, n, nil); }

static void put32(mpint *m, uint8_t out[32]) {
  memset(out, 0, 32);
  uchar *p = nil;
  int n = mptobe(m, nil, 0, &p);
  if (n > 32) n = 32;
  memcpy(out + 32 - n, p, n);
  free(p);
}

int libsec_p256_mul(const uint8_t k[32], const uint8_t point[65], uint8_t out[65]) {
  ECdomain *d = domain();
  ECpoint a, s;
  a.inf = 0;
  a.z = nil;
  s.inf = 0;
  s.z = nil;
  s.x = mpnew(0);
  s.y = mpnew(0);
  if (point == nil) {
    a.x = mpcopy(d->G.x);
    a.y = mpcopy(d->G.y);
  } else {
    a.x = scalar(point + 1, 32);
    a.y = scalar(point + 33, 32);
  }
  mpint *kk = scalar(k, 32);
  ecmul(d, &a, kk, &s);
  int ok = !s.inf;
  if (ok) {
    out[0] = 4;
    put32(s.x, out + 1);
    put32(s.y, out + 33);
  }
  mpfree(a.x);
  mpfree(a.y);
  mpfree(s.x);
  mpfree(s.y);
  mpfree(kk);
  return ok ? 0 : -1;
}

int libsec_ecdsa_p256_sign(const uint8_t priv[32], const uint8_t *digest, size_t n, uint8_t r[32], uint8_t s[32]) {
  ECdomain *d = domain();
  ECpriv key;
  memset(&key, 0, sizeof key);
  key.d = scalar(priv, 32);
  key.x = mpnew(0);
  key.y = mpnew(0);
  mpint *rr = mpnew(0), *ss = mpnew(0);
  ecdsasign(d, &key, (uchar *)digest, (int)n, rr, ss);
  put32(rr, r);
  put32(ss, s);
  mpfree(rr);
  mpfree(ss);
  mpfree(key.d);
  mpfree(key.x);
  mpfree(key.y);
  return 0;
}

int libsec_ecdsa_p256_verify(const uint8_t pub[65], const uint8_t *digest, size_t n, const uint8_t r[32],
                             const uint8_t s[32]) {
  ECdomain *d = domain();
  ECpub key;
  key.inf = 0;
  key.z = nil;
  key.x = scalar(pub + 1, 32);
  key.y = scalar(pub + 33, 32);
  mpint *rr = scalar(r, 32), *ss = scalar(s, 32);
  int ok = ecdsaverify(d, &key, (uchar *)digest, (int)n, rr, ss);
  mpfree(rr);
  mpfree(ss);
  mpfree(key.x);
  mpfree(key.y);
  return ok;
}

int libsec_rsa_public(const uint8_t *n, size_t nLength, const uint8_t *e, size_t eLength, const uint8_t *in,
                      size_t inLength, uint8_t *out) {
  RSApub *k = rsapuballoc();
  k->n = betomp((uchar *)n, nLength, nil);
  k->ek = betomp((uchar *)e, eLength, nil);
  mpint *m = betomp((uchar *)in, inLength, nil);
  mpint *c = rsaencrypt(k, m, nil);
  memset(out, 0, nLength);
  uchar *p = nil;
  int len = mptobe(c, nil, 0, &p);
  if (len > (int)nLength) len = (int)nLength;
  memcpy(out + nLength - len, p, len);
  free(p);
  mpfree(m);
  mpfree(c);
  rsapubfree(k);
  return 0;
}
