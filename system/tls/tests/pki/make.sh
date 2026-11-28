#!/usr/bin/env bash
# The test PKI of D190's tests: made once, committed, with 100-year
# validity so no test depends on the date it runs. The keys are public: they
# protect nothing. Run in this directory to make it again.
#
#   root-ec      a P-256 root, and ec-ca below it, an intermediate
#   ec           a P-256 leaf, issued by ec-ca: the server sends ec.cert.pem, then ec-extra.pem
#   root-rsa     an RSA-2048 root; rsa a RSA-2048 leaf, issued directly
#   other-root   a root that nothing trusts, and other, its leaf
#   expired      a leaf of root-ec's, valid only in 2020
#
# Every leaf names tls.vectraos.test, and 10.0.2.100.

set -euo pipefail
cd "$(dirname "$0")"
rm -f *.pem *.key *.srl *.csr *.cnf
san="subjectAltName=DNS:tls.vectraos.test,DNS:*.wild.vectraos.test,IP:10.0.2.100"
ca="basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign"
inter="basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign"
leaf="basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
$san"

ecKey() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1.key" 2> /dev/null; }
rsaKey() { openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1.key" 2> /dev/null; }

root() { # name keytype subject
  "$2Key" "$1"
  openssl req -x509 -new -key "$1.key" -subj "/CN=$3" -not_before 20250601000000Z -not_after 21260101000000Z -sha256 \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -out "$1.pem"
}
issue() { # name keytype subject issuer extensions days [start]
  "$2Key" "$1"
  openssl req -new -key "$1.key" -subj "/CN=$3" -out "$1.csr"
  printf '%s\n' "$5" > "$1.cnf"
  if true; then
    openssl x509 -req -in "$1.csr" -CA "$4.pem" -CAkey "$4.key" -CAcreateserial -sha256 -extfile "$1.cnf" \
      -not_before "$7" -not_after "$6" -out "$1.cert.pem" 2> /dev/null
  else
    openssl x509 -req -in "$1.csr" -CA "$4.pem" -CAkey "$4.key" -CAcreateserial -sha256 -extfile "$1.cnf" \
      -days "$6" -out "$1.cert.pem" 2> /dev/null
  fi
}

root root-ec ec "VectraOS test root (P-256)"
issue ec-ca ec "VectraOS test intermediate (P-256)" root-ec "$inter" 21260101000000Z 20250601000000Z
mv ec-ca.cert.pem ec-ca.pem
issue ec ec "tls.vectraos.test" ec-ca "$leaf" 21260101000000Z 20250601000000Z
cp ec-ca.pem ec-extra.pem  # what the server sends after the leaf

root root-rsa rsa "VectraOS test root (RSA-2048)"
issue rsa rsa "tls.vectraos.test" root-rsa "$leaf" 21260101000000Z 20250601000000Z

root other-root ec "VectraOS untrusted root"
issue other ec "tls.vectraos.test" other-root "$leaf" 21260101000000Z 20250601000000Z

issue expired ec "tls.vectraos.test" root-ec "$leaf" 20200201000000Z 20200101000000Z

# What a device trusts: both test roots, as a PEM bundle (not other-root).
cat root-ec.pem root-rsa.pem > roots.pem
rm -f *.csr *.cnf *.srl ec-ca.key.bak
ls
