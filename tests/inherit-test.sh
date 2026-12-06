#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# tool-sandbox --inherit: один mount-ns на демона и его вызовы
#
# A call running inside agent-sandbox must see the daemon's filesystem as it
# is (project, /tmp, even paths no whitelist mentions) and still get what a
# call is for: its own pid namespace and its own leaf cgroup.
#
# The cgroup subtree is a plain directory here, so the whole script stays
# host-independent (no root, no systemd, no cgroupfs):
#   bash tests/inherit-test.sh
set -uo pipefail

PROJ=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
fail=0
ok(){  echo "  OK   $1"; }
bad(){ echo "  FAIL $1${2:+: $2}"; fail=1; }
chk(){ local name=$1 want=$2 got=$3
  [[ "$got" == *"$want"* ]] && ok "$name" || bad "$name" "wanted '$want', got '$got'"; }

W=$(mktemp -d "${TMPDIR:-/tmp}/inherit-test.XXXXXX")
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/cg/pool" "$W/outside"
for f in memory.max pids.max; do echo max > "$W/cg/pool/$f"; done
echo 'max 100000' > "$W/cg/pool/cpu.max"
echo outside-marker > "$W/outside/marker.txt"
echo host-tmp-marker > "$W/host-tmp-marker.txt"
mkdir -p "$W/proj"
cd "$W/proj" || exit 1

# hermetic: no session/config/env leaking in from the caller's agent
run(){ env -u TOOL_SANDBOX_SESSION -u TOOL_SANDBOX_CONFIG -u TOOL_SANDBOX_INHERIT \
  CGROUP_BASE="$W/cg" TOOL_SANDBOX_NO_ANCESTOR_REPAIR=1 \
  bash "$PROJ/tool-sandbox" "$@" 2>/dev/null; }

echo "--- 1. ФС унаследована, ничего не перемонтировано ---"
out=$(run --inherit --name=it-inherit-$$ -- sh -c '
  cat '"$W/outside/marker.txt"' && echo outside-visible
  cat '"$W/host-tmp-marker.txt"' && echo noncwd-visible')
chk "путь вне whitelist виден" "outside-visible" "$out"
chk "файл рядом с cwd виден" "noncwd-visible" "$out"

echo "--- 2. /tmp — это /tmp вызывающего ---"
_tmpf="/tmp/inherit-test.$$.txt"
out=$(run --inherit --name=it-tmp-$$ -- sh -c "echo from-call > '$_tmpf'; cat '$_tmpf'")
chk "файл из вызова читается" "from-call" "$out"
[[ -f "$_tmpf" ]] && ok "/tmp общий с хостом" || bad "/tmp общий с хостом"
rm -f "$_tmpf"

echo "--- 3. у вызова свой pid-ns ---"
out=$(run --inherit --name=it-pid-$$ -- sh -c 'readlink /proc/self/ns/pid')
callns=$out
hostns=$(readlink /proc/self/ns/pid)
[[ -n "$callns" && "$callns" != "$hostns" ]] && ok "pid-ns отличается" \
  || bad "pid-ns отличается" "$callns == $hostns"

echo "--- 4. leaf cgroup создан и убран ---"
out=$(run --inherit --name=it-leaf-$$ -- sh -c 'readlink /proc/self/ns/pid >/dev/null && echo ran')
chk "команда выполнилась" "ran" "$out"
[[ -e "$W/cg/pool/it-leaf-$$" ]] && bad "leaf убран после выхода" "остался" \
  || ok "leaf убран после выхода"

echo "--- 5. обычный (не inherit) вызов по-прежнему строит whitelist ---"
out=$(run --name=it-full-$$ -- sh -c 'test -e '"$W/outside"' && echo visible || echo hidden')
chk "вне whitelist не виден" "hidden" "$out"

echo "--- 6. inherit = 1 в конфиге ---"
cat > "$W/cfg" <<EOF
inherit = 1
EOF
out=$(env -u TOOL_SANDBOX_SESSION CGROUP_BASE="$W/cg" TOOL_SANDBOX_NO_ANCESTOR_REPAIR=1 \
  bash "$PROJ/tool-sandbox" --config="$W/cfg" --name=it-cfg-$$ -- sh -c '
    test -e '"$W/outside"' && echo visible || echo hidden' 2>/dev/null)
chk "ключ inherit включает режим" "visible" "$out"

echo
if [[ $fail -eq 0 ]]; then echo "ALL OK"; else echo "FAILURES"; fi
exit $fail
