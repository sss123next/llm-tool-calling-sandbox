#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# uid-автоматика: где именно лежит делегированное нам дерево cgroup
#
# Проверка чисто userspace'ная — работает и внутри песочницы, где
# /sys/fs/cgroup не видно вообще.  Собственно, песочница и есть худший
# случай: внутри bwrap `id -u` врет (0), /proc/self/cgroup — это "/"
# (cgroup ns), единственный честный источник — uid_map.
PROJ=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
TSB="bash $PROJ/tool-sandbox"
INIT="bash $PROJ/tool-sandbox-init"
fail=0
chk(){ local name=$1 want=$2 got=$3
  [[ "$got" == *"$want"* ]] && echo "  OK   $name" || { echo "  FAIL $name: хотели '$want', получили '$got'"; fail=1; } }
nochk(){ local name=$1 notwant=$2 got=$3
  [[ "$got" != *"$notwant"* ]] && echo "  OK   $name" || { echo "  FAIL $name: не должно быть '$notwant', получили '$got'"; fail=1; } }

# честный uid: вне user namespace это id -u, внутри — внешний uid из uid_map
real_uid() {
  local inner outer n
  if read -r inner outer n _ < /proc/self/uid_map && (( inner != 0 || outer != 0 || n < 4294900000 )); then
    echo "$outer"
  else
    id -u
  fi
}
U=$(real_uid)
W=${XDG_RUNTIME_DIR:-/tmp}/tsuidtest; rm -rf "$W"; mkdir -p "$W"

echo "--- 1. путь выглядит как user-<uid>.slice/user@<uid>.service ---"
got=$($TSB --cgroup-base 2>&1)
chk "user-$U.slice" "user-$U.slice/user@$U.service/tool-sandbox" "$got"
chk "под /sys/fs/cgroup" "/sys/fs/cgroup/" "$got"

echo "--- 2. внутри user namespace uid берётся из uid_map, а не из id -u ---"
# Это и есть регрессия: внутри bwrap id -u = 0, а песочница живёт в слайсе
# реального пользователя.  Путь user-0.slice означал бы «пул не найден»,
# то есть tier-1 лимиты тихо отсутствовали бы у каждого агента.
if [[ "$(id -u)" != "$U" ]]; then
  chk "не по id -u ($(id -u))" "user-$U.slice" "$got"
else
  echo "  ---  (мы не в namespace: id -u=$U, проверять нечего)"
fi

echo "--- 3. ветки детектора на подставном /proc (хост из песочницы не воспроизвести) ---"
# На хосте срабатывает именно эта ветка: мы живём под user@UID.service
# (user unit / scope), и путь берётся оттуда, а не из uid.
mkproc(){ local dir=$1 cgroup=$2; rm -rf "$dir"; mkdir -p "$dir/self"
  printf '0::/%s\n' "$cgroup" > "$dir/self/cgroup"
  printf '%10s%11s%12s\n' 0 0 4294967295 > "$dir/self/uid_map"; }   # identity = хост
mkproc $W/p1 user.slice/user-4242.slice/user@4242.service/app.slice/tsb-x.scope
chk "обычный scope пользователя" "/sys/fs/cgroup/user.slice/user-4242.slice/user@4242.service/tool-sandbox" \
    "$(TOOL_SANDBOX_PROC=$W/p1 $TSB --cgroup-base 2>&1)"
chk "тот же путь видит init" "user@4242.service/tool-sandbox" \
    "$(TOOL_SANDBOX_PROC=$W/p1 $INIT --cgroup-base 2>&1)"
mkproc $W/p2 kubepods/podabc/user.slice/user-77.slice/user@77.service/x.slice
chk "префикс над user.slice сохраняется" "/sys/fs/cgroup/kubepods/podabc/user.slice/user-77.slice/user@77.service/tool-sandbox" \
    "$(TOOL_SANDBOX_PROC=$W/p2 $TSB --cgroup-base 2>&1)"
# system-контекст (systemd Unit с User=): в cgroup нет user.slice -> uid из id -u
rm -rf $W/p3; mkdir -p $W/p3/self
printf '0::/system.slice/backup.service\n' > $W/p3/self/cgroup
printf '%10s%11s%12s\n' 0 0 4294967295 > $W/p3/self/uid_map
chk "system-юнит -> uid $(id -u)" "user-$(id -u).slice/user@$(id -u).service" \
    "$(TOOL_SANDBOX_PROC=$W/p3 $TSB --cgroup-base 2>&1)"
# user namespace без чтения cgroup (наш реальный случай внутри bwrap): uid из uid_map
rm -rf $W/p4; mkdir -p $W/p4/self
printf '0::/\n' > $W/p4/self/cgroup
printf '%10s%11s%12s\n' 0 4321 1 > $W/p4/self/uid_map
chk "userns -> внешний uid 4321, не id -u" "user-4321.slice/user@4321.service" \
    "$(TOOL_SANDBOX_PROC=$W/p4 $TSB --cgroup-base 2>&1)"
echo "--- 3b. наш реальный /proc/self/cgroup (на хосте работает именно эта ветка) ---"
self=$(awk -F: '$1=="0"{print $3; exit}' /proc/self/cgroup)
if [[ "$self" == */user.slice/user-*.slice/user@*.service* ]]; then
  # NB: "user-" встречается в пути дважды (user-1000.slice), поэтому uid
  # берём регуляркой, а не ${self##*user-} — тот даёт "user-user-1000.slice".
  [[ "$self" =~ user-([0-9]+)\.slice ]] && want="user-${BASH_REMATCH[1]}.slice"
  chk "совпадает с собственным cgroup ($self)" "$want" "$got"
else
  echo "  ---  (в cgroup ns: /proc/self/cgroup='$self', проверить нельзя)"
fi

echo "--- 4. CGROUP_BASE (env) важнее автоопределения ---"
chk "env" "/мой/путь" "$(CGROUP_BASE=/мой/путь $TSB --cgroup-base 2>&1)"
chk "хвостовой / отрезан" "/мой/путь" "$(CGROUP_BASE=/мой/путь/ $TSB --cgroup-base 2>&1)"
nochk "хвостовой / не даёт //" "//мой" "$(CGROUP_BASE=/мой/путь/ $TSB --cgroup-base 2>&1)"

echo "--- 5. конфиг cgroup_base = PATH ---"
printf 'cgroup_base = %s/из-конфига\n' "$W" > $W/cfg
chk "конфиг" "из-конфига" "$($TSB --config=$W/cfg --cgroup-base 2>&1)"
chk "env важнее конфига" "из-env" "$(CGROUP_BASE=$W/из-env $TSB --config=$W/cfg --cgroup-base 2>&1)"
chk "флаг задаёт (печатает голый --cgroup-base)" "из-флага" "$($TSB --config=$W/cfg --cgroup-base=$W/из-флага --cgroup-base 2>&1)"
chk "~ раскрывается" ".config" "$(printf 'cgroup_base = ~/.config/../tool-sandbox\n' > $W/c2; $TSB --config=$W/c2 --cgroup-base 2>&1)"

echo "--- 6. tool-sandbox-init и tool-sandbox не расходятся ---"
# расхождение = пул создан не там, где его ищет каждый вызов: лимитов нет,
# ошибок нет, «просто всё медленно».
chk "init == tool-sandbox" "$($TSB --cgroup-base 2>"$W/e")" "$($INIT --cgroup-base 2>&1)"

echo "--- 7. init один (без tool-sandbox рядом) — понятная ошибка, не тихая ерунда ---"
mkdir -p $W/lonely; cp $PROJ/tool-sandbox-init $W/lonely/
out=$(cd $W/lonely && env -u CGROUP_BASE PATH=/run/current-system/sw/bin:/bin bash ./tool-sandbox-init 2>&1)
rc=$?
chk "ошибка говорит про CGROUP_BASE" "CGROUP_BASE" "$out"
[[ $rc -ne 0 ]] && echo "  OK   не нулевой rc=$rc" || { echo "  FAIL rc=0 при неразрешимом пути"; fail=1; }

echo "--- 8. расхождение XDG_RUNTIME_DIR и uid (sudo -u) видно глазами ---"
# Ветка предупреждения достижима только когда cgroup-путь не прочитан
# (cgroupns даёт "/"): поэтому подсовываем /proc, а не полагаемся на то,
# где запущен тест — на хосте ветка 2 возвращается раньше и молчит.
rm -rf $W/p8; mkdir -p $W/p8/self
printf '0::/\n' > $W/p8/self/cgroup
printf '%10s%11s%12s\n' 0 0 4294967295 > $W/p8/self/uid_map
out=$(TOOL_SANDBOX_PROC=$W/p8 XDG_RUNTIME_DIR=/run/user/9999 $TSB --cgroup-base 2>&1)
chk "предупреждение" "XDG_RUNTIME_DIR" "$out"
chk "использован реальный uid" "user-$(id -u).slice" "$out"

rm -rf $W
[[ $fail == 0 ]] && echo "UID TEST PASS" || { echo "UID TEST FAIL"; exit 1; }
