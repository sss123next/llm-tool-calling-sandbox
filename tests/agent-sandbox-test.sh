#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# agent-sandbox: the daemon's filesystem whitelist
#
# Checks the properties the whole design rests on, all from inside the
# sandbox (no cgroup, no root, no host state needed):
#   - cwd is the project and is writable;
#   - $HOME is a tmpfs: writes succeed, the host's $HOME is untouched, and
#     whitelisted entries outside the profile are simply not there;
#   - `ro` really is read-only, system paths exist read-only;
#   - TOOL_SANDBOX_INHERIT reaches the daemon (calls inherit this filesystem);
#   - --calls=remount flips it back.
#
# Run on a host (a sandbox-shell call works too, /sys is not needed here):
#   bash tests/agent-sandbox-test.sh
set -uo pipefail

PROJ=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
fail=0
ok(){   echo "  OK   $1"; }
bad(){  echo "  FAIL $1${2:+: $2}"; fail=1; }
chk(){  local name=$1 want=$2 got=$3
  [[ "$got" == *"$want"* ]] && ok "$name" || bad "$name" "wanted '$want', got '$got'"; }
nochk(){ local name=$1 notwant=$2 got=$3
  [[ "$got" != *"$notwant"* ]] && ok "$name" || bad "$name" "should not contain '$notwant'"; }
truth(){ local name=$1 got=$2
  [[ "$got" == "yes" ]] && ok "$name" || bad "$name" "wanted yes, got '$got'"; }
falsy(){ local name=$1 got=$2
  [[ "$got" == "no" ]] && ok "$name" || bad "$name" "wanted no, got '$got'"; }

W=$(mktemp -d "${TMPDIR:-/tmp}/agent-sandbox-test.XXXXXX")
trap 'rm -rf "$W"' EXIT
# Hermetic: the caller's real tool-call config must not leak into the tests
# (it is imported by default, see section 8).  Explicitly empty = disabled.
export TOOL_SANDBOX_CONFIG=''
mkdir -p "$W/proj" "$W/ro" "$W/rw"
echo original > "$W/ro/keep.txt"
echo host > "$W/probe-host.txt"

cat > "$W/agent.conf" <<EOF
ro = $W/ro
rw = $W/rw
EOF

run(){ # profile, body, extra flags...
  local cfg=$1 body=$2; shift 2
  bash "$PROJ/agent-sandbox" --config="$cfg" --cwd="$W/proj" "$@" -- sh -c "$body" 2>/dev/null
}

echo "--- 1. проект (cwd) доступен и пишется ---"
out=$(cd "$W/proj" && run "$W/agent.conf" '
  pwd
  echo made > project.txt && echo yes || echo no')
chk "cwd == проект" "$W/proj" "$out"
chk "запись в проект" "yes" "$out"
[[ -f "$W/proj/project.txt" ]] && ok "файл появился на хосте" || bad "файл появился на хосте"

echo "--- 2. \$HOME — tmpfs ---"
out=$(cd "$W/proj" && run "$W/agent.conf" '
  echo scratch > "$HOME/agent-probe.txt" && echo yes || echo no
  test -e "$HOME/agent-probe.txt" && echo visible')
chk "запись в \$HOME" "yes" "$out"
chk "запись видна внутри" "visible" "$out"
[[ -e "$HOME/agent-probe.txt" ]] && bad "\$HOME хоста не тронут" "файл просочился" \
  || ok "\$HOME хоста не тронут"
out=$(cd "$W/proj" && run "$W/agent.conf" 'test -e "$HOME/.ssh" && echo visible || echo hidden')
chk "не из профиля — не существует" "hidden" "$out"

echo "--- 3. ro действительно ro, системные пути на месте ---"
out=$(cd "$W/proj" && run "$W/agent.conf" '
  echo nope > '"$W/ro/keep.txt"' 2>/dev/null && echo writable || echo denied
  cat '"$W/ro/keep.txt"'
  test -r /etc/passwd && echo etc-ok
  echo x > /etc/passwd 2>/dev/null && echo etc-writable || echo etc-ro')
chk "ro не пишется" "denied" "$out"
chk "ro читается" "original" "$out"
chk "/etc читается" "etc-ok" "$out"
chk "/etc не пишется" "etc-ro" "$out"

echo "--- 4. rw из профиля ---"
out=$(cd "$W/proj" && run "$W/agent.conf" 'echo x > '"$W/rw/in.txt"' && echo yes || echo no')
chk "rw пишется" "yes" "$out"
[[ -f "$W/rw/in.txt" ]] && ok "rw-файл на хосте" || bad "rw-файл на хосте"

echo "--- 5. режим вызовов ---"
out=$(cd "$W/proj" && run "$W/agent.conf" 'echo "${TOOL_SANDBOX_INHERIT:-unset}"')
chk "по умолчанию inherit" "1" "$out"
out=$(cd "$W/proj" && run "$W/agent.conf" 'echo "${TOOL_SANDBOX_INHERIT:-unset}"' --calls=remount)
chk "--calls=remount" "0" "$out"

echo "--- 6. без профиля: только проект ---"
out=$(cd "$W/proj" && bash "$PROJ/agent-sandbox" --config="$W/absent.conf" --cwd="$W/proj" -- sh -c '
  test -e '"$W/rw"' && echo visible || echo hidden' 2>/dev/null)
chk "профиль не применён" "hidden" "$out"

echo "--- 7. ro не перебивает rw (cwd) ---"
# Regression: an ro bind at or below an rw path is applied *after* it and used
# to turn the project read-only (it did, when the script's own tree was the
# cwd).  The cwd must stay writable no matter what the profile says about it.
cat > "$W/clobber.conf" <<EOF
ro = $W/proj
ro = $W/proj/sub
EOF
mkdir -p "$W/proj/sub"
out=$(cd "$W/proj" && run "$W/clobber.conf" '\
  touch .probe && echo root-rw && rm -f .probe
  touch sub/.probe && echo sub-rw && rm -f sub/.probe')
chk "cwd остаётся rw" "root-rw" "$out"
chk "подкаталог cwd rw" "sub-rw" "$out"

echo "--- 8. пути из конфига вызовов импортируются ---"
# The daemon's mount ns is the outer bound: a nested tool-sandbox cannot bind
# a path the daemon does not see, so ro/rw from the *call* config must be
# imported here (otherwise `rw = ~/.gnupg` silently vanishes under it).
mkdir -p "$W/callrw"; echo call-ro > "$W/callro"
cat > "$W/calls.conf" <<EOF
mem = 1G
rw = $W/callrw
ro = $W/callro
EOF
: > "$W/empty.conf"
# NB: the daemon always binds the tool-config's own directory read-only (a
# call must be able to read the trusted config), so "is the path visible" is
# true either way — the import is what makes it *writable*.
out=$(cd "$W/proj" && TOOL_SANDBOX_CONFIG="$W/calls.conf" bash "$PROJ/agent-sandbox" \
  --config="$W/empty.conf" --cwd="$W/proj" -- sh -c '
    echo x > '"$W/callrw"'/f && echo rw-writable || echo rw-ro
    cat '"$W/callro"'' 2>/dev/null)
chk "rw из конфига вызовов пишется" "rw-writable" "$out"
chk "ro из конфига вызовов читается" "call-ro" "$out"
out=$(cd "$W/proj" && TOOL_SANDBOX_CONFIG="$W/calls.conf" bash "$PROJ/agent-sandbox" \
  --config="$W/empty.conf" --no-calls-config --cwd="$W/proj" -- sh -c \
  'echo x > '"$W/callrw"'/g && echo writable || echo ro' 2>/dev/null)
chk "--no-calls-config: rw из конфига вызовов не пишется" "ro" "$out"
printf 'calls_config = 0\n' > "$W/nocalls.conf"
out=$(cd "$W/proj" && TOOL_SANDBOX_CONFIG="$W/calls.conf" bash "$PROJ/agent-sandbox" \
  --config="$W/nocalls.conf" --cwd="$W/proj" -- sh -c \
  'echo x > '"$W/callrw"'/g && echo writable || echo ro' 2>/dev/null)
chk "calls_config = 0: rw из конфига вызовов не пишется" "ro" "$out"
printf 'rw = %s/nonexistent\n' "$W" > "$W/badcalls.conf"
err=$(cd "$W/proj" && TOOL_SANDBOX_CONFIG="$W/badcalls.conf" bash "$PROJ/agent-sandbox" \
  --config="$W/empty.conf" --cwd="$W/proj" -- true 2>&1 >/dev/null)
chk "отсутствующий rw из конфига вызовов предупреждает" "call config rw path missing" "$err"

echo "--- 9. symlink ДО бандов: bind через симлинк ---"
# Сценарий: symlink = TARGET LINK, и какой-то rw-банд (или cwd)
# проходит через LINK/subdir.  Цель симлинка должна быть примонтирована
# ДО этого банда, иначе bwrap не сможет создать mount point сквозь
# симлинк (см. commit b863dd2^~1 → b863dd2).
mkdir -p "$W/sl-target/sub"
echo "sl-data" > "$W/sl-target/sub/data"
cat > "$W/sl-before.conf" <<EOF
ro = $W/sl-target
symlink = $W/sl-target $W/sl-link
rw = $W/sl-target/sub
EOF
# cwd не через симлинк — тестируем bind rw-пути через симлинк
out=$(bash "$PROJ/agent-sandbox" --config="$W/sl-before.conf" \
  --cwd="$W/proj" -- /bin/sh -c '
    cat "'"$W/sl-link"'/sub/data"
    echo > "'"$W/sl-link"'/sub/probe" && echo writable || echo ro
    rm -f "'"$W/sl-link"'/sub/probe"
  ' 2>/dev/null)
chk "данные через симлинк читаются" "sl-data" "$out"
chk "запись через симлинк работает" "writable" "$out"

# CWD через симлинк (как в оригинальном баге)
# На хосте: $W/sl-real/sub — реальная директория,
#           $W/sl-host-link -> $W/sl-real — симлинк на хосте
# В конфиге: ro = $W/sl-real, symlink = $W/sl-real /inner-link
# CWD = $W/sl-host-link/sub (существует на хосте через симлинк)
mkdir -p "$W/sl-real/sub"
echo "cwd-data" > "$W/sl-real/sub/data"
ln -sfn "$W/sl-real" "$W/sl-host-link" 2>/dev/null || true
cat > "$W/sl-cwd.conf" <<EOF
ro = $W/sl-real
symlink = $W/sl-real /inner-link
EOF
out=$(cd "$W/sl-host-link/sub" && bash "$PROJ/agent-sandbox" \
  --config="$W/sl-cwd.conf" \
  --cwd="$W/sl-host-link/sub" -- /bin/sh -c '
    pwd
    cat data
    touch probe 2>/dev/null && echo writable || echo ro
    rm -f probe
  ' 2>/dev/null)
chk "cwd через симлинк: данные" "cwd-data" "$out"
chk "cwd через симлинк: запись" "writable" "$out"
# pwd внутри покажет реальный путь (через симлинк наружу, но bwrap
# разрешил его в /inner-link/sub — или $W/sl-real/sub — в зависимости
# от того, как chdir обработал симлинк).
out2=$(cd "$W/sl-host-link/sub" && bash "$PROJ/agent-sandbox" \
  --config="$W/sl-cwd.conf" \
  --cwd="$W/sl-host-link/sub" -- /bin/sh -c 'pwd' 2>/dev/null)
chk "cwd через симлинк: pwd не пуст" "sub" "$out2"

echo "--- 10. --swap-max: TOOL_SANDBOX_AGENT_CG установлен ---"
# Проверяем, что agent-sandbox нашёл свою cgroup и экспортировал TOOL_SANDBOX_AGENT_CG.
# Саму запись memory.swap.max изнутри sandbox'а (user namespace) проверить нельзя,
# т.к. cgroup fs read-only; на хосте (через systemd-run) запись работает.
out=$(cd "$W/proj" && run "$W/agent.conf" '
  if [ -n "$TOOL_SANDBOX_AGENT_CG" ]; then
    if [ -f "/sys/fs/cgroup${TOOL_SANDBOX_AGENT_CG}/memory.swap.max" ]; then
      echo "cg-ok"
    else
      echo "no-swapmax-file"
    fi
  else
    echo "no-agent-cg"
  fi
' --swap-max=512M 2>/dev/null)
chk "TOOL_SANDBOX_AGENT_CG + memory.swap.max" "cg-ok" "$out"

echo "--- 11. --swap-max=0: TOOL_SANDBOX_AGENT_CG установлен ---"
out=$(cd "$W/proj" && run "$W/agent.conf" '
  if [ -n "$TOOL_SANDBOX_AGENT_CG" ]; then
    echo "cg-set"
  else
    echo "no-agent-cg"
  fi
' --swap-max=0 2>/dev/null)
chk "TOOL_SANDBOX_AGENT_CG exists" "cg-set" "$out"

echo "--- 12. swap_max из конфига: TOOL_SANDBOX_AGENT_CG установлен ---"
cat > "$W/swap.cfg" <<EOF
ro = $W/ro
rw = $W/rw
swap_max = 256M
EOF
out=$(cd "$W/proj" && bash "$PROJ/agent-sandbox" --config="$W/swap.cfg" --cwd="$W/proj" -- sh -c '
  if [ -n "$TOOL_SANDBOX_AGENT_CG" ]; then
    echo "cg-set"
  else
    echo "no-agent-cg"
  fi
' 2>/dev/null)
chk "TOOL_SANDBOX_AGENT_CG from config" "cg-set" "$out"

echo
if [[ $fail -eq 0 ]]; then echo "ALL OK"; else echo "FAILURES"; fi
exit $fail
