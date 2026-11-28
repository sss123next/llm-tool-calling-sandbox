#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# smoke: ts-exec master/serve/run/gate с сессионным pidns+proc
TE=${TE:-/tmp/opencode/tsb/ts-exec}
M=${XDG_RUNTIME_DIR:-/tmp}/ts-smoke
rm -rf $M; mkdir -p $M; S=$M/s0.sock
NBW=$(command -v bwrap)
# ровно набор флагов tool-sandbox (session-режим: без --unshare-pid, без --unshare-user)
ARGS=(--ro-bind /nix /nix --ro-bind /run/current-system /run/current-system
      --ro-bind /run/wrappers /run/wrappers --ro-bind /usr /usr --ro-bind /etc /etc
      --ro-bind /bin /bin --dev /dev --proc /proc --tmpfs /tmp
      --unshare-ipc --unshare-uts --unshare-cgroup-try)
setsid $TE master --socket=$S >$M/d.log 2>&1 &
sleep 0.7
fail=0
chk(){ local name=$1 want=$2 got=$3; if [[ "$got" == *"$want"* ]]; then echo "  OK   $name"; else echo "  FAIL $name: want[$want] got[$got]"; fail=1; fi; }

echo "--- 1. вложенный bwrap (root-путь, без --unshare-pid) ---"
out=$($TE run --socket=$S -- $NBW "${ARGS[@]}" -- /bin/sh -c 'echo nested-ok; id -u; readlink /proc/self/ns/pid' 2>&1); rc=$?
chk "nested exec" "nested-ok" "$out"; chk "  ns!=host" "" "$out"
echo "  [$out] rc=$rc"
host_pid=$(readlink /proc/self/ns/pid); sess_pid=$(echo "$out" | grep -o 'pid:\[[0-9]*\]')
[[ "$sess_pid" && "$sess_pid" != "pid:[$host_pid]" ]] && echo "  OK   pidns сессии != host ($sess_pid)" || { echo "  FAIL pidns: $sess_pid vs $host_pid"; fail=1; }

echo "--- 1b. пустые элементы argv (payload v2) ---"
out=$($TE run --socket=$S -- /bin/sh -c 'printf "[%s]" "$@"' sh a "" b "" 2>&1)
chk "пустой аргумент доживает до команды" "[a][][b][]" "$out"

echo "--- 2. shared ps: демон живёт между вызовами ---"
$TE run --socket=$S -- $NBW "${ARGS[@]}" -- /bin/sh -c 'nohup sleep 711 >/dev/null 2>&1 & echo bg' >/dev/null
sleep 0.3
out=$($TE run --socket=$S -- $NBW "${ARGS[@]}" -- /bin/sh -c 'ps -eo args | grep "[s]leep 711"' 2>&1)
chk "демон виден в следующем вызове" "sleep 711" "$out"
nb=$(ps -eo args | grep -c '[b]wrap --ro-bind' || true)
chk "bwrap-ланчер не завис (все умерли)" "0" "$nb"

echo "--- 3. per-call /tmp ---"
$TE run --socket=$S -- $NBW "${ARGS[@]}" -- /bin/sh -c 'echo leak > /tmp/xyz' 
out=$($TE run --socket=$S -- $NBW "${ARGS[@]}" -- /bin/sh -c 'test -e /tmp/xyz && echo UTECHKA || echo tmp-ok' 2>&1)
chk "/tmp не течёт" "tmp-ok" "$out"

echo "--- 4. session-scoped ps (не видно host) ---"
out=$($TE run --socket=$S -- /bin/sh -c 'ps -eo args | grep -c "[t]ool-sandbox-init\|[s]ystemd --user"' 2>&1)
chk "host-процессы не видны" "0" "$out"

echo "--- 5. rc + сигналы ---"
$TE run --socket=$S -- /bin/sh -c 'exit 42' 2>/dev/null; chk "rc=42" "42" "$?"
$TE run --socket=$S -- /run/current-system/sw/bin/sleep 30 >/dev/null 2>&1 &
P=$!; sleep 0.8; kill -INT $P; wait $P; rc=$?
chk "Ctrl-C -> 130" "130" "$rc"
$TE run --socket=$S -- $NBW "${ARGS[@]}" -- /run/current-system/sw/bin/sleep 30 >/dev/null 2>&1 &
P=$!; sleep 0.8; kill -INT $P; wait $P; rc=$?
chk "Ctrl-C сквозь bwrap -> 130" "130" "$rc"

echo "--- 6. kill клиента: вызов добивается ---"
$TE run --socket=$S -- /bin/sh -c 'trap "" INT; /run/current-system/sw/bin/sleep 512' >/dev/null 2>&1 &
P=$!; sleep 0.8; kill -9 $P; wait $P 2>/dev/null; sleep 0.5
out=$($TE run --socket=$S -- /bin/sh -c 'ps -eo args | grep "[s]leep 512" | wc -l' 2>&1)
chk "sleep 512 убит" "0" "$out"

echo "--- 7. stop сносит ns с демонами ---"
$TE stop --socket=$S
sleep 0.5
alive=$(ps -eo args | grep -c '[s]leep 711' || true)
chk "демон 711 мёртв" "0" "$alive"
[[ -e $S ]] && { echo "  FAIL sock остался"; fail=1; } || echo "  OK   sock удалён"

echo "=== d.log ==="; head -6 $M/d.log
rm -rf $M
[[ $fail == 0 ]] && echo "SMOKE PASS" || echo "SMOKE FAIL"
