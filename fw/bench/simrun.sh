#!/bin/bash
# simrun.sh <simulation directory> <opt>...: every benchmark on one core and on both,
# six at a time, then the table. Called by make simbench.
B=$(cd "$(dirname "$0")" && pwd); S=$1; shift; O=$S/bench; mkdir -p "$O"
one() { cpu=$1 prog=$2 where=$3 opt=$4; n=$cpu-$prog-$where-$opt
    [ $prog = coremark ] && it=${CM_ITER:-10} || it=${DH_ITER:-2000}
    "$B/build.sh" $cpu $prog $where $opt $it "$O" -DUART_DIV_VAL=6u > "$O/$n.log" 2>&1 || { echo "$n: build failed" >&2; exit 1; }
    timeout 300 "$S/tb_bench_vl/tb_bench" +APP="$O/$n.hex" > "$O/$n.txt" 2>&1; grep -a '^BENCH' "$O/$n.txt" || { echo "$n: no result, see $O/$n.txt" >&2; exit 1; }; }
export -f one; export B S O
for o in "$@"; do for w in flash ram; do for p in coremark dhrystone; do for c in picorv32 picorv32x2; do
    echo $c $p $w $o; done; done; done; done | xargs -P 6 -L 1 bash -c 'one "$@"' _ > "$O/results.txt"; rc=$?
python3 "$B/table.py" "$O/results.txt"
exit $rc
