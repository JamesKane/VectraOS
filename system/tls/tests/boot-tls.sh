#!/usr/bin/env bash
# boot-tls (D190): the TLS 1.3 client on the target against a reference
# server on the host. Three `openssl s_server -rev` run here, each on its
# own port: the P-256 chain through an intermediate, the RSA-2048
# certificate, and a chain from a root the image doesn't trust. QEMU relays
# the guest's calls to 10.0.2.100 ports 4433, 4434 and 4435 to them
# (tools/qemu.sh --relay), and bin/tls-test, run by the launcher, checks
# the handshakes, the data, and the failures, then exits.
#
#   boot-tls.sh QEMU PORT ARCH ESP WORK EDK2 PKI
#
# PORT, PORT+1 and PORT+2 are the servers' (the host's).

set -euo pipefail
qemush=$1 port=$2 arch=$3 esp=$4 work=$5 edk2=$6 pki=$7
openssl=${OPENSSL:-openssl}
"$openssl" version > /dev/null || { echo "boot-tls: no openssl on the host"; exit 1; }
mkdir -p "$work"
pids=()
stop() { for p in "${pids[@]}"; do kill "$p" 2> /dev/null || true; done; }
trap stop EXIT

# server PORT NAME: a reference server, quiet, reversing lines, with NAME's
# certificate and the intermediate it sends after it, if there is one.
server() {
  local extra=()
  [[ -f $pki/$2-extra.pem ]] && extra=(-cert_chain "$pki/$2-extra.pem")
  "$openssl" s_server -accept "127.0.0.1:$1" -cert "$pki/$2.cert.pem" "${extra[@]}" -key "$pki/$2.key" \
    -tls1_3 -rev -quiet < /dev/null > "$work/server-$1.log" 2>&1 &
  pids+=($!)
}
server "$port" ec
server $((port + 1)) rsa
server $((port + 2)) other

# Each server must be listening before the guest dials.
for p in "$port" $((port + 1)) $((port + 2)); do
  for _ in $(seq 50); do (exec 3<> "/dev/tcp/127.0.0.1/$p") 2> /dev/null && break; sleep 0.1; done
done

"$qemush" --test "tls-test: passed" --exits --timeout 200 \
  --relay "4433:$port" --relay "4434:$((port + 1))" --relay "4435:$((port + 2))" \
  "$arch" "$esp" "$work/qemu" "$edk2" > "$work/boot.log" 2>&1 \
  || { echo "boot-tls: failed"; grep -a "tls-test" "$work/boot.log" | tail -30 || true; tail -20 "$work/boot.log"; exit 1; }
grep -a "tls-test: ok" "$work/boot.log" || true
echo "boot-tls: passed"
