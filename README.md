# tool-sandbox — Two-tier sandbox for LLM tool call isolation

## Overview

`tool-sandbox` is a lightweight sandbox system that isolates LLM tool-calling
processes (shell commands spawned by AI coding agents such as opencode, qwen-code,
and deepseek-harness) into separate cgroup + namespace environments.

Each tool call runs inside a **bubblewrap** container with PID, IPC, UTS, and
(optionally) network namespace isolation, bound to its own **cgroup v2 leaf** with
explicit resource limits, and cleaned up automatically on exit.

## Architecture: Two-tier resource model

```
LLM wrapper (opencode / qwen / dsh)
  └─ systemd-run --scope -p MemoryMax=2G -p CPUQuota=200%
       ├─ daemon process (HTTP + LLM API calls only)
       ├─ ACP workspace bridge (if applicable)
       └─ spawns tool call → sandbox-shell → tool-sandbox
                                        │
                                        ▼
                               bwrap + leaf cgroup (ts-xxxxx)
                               under pool/ ← 16 GB, 6 cores, 4096 PIDs
```

**Tier 1 — Wrapper limits** (systemd scope, per-service):
- RAM: 2 GB (`MemoryMax`)
- CPU: 2 cores (`CPUQuota=200%`)
- Applies to: daemon process, its children (except tool calls)

**Tier 2 — Tool call pool** (persistent cgroup, shared across all wrappers):
- RAM: 16 GB (`memory.max = 17179869184`)
- CPU: 6 cores (`cpu.max = 600000 100000`)
- PIDs: 4096 (`pids.max`)
- Applies to: every sandboxed tool call via its per-call leaf cgroup

Each tool call gets its own **leaf cgroup** under `pool/` with explicit limits
copied from the pool (or overridden via `--mem`, `--pids`, `--cpu`).  When the
tool call finishes, the leaf is removed automatically.

## The critical cgroup v2 constraint

### Q: Why is `tool-sandbox/pool/` placed *outside* `app.slice/`?

In **cgroup v2**, the effective resource limit for a process is the
**minimum** of `memory.max` (or `pids.max`, `cpu.max`) along the entire
ancestor chain:

```
effective_limit = min(self, parent, grandparent, …)
```

A child cgroup **cannot** raise a limit set by a parent — it can only
tighten it.  This is a deliberate kernel design.

If `pool/` were inside the systemd scope:

```
app.slice/run-PID.scope  (MemoryMax = 2G)
  └── pool/               (memory.max = 16G)   ← useless!
       └── ts-xxxxx/      (memory.max = 16G)
```

…the effective limit for `ts-xxxxx` would be `min(16G, 2G) = 2G`. Tool calls
would still be trapped by the wrapper's 2 GB limit and OOM would kill the
daemon together with the tool call.

#### Empirical proof

The constraint was verified experimentally.  Setup:

```
cgtest-parent (memory.max = 1G)
└── cgtest-child (memory.max = 4G)     ← written successfully, but has no effect
```

Ran `stress-ng --vm 1 --vm-bytes 1500M --vm-keep` inside `cgtest-child`
(process confirmed there via `/proc/PID/cgroup`):

| Metric | Value | Interpretation |
|---|---|---|
| `memory.current parent` | 888 MB | Memory charged at parent (includes descendants) |
| `memory.current child` | 890 MB | Visible at child too |
| `memory.events parent: oom` | 17 | OOM fired **in parent** |
| `memory.events parent: oom_kill` | 17 | 17 kill cycles from parent |
| `memory.events child: oom` | **0** | Child never hit its own 4G limit |
| `memory.events child: oom_kill` | 239 | Child's processes killed by parent OOM |

The kernel accepted `memory.max = 4294967296` in the child (no EINVAL),
but the effective limit was `min(4G, 1G) = 1G`.  Processes were killed
before child's limit ever mattered.

### The solution: sibling hierarchy

```
user@1000.service                    (no limit)
├── app.slice/
│   └── run-PID.scope               (2G)  ← daemon + ACP bridges
│
└── tool-sandbox/                    (no limit — MUST stay unlimited)
    └── pool/                        (16G, 6 cores) ← all tool calls
        └── ts-xxxxx/                (copied from pool) ← one tool call
```

`tool-sandbox/` is a **sibling** of `app.slice/`, not a child.  When the
subshell writes `$BASHPID` into `ts-xxxxx/cgroup.procs`, the process
**leaves** the systemd scope entirely.  Its effective limit becomes
`min(16G, pool_limit, …)` but **not** the scope's 2G.

Tool calls are thus fully isolated from the wrapper's resource pressure.

### The two corollaries that bite

Because the rule is symmetric, it works *against* you in two ways:

1. **Any limit on an ancestor of `pool/` caps every tool call**, and no leaf
   setting can undo it.  The base node `tool-sandbox/` must stay unlimited.
2. **`cpu.max` is `"<quota> <period>"` in microseconds**, so `N` cores is
   `N*100000 100000`.  `60000 100000` is **0.6 cores**, not 6 — a silent
   10× slowdown.  (`memory.max` and `pids.max` are plain values; only
   `cpu.max` has this unit trap.)

Both of these have actually happened here; see *Incident: 20% of one core*.

## Incident: "compilers use 20% of one core" (2026-11-28)

Symptom: several parallel compilers launched via tool calls consumed ~0.2 CPU
total instead of the 6-core pool budget.

Inspection of the ancestor chain found junk left behind by earlier ad-hoc
experiments on the base node (nothing ever reset it):

| Node | `cpu.max` | `memory.max` | `pids.max` | Meaning |
|---|---|---|---|---|
| `tool-sandbox/` | `20000 100000` | `4294967296` | `64` | **0.2 cores**, 4 GiB, 64 PIDs for the whole hierarchy |
| `tool-sandbox/pool/` | `60000 100000` | `17179869184` | `4096` | intended 6 cores, actually **0.6** |

`tool-sandbox/<base>/cpu.stat` confirmed it: `nr_throttled = 33227` of `34018`
periods (97.7%), `throttled_usec = 7844 s` against `usage_usec = 668 s`.

Aggregate throughput measured from the host (`d usage_usec / d wall` over a 5 s
window while `stress-ng` ran inside sandbox leaves):

| Config | 1 leaf × 6 workers | 4 leaves × 2 workers | base throttled periods / 50 |
|---|---|---|---|
| Before (`base=20000`, `pool=60000`) | **0.17 cores** | **0.18 cores** | 50 |
| After (`base=max`, `pool=600000`) | **5.41 cores** | **4.80 cores** | 0 |

Per-call quota scaling after the fix (same method):

| `--cpu` | effective | measured |
|---|---|---|
| *(inherited pool)* | 6 cores | 5.41 |
| `--cpu=2` | 2 cores | 1.99 |
| `--cpu=250%` | 2.5 cores | 1.50 (see note) |
| `--cpu="400000 100000"` | 4 cores | 3.99 |

Note: the `150%` row measured 1.50 because that run requested 150%, not 250%;
`--cpu=250%` resolves to `250000 100000` (verified via `OMP_NUM_THREADS=3`).

### Preventing a recurrence

- `tool-sandbox-init` now **clears every limit on the base node** each time it
  runs (`cpu.max`, `memory.max`, `memory.high`, `memory.low`, `pids.max`,
  `cpuset.*`), and derives pool `cpu.max` from a core count (`POOL_CORES=6`),
  so the ×100000 arithmetic lives in one place.
- `tool-sandbox` runs the same check before creating any leaf
  (`repair_ancestors`), printing `repaired stray ancestor limit …` to stderr.
  Disable with `TOOL_SANDBOX_NO_ANCESTOR_REPAIR=1`.  Limits *above*
  `user@1000.service` are only reported, never touched.
- Diagnose anytime:

  ```bash
  for c in /sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service{,/tool-sandbox{,/pool}}; do
    printf '%-70s cpu.max=%s\n' "${c#/sys/fs/cgroup}" "$(cat $c/cpu.max 2>/dev/null)"
  done
  # and look at throttling:
  grep -E 'nr_periods|nr_throttled|throttled_usec' .../tool-sandbox/cpu.stat
  ```

  `nr_throttled` close to `nr_periods` on an *ancestor* means you are capped
  above the leaves.

## CPU budget visibility inside the sandbox

`/sys/fs/cgroup` is not visible inside bwrap, so `nproc`, ninja's default job
count, OpenMP and `make -j$(nproc)` would assume all host CPUs (32 here) and
oversubscribe the quota.  `tool-sandbox` therefore exports:

```
OMP_NUM_THREADS = <cores granted to this leaf>     # pool value or --cpu
```

GNU coreutils `nproc` (≥ 9.x) honours `OMP_NUM_THREADS`, so `-j$(nproc)` and
OpenMP thread counts follow the cgroup budget.  Verified:

| Invocation | `OMP_NUM_THREADS` | `nproc` inside |
|---|---|---|
| default (pool = 6 cores) | 6 | 6 |
| `--cpu=2` | 2 | 2 |
| `--cpu=250%` | 3 | 3 |
| `--cpu=3 --env=OMP_NUM_THREADS=1` | 1 (explicit wins) | 1 |
| `SANDBOX_SHELL_NO_CPU_ENV=1` | unset | 32 (all host CPUs) |

If an agent still builds with `make -j1`, that is the agent's own command line,
not the sandbox: check the leaf (`cat pool/<leaf>/cgroup.procs`, then
`tr '\0' ' ' < /proc/PID/cmdline`).

## Files

| File | Purpose |
|---|---|
| `tool-sandbox` | Core script: creates per-call leaf cgroup, repairs stray ancestor limits, builds bwrap args, executes sandboxed command |
| `tool-sandbox-init` | One-time setup: creates hierarchy, sets pool limits, clears base limits, enables controllers |
| `tool-sandbox-init.service` | systemd user unit to run `tool-sandbox-init` at boot |
| `sandbox-shell` | Shell wrapper that translates `SHELL` env var into `tool-sandbox` invocations |
| `ts-exec.rs` | Single-file, zero-dependency Rust daemon: shared PID-ns per session (see below). Build: `bash build.sh` (nix dev shell, plain `rustc`, static) |
| `build.sh` / `ts-exec-dev.nix` | Build ts-exec (`nix develop -f ts-exec-dev.nix --command sh -c 'eval "$BUILD_CMD"'`); mirrors the binary to `/tmp/opencode/tsb/ts-exec` because `/mnt/data` is noexec |
| `tests/session-e2e.sh` | 11-step e2e matrix for `--session` mode |
| `start-opencode-web.sh` | Launch opencode with sandbox (sets `SHELL=sandbox-shell`, 2G scope) |
| `start-qwen.sh` | Launch qwen with sandbox |
| `start-dsh-web.sh` | Launch dsh with sandbox |
| `LICENSE` | GPL-3.0-or-later (full text) |
| `patches/qwen-code/` | Reference copies of downstream qwen-code patches (live versions in `~/nix/common_overlays`; see *Downstream patches*) |
| `patches/dsh/` | Reference copies of downstream deepseek-harness patches (same) |
| `README.md` | This file |

## Deployment on a new system

### Prerequisites

- **Linux** with **cgroup v2** (`cgroup_no_v1=all` on kernel cmdline, or
  `systemd.unified_cgroup_hierarchy=1`).
- **bubblewrap** (`bwrap`) — install via `nix shell nixpkgs#bubblewrap` or
  distribution package `bubblewrap`.
- **systemd --user** (`loginctl enable-linger $USER`).
- The user's UID must match the hardcoded `1000` in the cgroup paths (edit
  `tool-sandbox` and `tool-sandbox-init` if your UID differs).

### Quick start

```bash
# 1. Copy scripts to a noexec-free location
#    (/home/sss/bin is a separate btrfs subvolume without noexec)
mkdir -p ~/bin
cp tool-sandbox tool-sandbox-init sandbox-shell start-*.sh ~/bin/
chmod +x ~/bin/*

# 2. Install systemd user unit
mkdir -p ~/.config/systemd/user
cp tool-sandbox-init.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now tool-sandbox-init.service

# 3. Verify
systemctl --user status tool-sandbox-init.service
base=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox
cat "$base/pool/memory.max"   # 17179869184 (16G)
cat "$base/pool/cpu.max"      # 600000 100000 (6 cores)
cat "$base/cpu.max"           # max 100000    (unlimited!)

# 4. Launch a wrapper
SHELL=~/bin/sandbox-shell opencode serve    # or
SHELL=~/bin/sandbox-shell qwen serve        # or
SHELL=~/bin/sandbox-shell dsh web --no-open
```

### UID customisation

If your user UID is not `1000`, edit the `CGROUP_BASE` variable in both
`tool-sandbox` and `tool-sandbox-init`:

```bash
# Change
CGROUP_BASE="/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/tool-sandbox"
# To
CGROUP_BASE="/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox"
```

### Wrapper launch scripts

The `start-*.sh` scripts use `systemd-run --scope` to set wrapper-level
limits.  Adapt the resource values to your hardware:

```bash
exec systemd-run --scope --user \
  -E SHELL=/home/sss/bin/sandbox-shell \
  -E TOOL_SANDBOX_SESSION="qwen-$$-$RANDOM" \
  -p MemoryLow=128M \
  -p MemoryMax=2G \
  -p CPUQuota=200% \
  -p MemorySwapMax=0 \
  qwen serve "$@"
```

`TOOL_SANDBOX_SESSION` gives every tool call of that server instance a
shared PID namespace — see *Shared PID-ns sessions* below.

## Configuration

### Tool-call resource overrides

Set environment variables before launching the wrapper:

| Variable | Default | Description |
|---|---|---|
| `SANDBOX_SHELL_MEM` | pool value | Per-call memory limit (e.g. `4G`, `512M`) |
| `SANDBOX_SHELL_PIDS` | pool value | Per-call max PIDs (e.g. `256`) |
| `SANDBOX_SHELL_CPU` | pool value | Per-call CPU quota: `4` (cores), `250%`, or raw `"<quota> <period>"` µs (`200000 100000` = 2 cores) |
| `SANDBOX_SHELL_NO_CPU_ENV` | not set | Set to `1` to stop exporting `OMP_NUM_THREADS` into the sandbox |
| `SANDBOX_SHELL_NO_NET` | not set | Set to `1` to isolate network |
| `SANDBOX_SHELL_GPU` | not set | Set to `1` to bind `/dev/dri` |
| `SANDBOX_SHELL_DBUS` | not set | Set to `1` to bind D-Bus socket |
| `SANDBOX_SHELL_NO_X11` | not set | Set to `1` to disable X11 |
| `SANDBOX_SHELL_NO_AUDIO` | not set | Set to `1` to disable PulseAudio |
| `SANDBOX_SHELL_REAL` | bash | Shell binary used *inside* the sandbox |
| `SANDBOX_SHELL_RW` | empty | Colon-separated list of extra read-write paths |
| `SANDBOX_SHELL_NO_POOL` | not set | Set to `1` to bypass shared pool |
| `SANDBOX_SHELL_TS` | search `$PATH`, `~/bin` | Explicit path to the `tool-sandbox` script |
| `TOOL_SANDBOX_SESSION` | empty | Session name: run every call in a shared PID ns (same as `--session=`) |

### Configuration file

`~/.config/tool-sandbox/config` (override: `--config=PATH`,
`TOOL_SANDBOX_CONFIG=...`; empty env var disables). `key = value` lines,
`#`/`;` comments (inline after a space), paths expand `~` and `$VAR`
(trusted file — values go through shell expansion). CLI flags always win.

```ini
mem = 2G              # per-call memory cap (default: inherit pool)
mem_high = 1G         # memory.high
cpu = 2               # cores, or "150%", or raw "200000 100000"
pids = 256
ro = /usr/share/zoneinfo   # extra read-only binds (repeatable)
rw = $HOME/projects        # extra read-write binds (repeatable)
```

Missing `ro` paths are skipped silently; missing `rw` directories warn on
stderr. All user/cwd binds are emitted parent-first, so a read-only
whitelist entry *inside* the (rw) working directory stays read-only.
Tests: `tests/config-test.sh`.

### Pool limits

Edit `tool-sandbox-init` / its env (`POOL_MEM_BYTES`, `POOL_CORES`,
`POOL_PIDS`) and re-run — it is idempotent:

```bash
POOL_CORES=8 POOL_MEM_BYTES=$((32*1024**3)) bash ~/bin/tool-sandbox-init
```

Or write directly (remember: `cpu.max` is µs per 100 ms period):

```bash
cg=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox/pool
echo 34359738368 > "$cg/memory.max"              # 32G
echo '800000 100000' > "$cg/cpu.max"             # 8 cores
echo '80000 100000' > "$cg/cpu.max"              # 0.8 core  (!)
echo 8192 > "$cg/pids.max"                       # 8192 PIDs
```

## How tool call isolation works (step by step)

1. The LLM wrapper (opencode/qwen/dsh) reads `SHELL` → `sandbox-shell`
2. `sandbox-shell` parses env vars (`SANDBOX_SHELL_*`), builds `tool-sandbox` args
3. `tool-sandbox` clears stray limits on its own ancestors, then creates a leaf
   cgroup `pool/ts-$$-$RANDOM`
4. It copies `memory.max`, `pids.max`, `cpu.max` from pool into the leaf
5. It builds bwrap arguments (PID namespace, mounts, display forwarding, …) and
   exports `OMP_NUM_THREADS` matching the leaf's CPU quota
6. A subshell writes its `$BASHPID` into the leaf's `cgroup.procs` → process
   leaves the wrapper's systemd scope
7. The subshell `exec`s bwrap, which runs the real shell and the command
8. On exit, the `EXIT` trap removes the leaf cgroup (with `cgroup.kill` fallback)

## Shared PID-ns sessions (`ts-exec`)

Plain mode puts every tool call in its *own* PID namespace: `ps` shows only
that call, and dev servers (`vite`, test dbs, watchers) die with the call.
With a session, all calls of one wrapper instance are **born into one long
lived PID namespace**: `ps` is shared across calls, daemons survive between
them, while per-call mount/net/tmp isolation is fully kept (each call still
runs its own bwrap).

```bash
tool-sandbox --session=dev --cwd=$PWD -- ./server &      # dev server lives on
tool-sandbox --session=dev --cwd=$PWD -- ps -ef          # ...and is visible here
tool-sandbox --kill-session=dev                          # nuke the whole session
```

Usually you never pass the flag by hand: `start-*.sh` export
`TOOL_SANDBOX_SESSION` into the server scope and `tool-sandbox` picks it up
from the environment.

**Architecture.** A per-session `ts-exec master` (static, zero-dependency
Rust, next to `tool-sandbox`) owns the namespace:

1. `master` forks C1: `setsid` → `unshare(CLONE_NEWUSER)` → write own
   uid/gid maps (captured *before* unshare; must precede the PID ns clone —
   the kernel refuses maps once `pid_ns_for_children` differs) →
   `unshare(CLONE_NEWPID)` → `unshare(CLONE_NEWNS)` → `/` made `rprivate`.
2. C1 forks C2 (`serve`, ns init/pid 1), which mounts the session's `/proc`
   — bwrap needs `/proc/<pid>/ns/*` *inside* the ns to
   `--namespace=pid=…` into it — then serves `$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.sock`.
3. Each call: `tool-sandbox` execs `ts-exec run`, which connects, forks a
   `gate` **into** the ns (via serve, never `setns`), and the gate execs the
   usual bwrap (minus `--unshare-pid`/`--die-with-parent`) and `setsid`s
   it. Frame protocol: `TSX1|type|len|payload` + `SCM_RIGHTS` pidfd.
4. Teardown: kill the client's process group → `run` dies → `serve` sees EOF
   and pids the gate, which SIGKILLs the call's whole session group (proper
   `setsid` daemons escape, exactly like terminal semantics). `stop` (via
   the pidfile) kills master → `pdeathsig` chain wipes serve and every
   process in the ns. Master respawns `serve` if it crashes.

**Notes.**
- Inside the session, calls run as the ns root (uid 0 mapped); files they
  create on shared bind mounts still carry host uid 1000.
- `--unshare-user` remains for the *outer* call isolation; nested bwrap in
  session mode uses bwrap's as-root path (no nested userns).
- cgroup accounting is unchanged: each call still gets its leaf under
  `pool/`; the master lives in `pool/master-<name>` (outside any call's
  leaf, so call teardown never touches it).
- Debug: `TSX_DEBUG=1`, log at `sessions/<name>.log`.
- Rebuild: `bash build.sh` (uses `nix develop -f ts-exec-dev.nix`); a Nix
  build also lives inline in the desktop profile flake (`llm-tools` block of
  `~/nix/desktop1/ext/flake.nix`, `nix profile upgrade ext`). The wrapper
  finds the binary via `$TS_EXEC` → next to the script → `$PATH` → the
  `/tmp/opencode/tsb/ts-exec` dev mirror.

## Downstream patches (qwen-code, dsh)

The whole `SHELL=sandbox-shell` chain is pointless unless the agent actually
*runs its tool calls through `$SHELL`* — and both qwen-code and dsh hardcode
`bash`/`/bin/bash` in their shell executors.  These small downstream patches
make them honour `$SHELL`, so the wrapper (cgroup leaf + bwrap, and `ts-exec`
sessions) is picked up with no config change on the agent side.

The copies in `patches/` are **reference snapshots**; the ones actually
applied by the builds live in `~/nix/common_overlays` (`patches/qwen-code-*.patch`
and `patches/dsh-*.patch`, wired from `qwen-code.nix` / `deepseek-harness.nix`).
Edit there first, then sync the result back here so this repo keeps a
documented, versioned record of what the sandbox integration depends on.
Keep the file **names** identical on both sides: Nix adds a single-file path
literal to the store as `hash(content)-basename`, so a rename alone churns
the derivation hash (and the whole pnpm build) for nothing.

| Patch | Touches | Purpose |
|---|---|---|
| `qwen-code/qwen-code-shell-utils.patch` | `core/src/utils/shell-utils.ts` | `getShellConfiguration()` returns `$SHELL` → Shell tool runs under `sandbox-shell` |
| `qwen-code/qwen-code-runtime-shell.patch` | `core/src/sandbox/runtime-shell.ts` | Same for the internal sandbox path (bwrap/Landlock), which hardcoded `/bin/bash` |
| `qwen-code/qwen-code-web-shell-autorecap.patch` | `web-shell/client/App.tsx` | Unrelated to sandboxing: gates Web Shell auto-recap on `general.showSessionRecap` instead of the always-announced `session_recap` capability |
| `qwen-code/retry-forever.patch` | (api client) | **Not wired** anywhere — orphan from an older rev (rpm-limit retries), kept for reference |
| `dsh/dsh-bash-local.patch` | `shell/bash-local/src/index.ts` | `LocalBashExecutor` uses `$SHELL` instead of hardcoded `bash` |
| `dsh/dsh-bash-sandbox.patch` | `shell/bash-sandbox/src/index.ts` | `SandboxBashExecutor.confine()` passes `$SHELL` through the sandbox argv |

Regenerating after a version bump: unpack the new `src` (e.g. `nix-build -E
'...fetchFromGitHub...'`), try `patch -p1 --dry-run < <patch>`; on a rejected
hunk, redo the edit against the new source and regenerate with
`git diff -- <file> > <patch>` (paths must keep the `a/packages/...`
prefixes), update the copy under `~/nix/common_overlays/patches` in place,
then bump `version`/`hash`/`rev` in the overlay as usual.

## Troubleshooting

### Everything is crawling at a fraction of a core

Almost always a limit sitting on an *ancestor* of the leaves, or a `cpu.max`
unit mistake.  Check the chain and the throttling counters (see *Incident*
above), then `bash ~/bin/tool-sandbox-init` to reset the base node.

### OOM inside a tool call

Check which cgroup was killed:

```bash
dmesg | grep -i 'killed process'
dmesg | grep 'Memory cgroup out of memory'
```

The cgroup path tells you whether it was the wrapper scope (`app.slice/run-*`)
or a tool-call leaf (`pool/ts-*`).  If it was a tool-call leaf, increase
`SANDBOX_SHELL_MEM`.  If it was the wrapper scope, increase `MemoryMax` in
the start script.

### Fork failures (cgroup fork rejected)

```bash
dmesg | grep 'fork rejected'
```

Check `pids.current` in the pool cgroup **and `pids.max` on the base node** —
a leftover `pids.max` there caps all tool calls together.  Increase `pids.max`
or set a per-call `SANDBOX_SHELL_PIDS`.

### Cleanup failures

Old leaf cgroups that weren't removed indicate a bug or a forced kill
(`kill -9` of the sandbox).  Clean them up:

```bash
cg=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox/pool
for d in "$cg"/*; do
  if [[ -d "$d" ]] && [[ ! -s "$d/cgroup.procs" ]]; then
    rmdir "$d" 2>/dev/null || echo "Could not remove $d"
  fi
done
```

### Which cgroup am I in? / where did my processes go?

Read `cgroup.procs` of the leaf from the host:

```bash
cat .../tool-sandbox/pool/<name>/cgroup.procs | while read p; do
  printf '%s %s\n' "$p" "$(tr '\0' ' ' < /proc/$p/cmdline)"; done
```

Do **not** use `pgrep -f`: it matches the wrapper shell whose command line
contains the searched string, and inside bwrap `/proc/PID/cgroup` shows `/`.

## End-to-end verification (2026-11-28)

The two-tier isolation was verified empirically:

```bash
systemd-run --user --scope --quiet -p MemoryMax=1G -p MemorySwapMax=0 \
  bash /tmp/verify-final.sh
```

Where `verify-final.sh` runs `tool-sandbox --name=verify-final -- stress-ng
--vm-bytes 1400M --vm-keep --timeout 8`, and checks cgroup state from the
host side (via `/sys/fs/cgroup/.../tool-sandbox/pool/verify-final/`).

Results:

| Metric | Wrapper (`app.slice/run-*.scope`) | Leaf (`tool-sandbox/pool/verify-final`) |
|---|---|---|
| `memory.max` | 1 GB | 16 GB |
| `memory.peak` | **10 MB** | **1407 MB** |
| `oom_kill` | **0** | 0 |

All 5 processes (`bwrap`, `stress-ng`, `stress-ng-vm` workers) were inside
the leaf cgroup on the host side (`/proc/PID/cgroup`).  Sandbox exited 0
despite allocating 1.4× the wrapper's memory limit.  CPU-side verification is
in *Incident: compilers use 20% of one core*.

## License

GPL-3.0-or-later — see [`LICENSE`](LICENSE); every source file carries the
matching `SPDX-License-Identifier` header.

Exception: the `patches/` directory holds reference snapshots of downstream
patches derived from upstream projects, which stay under their own licenses —
qwen-code is Apache-2.0, deepseek-harness is MIT.  They are reproduced here
for documentation only; the canonical copies live in `~/nix/common_overlays`.

## Author

Created for LLM tool-call isolation on NixOS.

**Everything in this repository — this README, the shell scripts, `ts-exec.rs`,
tests and the reference patch copies — was generated entirely by Qwen and
DeepSeek models** (via the author's agent harness); no line was written by
hand.
