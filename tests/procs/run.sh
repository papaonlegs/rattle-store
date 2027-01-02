#!/bin/bash
# Tests that need several processes, or one that dies: many writers at once,
# kill -9 in the middle of writes, a waiting writer against a stream of
# readers, and stores written by version 0.1.
#
#   tests/procs/run.sh CASES [OLD_CASES]
#
# CASES is the built //tests/cases:cases. OLD_CASES is the same program from
# v0.1.0; without it the upgrade cases are skipped, and the script says so.
# Run it as an ordinary user: root may read anything, so the permission cases
# would be skipped too. Takes about 20 seconds.
set -u
cases=$(realpath "$1") || exit 2
old=; if [ $# -gt 1 ]; then old=$(realpath "$2") || exit 2; fi
top=$(mktemp -d); trap 'rm -rf "$top"' EXIT
fails=0; passes=0
command -v timeout >/dev/null || timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; } # a Mac has none
ok() { if [ "$1" = 0 ]; then echo "ok   $2"; passes=$((passes+1)); else echo "FAIL $2"; fails=$((fails+1)); fi; }
is() { [ "$1" = "$2" ]; ok $? "$3 ($1)"; }

waitfor() { for _ in $(seq 500); do grep -q held "$1" && return; sleep 0.02; done; echo "FAIL no holder"; fails=$((fails+1)); }

# --- each group runs in its own folder, so they can run side by side
in_process() {
  "$cases" "$top/cases" > "$top/cases.log" 2>&1; rc=$?
  cat "$top/cases.log"
  is $rc 0 "the in-process cases exit 0"
  is "$(grep -c '^skip' "$top/cases.log")" 0 "and none was skipped"
}
writers() {
  d=$top/many; "$cases" create "$d" 0; pids=
  for _ in 1 2 3 4; do "$cases" add "$d" 100 & pids="$pids $!"; done
  for _ in 1 2; do timeout 60 "$cases" follow "$d" 400 & pids="$pids $!"; done
  bad=0; for p in $pids; do wait "$p" || bad=$((bad+1)); done
  is $bad 0 "four writers and two readers at once all finish"
  "$cases" expect "$d" 400 >/dev/null; is $? 0 "and exactly their 400 records are there, no id used twice"
}
killed() {
  d=$top/kill; "$cases" create "$d" 0; bad=0; have=0; silent=0
  for i in $(seq 1 25); do
    "$cases" forever "$d" 0 > "$top/said" & p=$!
    sleep "0.$((RANDOM % 25 + 5))"; kill -9 $p; wait $p 2>/dev/null; [ $? = 137 ] || { bad=$((bad+1)); echo "     round $i: it ended by itself"; }
    # the last complete line is the last id reported as durable
    said=$(awk 'NF{print $1}' "$top/said" | tail -1)
    # killed before it reported anything: then what was there before must be
    last=${said:-$have}; [ -n "$said" ] || silent=$((silent+1))
    [ "$last" -ge "$have" ] || { bad=$((bad+1)); echo "     round $i: said $last after $have"; }
    have=$("$cases" count "$d" 0) || bad=$((bad+1))
    { [ "$have" -ge "$last" ] && [ "$have" -le $((last+1)) ]; } || { bad=$((bad+1)); echo "     round $i: said $last, have $have"; }
  done
  echo "     ($silent of the 25 were killed before their first report)"
  [ "$have" -ge 100 ]; ok $? "the killed writers did write ($have records)"
  is $bad 0 "after 25 kill -9s in the middle of writes, every acknowledged record is there and at most one more"
  "$cases" expect "$d" "$have" >/dev/null; is $? 0 "and the ids have no holes ($have records)"
}
faults() { # made with strace: the nth fsync of the log fails, once or twice
  if ! strace -V >/dev/null 2>&1; then echo "skip no strace, so no fsync can be made to fail"; return; fi
  for t in "none:saved saved:7" "1:io saved+snapshot:6" "2:io saved:6" "2..3:io saved+snapshot:6"; do
    when=${t%%:*}; want=${t#*:}; n=${want##*:}; want=${want%:*}; d=$top/fault$when
    "$cases" create "$d" 0; "$cases" add "$d" 5
    set -- -o "$top/trace$when" -P "$d/store.log" -e trace=fsync
    [ "$when" = none ] || set -- "$@" -e inject=fsync:error=EIO:when=$when
    is "$(strace "$@" "$cases" retry "$d" 0 | xargs)" "$want" "fsync $when of the log fails: $want"
    is "$("$cases" expect "$d" "$n"; echo $?)" "$n
0" "and every saved record is there"
  done
  mkdir "$top/here"; (cd "$top/here" && "$cases" create "" 0 && "$cases" add "" 2); [ -s "$top/here/store.snap" ]; ok $? "an empty folder name is the working directory"
  "$cases" create "$top/a/b/c" 0; is "$("$cases" expect "$top/a/b/c" 0; echo $?)" "0
0" "create makes several folders at once"
  strace -o "$top/tr" -e trace=openat,fsync,rename,renameat2 "$cases" create "$top/x/y/z" 0
  is "$(grep -c 'openat.*"[^"]*/\.\."' "$top/tr")" 3 "and syncs the folder above each of them"
}
gate() {
  d=$top/gate; "$cases" create "$d" 0
  "$cases" hold-read "$d" 1500 > "$top/held" & r=$!
  waitfor "$top/held"
  "$cases" try-read "$d" 200; is $? 0 "a second reader gets in beside the first"
  "$cases" try-write "$d" 8000 & w=$!; sleep 0.4
  "$cases" try-read "$d" 200; is $? 3 "but not once a writer is waiting"
  wait $r; wait $w; is $? 0 "the writer gets its turn when the first reader leaves"
  "$cases" hold-read "$d" 60000 > "$top/held2" & r=$!
  waitfor "$top/held2"
  "$cases" try-write "$d" 100; is $? 3 "a held store is Locked to a writer"
  kill -9 $r; wait $r 2>/dev/null
  "$cases" try-write "$d" 100; is $? 0 "and free as soon as the holder is killed"
}
turns() {
  d=$top/turns; "$cases" create "$d" 0; pids=
  for n in 1 2 3 4 5 6 7 8; do "$cases" crowd "$d" $n & pids="$pids $!"; done
  bad=0; for p in $pids; do wait "$p" || bad=$((bad+1)); done
  is $bad 0 "eight writers at once all finish"
  # in the order of the ids: how many of the others came between two of one writer's own
  most=$("$cases" posts "$d" 0 | tr ' ' '\n' | grep '^w[1-8]$' | awk '{ n++; if ($1 in last && n - last[$1] > most) most = n - last[$1]; last[$1] = n } END { print n, most }')
  is "${most% *}" 800 "and each record is there"
  echo "     (at most ${most#* } came between two of one writer)"
  if [ "$(uname)" = Linux ]; then
    [ "${most#* }" -le 60 ]; ok $? "and nobody was passed over again and again"
  else echo "skip nobody is queued on this system"; fi
  "$cases" give-up "$d" 200 > "$top/gave" & left=$!
  for _ in $(seq 500); do grep -q open "$top/gave" && break; sleep 0.02; done
  "$cases" hold-read "$d" 1500 > "$top/held3" & r=$!
  waitfor "$top/held3"
  "$cases" try-write "$d" 8000 & w=$!
  waitfor "$top/gave"
  wait $r; wait $w; is $? 0 "a writer that waits gets the lock"
  "$cases" try-write "$d" 1000; is $? 0 "and the next one too, though one that gave up still runs"
  wait $left; is $? 0 "which was told Locked in its time"
  # One that waits is stopped, and not ended: the others go on.
  "$cases" hold-read "$d" 1000 > "$top/held6" & r=$!
  waitfor "$top/held6"
  "$cases" try-write "$d" 8000 & w=$!; sleep 0.2
  "$cases" try-write "$d" 8000 & left=$!; sleep 0.2
  kill -STOP $left
  "$cases" try-write "$d" 4000; is $? 0 "one that is stopped while it waits holds nobody up"
  kill -CONT $left; wait $r $w; wait $left; is $? 0 "and gets the lock itself when it goes on"
  if [ "$(uname)" != Linux ]; then echo "skip only Linux counts threads in ulimit -u"; return; fi
  # A reader holds the store and a writer the gate, so the next one has to wait for the gate.
  "$cases" hold-read "$d" 1000 > "$top/held5" & r=$!
  waitfor "$top/held5"
  "$cases" try-write "$d" 8000 & w=$!; sleep 0.3
  (ulimit -u 1; exec "$cases" try-write "$d" 8000); is $? 0 "a program that may start no thread waits, too"
  wait $r $w
  "$cases" give-up-often "$d" 10 > "$top/often" & left=$!
  for _ in $(seq 500); do grep -q open "$top/often" && break; sleep 0.02; done
  "$cases" hold-read "$d" 2500 > "$top/held7" & r=$!
  waitfor "$top/held7"
  "$cases" try-write "$d" 8000 & w=$!
  wait $left; is $? 0 "sixty calls that give up leave sixteen threads at most ($(tail -1 "$top/often"))"
  wait $r $w
  # A signal that the program handles ends a wait in the system early; strace says so here.
  if ! strace -V >/dev/null 2>&1; then echo "skip no strace, so no wait can be interrupted"; return; fi
  "$cases" hold-read "$d" 1000 > "$top/held8" & r=$!
  waitfor "$top/held8"
  "$cases" try-write "$d" 8000 & w=$!; sleep 0.3
  strace -f -o "$top/interrupted" -e trace=flock -e inject=flock:error=EINTR:when=1 "$cases" try-write "$d" 8000
  is $? 0 "a wait that is interrupted goes on"
  is "$(grep -c 'LOCK_EX) .*EINTR' "$top/interrupted" | sed 's/^[1-9].*/some/')" some "and it was"
  wait $r $w
}
upgrade() {
  "$cases" count "$top/none" 0; is $? 5 "a directory that isn't there is NoStore"
  if [ -z "$old" ]; then echo "skip upgrade from 0.1: no 0.1 program given"; return; fi
  "$old" "$top/old" >/dev/null; is $? 0 "the 0.1 program's own cases pass, and leave its stores behind"
  # a snapshot with later batches in the log, which no 0.1 case leaves behind
  cp -r "$top/old/schema" "$top/old/both"; cp "$top/old/batch/store.log" "$top/old/both/store.log"
  cp -r "$top/old/schema" "$top/old/nolog"; rm "$top/old/nolog/store.log"
  cp -r "$top/old/schema" "$top/unnamed"
  cp "$top/old/recover/store.log" "$top/old-recover.log"
  while read -r name want; do
    d=$top/old/$name
    "$cases" total "$d" 0 >/dev/null; a=$?
    "$cases" upgrade "$d" 0; b=$?; "$cases" upgrade "$d" 0; c=$?
    is "$a $b $c $("$cases" total "$d" 0)" "4 0 0 $want" "a 0.1 store ($name) is OldFormat, then upgrades with everything in it"
  done <<END
recover 0 2 0 0 1
schema 1 0 0 0 2
batch 1 1 0 1 6
index 0 3 3 0 1
both 1 1 0 1 6
END
  is "$("$cases" posts "$top/old/recover" 0)" "2 10 a moved 3 10 a x " "record by record"
  (cd "$top/unnamed" && "$cases" upgrade "" 0 && "$cases" total "" 0) >/dev/null; ok $? "upgrade takes an empty folder name too"
  # killed after the new snapshot and before the old log was emptied
  cp "$top/old-recover.log" "$top/old/recover/store.log"
  "$cases" total "$top/old/recover" 0 >/dev/null; is $? 4 "an upgrade cut short is still OldFormat"
  "$cases" upgrade "$top/old/recover" 0; is "$? $("$cases" total "$top/old/recover" 0)" "0 0 2 0 0 1" "and running it again finishes it"
  "$cases" upgrade "$top/old/nolog" 0 >/dev/null; is $? 6 "a 0.1 snapshot without its log is refused"
  "$cases" add "$top/old/batch" 3; "$cases" total "$top/old/batch" 0 | grep -q '^4 4 '; ok $? "and takes new writes"
  "$cases" upgrade "$top/old/checkpoint" 0 >/dev/null; is $? 6 "a damaged 0.1 snapshot is refused, not upgraded"
}

groups="in_process writers killed faults gate turns upgrade"
for g in $groups; do ( $g > "$top/$g.out" 2>&1; echo "$passes $fails" > "$top/$g.sum" ) & done; wait
for g in $groups; do echo "== $g"; cat "$top/$g.out"; p=0; f=1; [ -s "$top/$g.sum" ] && read -r p f < "$top/$g.sum"; [ "$p$f" = 01 ] && echo "FAIL group $g did not finish"; passes=$((passes+p)); fails=$((fails+f)); done
echo; if [ $fails = 0 ]; then echo "PASS --- $passes checks"; else echo "FAILED --- $fails of $((passes+fails)) checks"; exit 1; fi
