#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# The report (vk-cts(8), D205): the consoles of the report's boots (shards.sh) turned into counts of pass, fail, not
# supported, quality warning, crash and timeout for each group, and the names of the cases that failed, crashed or hung.
# A case's result is the last one its console gives: the CTS's line after `Test case 'NAME'..`, or, where the next
# thing on the console is another case or vkcts-run's line for the process's end, a crash (the process ended by a
# fault) or a timeout (vkcts-run killed it). A case of the list no console began is `missing` (the boot ended first).
#
#   ports/vk-cts/report.sh [-c CASES] LOG...      markdown on standard output
#     CASES   the case list the boots ran (build/vk-cts-cases/cases.txt), to find the missing ones
#     LOG     each boot's console (build/vk-cts-logs/ARCH/shardNN.log)

set -euo pipefail

cases=""
if [[ ${1-} == -c ]]; then cases=$2; shift 2; fi
(($# > 0)) || { echo "usage: report.sh [-c CASES] LOG..." >&2; exit 2; }

# Results, in the order the report columns have them.
cat "$@" | tr -d '\r' | awk -v cases="$cases" '
function result(name, r, desc) { res[name] = r; why[name] = desc }
BEGIN {
    if (cases != "") while ((getline line < cases) > 0) { expected[line] = 1 }
    cur = ""
}
{
    line = $0
    # The console cuts a long line in two: a case name that runs past it goes on in the next line, after its prefix.
    if (held != "") { rest = line; sub(/^\[[0-9.]+\] [0-9]+:[0-9]+( [WE])?> /, "", rest); line = held rest; held = "" }
    if (index(line, "Test case \047") && !index(line, "\047..")) { held = line; next }
    if (match(line, /Test case \047[^\047]+\047\.\./)) {
        if (cur != "") result(cur, "Crash", "no result before the next case")
        cur = substr(line, RSTART + 11, RLENGTH - 14)
        seen[cur] = 1
        next
    }
    if (cur != "" && match(line, /(Pass|Fail|NotSupported|QualityWarning|CompatibilityWarning|ResourceError|InternalError|Waiver) \(/)) {
        r = substr(line, RSTART, RLENGTH - 2)
        d = substr(line, RSTART + RLENGTH)
        sub(/\)[ \t]*$/, "", d)
        result(cur, r, d)
        cur = ""
        next
    }
    if (match(line, /vkcts: (batch|single) [0-9]+ exit [a-z0-9]+/)) {
        if (cur != "") {
            code = line; sub(/.* exit /, "", code)
            result(cur, (code == "killed") ? "Timeout" : "Crash", "process ended (" code ") with the case unfinished")
            cur = ""
        }
    }
}
END {
    if (cur != "") result(cur, "Crash", "console ended with the case unfinished")
    for (c in expected) if (!(c in res)) result(c, "Missing", "no console began it")
    for (c in res) print res[c] "\t" c "\t" why[c]
}' | sort -t$'\t' -k2,2 >"${TMPDIR:-/tmp}/vkcts-report.$$"
trap 'rm -f "${TMPDIR:-/tmp}/vkcts-report.$$"' EXIT
R="${TMPDIR:-/tmp}/vkcts-report.$$"

table() { # NAMES: a row for each group of NAMES names after dEQP-VK, and a total
    awk -F'\t' -v names="$1" '
        function bucket(r) {
            if (r == "Pass") return "pass"
            if (r == "Fail" || r == "ResourceError" || r == "InternalError") return "fail"
            if (r == "NotSupported") return "ns"
            if (r == "QualityWarning" || r == "CompatibilityWarning") return "qw"
            if (r == "Crash") return "crash"
            if (r == "Timeout") return "timeout"
            if (r == "Waiver") return "pass"
            return "missing"
        }
        {
            n = split($2, p, "."); key = "dEQP-VK"
            for (i = 2; i <= names + 1 && i <= n; i++) key = key "." p[i]
            sub(/^dEQP-VK\./, "", key)
            b = bucket($1); cnt[key, b]++; tot[key]++; keys[key] = 1
            all[b]++; alln++
        }
        END {
            print "| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |"
            print "|---|---:|---:|---:|---:|---:|---:|---:|---:|"
            m = 0
            for (k in keys) order[++m] = k
            for (i = 1; i <= m; i++) for (j = i + 1; j <= m; j++) if (order[j] < order[i]) { t = order[i]; order[i] = order[j]; order[j] = t }
            for (i = 1; i <= m; i++) { k = order[i]
                printf "| %s | %d | %d | %d | %d | %d | %d | %d | %d |\n", k, tot[k], cnt[k, "pass"], cnt[k, "fail"], cnt[k, "ns"], cnt[k, "qw"], cnt[k, "crash"], cnt[k, "timeout"], cnt[k, "missing"] }
            printf "| **all** | %d | %d | %d | %d | %d | %d | %d | %d |\n", alln, all["pass"], all["fail"], all["ns"], all["qw"], all["crash"], all["timeout"], all["missing"]
        }' "$R"
}

echo "## Totals by group"
echo
table 1
echo
echo "## By group of two names"
echo
table 2
echo
echo "## Cases that did not pass"
echo
echo "Failed, errored, crashed or timed out (what the console said, and for a crash or timeout where the process ended):"
echo
awk -F'\t' '$1 != "Pass" && $1 != "NotSupported" && $1 != "Waiver" && $1 != "QualityWarning" && $1 != "CompatibilityWarning" { printf "- `%s` %s: %s\n", $2, $1, $3 }' "$R"
echo
echo "## Quality warnings"
echo
awk -F'\t' '$1 == "QualityWarning" || $1 == "CompatibilityWarning" { printf "- `%s`: %s\n", $2, $3 }' "$R"
echo
echo "## The consoles"
echo
# A serial console slower than the CTS loses debuglog records (the kernel says so); a case whose lines were lost
# shows as a crash, or not at all. Count what was lost once the runner began.
lost=$(awk 'FNR == 1 { on = 0 } /vkcts: |Test case / { on = 1 } on && match($0, /\[dlog: [0-9]+ records dropped\]/) { n += substr($0, RSTART + 7, RLENGTH - 24) + 0 } END { print n + 0 }' "$@")
if ((lost > 0)); then
    echo "**$lost debuglog records were dropped while the cases ran**: the counts above are short of what ran."
else
    echo "No debuglog record was dropped while the cases ran."
fi
