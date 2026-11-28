#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# Start qwen server with TWO-TIER resource limits:
#   Wrapper: 4GB memory, 1.5 CPU cores
#   Tool calls: shared pool 16GB, 6 cores (via sandbox-shell → tool-sandbox/pool/)
#
# TOOL_SANDBOX_SESSION: every tool call of THIS server instance runs inside
# one shared pid namespace (dev servers survive between calls, shared `ps`).
# Tear down: tool-sandbox --kill-session=<that name>
SESS="qwen-$$-$RANDOM"
exec systemd-run --scope --user \
  -E SHELL=/home/sss/bin/sandbox-shell \
  -E TOOL_SANDBOX_SESSION="$SESS" \
  -p MemoryLow=128M \
  -p MemoryMax=4G \
  -p CPUQuota=150% \
  -p MemorySwapMax=0 \
  qwen serve "$@"
