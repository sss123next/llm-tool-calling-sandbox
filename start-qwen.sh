#!/bin/sh
# Start qwen server with TWO-TIER resource limits:
#   Wrapper: 2GB memory, 2 CPU cores
#   Tool calls: shared pool 16GB, 6 cores
exec systemd-run --scope --user \
  -E SHELL=/home/sss/bin/sandbox-shell \
  -p MemoryLow=128M \
  -p MemoryMax=4G \
  -p CPUQuota=150% \
  -p MemorySwapMax=0 \
  qwen serve "$@"
