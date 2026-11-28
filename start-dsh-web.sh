#!/bin/sh
# Start dsh web with TWO-TIER resource limits:
#   Wrapper: 2GB memory, 2 CPU cores
#   Tool calls: shared pool 16GB, 6 cores
exec systemd-run --scope --user \
  -E TRUSTPOINT_API_KEY=sk-AA4hE1tVjSfp7ZfaBNbnPg \
  -E LLM_SMAKE_API_KEY=sk-hNau_A0OwHtS6p-DdcIwYg \
  -E SHELL=/home/sss/bin/sandbox-shell \
  -p MemoryLow=128M \
  -p MemoryMax=2G \
  -p CPUQuota=200% \
  -p MemorySwapMax=0 \
  dsh web --no-open "$@"
