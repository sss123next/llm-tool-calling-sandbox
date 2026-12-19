# tool-sandbox — Layered sandbox for LLM tool call isolation

**English** · [Русский](README.ru.md) · [中文](README.zh.md)

## Overview

`tool-sandbox` is a lightweight sandbox system that isolates LLM tool-calling
processes (shell commands spawned by AI coding agents such as opencode,
qwen-code, and deepseek-harness) into separate cgroup + namespace environments.

Each tool call runs inside a **bubblewrap** container with PID, IPC, UTS, and
(optionally) network namespace isolation, bound to its own **cgroup v2 leaf**
with explicit resource limits, and cleaned up automatically on exit.  An
optional **shared PID namespace per session** (`ts-exec`) lets dev servers and
watchers survive across tool calls while keeping per-call isolation.

An optional third layer, **`agent-sandbox`**, puts the agent *daemon* itself
behind the same filesystem whitelist (real `$HOME` replaced by a tmpfs, the
project mounted read-write, configs read-only), and tool calls then **inherit**
that filesystem instead of building their own — so the agent's built-in
read/write tools and its shell calls finally see byte-for-byte the same files,
`/tmp` included.  See *Tier 0 — the agent itself*.

## Why this, when the agent already ships a sandbox?

Built-in sandboxes (qwen-code's bwrap/Landlock path, dsh's
`SandboxBashExecutor`) isolate *the command* within whatever bounds their
authors thought of. They do not solve the resource layer or the blast radius:
neither bwrap nor Landlock caps resources at all, and a process running inside
them lives in *your* user session exactly as it would unsandboxed. Five things
this adds on top:

**1. Protect the user from the LLM.** A tool call runs under your uid; outside
a namespace, a prompted `pkill -f node`, `kill -9 -1` or fork bomb reaches your
entire session — browser, ssh, desktop. Every call gets a private PID namespace
(`--unshare-pid` + a fresh `/proc`), so there is nothing to kill beyond it.
Filesystem-wise, only the cwd and explicitly passed rw binds are writable,
system paths are ro-bind, and anything not mounted simply does not exist
inside. `pids.max` cuts off fork bombs. A built-in sandbox covers exactly the
cases its author thought of — and only inside the call.

**2. Protect the agent (daemon) from its own tool call.** A runaway
`cargo build` eats all the RAM, and the kernel OOM-killer picks its victim by
global oom_score — very often the fattest process around, i.e. the agent's own
daemon, mid-session. Limiting the daemon by hand (`MemoryMax=2G` on its systemd
scope) makes it worse: cgroup v2 inheritance pushes that limit onto every tool
call (see *The cgroup v2 constraint*). The two-tier model fixes exactly this:
the daemon sits in its scope, calls live in leaves under `pool/` (a sibling of
`app.slice/`), and an OOM inside a leaf kills only that leaf's processes — the
daemon and neighbouring calls are untouched.

**3. Protect the system from everyone at once.** `pool/` is a single
cross-agent budget: however many wrappers you start, all tool calls together
stay under 16 GB / 6 cores / 4096 PIDs — the desktop, login and the rest keep
their headroom. Built-in sandboxes do not cap resources in principle, and each
agent lives on its own ledger: start three agents and nobody counts the "×3
budget".

**4. Leave nothing behind after a call.** `--die-with-parent`, the cleanup
handler (kills leftovers in the leaf and removes its cgroup), `--kill-session`
for sessions. Without this, `nohup npm run dev &` becomes an immortal orphan
under your uid that you then hunt across the whole system.

**5. Configure one thing instead of one thing per agent.** Each built-in
sandbox speaks its own dialect: qwen-code reads `tools.sandbox` out of
`settings.json`, dsh configures its `SandboxBashExecutor` on the Java side, an
agent that ships no sandbox at all has nothing to configure — so N agents means
N schemas to learn, keep in sync by hand and re-learn after every upstream
rewrite. The hook used here is the one every program already honours: `SHELL`.
Export `SHELL=sandbox-shell` and the agent — any of them, sandboxed or not —
sends every tool call through one wrapper, reading one config file, into one
pool; that file is re-read on every call, so an edit applies to the next call
with no restart. Differences between agents become per-agent config *files*
(`TOOL_SANDBOX_CONFIG=…`), not per-agent patches, and the same shell outside an
agent (`make` in a script, a terminal you opened yourself) is covered by the
same setup. The agent's own confinement is switched off rather than stacked: two
bwrap layers do not compose without privileges.

Plus a small but sore point: built-in sandboxes usually do not work on NixOS
due to a hardcoded `/bin/bash` (see *Downstream patches*), and `nproc` lies
inside them — hence `make -j64` against a 6-core quota (fixed by exporting
`OMP_NUM_THREADS`).

| Whose hide we save | Threat | Mechanism |
|---|---|---|
| your session | `pkill -f`, `kill -9 -1`, ptrace | private PID namespace, fresh `/proc` |
| your files | `rm -rf ~`, writes outside the repo | only cwd + rw binds writable, system ro |
| your login | fork bomb | `pids.max` on leaf and pool |
| the agent daemon | OOM from a tool call | two tiers: an OOM dies inside its own leaf |
| the desktop/system | all of the above, summed | one pool budget (RAM/CPU/PIDs) |
| hygiene | orphans: dev servers, watchers | `--die-with-parent`, cleanup, `--kill-session` |
| your config | a sandbox dialect per agent, each drifting | one hook (`SHELL=sandbox-shell`), one config file, per-agent variants via `TOOL_SANDBOX_CONFIG` |

## Architecture: Two-tier resource model

```
LLM wrapper (opencode / qwen / dsh)
  └─ systemd-run --scope -p MemoryMax=2G -p CPUQuota=200%
       └─ agent-sandbox  (mount ns: $HOME=tmpfs, cwd rw, profile ro/rw)
            ├─ daemon process (HTTP + LLM API calls, built-in file tools)
            ├─ ACP workspace bridge (if applicable)
            └─ spawns tool call → sandbox-shell → tool-sandbox --inherit
                                                 │
                                                 ▼
                                        bwrap + leaf cgroup (ts-xxxxx)
                                        under pool/ ← 16 GB, 6 cores, 4096 PIDs
```

**Tier 1 — Wrapper limits** (systemd scope, per-service): the daemon itself
gets modest limits (e.g. 2 GB RAM, 2 cores).  These must never apply to tool
calls.

**Tier 2 — Tool call pool** (persistent cgroup, shared across all wrappers):
`pool/` carries the real budget (default 16 GB / 6 cores / 4096 PIDs).  Each
tool call gets its own **leaf cgroup** under `pool/` with explicit limits
copied from the pool (or overridden), and the leaf is removed on exit.

### The cgroup v2 constraint (why `pool/` is a sibling of `app.slice/`)

In cgroup v2 the effective limit for a process is the **minimum** along the
whole ancestor chain — a child can only tighten a limit, never raise it
(verified experimentally with `stress-ng`: a `memory.max=4G` child inside a
`memory.max=1G` parent gets OOM-killed by the *parent* at 1G).  Therefore:

```
user@1000.service                    (no limit)
├── app.slice/
│   └── run-PID.scope               (2G)  ← daemon only
│
└── tool-sandbox/                    (no limit — MUST stay unlimited)
    └── pool/                        (16G, 6 cores) ← all tool calls
        └── ts-xxxxx/                (copied from pool) ← one tool call
```

`tool-sandbox/` is a **sibling** of `app.slice/`.  When the call's subshell
writes its `$BASHPID` into `ts-xxxxx/cgroup.procs`, the process leaves the
systemd scope entirely, so the wrapper's 2G no longer caps it.

Two corollaries to remember:

1. **Any limit on an ancestor of `pool/` silently caps every tool call** —
   the base node must stay unlimited (the tools self-repair this, see
   *Common problems*).
2. **`cpu.max` is `"<quota> <period>"` in microseconds**: `N` cores =
   `N*100000 100000`.  `60000 100000` is **0.6 cores**, not 6.

### Tier 0 — the agent itself (`agent-sandbox`)

Tiers 1 and 2 bound the daemon's *resources* and its *tool calls*.  The daemon
process itself — and with it the built-in `read`/`write`/`edit`/`glob`/`grep`
tools, the LSP servers it spawns, and every path those resolve — used to run
with the full `$HOME`: `rm -rf ~` typed into a file tool was a real command,
and `~/.ssh` was one `read` away from an LLM.  `agent-sandbox` closes that gap
with the same instrument the calls already use.

It runs the daemon under one mount namespace:

```
cwd (the project)                     rw   always
$HOME/git                             rw   from the profile (web agents open projects here)
~/.local/share/opencode               rw   session DB, auth, caches (profile)
~/.config/opencode                    ro   rules, MCP servers, model list (profile)
/nix /etc /usr /bin /run/current-system  ro
$HOME (everything else)               —    empty tmpfs
/run/user/$UID                        rw   sessions, ssh-agent, sockets
tool-call config ro/rw paths          as written  imported (calls_config, on by default)
/sys (and .../tool-sandbox below it)  ro / the delegated subtree rw
/tmp, /var/tmp                        tmpfs
```

No PID, network or cgroup namespace is unshared: a daemon needs its LLM API
and its LSP children, has no pid 1 to reap zombies, and the cgroup subtree it
must address has to stay the real one.  Protecting the user session from a
tool call is still the call's job — it keeps a private pid namespace.

**The two layers share one filesystem.**  `agent-sandbox` exports
`TOOL_SANDBOX_INHERIT=1`; `tool-sandbox` then skips its own whitelist entirely
(`--dev-bind / /`) and adds only what a call must add: the pid namespace with
a fresh `/proc` and the leaf cgroup.  That is what makes the built-in file
tools and the shell see the same project, the same `/tmp` and the same config
— two separate mount namespaces could never share `/tmp`, which is why the
older "keep scratch in the cwd" advice existed.  `--calls=remount` in the
profile restores the old behaviour (each call builds its own whitelist).

Write zones are configuration, not policy: the daemon's profile
(`~/.config/tool-sandbox/agent-<name>.conf`, see `profiles/`) lists `ro` and
`rw` paths with exactly the syntax of the tool-call config, re-read on every
start.  `ro` is **not** "safe": the agent can read a read-only path, so never
list `~/.ssh`, `~/.gnupg` or all of `~/.config` — git push needs the ssh-agent
socket under `/run/user/$UID`, not the private keys.

**Tool-call paths are imported, not duplicated.**  The daemon's namespace is
the outer bound: a call inherits it, and a nested `tool-sandbox` cannot bind a
path the daemon cannot see.  So `agent-sandbox` also reads the *tool-call*
config (`~/.config/tool-sandbox/config`, or `$TOOL_SANDBOX_CONFIG`) and
imports its `ro`/`rw` paths — otherwise `rw = ~/.gnupg` or `ro = ~/Downloads`
works in an unwrapped shell and silently disappears under the daemon,
together with the GPG socket that lives there.  Limits and every other key
stay per-call.  `calls_config = 0` (or `--no-calls-config`) turns the import
off when the two policies must differ; the daemon always binds the config's
own directory read-only, so a call can still read it.

What does break, and is worth knowing before blaming the sandbox: global
installs (`npm i -g`, `cargo install`) into a tmpfs `$HOME`, files the agent
is asked to touch outside the profile, and any tool whose config lives in a
dotfile you did not list.  Each of those is one `rw`/`ro` line — the point is
that it is a line you wrote.

## Files

| File | Purpose |
|---|---|
| `tool-sandbox` | Core script: creates per-call leaf cgroup, repairs stray ancestor limits, builds bwrap args, executes sandboxed command |
| `tool-sandbox-init` | One-time setup: creates hierarchy, sets pool limits, clears base limits, enables controllers (`--cgroup-base` prints the path it resolved) |
| `tool-sandbox-init.service` | systemd user unit to run `tool-sandbox-init` at boot |
| `sandbox-shell` | Shell wrapper that translates `SHELL` env var into `tool-sandbox` invocations |
| `agent-sandbox` | Launcher for the **daemon**: mount-ns whitelist (`$HOME`→tmpfs, cwd rw, profile ro/rw), exports `TOOL_SANDBOX_INHERIT=1` so calls share that filesystem |
| `profiles/` | Per-agent `agent-sandbox` profiles (`agent-opencode.conf`, `agent-qwen.conf`, `agent-dsh.conf`, generic `agent.conf`) — copy to `~/.config/tool-sandbox/` |
| `ts-exec.rs` | Single-file, zero-dependency Rust daemon: shared PID-ns per session. Build: `bash build.sh` (nix dev shell, plain `rustc`, static) |
| `build.sh` / `ts-exec-dev.nix` | Build ts-exec (`nix develop -f ts-exec-dev.nix --command sh -c 'eval "$BUILD_CMD"'`; static, portable binary) |
| `flake.nix` / `ts-exec-pkg.nix` | Install ts-exec: `nix profile add .#ts-exec`, `nix develop`, and an overlay for NixOS (`overlays.default`, `x86_64-linux` only) |
| `tests/` | `cgroup-base-test.sh`, `config-test.sh`, `session-e2e.sh`, `ts-exec-smoke.sh`, `agent-sandbox-test.sh`, `inherit-test.sh` |
| `start-opencode-web.sh`, `start-qwen.sh`, `start-dsh-web.sh` | Launch agents with sandbox + session (systemd scope, `agent-sandbox`, `SHELL=sandbox-shell`) |
| `LICENSE` | GPL-3.0-or-later (full text) |
| `patches/qwen-code/`, `patches/dsh/` | Reference copies of downstream agent patches (see *Downstream patches*) |
| `README.md` / `README.ru.md` / `README.zh.md` | This file and its translations |

## Deploy

Prerequisites: Linux with **cgroup v2**, **bubblewrap**, **systemd --user**
(`loginctl enable-linger $USER`).  The cgroup subtree is resolved from the
uid of whoever runs the script (`user.slice/user-UID.slice/user@UID.service`),
so no UID is baked in: the same copy of the scripts works for any user, in a
user unit or in a scope.  `tool-sandbox --cgroup-base` prints the resolved
path; `CGROUP_BASE=…` (or config `cgroup_base = …`) overrides it.

```bash
# 1. Install scripts (exec-capable filesystem)
install -m755 tool-sandbox tool-sandbox-init sandbox-shell agent-sandbox start-*.sh ~/bin/

# 1b. Per-agent write zones (ro/rw paths for the daemon itself)
install -Dm644 profiles/agent-*.conf ~/.config/tool-sandbox/

# 2. Start the pool (also at every boot)
mkdir -p ~/.config/systemd/user
install -m644 tool-sandbox-init.service ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now tool-sandbox-init.service

# 3. Run an agent with the sandbox
SHELL=~/bin/sandbox-shell ~/bin/start-qwen.sh serve
```

`ts-exec` can come from the flake instead of `build.sh` — the wrapper resolves
it as `$TS_EXEC` → next to the script → `$PATH`, so installing the binary
alone is enough:

```bash
nix build .#ts-exec && ./result/bin/ts-exec   # check the binary
nix profile add .#ts-exec                     # or: /path/to/repo#ts-exec
nix develop                                   # build shell (= -f ts-exec-dev.nix)
```

On a NixOS host, prefer the overlay: it builds `ts-exec` with the system's own
nixpkgs (the derivation is a plain `final.callPackage ./ts-exec-pkg.nix { }`),
so no second copy of rustc/gcc appears next to your system's:

```nix
# flake inputs
inputs.tool-sandbox.url = "github:sss123next/llm-tool-calling-sandbox";

# module
{ pkgs, ... }: {
  nixpkgs.overlays = [ inputs.tool-sandbox.overlays.default ];
  environment.systemPackages = [ pkgs.ts-exec ];   # or users.users.u.packages
}
```

The `nixpkgs` input is `flake:nixpkgs` — whatever your registry points at, the
same convention as `import <nixpkgs> { }` in `ts-exec-dev.nix` — and
`flake.lock` is deliberately not committed: a lock would pin one machine's
mirror and rebuild the whole toolchain beside the system's own.  Name one
explicitly with `--override-input nixpkgs <ref>`.  The package is
`x86_64-linux` only, because `ts-exec.rs` declares its FFI (syscall numbers
included) by hand.

Verify (the pool lives wherever *this* uid's systemd delegation is —
`--cgroup-base` is what the scripts themselves resolve):

```bash
cg=$(bash ~/bin/tool-sandbox --cgroup-base)   # /sys/fs/cgroup/user.slice/user-<uid>.slice/user@<uid>.service/tool-sandbox
cat "$cg/pool/memory.max"   # 17179869184
cat "$cg/cpu.max"           # max 100000  (the base node stays unlimited)
```

The `start-*.sh` scripts are thin `systemd-run --scope` wrappers that set
tier-1 limits, export `SHELL=sandbox-shell`, and export a unique
`TOOL_SANDBOX_SESSION` per instance (see *Shared PID-ns sessions*); adapt the
numbers to your hardware or roll your own launcher:

```bash
systemd-run --scope --user \
  -E SHELL="$HOME/bin/sandbox-shell" \
  -E TOOL_SANDBOX_SESSION="qwen-$$-$RANDOM" \
  -p MemoryMax=2G -p CPUQuota=200% -p MemorySwapMax=0 \
  qwen serve
```

## Configuration

Three layers, highest first: **CLI flags** → **config file** → **pool
defaults**.  Environment variables feed per-call defaults (they behave like
CLI input: they win over the config file).

### Config file

Location, first match wins:

1. `--config=PATH`
2. `$TOOL_SANDBOX_CONFIG` (an *empty* value disables the config file entirely)
3. `${XDG_CONFIG_HOME:-$HOME/.config}/tool-sandbox/config`

The file is re-read on **every tool call**, so edits apply to the next call
with no agent restart.

**Syntax.** `key = value` lines; whitespace around key/value is trimmed.
Comments start with `#` or `;` — a full-line comment has it in column 1
(after optional indent), an inline one must follow a space
(`ro = /opt/data # keep`).  Lines without `=` are ignored; unknown keys are
reported on stderr.

**Value expansion.** `~` at the start expands to `$HOME`, and values are
further expanded through the shell, so `$VAR`, `${VAR}` and `~user` work.
Because of that expansion the file is **trusted input** — keep it owned by
you and not group/world-writable.

**Keys.**

| Key | Repeatable | Meaning |
|---|---|---|
| `mem` | no | Per-call `memory.max` (`2G`, `512M`; plain bytes ok) |
| `mem_high` | no | Per-call `memory.high` (soft throttle before the hard cap) |
| `cpu` | no | Per-call CPU: cores (`2`), percent (`150%`), or raw `"200000 100000"` µs |
| `pids` | no | Per-call max process count |
| `cgroup_base` | no | Cgroup subtree to use (default: auto-detected for the uid) |
| `shared_tmp` | no | `1` (default with a session) shares `/tmp` and `/var/tmp` between the calls of one session; `0` = fresh tmpfs per call |
| `ro` | yes | Extra read-only bind inside the sandbox |
| `rw` | yes | Extra read-write bind inside the sandbox |
| `symlink` | yes | Recreate a host symlink inside: `"TARGET LINK"` — the link at LINK pointing to TARGET; TARGET is bound read-only so the link resolves |

**Bind semantics (whitelist).**

- Only paths that **exist** are bound: missing `ro` entries are skipped
  silently (a profile can list optional paths); missing `rw` entries warn on
  stderr (a typo in a writable path is worth noticing).
- All user/cwd binds are emitted **parent-first** (deepest path last), so a
  read-only entry *inside* a read-write tree — or inside the (rw) working
  directory — really stays read-only.
- `ro`/`rw` do not replace the agent's own working directory bind, they add
  to it.
- Bind mounts resolve to *real* paths: a host symlink does not exist inside
  the sandbox, and tools that canonicalise paths (workspace registration,
  build systems) then see a different tree.  `symlink = /mnt/media/video
  $HOME/video` recreates that link inside, binding `/mnt/media/video`
  read-only (add an explicit `rw` for what must stay writable).  A directive
  is skipped with a warning when its target is missing (an offline mount — a
  dangling link would abort bwrap) or its link path collides with a bound or
  read-only system path.  Ignored in `--inherit` mode, where the daemon's own
  config owns the links.

**Example** (`~/.config/tool-sandbox/config`):

```ini
mem  = 2G           # per-call memory cap (else: inherit pool)
cpu  = 2            # cores, or "150%", or raw "200000 100000"
pids = 512

ro = $HOME/.config/myapp/knowledge   # knowledge dir visible, untouchable
ro = /usr/share/zoneinfo
rw = $HOME/projects                  # the only writable place outside cwd
symlink = /mnt/media/video $HOME/video   # the host link, recreated inside
```

**Per-agent profiles.** Point each launcher at its own file instead of the
shared one:

```bash
systemd-run --scope --user -E TOOL_SANDBOX_CONFIG=$HOME/.config/tool-sandbox/build ...
TOOL_SANDBOX_CONFIG= bash tool-sandbox -- true      # empty value: no config
```

Tests: `bash tests/config-test.sh`.

### Environment variables

Read by `tool-sandbox` / `tool-sandbox-init`:

| Variable | Default | Description |
|---|---|---|
| `CGROUP_BASE` | auto-detected | Cgroup subtree to use; wins over the config's `cgroup_base`. Detection order: own path under `user@UID.service` → real uid (`uid_map` outside a namespace, its **outer** uid inside one, where `id -u` is 0) → `XDG_RUNTIME_DIR` |
| `TOOL_SANDBOX_PROC` | `/proc` | Where to read `self/cgroup` and `self/uid_map` from (test hook for the host-only branches) |

Read by `sandbox-shell` (set them before launching the wrapper):

| Variable | Default | Description |
|---|---|---|
| `SANDBOX_SHELL_MEM` | pool value | Per-call memory limit (`4G`, `512M`) |
| `SANDBOX_SHELL_PIDS` | pool value | Per-call max PIDs |
| `SANDBOX_SHELL_CPU` | pool value | Per-call CPU quota (`4`, `250%`, raw `"quota period"`) |
| `SANDBOX_SHELL_NO_CPU_ENV` | not set | `1` = stop exporting `OMP_NUM_THREADS` |
| `SANDBOX_SHELL_NO_NET` | not set | `1` = isolate network |
| `SANDBOX_SHELL_GPU` | not set | `1` = bind `/dev/dri` |
| `SANDBOX_SHELL_DBUS` | not set | `1` = bind D-Bus socket |
| `SANDBOX_SHELL_NO_X11` | not set | `1` = disable X11 |
| `SANDBOX_SHELL_NO_AUDIO` | not set | `1` = disable PulseAudio |
| `SANDBOX_SHELL_REAL` | bash | Shell binary used *inside* the sandbox |
| `SANDBOX_SHELL_RW` | empty | Colon-separated extra read-write paths |
| `SANDBOX_SHELL_NO_POOL` | not set | `1` = bypass the shared pool |
| `SANDBOX_SHELL_TS` | search `$PATH`, `~/bin` | Path to the `tool-sandbox` script |
| `TOOL_SANDBOX_SESSION` | empty | Session name: every call runs in that shared PID ns |
| `TOOL_SANDBOX_INHERIT` | empty | `1` = the caller already owns the filesystem (`agent-sandbox`): mount nothing, add only the pid ns and the leaf cgroup |
| `TOOL_SANDBOX_CONFIG` | (see above) | Config file path; empty disables |
| `TOOL_SANDBOX_NO_ANCESTOR_REPAIR` | not set | `1` = disable ancestor limit self-repair |
| `TS_EXEC` | see resolution | Path to the `ts-exec` binary |

### CLI flags

`tool-sandbox [options] -- command …`:
`--mem=`, `--mem-high=`, `--pids=`, `--cpu=` (limit overrides), `--cwd=DIR`,
`--name=NAME` (leaf cgroup name), `--config=PATH`, `--env=K=V` (repeatable),
`--no-x11`, `--session=NAME`, `--kill-session=NAME`, `--cgroup-base` (print
the resolved cgroup subtree and exit; `--cgroup-base=PATH` sets it),
`--tmpfs=PATH` (extra tmpfs mount), `--shared-tmp` / `--private-tmp` (share
`/tmp`+`/var/tmp` across a session's calls, which is the default there, or
give each call a fresh tmpfs), `--inherit` (caller already sandboxed; see
*Tier 0*), `--symlink="TARGET LINK"` (create a symlink at LINK pointing to
TARGET, binding TARGET read-only; repeatable).
`tool-sandbox --help` prints the full list.

`agent-sandbox [options] -- command …`:
`--config=PATH` (profile; default `$XDG_CONFIG_HOME/tool-sandbox/agent.conf`,
env `TOOL_SANDBOX_AGENT_CONFIG`), `--rw=PATH`, `--ro=PATH`, `--cwd=DIR`,
`--calls=inherit|remount`, `--calls-config` / `--no-calls-config` (import or
not the tool-call config's `ro`/`rw` paths), `--home-tmpfs` / `--no-home-tmpfs`,
`--dev=minimal|full`, `--no-default-ro`, `--cgroup-base[=PATH]`,
`--symlink="TARGET LINK"`.
Its profile uses the same `key = value` syntax: `ro`, `rw`, `calls`,
`calls_config`, `home_tmpfs`, `dev`, `cgroup_base`, `no_default_ro`, `symlink`.

### Pool limits

`tool-sandbox-init` is idempotent — edit defaults and re-run:

```bash
POOL_CORES=8 POOL_MEM_BYTES=$((32*1024**3)) bash ~/bin/tool-sandbox-init
```

Or write cgroup files directly (remember: `cpu.max` is µs per 100 ms period —
`800000 100000` = 8 cores, `80000 100000` = 0.8):

```bash
cg=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox/pool
echo $((32*1024**3)) > "$cg/memory.max"
echo '800000 100000' > "$cg/cpu.max"
echo 8192 > "$cg/pids.max"
```

### CPU budget and parallelism inside the sandbox

`/sys/fs/cgroup` is not visible inside bwrap, so `nproc`, ninja, OpenMP and
`make -j$(nproc)` would otherwise assume all host CPUs and oversubscribe the
quota.  `tool-sandbox` therefore exports `OMP_NUM_THREADS` = cores granted to
the leaf; GNU coreutils `nproc` (≥ 9.x) honours it, so `-j$(nproc)` follows
the budget.  Opt out with `SANDBOX_SHELL_NO_CPU_ENV=1`.  An explicit
`--env=OMP_NUM_THREADS=1` always wins.

## How tool call isolation works (step by step)

1. The LLM wrapper (opencode/qwen/dsh) reads `SHELL` → `sandbox-shell`
2. `sandbox-shell` parses env vars (`SANDBOX_SHELL_*`), builds `tool-sandbox` args
3. `tool-sandbox` loads the config file, clears stray limits on its own
   ancestors, then creates a leaf cgroup `pool/ts-$$-$RANDOM`
4. It copies `memory.max`, `pids.max`, `cpu.max` from pool into the leaf
   (config/env/CLI overrides applied)
5. It builds bwrap arguments (PID namespace, mounts, display forwarding, …) and
   exports `OMP_NUM_THREADS` matching the leaf's CPU quota
6. A subshell writes its `$BASHPID` into the leaf's `cgroup.procs` → process
   leaves the wrapper's systemd scope
7. The subshell `exec`s bwrap (in session mode: via `ts-exec run`), which runs
   the real shell and the command
8. On exit, the `EXIT` trap removes the leaf cgroup (with `cgroup.kill` fallback)

## Shared PID-ns sessions (`ts-exec`)

Plain mode puts every tool call in its *own* PID namespace: `ps` shows only
that call, and dev servers (`vite`, test dbs, watchers) die with the call.
With a session, all calls of one wrapper instance are **born into one long-lived
PID namespace**: `ps` is shared across calls, daemons survive between
them, while per-call mount/net isolation is fully kept (each call still runs
its own bwrap).

`/tmp` and `/var/tmp` follow the same scope — shared across the session's calls
(`--shared-tmp`, the default with `--session`; `--private-tmp` restores a fresh
tmpfs per call).  A session's `/tmp` is a directory under
`$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.tmp`, i.e. tmpfs already, so
nothing needs privileges to share it, and its lifetime is the master's: a
session whose master is gone starts with an empty `/tmp` (as it starts with an
empty pid ns), and `--kill-session` takes the directory out with it.  The point
is exactly the dev-server case: a unix socket, a pid file or `TMPDIR` scratch
written by one call is there for the next.  One caveat worth knowing: tmpfs is
not accounted by `memory.max`, so a runaway writer inside `/tmp` is bounded by
the size of `/run/user/$UID`, not by the pool's limits.

Nothing reclaims such a directory when a wrapper dies with its systemd scope
and nobody is left to call `--kill-session`, so the session that starts next
sweeps the ones whose master's pid (`<socket>.pid`) is dead — anything younger
than two minutes is left alone, because a session coming up in parallel has no
pidfile yet.

```bash
tool-sandbox --session=dev --cwd=$PWD -- ./server &      # dev server lives on
tool-sandbox --session=dev --cwd=$PWD -- ps -ef          # ...and is visible here
tool-sandbox --kill-session=dev                          # nuke the whole session
```

**Making the name static.**  The session *name* is the only switch: calls that
share it share the PID namespace, and — as soon as there is a session — they
share `/tmp` and `/var/tmp` as well.  There is no second knob to turn, only
three ways to pin the name:

Per call, the flag:

```bash
tool-sandbox --session=dev --cwd=$PWD -- make -j
```

For a whole agent instance, the environment — this is the static way, and what
`start-*.sh` do.  Once it is set, every tool call of that instance lands in the
same PID namespace and the same `/tmp`, with no flags anywhere:

```bash
export TOOL_SANDBOX_SESSION=dev                              # launcher / profile
systemd-run --scope --user -E TOOL_SANDBOX_SESSION=dev …     # one instance = one world
```

`--session=NAME` wins over `TOOL_SANDBOX_SESSION`; the environment only fills
in when the flag is absent.  The config file deliberately has **no `session`
key** (writing one earns you `config: unknown key 'session'`): a session
belongs to a process tree, not to a machine.  Its `shared_tmp` key only says
*how* a session's `/tmp` is mounted, and without a session there is nobody to
share with — the wrapper says so on stderr and falls back to a private tmpfs.

Both halves checked at once — a `setsid` daemon and a scratch file, each written
by one call and found by the next:

```bash
tool-sandbox --session=dev -- bash -c 'setsid sleep 300 </dev/null >/dev/null 2>&1 & echo started'
tool-sandbox --session=dev -- bash -c 'echo shared > /tmp/x'
tool-sandbox --session=dev -- bash -c 'pgrep -a sleep; cat /tmp/x'    # 11 sleep 300 / shared
tool-sandbox --session=dev --private-tmp -- bash -c 'cat /tmp/x'      # no such file
```

(`pgrep -a sleep`, not `pgrep -f`: the wrapper's own command line contains the
pattern — see *Common problems*.)

What a session leaves on disk is a few files under
`$XDG_RUNTIME_DIR/tool-sandbox/sessions/`: `<name>.sock`, `<name>.sock.pid`,
`<name>.tmp`, `<name>.log`.  `--kill-session` removes the first three; the log
outlives the session, being the post-mortem of something you can no longer talk
to, so delete it yourself if that bothers you.

**Three limits to keep in mind.**

- Shared state lasts exactly as long as the master.  After `--kill-session`, a
  logout or a reboot — all of it is tmpfs under `/run/user` — the next call
  under the same name starts empty, PID namespace and `/tmp` both.  A name buys
  continuity, not persistence.
- One name is one world for everybody who uses it.  Give two agents the same
  `TOOL_SANDBOX_SESSION` and they really do see, and can kill, each other's
  processes and scratch files: right for one agent's own calls, rarely wanted
  between two of them, which is why `start-*.sh` generate a unique name per
  instance instead of a constant one.
- The sandbox's `/tmp` is not the *host's* `/tmp`, and no session name changes
  that.  Without `agent-sandbox` the agent's own file tools (read/write/edit)
  run outside the sandbox and write to the host `/tmp`, a different filesystem;
  crossing that boundary is a bind, not a name.  Under `agent-sandbox`
  (default `--calls=inherit`) the call inherits the daemon's filesystem, so
  `/tmp` is one directory for both and the problem disappears.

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
   The `RUN` payload counts its elements (`TSX2` header) because argv may
   legitimately contain empty strings; `run` probes the master with `PING`
   first and falls back to the old encoding (or fails loudly, if the call
   *needs* an empty argument) against a master that predates the format.
4. Teardown: kill the client's process group → `run` dies → `serve` sees EOF
   and pings the gate, which SIGKILLs the call's whole session group (proper
   `setsid` daemons escape, exactly like terminal semantics). `stop` (via
   the pidfile) kills master → `pdeathsig` chain wipes serve and every
   process in the ns. Master respawns `serve` if it crashes.

**Notes.**

- Inside the session, calls run as the ns root (uid 0 mapped); files they
  create on shared bind mounts still carry the host uid.
- `--unshare-user` remains for the *outer* call isolation; nested bwrap in
  session mode uses bwrap's as-root path (no nested userns).
- cgroup accounting is unchanged: each call still gets its leaf under
  `pool/`; the master lives in `pool/master-<name>` (outside any call's
  leaf, so call teardown never touches it).
- Debug: `TSX_DEBUG=1`, log at `$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.log`.
- Rebuild: `bash build.sh` (uses `nix develop -f ts-exec-dev.nix`) or
  `nix build .#ts-exec` (see *Deploy*).  The wrapper finds the binary via
  `$TS_EXEC` → next to the script → `$PATH`.

## Downstream patches (qwen-code, dsh)

The whole `SHELL=sandbox-shell` chain is pointless unless the agent actually
*runs its tool calls through `$SHELL`* — and both qwen-code and dsh hardcode
`bash`/`/bin/bash` in their shell executors.  These small downstream patches
make them honour `$SHELL`, so the wrapper (cgroup leaf + bwrap, and `ts-exec`
sessions) is picked up with no config change on the agent side.

The copies in `patches/` are **reference snapshots**; wire them into whatever
build/overlay produces your qwen-code and dsh packages (the `patches`
attribute of the derivation).  Keep the file **names** stable: Nix adds a
single-file path literal to the store as `hash(content)-basename`, so a
rename alone churns the derivation hash (and the whole pnpm build) for
nothing.

| Patch | Touches | Purpose |
|---|---|---|
| `qwen-code/qwen-code-shell-utils.patch` | `core/src/utils/shell-utils.ts` | `getShellConfiguration()` returns `$SHELL` → Shell tool runs under `sandbox-shell` |
| `qwen-code/qwen-code-runtime-shell.patch` | `core/src/sandbox/runtime-shell.ts` | Same for the internal sandbox path (bwrap/Landlock), which hardcoded `/bin/bash` |
| `dsh/dsh-bash-local.patch` | `shell/bash-local/src/index.ts` | `LocalBashExecutor` uses `$SHELL` instead of hardcoded `bash` |
| `dsh/dsh-bash-sandbox.patch` | `shell/bash-sandbox/src/index.ts` | `SandboxBashExecutor.confine()` passes `$SHELL` through the sandbox argv |

Regenerating after a version bump: unpack the new `src` (e.g. `nix-build -E
'...fetchFromGitHub...'`), try `patch -p1 --dry-run < <patch>`; on a rejected
hunk, redo the edit against the new source and regenerate with
`git diff -- <file> > <patch>` (paths must keep the `a/packages/...`
prefixes), then bump `version`/`hash`/`rev` in the packaging as usual.

## Common problems

Short catalogue of issues that were actually encountered and are now
mitigated by design:

| Symptom | Cause | Fix |
|---|---|---|
| Everything crawls at a fraction of a core | Stray limit on an **ancestor** of the leaves (e.g. leftovers on the base node), or `cpu.max` unit mistake (`60000` = 0.6 cores) | Self-repair: `tool-sandbox` clears stray ancestor limits before each call (`repaired stray ancestor limit …` on stderr; disable with `TOOL_SANDBOX_NO_ANCESTOR_REPAIR=1`), and `tool-sandbox-init` resets the base to unlimited each run |
| Wrapper (daemon) OOM-killed together with a tool call | `pool/` ended up **inside** the wrapper's scope, so the scope limit caps calls | Re-create the hierarchy (`tool-sandbox-init`); pool must be a sibling of `app.slice/` |
| `fork rejected` in dmesg | `pids.max` leftover on the base node, or pool pressure | Re-run init; raise pool `pids.max` or set `SANDBOX_SHELL_PIDS` |
| Builds use `make -j1` or all 64 cores | Missing cgroup visibility inside bwrap | Exported `OMP_NUM_THREADS` fixes `-j$(nproc)`; `SANDBOX_SHELL_NO_CPU_ENV=1` to opt out |
| Old `ts-*` leaf cgroups pile up | Forced `kill -9` of a sandbox skipped the EXIT trap | `rmdir` leaves with empty `cgroup.procs` under `pool/` (they are empty; nothing to lose) |
| `pgrep -f` finds "processes" that don't exist | It matches the wrapper shell whose cmdline contains the pattern; inside bwrap `/proc/PID/cgroup` reads `/` | Read the leaf's `cgroup.procs` from the host side instead |
| `cannot create cgroup …/tool-sandbox/pool`, or the pool exists but nothing is limited | The delegated subtree is per-**uid** (`user-<uid>.slice/user@<uid>.service`); assuming a fixed one put one user's pool where another user's never is — and a wrong path is not an error, just a missing pool | Resolved from the running uid (`tool-sandbox --cgroup-base` shows it; inside a user namespace the outer uid comes from `uid_map`, since `id -u` reads 0 there). Set `CGROUP_BASE` or config `cgroup_base` for a non-standard slice |
| `/run/user/$UID` filling up, or a session's `/tmp` full of someone else's scratch | A session's shared `/tmp` lives there and outlives calls by design; `mem`/`memory.max` do not bound tmpfs. | Look with `du -sh $XDG_RUNTIME_DIR/tool-sandbox/sessions/*.tmp`, tear dead sessions down with `--kill-session` (a session that starts sweeps the directories whose master is gone) |
| The agent's own write/edit tool left a file in `/tmp` and the tool call cannot see it (or the reverse) | Two mount namespaces never share `/tmp`: the call's `/tmp` is a session tmpfs or a private one. **Only** possible without `agent-sandbox`, or with `--calls=remount` | Run the daemon under `agent-sandbox` (the default `--calls=inherit` makes `/tmp` the daemon's own `/tmp`, no name needed). Otherwise keep scratch where both sides reach it: the cwd (always bound rw) or config `rw = /abs/dir` |
| The daemon sees a whitelisted path but the tool call does not (`~/.ssh`, a second checkout) | The path is only in the agent profile, not in the call's config — in `remount` mode the call rebuilds its own whitelist from `tool-sandbox`'s config | With `agent-sandbox` (inherit) this cannot happen: both see one filesystem. In remount mode add the path to `~/.config/tool-sandbox/config` |
| Every call dies with `cannot create cgroup …` once the daemon is sandboxed | The delegated cgroup subtree is not bound read-write into the daemon's mount ns (or `tool-sandbox-init` never ran) | `agent-sandbox` binds it automatically when it exists and warns otherwise; run `tool-sandbox-init` once on the host, and check `agent-sandbox --cgroup-base` |
| The agent "forgot" its session DB / auth after a restart | `$HOME` is a tmpfs; the agent's state directory is not in the profile | Add `rw = ~/.local/share/<agent>` (or the equivalent) to the profile — see `profiles/` |
| `npm i -g`, `cargo install`, `pip install --user` succeed but vanish | They write into the tmpfs `$HOME` that replaces the real one | Install into the project (`.venv`, `node_modules`, `target/`) or add the exact prefix to the profile |
| In a `--session` wrapper **every** tool call dies with `bwrap: --setenv takes two arguments`, while read/write tools keep working | bwrap never got its whole argv: the pre-v2 `RUN` payload delimited argv with `\0\0`, so it was **silently truncated at the first empty element** — and a bare `--env=K=` is exactly `--setenv K ""`. `sandbox-shell` sent `--env=OPENCODE_TERMINAL=` whenever that variable was unset, so any launcher other than opencode (which exports it) killed its own session at the first call | `RUN` payload v2 carries element counts (see `ts-exec.rs`); the client probes the master with `PING` and either uses the legacy encoding or refuses loudly, and `sandbox-shell` no longer forwards empty values. Sessions started by an old binary must be recreated: `tool-sandbox --kill-session=NAME` |

Diagnosing throttling — walk the ancestor chain and read the counters:

```bash
base=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox
for c in "$base/.." "$base" "$base/pool"; do
  printf '%-60s cpu.max=%s memory.max=%s\n' "${c}" "$(cat $c/cpu.max)" "$(cat $c/memory.max)"
done
grep -E 'nr_periods|nr_throttled|throttled_usec' "$base/cpu.stat"
```

`nr_throttled` close to `nr_periods` on an *ancestor* means you are capped
above the leaves.  OOM attribution: `dmesg | grep 'Memory cgroup out of
memory'` — the cgroup path in the message tells wrapper (`app.slice/run-*`)
from tool-call leaf (`pool/ts-*`).

## License

GPL-3.0-or-later — see [`LICENSE`](LICENSE); every source file carries the
matching `SPDX-License-Identifier` header.

Exception: the `patches/` directory holds reference snapshots of downstream
patches derived from upstream projects, which stay under their own licenses —
qwen-code is Apache-2.0, deepseek-harness is MIT.  They are reproduced here
for documentation only.

## Author

Created for LLM tool-call isolation on NixOS.

**Everything in this repository — this README, the shell scripts, `ts-exec.rs`,
tests and the reference patch copies — was generated entirely by Qwen and
DeepSeek models** (via the author's agent harness); no line was written by
hand.

## Acknowledgements

Thanks to «Смаке» and «Трастпонт» for the provided computational resources.
