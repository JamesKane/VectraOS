#!/usr/bin/env bash
# Holds what a debug boot's calls returned against the table of what each call can return. Written for this tree. Correctness only.
#   check-call-statuses.sh CONSOLE-LOG TABLE ABI-H
# The log's lines `athanor: call N returned S ...` (the kernel's CallStatuses, decimal) must each name a call of the table and only statuses its row
# lists (by abi.h's values), and the log must end the list with `athanor: call statuses: K calls returned`. Exits non-zero otherwise, naming what is not.
set -uo pipefail
log="$1"; table="$2"; abi="$3"
tr -d '\r' <"$log" | grep -q '^athanor: call statuses: [0-9]* calls returned$' || { echo "FAIL: the boot did not list its calls' statuses"; exit 1; }
tr -d '\r' <"$log" | awk -v table="$table" -v abi="$abi" '
  BEGIN {
    on = 0
    while ((getline line < abi) > 0) {
      if (line ~ /ATH_OK = /) on = 1
      if (on && match(line, /ATH_[A-Z_]+ = 0x[0-9a-f]+/)) {
        split(substr(line, RSTART, RLENGTH), p, " = "); name = tolower(substr(p[1], 5)); value = 0
        hex = substr(p[2], 3); for (i = 1; i <= length(hex); i++) value = value * 16 + index("0123456789abcdef", substr(hex, i, 1)) - 1
        status[name] = value
      }
      if (line ~ /ATH_LIMIT = /) on = 0
    }
    while ((getline line < table) > 0) {
      if (line ~ /^#/ || line == "") continue
      n = split(line, w, " "); number = w[1]; call[number] = substr(w[2], 1, length(w[2]) - 1)
      for (i = 3; i <= n; i++) { if (!(w[i] in status)) { print "FAIL: the table names a status abi.h lacks: " w[i]; bad = 1 }; allowed[number, status[w[i]]] = 1 }
    }
  }
  /^athanor: call [0-9]+ returned/ {
    number = $3
    if (!(number in call)) { print "FAIL: call " number " is not in the table"; bad = 1; next }
    for (i = 5; i <= NF; i++) if (!((number, $i) in allowed)) { print "FAIL: " call[number] " returned status " $i ", which the table does not list"; bad = 1 }
    seen++
  }
  END { if (bad) exit 1; print "ok: " seen " calls returned only the statuses the table lists" }'
