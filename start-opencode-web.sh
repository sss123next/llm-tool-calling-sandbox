#!/bin/sh
# Start opencode server with TWO-TIER resource limits:
#   Wrapper: 2GB memory, 2 CPU cores (tight — only HTTP + LLM API calls)
#   Tool calls: shared pool 16GB, 6 cores (via sandbox-shell → tool-sandbox/pool/)
exec systemd-run --scope --user \
  -E MAX_TIMEOUT_RETRIES=65536 \
  -E SHELL=/home/sss/bin/sandbox-shell \
  -p MemoryLow=128M \
  -p MemoryMax=2G \
  -p CPUQuota=200% \
  -p MemorySwapMax=0 \
  opencode serve "$@"
