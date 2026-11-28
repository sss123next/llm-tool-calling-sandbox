#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# Build ts-exec (static) and mirror it to an exec-capable location.
# (/mnt/data is mounted noexec, so binaries cannot run from this dir.)
set -e
cd "$(dirname "$(readlink -f "$0")")"
OUT=/tmp/opencode/tsb
mkdir -p "$OUT"
_before=$(stat -c%Y ts-exec 2>/dev/null || echo 0)
if nix develop -f ts-exec-dev.nix --command sh -c 'eval "$BUILD_CMD"' >/tmp/tsb-build.log 2>&1; then
  rm -f /tmp/tsb-build.log
else
  grep -E '^error' -A8 /tmp/tsb-build.log | head -40
  echo "BUILD FAILED (rustc)"; exit 1
fi
_after=$(stat -c%Y ts-exec 2>/dev/null || echo 0)
if [[ "$_after" != "$_before" ]] && file ts-exec | grep -q static-pie; then
  cp -f ts-exec "$OUT/ts-exec"
  echo "BUILD OK -> $OUT/ts-exec ($(stat -c%s ts-exec) bytes, static-pie)"
else
  echo "BUILD FAILED"; exit 1
fi
