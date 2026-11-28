#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# e2e: tool-sandbox --session=NAME (master = автозапуск, вложенный bwrap без pidns)
PROJ=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
export TS_EXEC=${TS_EXEC:-/tmp/opencode/tsb/ts-exec}
TSB="bash $PROJ/tool-sandbox"
TS="$TSB --session=e2e"
CG=$($TSB --cgroup-base)
W=${XDG_RUNTIME_DIR:-/tmp}/e2e-w; rm -rf $W; mkdir -p $W
cd $W
fail=0
chk(){ local name=$1 want=$2 got=$3
  if [[ "$got" == *"$want"* ]]; then echo "  OK   $name"; else echo "  FAIL $name: want[$want] got[$got]"; fail=1; fi; }

echo "--- 1. база: cwd, вывод, uid файлов ---"
out=$($TS --cwd=$W -- /bin/sh -c 'pwd; echo hello' 2>&1)
chk "hello+cwd" "hello" "$out"
$TS --cwd=$W -- /bin/sh -c 'touch marker' 2>/dev/null
# Внутри user namespace песочница пишет файлы от ВНУТРЕННЕГО uid (обычно 0) —
# проверять здесь реальный uid можно только на голом хосте.
read _inner _outer _rest < /proc/self/uid_map 2>/dev/null || { _inner=0; _outer=$(id -u); }
if [[ "${_inner:-0}" != "${_outer:-0}" ]]; then
  echo "  SKIP файлы от реального uid (userns inner=$_inner outer=$_outer)"
else
  chk "файл от реального uid $(id -u)" "$(id -u)" "$(stat -c %u $W/marker 2>&1)"
fi

echo "--- 2. демон живёт между вызовами и виден в ps ---"
$TS --cwd=$W -- /bin/sh -c 'nohup sleep 611 >/dev/null 2>&1 & echo bg' >/dev/null 2>&1
sleep 0.3
out=$($TS --cwd=$W -- /bin/sh -c 'ps -eo args | grep "[s]leep 611"' 2>&1)
chk "демон виден в следующем вызове" "sleep 611" "$out"

echo "--- 3. ns-маркеры ---"
$TS --cwd=$W -- /bin/sh -c 'readlink /proc/self/ns/pid' > $W/n1 2>/dev/null
$TS --cwd=$W -- /bin/sh -c 'readlink /proc/self/ns/pid' > $W/n2 2>/dev/null
cmp -s $W/n1 $W/n2 && echo "  OK   один ns для всех вызовов ($(cat $W/n1))" || { echo "  FAIL разные ns"; fail=1; }
cmp -s <(readlink /proc/self/ns/pid) $W/n1 && { echo "  FAIL ns == host"; fail=1; } || echo "  OK   ns != host"
out=$($TS --cwd=$W -- /bin/sh -c 'ps -eo args | grep -cE "[s]ystemd --user|[l]ogind|[x]org" | head -1' 2>&1)
chk "host-процессы не видны" "0" "$out"

echo "--- 4. per-call изоляция живая ---"
$TS --cwd=$W -- /bin/sh -c 'echo percall > /tmp/xyz && cat /tmp/xyz' >/dev/null 2>&1
out=$($TS --cwd=$W -- /bin/sh -c 'test -e /tmp/xyz && echo UTECHKA || echo tmp-ok' 2>&1)
chk "/tmp не течёт между вызовами" "tmp-ok" "$out"
out=$($TS --cwd=$W -- /bin/sh -c 'echo $HOME' 2>&1)
chk "HOME проброшен" "/home" "$out"

echo "--- 4b. пустые значения env/аргументов (регрессия) ---"
# `--env=K=` превращается в `--setenv K ""`, то есть в ПУСТОЙ элемент argv.
# До payload v2 ts-exec обрезал argv на первом пустом элементе, bwrap получал
# обрезанный набор и умирал с "--setenv takes two arguments" — на каждом
# вызове сессии, при живых read/write (они через шелл не идут).
out=$($TS --cwd=$W --env=OPENCODE_TERMINAL= -- /bin/sh -c 'echo env-empty-ok' 2>&1)
chk "--env=K= не ломает вызов" "env-empty-ok" "$out"
out=$($TS --cwd=$W -- /bin/sh -c 'printf "[%s]" "$@"' sh a "" b 2>&1)
chk "пустой аргумент доживает до команды" "[a][][b]" "$out"

echo "--- 5. exit code ---"
$TS --cwd=$W -- /bin/sh -c 'exit 42' >/dev/null 2>&1
chk "rc=42" "42" "$?"

echo "--- 6. Ctrl-C (группе, как терминал) ---"
set -m   # job control: фоновые джобы получают собственный process group
$TS --cwd=$W -- /run/current-system/sw/bin/sleep 20 >/dev/null 2>&1 &
P=$!; sleep 1.2; kill -INT -$P 2>/dev/null || kill -INT $P; wait $P; rc=$?
chk "INT -> 130" "130" "$rc"

echo "--- 7. leaf-cgroup: вызов в своём leaf под pool ---"
$TS --cwd=$W -- /run/current-system/sw/bin/sleep 3 >/dev/null 2>&1 &
P=$!; sleep 1
found=0
if [[ -w "$CG/pool" ]]; then
  for d in "$CG"/pool/ts-* "$CG"/ts-*; do
    [[ -f "$d/cgroup.procs" ]] || continue
    n=$(grep -c . "$d/cgroup.procs" 2>/dev/null); n=${n:-0}
    [[ $n -gt 0 ]] || continue
    first=$(head -1 "$d/cgroup.procs")
    comm=$(cat /proc/$first/comm 2>/dev/null)
    case $comm in sleep|bwrap|sh|ts-exec) found=1; echo "  leaf $(basename $d): $n proc, старший=$comm";; esac
  done
  [[ $found == 1 ]] && echo "  OK   leaf содержит дерево вызова" || { echo "  FAIL leaf пуст/не найден"; fail=1; }
else
  # cgroupfs пользователя сюда не примонтирован (песочница/контейнер): leaf
  # создать нельзя, это не регрессия — проверка живёт на хосте.
  echo "  SKIP leaf-cgroup: $CG/pool недоступен на запись"
fi
wait $P

echo "--- 8. kill -9 группы клиента: цепочка добивает вызов ---"
$TS --cwd=$W -- /bin/sh -c 'trap "" INT; exec /run/current-system/sw/bin/sleep 612' >/dev/null 2>&1 &
P=$!; sleep 1.2; kill -9 -$P 2>/dev/null || kill -9 $P; wait $P 2>/dev/null; sleep 0.8
out=$($TS --cwd=$W -- /bin/sh -c 'ps -eo args | grep -c "[s]leep 612"' 2>&1)
chk "sleep 612 мёртв" "0" "$out"

echo "--- 9. две сессии изолированы по ps ---"
$TSB --session=e2eb --cwd=$W -- /bin/sh -c 'nohup sleep 615 >/dev/null 2>&1 & echo bg' >/dev/null 2>&1
sleep 0.3
out=$($TS --cwd=$W -- /bin/sh -c 'ps -eo args | grep -c "[s]leep 615"' 2>&1)
chk "e2e не видит демона e2eb" "0" "$out"

echo "--- 10. kill-session: снос всего ---"
bash $PROJ/tool-sandbox --kill-session=e2eb >/dev/null 2>&1
$TSB --kill-session=e2e; echo "  stop rc=$?"
sleep 0.6
out=$(bash $PROJ/tool-sandbox --session=e2e --cwd=$W -- /bin/sh -c 'ps -eo args | grep -cE "[s]leep (611|612|615)"' 2>&1)
chk "все демоны мертвы, master пересоздан автозапуском" "0" "$out"

echo "--- 11. повторный stop идемпотентен ---"
bash $PROJ/tool-sandbox --kill-session=e2e; rc=$?
[[ $rc == 0 || $rc == 1 ]] && echo "  OK   rc=$rc (без падения)" || { echo "  FAIL rc=$rc"; fail=1; }
bash $PROJ/tool-sandbox --kill-session=e2e >/dev/null 2>&1
rm -rf $W
[[ $fail == 0 ]] && echo "E2E PASS" || echo "E2E FAIL"
