# tool-sandbox — 用于隔离 LLM 工具调用的分层沙箱

[English](README.md) · [Русский](README.ru.md) · **中文**

## 概述

`tool-sandbox` 是一套轻量级沙箱系统，把执行 LLM 工具调用的进程（由 opencode、
qwen-code、deepseek-harness 等 AI 编码代理派生的 shell 命令）隔离到各自独立的
cgroup + 命名空间环境中。

每次工具调用都运行在一个 **bubblewrap** 容器内，具备 PID、IPC、UTS 以及（可选）
网络命名空间隔离，并挂在属于自己的 **cgroup v2 叶子节点**上，带有明确的资源
上限，退出时自动清理。可选的**每会话共享 PID 命名空间**（`ts-exec`）让开发
服务器和 watcher 能够跨多次工具调用存活，同时保留逐次调用的隔离性。

可选的第三层 **`agent-sandbox`** 把智能体**守护进程本身**放到同一份文件系统
白名单之后（真实 `$HOME` 换成 tmpfs、项目以 rw 挂载、配置只读），工具调用则
**继承**这份文件系统，而不是另建一套——智能体内置的 read/write 工具与 shell
调用终于看到逐字节相同的文件，包括 `/tmp`。见*第 0 级 —— 守护进程本身*。

## 智能体不是自带沙箱吗，为什么还需要这个？

内置沙箱（qwen-code 的 bwrap/Landlock 路径、dsh 的 `SandboxBashExecutor`）
隔离的是*命令本身*，边界止于其作者想到的范围。它们不解决资源层和问题半径
（blast radius）：bwrap 和 Landlock 根本不限制资源，而且在其中运行的进程依然
住在*你的*用户会话里，和不加沙箱时一模一样。这里补上的是另外五件事：

**1. 保护用户，免受 LLM 之害。** 工具调用运行在你的 uid 之下；没有命名空间时，
一句提示词引出的 `pkill -f node`、`kill -9 -1` 或 fork 炸弹就会波及整个会话：
浏览器、ssh、桌面。每次调用都拥有独立的 PID 命名空间（`--unshare-pid` +
全新的 `/proc`），越界之后无可杀之物。文件系统方面，只有 cwd 和显式传入的
rw 绑定可写，系统路径以只读绑定，其余内容在沙箱内根本不存在。`pids.max`
掐断 fork 炸弹。内置沙箱只覆盖它的作者想到的那些情形——而且仅在调用内部。

**2. 保护智能体（守护进程）不被自己的工具调用拖垮。** 失控的 `cargo build`
吃光全部内存，而内核 OOM-killer 按全局 oom_score 挑选牺牲者——往往正是最肥
的那个进程，也就是智能体自己的守护进程，还是会话进行到一半时。手动限制守护
进程（给它的 systemd scope 加 `MemoryMax=2G`）反而更糟：cgroup v2 的继承
会把该限制压到每一次工具调用上（见 *cgroup v2 的约束*）。两级模型解决的正是
这一点：守护进程待在自己的 scope 里，调用住在 `pool/`（`app.slice/` 的兄弟
节点）之下的叶子中，叶子内的 OOM 只杀死该叶子自己的进程——守护进程与相邻
调用毫发无损。

**3. 保护系统，免受所有人之害。** `pool/` 是唯一的跨智能体预算：无论启动多少
个 wrapper，所有工具调用加起来不超过 16 GB / 6 核 / 4096 个 PID——桌面、
登录和其他一切保有呼吸空间。内置沙箱原则上完全不限资源，而且每个智能体各记
各的账：启动三个智能体，没人替你算"预算 ×3"这笔账。

**4. 调用之后片叶不沾身。** `--die-with-parent`、cleanup 处理器（杀死叶子里
的残留进程并删除其 cgroup）、面向会话的 `--kill-session`。否则
`nohup npm run dev &` 就变成挂在你 uid 下的不朽孤儿，之后要满系统去搜。

**5. 配置一份，而不是每个智能体各配一份。** 每个内置沙箱都讲自己的方言：
qwen-code 从 `settings.json` 读 `tools.sandbox`，dsh 在 Java 侧配置自己的
`SandboxBashExecutor`，而根本不带沙箱的智能体则无从配置——于是 N 个智能体就是
N 套模式，都得学会、手动对齐，并在每次上游重写之后重新学一遍。这里用的是所有
程序本来就认的那个钩子：`SHELL`。导出 `SHELL=sandbox-shell`，任何智能体（有无
沙箱都一样）都会把每次工具调用交给同一个 wrapper、读取同一份配置文件、进入同
一个池；该文件每次调用都重新读取，因此改动从下一次调用起生效，无需重启。智能体
之间的差异靠各自的配置文件（`TOOL_SANDBOX_CONFIG=…`）表达，而不靠各自的补丁；
脱离智能体的同一个 shell（脚本里的 `make`、你自己打开的终端）也被同一套配置
覆盖。此时智能体自己的沙箱是关掉而非叠加：没有特权，两层 bwrap 无法共存。

另有一桩小而气人的事：内置沙箱通常因硬编码 `/bin/bash` 而在 NixOS 上无法
工作（见 *下游补丁*），且其中的 `nproc` 会撒谎——于是出现对着 6 核配额跑
`make -j64`（由导出的 `OMP_NUM_THREADS` 修正）。

| 在保护谁的命 | 威胁 | 机制 |
|---|---|---|
| 你的会话 | `pkill -f`、`kill -9 -1`、ptrace | 独立 PID 命名空间、全新 `/proc` |
| 你的文件 | `rm -rf ~`、向仓库之外写入 | 只有 cwd + rw 绑定可写，系统只读 |
| 你的登录会话 | fork 炸弹 | 叶子与池上的 `pids.max` |
| 智能体守护进程 | 工具调用引发的 OOM | 两级结构：OOM 死在自己的叶子里 |
| 桌面/系统 | 以上全部叠加 | 统一的池预算（RAM/CPU/PIDs） |
| 卫生状况 | 孤儿进程：dev 服务器、watcher | `--die-with-parent`、cleanup、`--kill-session` |
| 你的配置 | 每个智能体一套沙箱方言，且各自漂移 | 一个钩子（`SHELL=sandbox-shell`）、一份配置文件，差异交给 `TOOL_SANDBOX_CONFIG` |

## 架构：两级资源模型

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

**第 1 级 —— wrapper 的上限**（systemd scope，按服务）：守护进程本身只获得很低的
限额（例如 2 GB 内存、2 核）。这些限额**绝不应该**作用到工具调用上。

**第 2 级 —— 工具调用池**（持久 cgroup，所有 wrapper 共享）：`pool/` 承载真正的
预算（默认 16 GB / 6 核 / 4096 进程）。每次工具调用在 `pool/` 下获得自己的
**叶子 cgroup**，其限额从池中复制（或被覆盖），并在退出时被删除。

### cgroup v2 的约束（为什么 `pool/` 是 `app.slice/` 的兄弟节点）

在 cgroup v2 中，进程的有效限额是整条祖先链上的**最小值**——子节点只能收紧
限额，永远不能放大（已用 `stress-ng` 实验验证：`memory.max=1G` 父节点内的
`memory.max=4G` 子节点会在 1G 处被*父节点* OOM 杀掉）。因此：

```
user@1000.service                    (no limit)
├── app.slice/
│   └── run-PID.scope               (2G)  ← daemon only
│
└── tool-sandbox/                    (no limit — MUST stay unlimited)
    └── pool/                        (16G, 6 cores) ← all tool calls
        └── ts-xxxxx/                (copied from pool) ← one tool call
```

`tool-sandbox/` 是 `app.slice/` 的**兄弟节点**。当调用的子 shell 把自己的
`$BASHPID` 写入 `ts-xxxxx/cgroup.procs` 时，该进程就彻底离开了 systemd scope，
wrapper 的 2G 不再约束它。

两个必须记住的推论：

1. **`pool/` 的任何祖先上的限额都会悄无声息地压制每一次工具调用**——基础节点
   必须保持无限制（工具会自我修复这一点，见*常见问题*）。
2. **`cpu.max` 的格式是 `"<quota> <period>"`，单位为微秒**：`N` 核 =
   `N*100000 100000`。`60000 100000` 是 **0.6 核**，不是 6 核。

### 第 0 级 —— 守护进程本身（`agent-sandbox`）

第 1、2 级约束的是守护进程的*资源*和它的*工具调用*。守护进程自身——连同内置的
`read`/`write`/`edit`/`glob`/`grep`、它派生的 LSP 服务器，以及这些进程解析到的
所有路径——一直运行在完整的 `$HOME` 之下：在文件工具里敲下 `rm -rf ~` 就是真题，
而 `~/.ssh` 距离 LLM 只有一次 `read`。`agent-sandbox` 用调用层已有的同一件工具
补上这个缺口。

它在唯一的 mount namespace 里启动守护进程：

```
cwd（项目）                             rw   始终
$HOME/git                               rw   来自 profile（Web 端从这里打开项目）
~/.local/share/opencode                 rw   会话库、auth、缓存（profile）
~/.config/opencode                      ro   规则、MCP 服务器、模型列表（profile）
/nix /etc /usr /bin /run/current-system ro
$HOME（其余全部）                       —    空 tmpfs
/run/user/$UID                          rw   会话、ssh-agent、套接字
工具调用配置中的 ro/rw 路径            按原样  导入（calls_config）
/sys（其中 .../tool-sandbox）           ro / 委派子树 rw
/tmp、/var/tmp                          tmpfs
```

PID、网络与 cgroup 命名空间**不**隔离：守护进程需要 LLM API 和 LSP 子进程，
没有 pid 1 来回收僵尸进程，而它必须寻址的 cgroup 子树必须保持真实路径。保护
用户会话不被工具调用波及仍是调用层的职责——调用依然拥有自己的 PID 命名空间。

**两层共享同一份文件系统。** `agent-sandbox` 导出 `TOOL_SANDBOX_INHERIT=1`；
`tool-sandbox` 于是完全跳过自己的白名单（`--dev-bind / /`），只添加调用必须添加
的东西：带新 `/proc` 的 PID 命名空间和叶子 cgroup。正因如此，内置文件工具与 shell
看到同一个项目、同一个 `/tmp`、同一份配置——两个不同的 mount namespace 永远无法
共享 `/tmp`，这正是旧建议“把临时内容放在 cwd”的由来。profile 里的
`--calls=remount` 会恢复旧行为（每次调用自建白名单）。

写入区是配置，不是策略：守护进程的 profile
（`~/.config/tool-sandbox/agent-<name>.conf`，见 `profiles/`）用与工具调用配置
完全相同的语法列出 `ro`/`rw` 路径，每次启动重新读取。`ro` **不等于**“安全”：
只读路径智能体照样能读，所以不要把 `~/.ssh`、`~/.gnupg` 或整个 `~/.config` 列进去
——git push 需要的是 `/run/user/$UID` 下的 ssh-agent 套接字，不是私钥。

**工具调用配置里的路径是导入的，不是重复声明的。** 守护进程的命名空间是外层边界：
调用继承它，嵌套的 `tool-sandbox` 无法挂载守护进程看不见的路径。因此
`agent-sandbox` 也会读取*工具调用*配置（`~/.config/tool-sandbox/config` 或
`$TOOL_SANDBOX_CONFIG`）并导入其中的 `ro`/`rw` 路径——否则 `rw = ~/.gnupg` 或
`ro = ~/Downloads` 在普通 shell 里有效，到了守护进程下却连同其中的 GPG 套接字一起
悄悄消失。限额及其他键仍然只在调用层。当两份策略必须不同时，用
`calls_config = 0`（或 `--no-calls-config`）关闭导入；配置自身所在目录始终以只读
方式挂载，调用仍可读取它。

确实会坏的地方（在指责沙箱之前值得知道）：装进 tmpfs `$HOME` 的全局安装
（`npm i -g`、`cargo install`）、被要求改动 profile 之外文件的场景，以及任何把配置
放在你没列出的 dotfile 里的工具。每一种都只是一行 `rw`/`ro`——重点在于这行是你写的。

## 文件

| 文件 | 用途 |
|---|---|
| `tool-sandbox` | 核心脚本：为每次调用创建叶子 cgroup，修复祖先上的异常限额，构造 bwrap 参数，执行沙箱内命令 |
| `tool-sandbox-init` | 一次性初始化：创建层级结构，设置池限额，清除基础节点限额，启用控制器（`--cgroup-base` 打印解析出的路径） |
| `tool-sandbox-init.service` | 开机运行 `tool-sandbox-init` 的 systemd user unit |
| `sandbox-shell` | shell 包装器，把 `SHELL` 环境变量转换为对 `tool-sandbox` 的调用 |
| `agent-sandbox` | **守护进程**的启动器：mount-ns 白名单（`$HOME`→tmpfs、cwd rw、profile ro/rw），导出 `TOOL_SANDBOX_INHERIT=1` 让调用继承这份文件系统 |
| `profiles/` | 每个智能体的 `agent-sandbox` profile（`agent-opencode.conf`、`agent-qwen.conf`、`agent-dsh.conf`、通用 `agent.conf`）——复制到 `~/.config/tool-sandbox/` |
| `ts-exec.rs` | 单文件、零依赖的 Rust 守护进程：每会话共享 PID 命名空间。构建：`bash build.sh`（nix dev shell，纯 `rustc`，静态链接） |
| `build.sh` / `ts-exec-dev.nix` | 构建 ts-exec（`nix develop -f ts-exec-dev.nix --command sh -c 'eval "$BUILD_CMD"'`；静态、可移植二进制） |
| `flake.nix` / `ts-exec-pkg.nix` | 安装 ts-exec：`nix profile add .#ts-exec`、`nix develop`，以及供 NixOS 使用的 overlay（`overlays.default`，仅 `x86_64-linux`） |
| `tests/` | `cgroup-base-test.sh`、`config-test.sh`、`session-e2e.sh`、`ts-exec-smoke.sh`、`agent-sandbox-test.sh`、`inherit-test.sh` |
| `start-opencode-web.sh`、`start-qwen.sh`、`start-dsh-web.sh` | 以沙箱 + 会话方式启动代理（systemd scope、`agent-sandbox`、`SHELL=sandbox-shell`） |
| `LICENSE` | GPL-3.0-or-later（完整文本） |
| `patches/qwen-code/`、`patches/dsh/` | 下游代理补丁的参考副本（见*下游补丁*） |
| `README.md` / `README.ru.md` / `README.zh.md` | 本文件及其译文 |

## 部署

前置条件：具备 **cgroup v2** 的 Linux、**bubblewrap**、**systemd --user**
（`loginctl enable-linger $USER`）。cgroup 子树由运行脚本者的 uid 解析得到
（`user.slice/user-UID.slice/user@UID.service`），因此没有硬编码任何 UID：同一份
脚本对任何用户都可用，无论运行在 user unit 还是 scope 中。
`tool-sandbox --cgroup-base` 会打印解析出的路径；`CGROUP_BASE=…`（或配置中的
`cgroup_base = …`）可以覆盖它。

```bash
# 1. 安装脚本（必须位于可执行的文件系统上）
install -m755 tool-sandbox tool-sandbox-init sandbox-shell agent-sandbox start-*.sh ~/bin/

# 1b. 每个智能体的写入区（守护进程自身的 ro/rw 路径）
install -Dm644 profiles/agent-*.conf ~/.config/tool-sandbox/

# 2. 启动池（并在每次开机时启动）
mkdir -p ~/.config/systemd/user
install -m644 tool-sandbox-init.service ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now tool-sandbox-init.service

# 3. 在沙箱中运行代理
SHELL=~/bin/sandbox-shell ~/bin/start-qwen.sh serve
```

`ts-exec` 也可以来自 flake 而不必用 `build.sh`——包装器按
`$TS_EXEC` → 脚本同目录 → `$PATH` 的顺序解析它，所以只安装二进制就够了：

```bash
nix build .#ts-exec && ./result/bin/ts-exec   # 检查二进制
nix profile add .#ts-exec                     # 或者：/path/to/repo#ts-exec
nix develop                                   # 构建 shell（等价于 -f ts-exec-dev.nix）
```

在 NixOS 主机上优先使用 overlay：它用系统自身的 nixpkgs 构建 `ts-exec`
（派生就是普通的 `final.callPackage ./ts-exec-pkg.nix { }`），因此系统旁边不会
多出第二份 rustc/gcc：

```nix
# flake inputs
inputs.tool-sandbox.url = "github:sss123next/llm-tool-calling-sandbox";

# module
{ pkgs, ... }: {
  nixpkgs.overlays = [ inputs.tool-sandbox.overlays.default ];
  environment.systemPackages = [ pkgs.ts-exec ];   # 或者 users.users.u.packages
}
```

`nixpkgs` input 就是 `flake:nixpkgs`——即你的 registry 指向何处就用何处，与
`ts-exec-dev.nix` 里的 `import <nixpkgs> { }` 是同一约定；`flake.lock` 是有意
不提交的：lock 会把项目钉死在一台机器的镜像上，并在系统旁边重建一整套工具链。
如需显式指定，请用 `--override-input nixpkgs <ref>`。该包仅支持
`x86_64-linux`，因为 `ts-exec.rs` 中的 FFI（包括 syscall 编号）都是手写声明的。

验证（池位于*当前* uid 的 systemd 委派位置——`--cgroup-base` 打印的正是脚本
自己解析出的结果）：

```bash
cg=$(bash ~/bin/tool-sandbox --cgroup-base)   # /sys/fs/cgroup/user.slice/user-<uid>.slice/user@<uid>.service/tool-sandbox
cat "$cg/pool/memory.max"   # 17179869184
cat "$cg/cpu.max"           # max 100000  （基础节点保持无限制）
```

`start-*.sh` 脚本是很薄的 `systemd-run --scope` 包装：设置第 1 级限额、导出
`SHELL=sandbox-shell`，并为每个实例导出唯一的 `TOOL_SANDBOX_SESSION`
（见*共享 PID 命名空间的会话*）；请把数值改成符合你的硬件，或者自己写启动器：

```bash
systemd-run --scope --user \
  -E SHELL="$HOME/bin/sandbox-shell" \
  -E TOOL_SANDBOX_SESSION="qwen-$$-$RANDOM" \
  -p MemoryMax=2G -p CPUQuota=200% -p MemorySwapMax=0 \
  qwen serve
```

## 配置

共三层，优先级由高到低：**命令行参数** → **配置文件** → **池默认值**。
环境变量提供逐次调用的默认值（其行为等同于命令行输入：优先于配置文件）。

### 配置文件

位置，取第一个命中者：

1. `--config=PATH`
2. `$TOOL_SANDBOX_CONFIG`（*空*值会彻底禁用配置文件）
3. `${XDG_CONFIG_HOME:-$HOME/.config}/tool-sandbox/config`

配置文件在**每次**工具调用时都会重新读取，因此修改在下一次调用即生效，无需
重启代理。

**语法。** `key = value` 形式的行；键与值周围的空白会被裁剪。注释以 `#` 或 `;`
开头——整行注释需把它放在第 1 列（允许前置缩进），行内注释前面必须有空格
（`ro = /opt/data # keep`）。不含 `=` 的行被忽略；未知键会在 stderr 上报告。

**取值展开。** 开头的 `~` 展开为 `$HOME`，随后取值还会经由 shell 进一步展开，
因此 `$VAR`、`${VAR}` 与 `~user` 都可用。正因为存在这种展开，该文件属于
**可信输入**——请确保其所有者是你本人，且组内与其他用户不可写。

**键。**

| 键 | 可重复 | 含义 |
|---|---|---|
| `mem` | 否 | 逐次调用的 `memory.max`（`2G`、`512M`；也可写字节数） |
| `mem_high` | 否 | 逐次调用的 `memory.high`（硬上限之前的软限流） |
| `cpu` | 否 | 逐次调用的 CPU：核数（`2`）、百分比（`150%`）或原始 `"200000 100000"` µs |
| `pids` | 否 | 逐次调用的最大进程数 |
| `cgroup_base` | 否 | 使用的 cgroup 子树（默认：按 uid 自动检测） |
| `shared_tmp` | 否 | `1`（有会话时为默认）在同一会话的多次调用之间共享 `/tmp` 与 `/var/tmp`；`0` = 每次调用一个新的 tmpfs |
| `ro` | 是 | 沙箱内额外的只读 bind |
| `rw` | 是 | 沙箱内额外的读写 bind |

**bind 语义（白名单）。**

- 只有**存在**的路径才会被 bind：缺失的 `ro` 条目被静默跳过（配置文件可以列出
  可选路径）；缺失的 `rw` 条目会在 stderr 上告警（可写路径上的拼写错误值得注意）。
- 所有用户/cwd 的 bind 都按**父先子后**的顺序发出（最深的路径最后），因此位于
  读写树*内部*——或位于（可写）工作目录内部——的只读条目确实会保持只读。
- `ro`/`rw` 不会取代代理自身工作目录的 bind，而是叠加其上。

**示例**（`~/.config/tool-sandbox/config`）：

```ini
mem  = 2G           # 逐次调用的内存上限（否则：继承池的值）
cpu  = 2            # 核数，或 "150%"，或原始 "200000 100000"
pids = 512

ro = $HOME/.config/myapp/knowledge   # 知识目录可见但不可改
ro = /usr/share/zoneinfo
rw = $HOME/projects                  # cwd 之外唯一可写的位置
```

**按代理分档配置。** 让每个启动器指向自己的文件，而不是共用一份：

```bash
systemd-run --scope --user -E TOOL_SANDBOX_CONFIG=$HOME/.config/tool-sandbox/build ...
TOOL_SANDBOX_CONFIG= bash tool-sandbox -- true      # 空值：不使用配置
```

测试：`bash tests/config-test.sh`。

### 环境变量

由 `tool-sandbox` / `tool-sandbox-init` 读取：

| 变量 | 默认值 | 说明 |
|---|---|---|
| `CGROUP_BASE` | 自动检测 | 使用的 cgroup 子树；优先于配置中的 `cgroup_base`。检测顺序：自己在 `user@UID.service` 下的路径 → 真实 uid（命名空间外读 `uid_map`，命名空间内取其**外部** uid，因为那里 `id -u` 为 0）→ `XDG_RUNTIME_DIR` |
| `TOOL_SANDBOX_PROC` | `/proc` | 从哪里读取 `self/cgroup` 与 `self/uid_map`（用于测试仅主机可用的分支） |

由 `sandbox-shell` 读取（在启动 wrapper 之前设置）：

| 变量 | 默认值 | 说明 |
|---|---|---|
| `SANDBOX_SHELL_MEM` | 池的值 | 逐次调用的内存上限（`4G`、`512M`） |
| `SANDBOX_SHELL_PIDS` | 池的值 | 逐次调用的最大 PID 数 |
| `SANDBOX_SHELL_CPU` | 池的值 | 逐次调用的 CPU 配额（`4`、`250%`、原始 `"quota period"`） |
| `SANDBOX_SHELL_NO_CPU_ENV` | 未设置 | `1` = 不再导出 `OMP_NUM_THREADS` |
| `SANDBOX_SHELL_NO_NET` | 未设置 | `1` = 隔离网络 |
| `SANDBOX_SHELL_GPU` | 未设置 | `1` = bind `/dev/dri` |
| `SANDBOX_SHELL_DBUS` | 未设置 | `1` = bind D-Bus socket |
| `SANDBOX_SHELL_NO_X11` | 未设置 | `1` = 禁用 X11 |
| `SANDBOX_SHELL_NO_AUDIO` | 未设置 | `1` = 禁用 PulseAudio |
| `SANDBOX_SHELL_REAL` | bash | 沙箱*内部*使用的 shell 程序 |
| `SANDBOX_SHELL_RW` | 空 | 以冒号分隔的额外读写路径 |
| `SANDBOX_SHELL_NO_POOL` | 未设置 | `1` = 绕开共享池 |
| `SANDBOX_SHELL_TS` | 在 `$PATH`、`~/bin` 中查找 | `tool-sandbox` 脚本的路径 |
| `TOOL_SANDBOX_SESSION` | 空 | 会话名：每次调用都在该共享 PID 命名空间中运行 |
| `TOOL_SANDBOX_INHERIT` | 空 | `1` = 调用者已持有文件系统（`agent-sandbox`）：不再挂载，只加 PID ns 与叶子 cgroup |
| `TOOL_SANDBOX_CONFIG` | （见上文） | 配置文件路径；为空则禁用 |
| `TOOL_SANDBOX_NO_ANCESTOR_REPAIR` | 未设置 | `1` = 禁用祖先限额自我修复 |
| `TS_EXEC` | 见解析顺序 | `ts-exec` 二进制的路径 |

### 命令行参数

`tool-sandbox [options] -- command …`：
`--mem=`、`--mem-high=`、`--pids=`、`--cpu=`（覆盖限额）、`--cwd=DIR`、
`--name=NAME`（叶子 cgroup 名称）、`--config=PATH`、`--env=K=V`（可重复）、
`--no-x11`、`--session=NAME`、`--kill-session=NAME`、`--cgroup-base`（打印解析出
的 cgroup 子树后退出；`--cgroup-base=PATH` 用于设置它）、`--tmpfs=PATH`（额外的
tmpfs 挂载）、`--shared-tmp` / `--private-tmp`（在会话的多次调用之间共享
`/tmp`+`/var/tmp`——在该场景下这就是默认行为——或为每次调用提供新的 tmpfs）、
`--inherit`（调用者已在沙箱内；见*第 0 级*）。
`tool-sandbox --help` 打印完整列表。

`agent-sandbox [options] -- command …`：
`--config=PATH`（profile；默认 `$XDG_CONFIG_HOME/tool-sandbox/agent.conf`，
环境变量 `TOOL_SANDBOX_AGENT_CONFIG`）、`--rw=PATH`、`--ro=PATH`、`--cwd=DIR`、
`--calls=inherit|remount`、`--calls-config` / `--no-calls-config`（导入/不导入
工具调用配置中的 `ro`/`rw` 路径）、`--home-tmpfs` / `--no-home-tmpfs`、
`--dev=minimal|full`、`--no-default-ro`、`--cgroup-base[=PATH]`。
其 profile 使用同样的 `key = value` 语法：`ro`、`rw`、`calls`、`calls_config`、
`home_tmpfs`、`dev`、`cgroup_base`、`no_default_ro`。

### 池限额

`tool-sandbox-init` 是幂等的——修改默认值后重新运行即可：

```bash
POOL_CORES=8 POOL_MEM_BYTES=$((32*1024**3)) bash ~/bin/tool-sandbox-init
```

也可以直接写 cgroup 文件（记住：`cpu.max` 是每个 100 ms 周期内的微秒数——
`800000 100000` = 8 核，`80000 100000` = 0.8 核）：

```bash
cg=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox/pool
echo $((32*1024**3)) > "$cg/memory.max"
echo '800000 100000' > "$cg/cpu.max"
echo 8192 > "$cg/pids.max"
```

### CPU 预算与沙箱内的并行度

`/sys/fs/cgroup` 在 bwrap 内不可见，否则 `nproc`、ninja、OpenMP 和
`make -j$(nproc)` 会按主机全部 CPU 计算，导致配额被超售。因此 `tool-sandbox` 会
导出 `OMP_NUM_THREADS` = 分配给该叶子的核数；GNU coreutils 的 `nproc`
（≥ 9.x）会遵循它，于是 `-j$(nproc)` 与预算保持一致。可用
`SANDBOX_SHELL_NO_CPU_ENV=1` 关闭。显式的 `--env=OMP_NUM_THREADS=1` 总是优先。

## 工具调用隔离是如何工作的（逐步）

1. LLM wrapper（opencode/qwen/dsh）读取 `SHELL` → `sandbox-shell`
2. `sandbox-shell` 解析环境变量（`SANDBOX_SHELL_*`），构造 `tool-sandbox` 的参数
3. `tool-sandbox` 加载配置文件，清除自己祖先上的异常限额，随后创建叶子 cgroup
   `pool/ts-$$-$RANDOM`
4. 把 `memory.max`、`pids.max`、`cpu.max` 从池复制进叶子（应用配置/环境/CLI 的
   覆盖）
5. 构造 bwrap 参数（PID 命名空间、挂载、显示转发……），并导出与叶子 CPU 配额
   相符的 `OMP_NUM_THREADS`
6. 子 shell 把自己的 `$BASHPID` 写入叶子的 `cgroup.procs` → 进程离开 wrapper 的
   systemd scope
7. 子 shell `exec` bwrap（会话模式下经由 `ts-exec run`），由它运行真正的 shell
   和命令
8. 退出时，`EXIT` trap 删除叶子 cgroup（必要时回退到 `cgroup.kill`）

## 共享 PID 命名空间的会话（`ts-exec`）

普通模式下每次工具调用都在*自己*的 PID 命名空间中：`ps` 只看到该次调用，而开发
服务器（`vite`、测试数据库、watcher）随调用一起消亡。启用会话后，同一个 wrapper
实例的所有调用都**出生在同一个长生命周期 PID 命名空间**里：`ps` 在调用之间共享，守护
进程能在调用之间存活，而逐次调用的挂载/网络隔离完全保留（每次调用仍运行自己的
bwrap）。

`/tmp` 与 `/var/tmp` 遵循同一作用域——在会话的调用之间共享（`--shared-tmp`，使用
`--session` 时即为默认；`--private-tmp` 恢复为每次调用一个新的 tmpfs）。会话的
`/tmp` 是 `$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.tmp` 下的一个目录，也就是
说本来就是 tmpfs，因此共享它不需要任何特权；它的生命周期与 master 相同：master
已不存在的会话从一个空的 `/tmp` 开始（正如从一个空的 PID 命名空间开始），而
`--kill-session` 会连同该目录一起清除。意义恰恰就在开发服务器这种场景：某次调用
写下的 unix socket、pid 文件或 `TMPDIR` 临时内容，下一次调用还在原地。有一个需要
知晓的边界：tmpfs 不计入 `memory.max`，因此 `/tmp` 内失控的写入者受
`/run/user/$UID` 的容量约束，而不是池的限额。

当 wrapper 随其 systemd scope 一起死亡、再也没人来调用 `--kill-session` 时，没有
什么会回收这样的目录；所以下一个启动的会话会清扫那些 master 进程号
（`<socket>.pid`）已死的目录——创建不足两分钟的目录一律放过，因为并行启动中的
会话还没有 pid 文件。

```bash
tool-sandbox --session=dev --cwd=$PWD -- ./server &      # 开发服务器继续存活
tool-sandbox --session=dev --cwd=$PWD -- ps -ef          # ……并且在这里看得见
tool-sandbox --kill-session=dev                          # 端掉整个会话
```

**如何固定名字。** 会话*名字*就是唯一的开关：同名调用共享 PID 命名空间，而一旦
有了会话，`/tmp` 与 `/var/tmp` 也随之共享。没有第二个需要打开的旋钮；固定名字
只有三种方式。

逐次调用——用参数：

```bash
tool-sandbox --session=dev --cwd=$PWD -- make -j
```

整个智能体实例——用环境变量：这才是“静态”的做法，`start-*.sh` 就是这么干的。
一旦设好，该实例的每次工具调用都会落进同一个 PID 命名空间和同一个 `/tmp`，
不必带任何参数：

```bash
export TOOL_SANDBOX_SESSION=dev                              # 启动器 / profile
systemd-run --scope --user -E TOOL_SANDBOX_SESSION=dev …     # 一个实例 = 一个世界
```

`--session=NAME` 优先于 `TOOL_SANDBOX_SESSION`：只有参数缺席时环境才补位。配置
文件里*故意***没有** `session` 这个键（写了会得到
`config: unknown key 'session'`）：会话属于某棵进程树，而不是属于这台机器。那里
的 `shared_tmp` 只说明会话的 `/tmp` *怎样*挂载；没有会话就无从共享——wrapper 会
在 stderr 上说明，并退回每次调用一个私有 tmpfs。

一次验证两半——一个 `setsid` 守护进程加一个临时文件，各由一次调用写下、被下一次
找到：

```bash
tool-sandbox --session=dev -- bash -c 'setsid sleep 300 </dev/null >/dev/null 2>&1 & echo started'
tool-sandbox --session=dev -- bash -c 'echo shared > /tmp/x'
tool-sandbox --session=dev -- bash -c 'pgrep -a sleep; cat /tmp/x'    # 11 sleep 300 / shared
tool-sandbox --session=dev --private-tmp -- bash -c 'cat /tmp/x'      # 没有这个文件
```

（用 `pgrep -a sleep` 而不是 `pgrep -f`：wrapper 自己的命令行里就含有该模式——
见*常见问题*。）

会话在磁盘上留下的不过是
`$XDG_RUNTIME_DIR/tool-sandbox/sessions/` 下的几个文件：`<name>.sock`、
`<name>.sock.pid`、`<name>.tmp`、`<name>.log`。`--kill-session` 清掉前三个；
日志比会话活得久——它是对一个再也无法对话的对象的验尸记录——介意就自己删。

**三个需要记住的边界。**

- 共享状态只与 master 同寿。`--kill-session`、登出或重启之后（这些全在
  `/run/user` 下的 tmpfs 里），同名的一次新调用会从零开始，PID 命名空间和
  `/tmp` 都是空的。名字买来的是连续性，不是持久化。
- 一个名字对所有使用它的人就是同一个世界。给两个智能体同一个
  `TOOL_SANDBOX_SESSION`，它们真的能看见、也能杀掉彼此的进程和临时文件：对同一个
  智能体的调用正合需要，在两个智能体之间则几乎总是错的，所以 `start-*.sh` 为每个
  实例生成唯一名字，而不是写死一个。
- 沙箱的 `/tmp` 不是*宿主*的 `/tmp`，任何会话名都改变不了这一点。没有
  `agent-sandbox` 时，智能体自己的文件工具（read/write/edit）运行在沙箱之外，
  写的是宿主 `/tmp`，那是另一个文件系统；跨过这条边界靠的是 bind，不是名字。
  在 `agent-sandbox` 下（默认 `--calls=inherit`），调用继承守护进程的文件系统，
  `/tmp` 对两者是同一个目录，问题随之消失。

**架构。** 每个会话有一个 `ts-exec master`（静态、零依赖的 Rust 程序，与
`tool-sandbox` 放在一起），由它持有该命名空间：

1. `master` fork 出 C1：`setsid` → `unshare(CLONE_NEWUSER)` → 写入自己的
   uid/gid map（在 unshare *之前*捕获；必须先于 PID ns 的 clone——一旦
   `pid_ns_for_children` 不同，内核就拒绝写 map）→ `unshare(CLONE_NEWPID)` →
   `unshare(CLONE_NEWNS)` → 把 `/` 置为 `rprivate`。
2. C1 fork 出 C2（`serve`，即 ns 的 init/pid 1），它挂载会话的 `/proc`——bwrap
   需要在该命名空间*内部*看到 `/proc/<pid>/ns/*`，才能
   `--namespace=pid=…` 进入其中——随后开始服务
   `$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.sock`。
3. 每次调用：`tool-sandbox` 执行 `ts-exec run`，它连接上去，*经由 serve*（绝不
   用 `setns`）fork 出一个位于命名空间**内部**的 `gate`，gate 再执行平常的 bwrap
   （去掉 `--unshare-pid`/`--die-with-parent`）并对其 `setsid`。帧协议：
   `TSX1|type|len|payload` + 通过 `SCM_RIGHTS` 传递的 pidfd。`RUN` 载荷会带上
   元素个数（`TSX2` 头），因为 argv 中本来就允许出现空字符串；`run` 先用 `PING`
   探测 master，面对早于该格式的 master 时，要么退回旧编码，要么（当调用确实
   *需要*空参数时）明确失败。
4. 拆除：杀掉客户端的进程组 → `run` 死亡 → `serve` 看到 EOF 并向 gate 发信号，
   gate 对调用所在的整个会话进程组发 SIGKILL（规范地使用 `setsid` 的守护进程会
   存活下来，正如终端语义）。`stop`（经由 pid 文件）杀掉 master → `pdeathsig`
   链清除 serve 以及命名空间内的所有进程。若 `serve` 崩溃，master 会重新拉起它。

**注意。**

- 在会话内，调用以命名空间的 root 身份运行（映射后的 uid 0）；它们在共享 bind
  挂载上创建的文件仍带主机的 uid。
- `--unshare-user` 仍用于*外层*的调用隔离；会话模式下的嵌套 bwrap 走 bwrap 的
  root 路径（不嵌套 userns）。
- cgroup 记账不变：每次调用仍在 `pool/` 下获得自己的叶子；master 位于
  `pool/master-<name>`（在任何调用的叶子之外，因此调用拆除永远不会碰到它）。
- 调试：`TSX_DEBUG=1`，日志在
  `$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.log`。
- 重新构建：`bash build.sh`（内部使用 `nix develop -f ts-exec-dev.nix`）或
  `nix build .#ts-exec`（见*部署*）。包装器按 `$TS_EXEC` → 脚本同目录 →
  `$PATH` 找到二进制。

## 下游补丁（qwen-code、dsh）

整条 `SHELL=sandbox-shell` 链路毫无意义，除非代理确实*通过 `$SHELL` 执行它的
工具调用*——而 qwen-code 与 dsh 都在各自的 shell 执行器里硬编码了
`bash`/`/bin/bash`。这些小的下游补丁让它们尊重 `$SHELL`，于是包装器（叶子
cgroup + bwrap，以及 `ts-exec` 会话）无需在代理侧改任何配置即可生效。

`patches/` 中的副本是**参考快照**；请把它们接入实际产出你的 qwen-code 与 dsh
包的那套 build/overlay（派生的 `patches` 属性）。请保持文件**名称**稳定：Nix
把单文件路径字面量加入 store 时命名为 `hash(content)-basename`，因此仅仅改个
名字就会白白改动派生的 hash（以及整个 pnpm 构建）。

| 补丁 | 改动位置 | 目的 |
|---|---|---|
| `qwen-code/qwen-code-shell-utils.patch` | `core/src/utils/shell-utils.ts` | `getShellConfiguration()` 返回 `$SHELL` → Shell 工具在 `sandbox-shell` 下运行 |
| `qwen-code/qwen-code-runtime-shell.patch` | `core/src/sandbox/runtime-shell.ts` | 内部沙箱路径（bwrap/Landlock）同样处理，那里硬编码了 `/bin/bash` |
| `dsh/dsh-bash-local.patch` | `shell/bash-local/src/index.ts` | `LocalBashExecutor` 使用 `$SHELL` 而非硬编码的 `bash` |
| `dsh/dsh-bash-sandbox.patch` | `shell/bash-sandbox/src/index.ts` | `SandboxBashExecutor.confine()` 把 `$SHELL` 透传进沙箱 argv |

版本升级后重新生成：解包新的 `src`（例如
`nix-build -E '...fetchFromGitHub...'`），先试
`patch -p1 --dry-run < <patch>`；若某个 hunk 被拒绝，就针对新源码重做该改动并用
`git diff -- <file> > <patch>` 重新生成（路径必须保留 `a/packages/...` 前缀），
然后按惯例更新打包中的 `version`/`hash`/`rev`。

## 常见问题

下面是一份确实遇到过、并且如今已被设计本身化解的问题清单：

| 症状 | 原因 | 处理 |
|---|---|---|
| 一切都以零点几核的速度蠕动 | 叶子的某个**祖先**上有残留限额（例如基础节点上的遗留值），或 `cpu.max` 单位弄错（`60000` = 0.6 核） | 自我修复：`tool-sandbox` 在每次调用前清除祖先上的异常限额（stderr 上会看到 `repaired stray ancestor limit …`；用 `TOOL_SANDBOX_NO_ANCESTOR_REPAIR=1` 关闭）；`tool-sandbox-init` 每次运行都会把基础节点重置为无限制 |
| wrapper（守护进程）与某次工具调用一起被 OOM 杀掉 | `pool/` 最终落在了 wrapper 的 scope **内部**，于是 scope 限额也管住了调用 | 重建层级（`tool-sandbox-init`）；池必须是 `app.slice/` 的兄弟节点 |
| dmesg 中出现 `fork rejected` | 基础节点上有残留的 `pids.max`，或池压力大 | 重新运行 init；调高池的 `pids.max` 或设置 `SANDBOX_SHELL_PIDS` |
| 构建要么 `make -j1`，要么吃满 64 核 | bwrap 内看不到 cgroup | 导出的 `OMP_NUM_THREADS` 修好了 `-j$(nproc)`；用 `SANDBOX_SHELL_NO_CPU_ENV=1` 关闭 |
| 旧的 `ts-*` 叶子 cgroup 不断堆积 | 被强制 `kill -9` 的沙箱跳过了 EXIT trap | 对 `pool/` 下 `cgroup.procs` 为空的叶子执行 `rmdir`（它们是空的，不会丢东西） |
| `pgrep -f` 找到并不存在的“进程” | 它匹配到了包装 shell（其 cmdline 含有该模式）；在 bwrap 内 `/proc/PID/cgroup` 读出来是 `/` | 改为主机侧读取叶子的 `cgroup.procs` |
| `cannot create cgroup …/tool-sandbox/pool`，或者池存在但什么都没被限制 | 被委派的子树是按 **uid** 划分的（`user-<uid>.slice/user@<uid>.service`）；以为是固定路径，结果把某个用户的池建在另一个用户永远不会出现的地方——而且路径写错不算错误，只是“池不见了” | 由运行时的 uid 解析（`tool-sandbox --cgroup-base` 会显示；在 user namespace 内，外部 uid 取自 `uid_map`，因为那里 `id -u` 读到 0）。非标准 slice 请设置 `CGROUP_BASE` 或配置项 `cgroup_base` |
| `/run/user/$UID` 被写满，或某会话的 `/tmp` 塞满了别人的临时文件 | 会话的共享 `/tmp` 就住在那里，并且按设计比单次调用更长寿；`mem`/`memory.max` 并不约束 tmpfs。 | 用 `du -sh $XDG_RUNTIME_DIR/tool-sandbox/sessions/*.tmp` 查看，用 `--kill-session` 拆除已死的会话（新启动的会话会清扫那些 master 已消失的目录） |
| 智能体自己的 write/edit 工具把文件放进 `/tmp`，工具调用却看不见它（反之亦然） | 两个 mount namespace 永远无法共享 `/tmp`：调用的 `/tmp` 是会话 tmpfs 或私有 tmpfs。**只有**在不用 `agent-sandbox` 或用 `--calls=remount` 时才会发生 | 用 `agent-sandbox` 启动守护进程（默认 `--calls=inherit` 让 `/tmp` 就是守护进程自己的 `/tmp`，无需会话名）。否则把临时内容放在两侧都够得着的地方：cwd（总是 rw）或配置里的 `rw = /abs/dir` |
| 守护进程看得到某个白名单路径，工具调用却看不到（`~/.ssh`、第二个工作副本） | 该路径只写在智能体 profile 里，不在调用的配置里——`remount` 模式下调用会按 `tool-sandbox` 的配置重建白名单 | 用 `agent-sandbox`（inherit）时不会发生：两者看到同一份文件系统。`remount` 模式下把路径加进 `~/.config/tool-sandbox/config` |
| 守护进程进沙箱后每次调用都报 `cannot create cgroup …` | 委派的 cgroup 子树没有以 rw 挂进守护进程的 mount ns（或 `tool-sandbox-init` 从未运行） | 子树存在时 `agent-sandbox` 会自动挂载，否则给出警告；先在宿主机运行一次 `tool-sandbox-init`，并用 `agent-sandbox --cgroup-base` 检查 |
| 重启后智能体“忘了”会话库 / auth | `$HOME` 是 tmpfs，而智能体的状态目录不在 profile 里 | 在 profile 中加 `rw = ~/.local/share/<智能体>`（或等价路径）——见 `profiles/` |
| `npm i -g`、`cargo install`、`pip install --user` 成功却随即消失 | 它们写进了替代真实 `$HOME` 的 tmpfs | 装进项目（`.venv`、`node_modules`、`target/`），或把确切的安装前缀加进 profile |
| 在带 **`--session`** 的 wrapper 里**每一次**工具调用都以 `bwrap: --setenv takes two arguments` 失败，而 read/write 工具照常工作 | bwrap 从未拿到完整的 argv：v2 之前的 `RUN` 载荷用 `\0\0` 分隔 argv，于是它在**第一个空元素处被静默截断**——而光秃秃的 `--env=K=` 恰好就是 `--setenv K ""`。每当 `OPENCODE_TERMINAL` 未设置时，`sandbox-shell` 都会发出 `--env=OPENCODE_TERMINAL=`，因此除 opencode（它会导出该变量）之外的任何启动器，都会在第一次调用就杀掉自己的会话 | `RUN` 载荷 v2 携带元素个数（见 `ts-exec.rs`）；客户端先用 `PING` 探测 master，然后要么使用旧编码，要么明确拒绝，且 `sandbox-shell` 不再转发空值。由旧二进制建立的会话必须重建：`tool-sandbox --kill-session=NAME` |

诊断限流——沿祖先链走一遍并读出计数器：

```bash
base=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox
for c in "$base/.." "$base" "$base/pool"; do
  printf '%-60s cpu.max=%s memory.max=%s\n' "${c}" "$(cat $c/cpu.max)" "$(cat $c/memory.max)"
done
grep -E 'nr_periods|nr_throttled|throttled_usec' "$base/cpu.stat"
```

如果*祖先*上的 `nr_throttled` 接近 `nr_periods`，说明限制来自叶子之上。OOM
归因：`dmesg | grep 'Memory cgroup out of memory'`——消息里的 cgroup 路径能区分
wrapper（`app.slice/run-*`）与工具调用叶子（`pool/ts-*`）。

## 许可

GPL-3.0-or-later —— 见 [`LICENSE`](LICENSE)；每个源文件都带有对应的
`SPDX-License-Identifier` 头。

例外：`patches/` 目录中是派生自上游项目的下游补丁参考快照，它们仍受各自许可
约束——qwen-code 为 Apache-2.0，deepseek-harness 为 MIT。此处收录仅作文档用途。

## 作者

为 NixOS 上的 LLM 工具调用隔离而作。

**本仓库的全部内容——包括本 README、shell 脚本、`ts-exec.rs`、测试以及补丁参考
副本——完全由 Qwen 与 DeepSeek 模型生成**（经由作者的 agent 框架）；没有任何
一行是手写的。

## 致谢

感谢 «Смаке» 和 «Трастпонт» 提供的计算资源。
