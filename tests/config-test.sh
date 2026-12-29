#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# Конфиг-матрица для tool-sandbox: лимиты + ro/rw whitelist
PROJ=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
# env -u: тесты проверяют БЕЛЫЙ СПИСОК, а не унаследованный от agent-sandbox
# файловый стек; сессийный env демона (TOOL_SANDBOX_SESSION/INHERIT) вложенные
# вызовы унаследовали бы и ушли бы в ts-exec/inherit вместо whitelist-сборки
TSB="env -u TOOL_SANDBOX_SESSION -u TOOL_SANDBOX_INHERIT bash $PROJ/tool-sandbox"
CG=$($TSB --cgroup-base)/pool
W=${XDG_RUNTIME_DIR:-/tmp}/tsconf; rm -rf $W; mkdir -p $W/rwd $W/rod; echo data > $W/rod/f
# фикстура для проверки, что `~`/`$HOME` в конфиге раскрываются и путь реально
# примонтирован: свой HOME, а не настоящий (тот может чего-то не содержать, а
# песочница вообще видит только часть ~/.config)
mkdir -p $W/home/.config/tool-sandbox
echo '# fixture' > $W/home/.config/tool-sandbox/config
CFG=$W/cfg
cat > "$CFG" <<EOF
mem = 200M          # inline comment
cpu = 1
ro = $W/rod
rw = $W/rwd
rw = $HOME/projects
rw = $W/nonexistent-xyz
bogus = 1
EOF
printf 'ro = $HOME/.config\n' >> "$CFG"   # literal $HOME — parser must expand
fail=0
chk(){ local n=$1 w=$2 g=$3; if [[ "$g" == *"$w"* ]]; then echo "  OK   $n"; else echo "  FAIL $n: want[$w] got[$g]"; fail=1; fi; }

echo "--- 1. лимиты из конфига (без флагов) ---"
$TSB --config=$CFG --name=c1 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
chk "memory.max=200M" "209715200" "$(cat $CG/c1/memory.max 2>&1)"
chk "cpu.max=1 core" "100000 100000" "$(cat $CG/c1/cpu.max 2>&1)"
wait $P 2>/dev/null

echo "--- 2. CLI перебивает конфиг ---"
$TSB --config=$CFG --mem=300M --name=c2 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
chk "memory.max=300M (CLI win)" "314572800" "$(cat $CG/c2/memory.max 2>&1)"
wait $P 2>/dev/null

echo "--- 3. rw из конфига пишется, ro — нет ---"
out=$($TSB --config=$CFG --cwd=$W -- /bin/sh -c 'echo x > '"$W"'/rwd/ok && echo RW-OK' 2>&1)
chk "rw запись прошла" "RW-OK" "$out"
out=$($TSB --config=$CFG --cwd=$W -- /bin/sh -c 'echo x > '"$W"'/rod/f 2>&1; cat '"$W"'/rod/f' 2>&1)
chk "ro не пишется, читается" "data" "$out"
grep -q x "$W/rod/f" && { echo "  FAIL ro перезаписан"; fail=1; }

echo "--- 4. предупреждения: отсутствующий rw, unknown key ---"
err=$($TSB --config=$CFG --cwd=$W -- /bin/sh -c : 2>&1)
chk "warn про nonexistent" "nonexistent-xyz" "$err"
chk "warn про bogus" "unknown key" "$err"
out=$(HOME=$W/home $TSB --config=$CFG --cwd=$W -- /bin/sh -c "test -r \$HOME/.config/tool-sandbox/config && echo RO-EXPAND" 2>/dev/null)
chk "ro=\$HOME/.config примонтирован" "RO-EXPAND" "$out"

echo "--- 5. без конфига — поведение как раньше ---"
# HOME=фикстура: в живом ~/.config может быть рабочий конфиг (шум, чужие
# лимиты), а проверяем мы именно шаблонное молчание
HOME=$W/home $TSB --name=c3 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
m=$(cat $CG/c3/memory.max 2>&1)
[[ "$m" != "209715200" ]] && echo "  OK   memory.max из pool ($m)" || { echo "  FAIL конфиг просочился"; fail=1; }
wait $P 2>/dev/null

echo "--- 6. TOOL_SANDBOX_CONFIG='' отключает; env указывает файл ---"
out=$(TOOL_SANDBOX_CONFIG='' $TSB --cwd=$W -- /bin/sh -c : 2>&1)
[[ "$out" != *"unknown key"* ]] && echo "  OK   пустой env = конфиг выключен" || { echo "  FAIL"; fail=1; }
out=$(TOOL_SANDBOX_CONFIG=$CFG $TSB --cwd=$W -- /bin/sh -c : 2>&1)
chk "env-путь работает" "unknown key" "$out"

echo "--- 7. шаблон в ~/.config не мешает ---"
out=$(HOME=$W/home $TSB --cwd=$W -- /bin/sh -c : 2>&1)
[[ -z "$out" ]] && echo "  OK   шаблон (все закомментировано) молчит" || { echo "  FAIL [$out]"; fail=1; }

echo "--- 8. symlink директива ---"
mkdir -p $W/tgt; echo linked > $W/tgt/f
CFG2=$W/cfg2
cat > "$CFG2" <<EOF
ro = $W/rod
rw = $W/rwd
symlink = $W/rod /opt/tsvlink
symlink = $W/nope-xyz /opt/tsbad
symlink = only-one-field
symlink = $W/tgt $W/rwd
EOF
out=$($TSB --config=$CFG2 --cwd=$W -- /bin/sh -c 'readlink /opt/tsvlink && cat /opt/tsvlink/f' 2>&1)
chk "link создан, target резолвится" "$W/rod
data" "$out"
err=$($TSB --config=$CFG2 --cwd=$W -- /bin/sh -c : 2>&1)
chk "warn: target отсутствует" "target missing" "$err"
chk "warn: кривой формат" "expects 'target link'" "$err"
chk "warn: link внутри бинда" "inside a bound path" "$err"
[[ "$err" != *"unknown key"* ]] && echo "  OK   symlink не unknown key" || { echo "  FAIL [$err]"; fail=1; }
out=$($TSB --cwd=$W --symlink="/etc /opt/tscli" -- /bin/sh -c 'test -s /opt/tscli/os-release && echo CLI-OK' 2>/dev/null)
chk "--symlink= флаг" "CLI-OK" "$out"

echo "--- 9. swap_max из конфига ---"
CFG3=$W/cfg3
cat > "$CFG3" <<EOF
mem = 200M
swap_max = 8G
ro = $W/rod
rw = $W/rwd
EOF
$TSB --config=$CFG3 --name=c9 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
chk "swap_max=8G" "8589934592" "$(cat $CG/c9/memory.swap.max 2>&1)"
chk "memory.max=200M (не тронут swap_max)" "209715200" "$(cat $CG/c9/memory.max 2>&1)"
wait $P 2>/dev/null

echo "--- 10. swap_max без swap_max в конфиге = memory.max / 2 ---"
$TSB --config=$CFG --name=c10 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
# CFG задаёт mem=200M -> memory.max=209715200, без swap_max -> 209715200/2=104857600
chk "swap_max default = mem/2" "104857600" "$(cat $CG/c10/memory.swap.max 2>&1)"
wait $P 2>/dev/null

echo "--- 11. --swap-max=4G перебивает конфиг ---"
$TSB --config=$CFG3 --swap-max=4G --name=c11 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
chk "swap-max CLI = 4G" "4294967296" "$(cat $CG/c11/memory.swap.max 2>&1)"
wait $P 2>/dev/null

echo "--- 12. --swap-max=0 (swap отключён) ---"
$TSB --config=$CFG --swap-max=0 --name=c12 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
chk "swap-max=0" "0" "$(cat $CG/c12/memory.swap.max 2>&1)"
wait $P 2>/dev/null

echo "--- 13. --swap-max=max (наследует от предка) ---"
$TSB --config=$CFG --swap-max=max --name=c13 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
chk "swap-max=max" "max" "$(cat $CG/c13/memory.swap.max 2>&1)"
wait $P 2>/dev/null

echo "--- 14. swap_max в env-конфиге ---"
CFG4=$W/cfg4
cat > "$CFG4" <<EOF
mem = 512M
swap_max = 256M
EOF
TOOL_SANDBOX_CONFIG=$CFG4 $TSB --name=c14 --cwd=$W -- /run/current-system/sw/bin/sleep 4 >/dev/null 2>&1 &
P=$!; sleep 1
chk "swap_max=256M из env-конфига" "268435456" "$(cat $CG/c14/memory.swap.max 2>&1)"
wait $P 2>/dev/null

rm -rf $W
[[ $fail == 0 ]] && echo "CONF PASS" || echo "CONF FAIL"
