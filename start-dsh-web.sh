#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# Start dsh web with TWO-TIER resource limits:
#   Wrapper: 2GB memory, 2 CPU cores
#   Tool calls: shared pool 16GB, 6 cores (via sandbox-shell → tool-sandbox/pool/)
#
# TOOL_SANDBOX_SESSION: every tool call of THIS server instance runs inside
# one shared pid namespace (dev servers survive between calls, shared `ps`).
# Tear down: tool-sandbox --kill-session=<that name>
SESS="dsh-$$-$RANDOM"
exec systemd-run --scope --user \
  -E TRUSTPOINT_API_KEY=sk-AA4hE1tVjSfp7ZfaBNbnPg \
  -E LLM_SMAKE_API_KEY=sk-hNau_A0OwHtS6p-DdcIwYg \
  -E SHELL=/home/sss/bin/sandbox-shell \
  -E TOOL_SANDBOX_SESSION="$SESS" \
  -p MemoryLow=128M \
  -p MemoryMax=2G \
  -p CPUQuota=200% \
  -p MemorySwapMax=0 \
  dsh web --no-open "$@"
