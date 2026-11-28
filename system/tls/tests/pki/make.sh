#!/usr/bin/env bash
# The test PKI of the TLS client's tests: made once, committed, valid from
# 2025-06-01 to 2126, so no test depends on the date it runs. The keys are
# public: they protect nothing. Run this to make it again (every file
# changes: the keys are new).
#
#   root-ec      a P-256 root, and ec-ca below it, an intermediate (path length 0)
#   ec           a P-256 leaf, issued by ec-ca: the server sends ec.cert.pem, then ec-extra.pem
#   root-rsa     an RSA-2048 root; rsa, a RSA-2048 leaf issued directly
#   other-root   a root that nothing trusts, and other, its leaf
#   expired      a leaf of root-ec's, valid only in January 2020
#   badca        a certificate of root-ec's that is no CA, and victim, issued by it
#   ec-ca2       a CA below ec-ca (past its path length), and deep, its leaf
#
# Every leaf names tls.vectraos.test, *.wild.vectraos.test and 10.0.2.100.

set -euo pipefail
cd "$(dirname "$0")"
rm -f *.pem *.key *.srl *.csr *.cnf
san="subjectAltName=DNS:tls.vectraos.test,DNS:*.wild.vectraos.test,IP:10.0.2.100"
inter="basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign"
ca="basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign"
leaf="basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
$san"
from=20250601000000Z until=21260101000000Z

ecKey() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1.key" 2> /dev/null; }
rsaKey() { openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1.key" 2> /dev/null; }

root() { # name keytype subject
  "$2Key" "$1"
  openssl req -x509 -new -key "$1.key" -subj "/CN=$3" -not_before $from -not_after $until -sha256 \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -out "$1.pem"
}
issue() { # name keytype subject issuer extensions [not_after not_before]
  "$2Key" "$1"
  openssl req -new -key "$1.key" -subj "/CN=$3" -out "$1.csr"
  printf '%s\n' "$5" > "$1.cnf"
  openssl x509 -req -in "$1.csr" -CA "$4.pem" -CAkey "$4.key" -CAcreateserial -sha256 -extfile "$1.cnf" \
    -not_before "${7:-$from}" -not_after "${6:-$until}" -out "$1.cert.pem" 2> /dev/null
}
asCA() { mv "$1.cert.pem" "$1.pem"; }

root root-ec ec "VectraOS test root (P-256)"
issue ec-ca ec "VectraOS test intermediate (P-256)" root-ec "$inter"
asCA ec-ca
issue ec ec "tls.vectraos.test" ec-ca "$leaf"
cp ec-ca.pem ec-extra.pem

root root-rsa rsa "VectraOS test root (RSA-2048)"
issue rsa rsa "tls.vectraos.test" root-rsa "$leaf"

root other-root ec "VectraOS untrusted root"
issue other ec "tls.vectraos.test" other-root "$leaf"

issue expired ec "tls.vectraos.test" root-ec "$leaf" 20200201000000Z 20200101000000Z

issue badca ec "VectraOS test not a CA" root-ec "$leaf"
asCA badca
issue victim ec "tls.vectraos.test" badca "$leaf"

issue ec-ca2 ec "VectraOS test intermediate 2 (P-256)" ec-ca "$ca"
asCA ec-ca2
issue deep ec "tls.vectraos.test" ec-ca2 "$leaf"

# What a device trusts: both test roots, as a PEM bundle (not other-root).
cat root-ec.pem root-rsa.pem > roots.pem
rm -f *.csr *.cnf *.srl
