#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors
#
# Start dsh web with THREE tiers of confinement:
#   Wrapper:  2GB memory, 2 CPU cores
#   Agent:    filesystem whitelist — $HOME is a tmpfs, cwd rw, profile ro/rw
#             (agent-sandbox)
#   Calls:    shared pool 16GB, 6 cores; each call a pid ns + cgroup leaf,
#             inheriting the agent's filesystem (sandbox-shell → tool-sandbox)
#
# TOOL_SANDBOX_SESSION: every tool call of THIS server instance runs inside
# one shared pid namespace (dev servers survive between calls, shared `ps`).
# Tear down: tool-sandbox --kill-session=<that name>
#
# The write zone comes from ~/.config/tool-sandbox/agent-dsh.conf (copy
# profiles/agent-dsh.conf there); projects under ~/git are writable, the rest
# of $HOME is not even visible.
_self="$(dirname "$(readlink -f "$0")")"
# sandbox-shell/agent-sandbox: preferred is the installed copy in ~/bin — a
# git tree can sit on a noexec mount.  Fallback: the sibling next to this
# script (source-only checkout).
_sb="$HOME/bin/sandbox-shell"; [ -x "$_sb" ] || _sb="$_self/sandbox-shell"
_as="$HOME/bin/agent-sandbox"; [ -x "$_as" ] || _as="$_self/agent-sandbox"
_ac="$HOME/.config/tool-sandbox/agent-dsh.conf"
SESS="dsh-$$-$RANDOM"
exec systemd-run --scope --user \
  -E TRUSTPOINT_API_KEY=sk-AA4hE1tVjSfp7ZfaBNbnPg \
  -E LLM_SMAKE_API_KEY=sk-hNau_A0OwHtS6p-DdcIwYg \
  -E SHELL="$_sb" \
  -E TOOL_SANDBOX_SESSION="$SESS" \
  -E TOOL_SANDBOX_AGENT_CONFIG="$_ac" \
  -p MemoryLow=128M \
  -p MemoryMax=2G \
  -p CPUQuota=200% \
  -p MemorySwapMax=0 \
  "$_as" dsh web --no-open "$@"
