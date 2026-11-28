# tool-sandbox — двухуровневая песочница для изоляции tool-вызовов LLM

[English](README.md) · **Русский** · [中文](README.zh.md)

## Обзор

`tool-sandbox` — лёгкая система песочниц, которая изолирует процессы,
выполняющие tool-вызовы LLM (shell-команды, запускаемые AI-агентами вроде
opencode, qwen-code и deepseek-harness), в отдельные окружения из cgroup +
пространств имён.

Каждый tool-вызов выполняется внутри контейнера **bubblewrap** с изоляцией
PID, IPC, UTS и (по желанию) сетевого пространства имён, попадая в собственную
**листовую cgroup v2** с явными лимитами ресурсов и убираясь автоматически при
выходе. Опциональное **общее PID-пространство имён на сессию** (`ts-exec`)
позволяет dev-серверам и watcher'ам переживать несколько tool-вызовов, сохраняя
при этом изоляцию каждого вызова.

## Архитектура: двухуровневая модель ресурсов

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

**Уровень 1 — лимиты wrapper'а** (systemd scope, на сервис): сам демон
получает скромные лимиты (например, 2 ГБ RAM, 2 ядра). На tool-вызовы они не
должны распространяться **никогда**.

**Уровень 2 — пул tool-вызовов** (постоянная cgroup, общая для всех
wrapper'ов): `pool/` несёт настоящий бюджет (по умолчанию 16 ГБ / 6 ядер /
4096 процессов). Каждый tool-вызов получает собственный **листовой cgroup** под
`pool/` с лимитами, скопированными из пула (или перезаписанными), и этот лист
удаляется при выходе.

### Ограничение cgroup v2 (почему `pool/` — сосед `app.slice/`)

В cgroup v2 действующий лимит процесса — **минимум** по всей цепочке
предков: потомок может только ужесточить лимит, но не поднять его
(проверено экспериментально на `stress-ng`: потомок с `memory.max=4G` внутри
родителя с `memory.max=1G` получает OOM-kill от *родителя* на 1G). Поэтому:

```
user@1000.service                    (no limit)
├── app.slice/
│   └── run-PID.scope               (2G)  ← daemon only
│
└── tool-sandbox/                    (no limit — MUST stay unlimited)
    └── pool/                        (16G, 6 cores) ← all tool calls
        └── ts-xxxxx/                (copied from pool) ← one tool call
```

`tool-sandbox/` — **сосед** `app.slice/`. Когда дочерняя оболочка вызова
записывает свой `$BASHPID` в `ts-xxxxx/cgroup.procs`, процесс полностью
покидает scope systemd, и лимит 2G wrapper'а на него больше не действует.

Два следствия, которые стоит помнить:

1. **Любой лимит на предке `pool/` молча ограничивает каждый tool-вызов** —
   базовый узел обязан оставаться безлимитным (инструменты чинят это сами,
   см. *Частые проблемы*).
2. **`cpu.max` — это `"<quota> <period>"` в микросекундах**: `N` ядер =
   `N*100000 100000`. `60000 100000` — это **0.6 ядра**, а не 6.

## Файлы

| Файл | Назначение |
|---|---|
| `tool-sandbox` | Основной скрипт: создаёт листовую cgroup на вызов, чинит чужие лимиты на предках, собирает аргументы bwrap, запускает команду в песочнице |
| `tool-sandbox-init` | Одноразовая настройка: создаёт иерархию, задаёт лимиты пула, снимает лимиты с базы, включает контроллеры (`--cgroup-base` печатает определённый путь) |
| `tool-sandbox-init.service` | User-юнит systemd для запуска `tool-sandbox-init` при загрузке |
| `sandbox-shell` | Shell-обёртка, превращающая переменную окружения `SHELL` в вызовы `tool-sandbox` |
| `ts-exec.rs` | Однофайловый Rust-демон без зависимостей: общее PID-пространство имён на сессию. Сборка: `bash build.sh` (nix dev shell, обычный `rustc`, статический) |
| `build.sh` / `ts-exec-dev.nix` | Сборка ts-exec (`nix develop -f ts-exec-dev.nix --command sh -c 'eval "$BUILD_CMD"'`; статический переносимый бинарник) |
| `flake.nix` / `ts-exec-pkg.nix` | Установка ts-exec: `nix profile add .#ts-exec`, `nix develop` и overlay для NixOS (`overlays.default`, только `x86_64-linux`) |
| `tests/` | `cgroup-base-test.sh`, `config-test.sh`, `session-e2e.sh`, `ts-exec-smoke.sh` |
| `start-opencode-web.sh`, `start-qwen.sh`, `start-dsh-web.sh` | Запуск агентов с песочницей и сессией (systemd scope, `SHELL=sandbox-shell`) |
| `LICENSE` | GPL-3.0-or-later (полный текст) |
| `patches/qwen-code/`, `patches/dsh/` | Эталонные копии патчей к агентам (см. *Патчи для агентов*) |
| `README.md` / `README.ru.md` / `README.zh.md` | Этот файл и его переводы |

## Установка

Требования: Linux с **cgroup v2**, **bubblewrap**, **systemd --user**
(`loginctl enable-linger $USER`). Поддерево cgroup определяется по uid того, кто
запускает скрипт (`user.slice/user-UID.slice/user@UID.service`), так что
никакой UID не зашит: один и тот же набор скриптов работает для любого
пользователя, в user-юните или в scope. `tool-sandbox --cgroup-base` печатает
определённый путь; `CGROUP_BASE=…` (или `cgroup_base = …` в конфиге)
перезаписывает его.

```bash
# 1. Установить скрипты (на ФС без noexec)
install -m755 tool-sandbox tool-sandbox-init sandbox-shell start-*.sh ~/bin/

# 2. Поднять пул (и на каждую загрузку)
mkdir -p ~/.config/systemd/user
install -m644 tool-sandbox-init.service ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now tool-sandbox-init.service

# 3. Запустить агента в песочнице
SHELL=~/bin/sandbox-shell ~/bin/start-qwen.sh serve
```

`ts-exec` можно взять из flake вместо `build.sh` — обёртка находит его по
цепочке `$TS_EXEC` → рядом со скриптом → `$PATH`, так что достаточно поставить
сам бинарник:

```bash
nix build .#ts-exec && ./result/bin/ts-exec   # проверить бинарник
nix profile add .#ts-exec                     # или: /path/to/repo#ts-exec
nix develop                                   # shell для сборки (= -f ts-exec-dev.nix)
```

На хосте с NixOS лучше использовать overlay: он собирает `ts-exec` на собственном
nixpkgs системы (дериват — обычный `final.callPackage ./ts-exec-pkg.nix { }`),
поэтому рядом с системой не появляется вторая копия rustc/gcc:

```nix
# flake inputs
inputs.tool-sandbox.url = "github:sss123next/llm-tool-calling-sandbox";

# module
{ pkgs, ... }: {
  nixpkgs.overlays = [ inputs.tool-sandbox.overlays.default ];
  environment.systemPackages = [ pkgs.ts-exec ];   # или users.users.u.packages
}
```

Input `nixpkgs` — это `flake:nixpkgs`, то есть куда смотрит ваш реестр, — та же
конвенция, что и `import <nixpkgs> { }` в `ts-exec-dev.nix`; `flake.lock`
намеренно не закоммичен: lock приковал бы к зеркалу одной машины и пересобрал
бы весь тулчейн рядом с системным. Нужный input можно назвать явно:
`--override-input nixpkgs <ref>`. Пакет собран только для `x86_64-linux`,
потому что FFI (включая номера syscall) в `ts-exec.rs` объявлено вручную.

Проверка (пул живёт там, где делегирование systemd именно *этого* uid —
`--cgroup-base` печатает ровно то, что определяют сами скрипты):

```bash
cg=$(bash ~/bin/tool-sandbox --cgroup-base)   # /sys/fs/cgroup/user.slice/user-<uid>.slice/user@<uid>.service/tool-sandbox
cat "$cg/pool/memory.max"   # 17179869184
cat "$cg/cpu.max"           # max 100000  (базовый узел остаётся безлимитным)
```

Скрипты `start-*.sh` — тонкие обёртки `systemd-run --scope`: они задают лимиты
уровня 1, экспортируют `SHELL=sandbox-shell` и уникальное
`TOOL_SANDBOX_SESSION` на экземпляр (см. *Сессии с общим PID-пространством*);
числа подстройте под своё железо или соберите собственный лаунчер:

```bash
systemd-run --scope --user \
  -E SHELL="$HOME/bin/sandbox-shell" \
  -E TOOL_SANDBOX_SESSION="qwen-$$-$RANDOM" \
  -p MemoryMax=2G -p CPUQuota=200% -p MemorySwapMax=0 \
  qwen serve
```

## Конфигурация

Три слоя, по убыванию приоритета: **флаги CLI** → **файл конфигурации** →
**значения пула**. Переменные окружения задают значения по умолчанию на вызов
(ведут себя как ввод CLI: они важнее файла конфигурации).

### Файл конфигурации

Расположение, выигрывает первое совпадение:

1. `--config=PATH`
2. `$TOOL_SANDBOX_CONFIG` (*пустое* значение полностью отключает конфиг)
3. `${XDG_CONFIG_HOME:-$HOME/.config}/tool-sandbox/config`

Файл перечитывается на **каждом** tool-вызове, так что правки действуют со
следующего вызова без перезапуска агента.

**Синтаксис.** Строки `key = value`; пробелы вокруг ключа и значения
срезаются. Комментарии начинаются с `#` или `;` — комментарий в всю строку
должен стоять в колонке 1 (после возможного отступа), перед строчным обязан
стоять пробел (`ro = /opt/data # keep`). Строки без `=` игнорируются;
неизвестные ключи выводятся на stderr.

**Раскрытие значений.** `~` в начале раскрывается в `$HOME`, и далее значения
раскрываются оболочкой, так что работают `$VAR`, `${VAR}` и `~user`. Из-за
этого файл является **доверяемым входом** — держите его в своей собственности
и не доступным на запись группе/окружающим.

**Ключи.**

| Ключ | Повторяется | Значение |
|---|---|---|
| `mem` | нет | `memory.max` на вызов (`2G`, `512M`; можно просто байты) |
| `mem_high` | нет | `memory.high` на вызов (мягкое ограничение перед жёстким лимитом) |
| `cpu` | нет | CPU на вызов: ядра (`2`), проценты (`150%`) или сырое `"200000 100000"` мкс |
| `pids` | нет | Максимум процессов на вызов |
| `cgroup_base` | нет | Используемое поддерево cgroup (по умолчанию: автоопределение по uid) |
| `shared_tmp` | нет | `1` (по умолчанию при сессии) — общие `/tmp` и `/var/tmp` между вызовами одной сессии; `0` — свежий tmpfs на каждый вызов |
| `ro` | да | Дополнительное read-only bind внутри песочницы |
| `rw` | да | Дополнительное read-write bind внутри песочницы |

**Семантика bind (белый список).**

- Биндятся только **существующие** пути: отсутствующие записи `ro` молча
  пропускаются (профиль может перечислять необязательные пути), отсутствующие
  `rw` дают предупреждение на stderr (опечатка в записываемом пути заслуживает
  внимания).
- Все пользовательские bind'ы и bind рабочего каталога выдаются **от родителя к
  потомку** (самый глубокий путь последним), поэтому read-only запись *внутри*
  read-write дерева — или внутри (rw) рабочего каталога — действительно
  остаётся read-only.
- `ro`/`rw` не заменяют bind рабочего каталога агента, а добавляются к нему.

**Пример** (`~/.config/tool-sandbox/config`):

```ini
mem  = 2G           # лимит памяти на вызов (иначе: наследуется из пула)
cpu  = 2            # ядра, или "150%", или сырое "200000 100000"
pids = 512

ro = $HOME/.config/myapp/knowledge   # каталог знаний виден, но неприкосновенен
ro = /usr/share/zoneinfo
rw = $HOME/projects                  # единственное записываемое место вне cwd
```

**Профили на агента.** Направьте каждый лаунчер на свой файл вместо
общего:

```bash
systemd-run --scope --user -E TOOL_SANDBOX_CONFIG=$HOME/.config/tool-sandbox/build ...
TOOL_SANDBOX_CONFIG= bash tool-sandbox -- true      # пустое значение: без конфига
```

Тесты: `bash tests/config-test.sh`.

### Переменные окружения

Читаются `tool-sandbox` / `tool-sandbox-init`:

| Переменная | По умолчанию | Описание |
|---|---|---|
| `CGROUP_BASE` | автоопределение | Используемое поддерево cgroup; важнее `cgroup_base` из конфига. Порядок поиска: собственный путь под `user@UID.service` → реальный uid (`uid_map` вне пространства имён, его **внешний** uid внутри него, где `id -u` возвращает 0) → `XDG_RUNTIME_DIR` |
| `TOOL_SANDBOX_PROC` | `/proc` | Откуда читать `self/cgroup` и `self/uid_map` (тестовый крючок для ветвей, работающих только на хосте) |

Читаются `sandbox-shell` (задавайте до запуска wrapper'а):

| Переменная | По умолчанию | Описание |
|---|---|---|
| `SANDBOX_SHELL_MEM` | значение пула | Лимит памяти на вызов (`4G`, `512M`) |
| `SANDBOX_SHELL_PIDS` | значение пула | Максимум PID на вызов |
| `SANDBOX_SHELL_CPU` | значение пула | Квота CPU на вызов (`4`, `250%`, сырое `"quota period"`) |
| `SANDBOX_SHELL_NO_CPU_ENV` | не задана | `1` = не экспортировать `OMP_NUM_THREADS` |
| `SANDBOX_SHELL_NO_NET` | не задана | `1` = изолировать сеть |
| `SANDBOX_SHELL_GPU` | не задана | `1` = забиндить `/dev/dri` |
| `SANDBOX_SHELL_DBUS` | не задана | `1` = забиндить сокет D-Bus |
| `SANDBOX_SHELL_NO_X11` | не задана | `1` = выключить X11 |
| `SANDBOX_SHELL_NO_AUDIO` | не задана | `1` = выключить PulseAudio |
| `SANDBOX_SHELL_REAL` | bash | Оболочка, используемая *внутри* песочницы |
| `SANDBOX_SHELL_RW` | пусто | Дополнительные read-write пути через двоеточие |
| `SANDBOX_SHELL_NO_POOL` | не задана | `1` = обойти общий пул |
| `SANDBOX_SHELL_TS` | поиск в `$PATH`, `~/bin` | Путь к скрипту `tool-sandbox` |
| `TOOL_SANDBOX_SESSION` | пусто | Имя сессии: каждый вызов выполняется в этом общем PID-пространстве |
| `TOOL_SANDBOX_CONFIG` | (см. выше) | Путь к файлу конфигурации; пустое значение отключает его |
| `TOOL_SANDBOX_NO_ANCESTOR_REPAIR` | не задана | `1` = выключить самопочинку лимитов на предках |
| `TS_EXEC` | см. порядок поиска | Путь к бинарнику `ts-exec` |

### Флаги CLI

`tool-sandbox [options] -- command …`:
`--mem=`, `--mem-high=`, `--pids=`, `--cpu=` (переопределение лимитов),
`--cwd=DIR`, `--name=NAME` (имя листового cgroup), `--config=PATH`,
`--env=K=V` (повторяется), `--no-x11`, `--session=NAME`,
`--kill-session=NAME`, `--cgroup-base` (напечатать определённое поддерево и
выйти; `--cgroup-base=PATH` задаёт его), `--tmpfs=PATH` (дополнительный монтаж
tmpfs), `--shared-tmp` / `--private-tmp` (общие `/tmp`+`/var/tmp` между
вызовами сессии — что там и есть по умолчанию — либо свежий tmpfs на каждый
вызов). `tool-sandbox --help` печатает полный список.

### Лимиты пула

`tool-sandbox-init` идемпотентен — поправьте значения по умолчанию и
перезапустите:

```bash
POOL_CORES=8 POOL_MEM_BYTES=$((32*1024**3)) bash ~/bin/tool-sandbox-init
```

Можно писать в файлы cgroup напрямую (помните: `cpu.max` — это мкс на период в
100 мс — `800000 100000` = 8 ядер, `80000 100000` = 0.8):

```bash
cg=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox/pool
echo $((32*1024**3)) > "$cg/memory.max"
echo '800000 100000' > "$cg/cpu.max"
echo 8192 > "$cg/pids.max"
```

### Бюджет CPU и параллелизм внутри песочницы

`/sys/fs/cgroup` внутри bwrap не виден, поэтому `nproc`, ninja, OpenMP и
`make -j$(nproc)` иначе посчитали бы все CPU машины и превысили бы квоту.
Поэтому `tool-sandbox` экспортирует `OMP_NUM_THREADS` = число ядер, выделенных
листу; GNU coreutils `nproc` (≥ 9.x) его учитывает, так что `-j$(nproc)`
следует бюджету. Отключение — `SANDBOX_SHELL_NO_CPU_ENV=1`. Явное
`--env=OMP_NUM_THREADS=1` всегда важнее.

## Как устроена изоляция tool-вызова (по шагам)

1. LLM wrapper (opencode/qwen/dsh) читает `SHELL` → `sandbox-shell`
2. `sandbox-shell` разбирает переменные окружения (`SANDBOX_SHELL_*`) и собирает
   аргументы `tool-sandbox`
3. `tool-sandbox` читает файл конфигурации, снимает чужие лимиты со своих
   предков, затем создаёт листовую cgroup `pool/ts-$$-$RANDOM`
4. Копирует `memory.max`, `pids.max`, `cpu.max` из пула в лист (с учётом
   переопределений из конфига/окружения/CLI)
5. Собирает аргументы bwrap (PID-пространство имён, монтирования, проброс
   дисплея, …) и экспортирует `OMP_NUM_THREADS` согласно квоте CPU листа
6. Дочерняя оболочка записывает свой `$BASHPID` в `cgroup.procs` листа →
   процесс покидает scope wrapper'а
7. Оболочка через `exec` заменяется bwrap (в режиме сессии — через `ts-exec run`), который и
   запускает настоящую оболочку с командой
8. При выходе trap `EXIT` удаляет листовую cgroup (с запасным вариантом через
   `cgroup.kill`)

## Сессии с общим PID-пространством (`ts-exec`)

В обычном режиме каждый tool-вызов попадает в *своё* PID-пространство имён:
`ps` показывает только этот вызов, а dev-серверы (`vite`, тестовые БД,
watcher'ы) умирают вместе с вызовом. С сессией все вызовы одного экземпляра
wrapper'а **рождаются в одном долгоживущем PID-пространстве**: `ps` общий для
всех вызовов, демоны переживают их, а изоляция монтирований/сети на вызов
сохраняется полностью (каждый вызов по-прежнему выполняет собственный bwrap).

`/tmp` и `/var/tmp` живут в той же области видимости — общие для вызовов сессии
(`--shared-tmp`, по умолчанию при `--session`; `--private-tmp` возвращает
свежий tmpfs на каждый вызов). `/tmp` сессии — это каталог
`$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.tmp`, т. е. и так tmpfs, так что
для расшаривания привилегии не нужны, а время жизни у него — как у мастера: у
сессии без мастера `/tmp` начинается пустым (как и пустым PID-пространством), а
`--kill-session` убирает каталог вместе с сессией. Смысл ровно в случае
dev-сервера: unix-сокет, pid-файл или мусор `TMPDIR`, записанные одним вызовом,
оказываются на месте для следующего. Одно ограничение стоит знать: tmpfs не
учитывается `memory.max`, так что неосторожный писатель в `/tmp` ограничен
размером `/run/user/$UID`, а не лимитами пула.

Когда wrapper умирает вместе со своим systemd scope и `--kill-session` позвать
некому, такой каталог не убирает никто — поэтому следующая стартующая сессия
метёт те, у которых pid мастера (`<socket>.pid`) мёртв; всё, что моложе двух
минут, не трогается, потому что у стартующей параллельно сессии pid-файла ещё
нет.

```bash
tool-sandbox --session=dev --cwd=$PWD -- ./server &      # dev-сервер переживает вызов
tool-sandbox --session=dev --cwd=$PWD -- ps -ef          # ...и виден отсюда
tool-sandbox --kill-session=dev                          # снести всю сессию
```

Обычно флаг руками не передают: `start-*.sh` экспортируют
`TOOL_SANDBOX_SESSION` в scope сервера, а `tool-sandbox` подхватывает его из
окружения.

**Архитектура.** На каждую сессию существует `ts-exec master` (статический
Rust, без зависимостей, рядом с `tool-sandbox`), который и владеет
пространством имён:

1. `master` форкает C1: `setsid` → `unshare(CLONE_NEWUSER)` → запись собственных
   uid/gid maps (снимаются *до* unshare; обязаны предшествовать clone PID —
   ядро отказывается писать maps, когда `pid_ns_for_children` уже отличается) →
   `unshare(CLONE_NEWPID)` → `unshare(CLONE_NEWNS)` → `/` делается `rprivate`.
2. C1 форкает C2 (`serve`, ns init/pid 1), который монтирует `/proc` сессии —
   bwrap нуждается в `/proc/<pid>/ns/*` *внутри* пространства имён, чтобы
   войти в него через `--namespace=pid=…`, — затем обслуживает
   `$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.sock`.
3. Каждый вызов: `tool-sandbox` исполняет `ts-exec run`, тот подключается,
   форкает `gate` **внутрь** пространства имён (через serve, никогда не
   `setns`), и gate исполняет обычный bwrap (без
   `--unshare-pid`/`--die-with-parent`) и `setsid`'ит его. Протокол кадров:
   `TSX1|type|len|payload` + `SCM_RIGHTS` pidfd. Payload `RUN` считает свои
   элементы (заголовок `TSX2`), потому что argv вправе содержать пустые
   строки; `run` сначала пробует мастера через `PING` и либо откатывается к
   старому кодированию, либо громко отказывается (если вызову пустой аргумент
   *нужен*) против мастера, пережившего смену формата.
4. Разбор: убить группу процессов клиента → умирает `run` → `serve` видит EOF и
   бьёт по gate, а тот SIGKILL'ит всю сессионную группу вызова (настоящие
   `setsid`-демоны выживают, ровно как в семантике терминала). `stop` (по
   pid-файлу) убивает master → цепочка `pdeathsig` вычищает serve и все
   процессы в пространстве имён. Если `serve` падает, master поднимает его
   заново.

**Замечания.**

- Внутри сессии вызовы работают от root пространства имён (uid 0 с маппингом);
  файлы, которые они создают на общих bind-монтированиях, несут хостовый uid.
- `--unshare-user` остаётся для *внешней* изоляции вызова; вложенный bwrap в
  режиме сессии использует путь bwrap от root (без вложенного userns).
- Учёт по cgroup не меняется: каждый вызов получает свой лист под `pool/`;
  мастер живёт в `pool/master-<name>` (вне листа любого вызова, поэтому
  разбор вызова его никогда не касается).
- Отладка: `TSX_DEBUG=1`, лог в `$XDG_RUNTIME_DIR/tool-sandbox/sessions/<name>.log`.
- Пересборка: `bash build.sh` (использует `nix develop -f ts-exec-dev.nix`) или
  `nix build .#ts-exec` (см. *Установка*). Обёртка находит бинарник по цепочке
  `$TS_EXEC` → рядом со скриптом → `$PATH`.

## Патчи для агентов (qwen-code, dsh)

Вся цепочка `SHELL=sandbox-shell` бессмысленна, пока агент действительно
*не выполняет свои tool-вызовы через `$SHELL`* — а и qwen-code, и dsh хардкодят
`bash`/`/bin/bash` в своих исполнителях shell. Эти небольшие патчи «вниз по
течению» заставляют их уважать `$SHELL`, так что обёртка (листовой cgroup +
bwrap, а также сессии `ts-exec`) подключается без всяких изменений конфига на
стороне агента.

Копии в `patches/` — **эталонные снимки**; подключите их к тому build/overlay,
который производит ваши пакеты qwen-code и dsh (атрибут `patches` деривата).
Сохраняйте **имена** файлов стабильными: Nix добавляет одиночный файл в стор
как `hash(content)-basename`, поэтому один только переименование бессмысленно
меняет хэш деривата (и всю сборку pnpm).

| Патч | Затрагивает | Назначение |
|---|---|---|
| `qwen-code/qwen-code-shell-utils.patch` | `core/src/utils/shell-utils.ts` | `getShellConfiguration()` возвращает `$SHELL` → Shell tool работает под `sandbox-shell` |
| `qwen-code/qwen-code-runtime-shell.patch` | `core/src/sandbox/runtime-shell.ts` | То же для внутреннего пути песочницы (bwrap/Landlock), где был хардкод `/bin/bash` |
| `dsh/dsh-bash-local.patch` | `shell/bash-local/src/index.ts` | `LocalBashExecutor` использует `$SHELL` вместо хардкода `bash` |
| `dsh/dsh-bash-sandbox.patch` | `shell/bash-sandbox/src/index.ts` | `SandboxBashExecutor.confine()` передаёт `$SHELL` через argv песочницы |

Перегенерация после повышения версии: распакуйте новый `src` (например,
`nix-build -E '...fetchFromGitHub...'`), попробуйте
`patch -p1 --dry-run < <patch>`; на отклонённом хунке повторите правку против
нового исходника и перегенерируйте через `git diff -- <file> > <patch>`
(пути должны сохранить префиксы `a/packages/...`), затем обычным порядком
поднимите `version`/`hash`/`rev` в упаковке.

## Частые проблемы

Короткий каталог неполадок, которые действительно встречались и теперь
снимаются самой конструкцией:

| Симптом | Причина | Решение |
|---|---|---|
| Всё ползает на доле ядра | Чужой лимит на **предке** листов (например, остатки на базовом узле) или ошибка единиц в `cpu.max` (`60000` = 0.6 ядра) | Самопочинка: `tool-sandbox` перед каждым вызовом снимает чужие лимиты с предков (`repaired stray ancestor limit …` на stderr; отключается `TOOL_SANDBOX_NO_ANCESTOR_REPAIR=1`), а `tool-sandbox-init` при каждом запуске возвращает базе безлимит |
| Wrapper (демон) получает OOM-kill вместе с tool-вызовом | `pool/` оказался **внутри** scope wrapper'а, так что лимит scope ограничивает и вызовы | Пересоздать иерархию (`tool-sandbox-init`); пул обязан быть соседом `app.slice/` |
| `fork rejected` в dmesg | Остаточный `pids.max` на базовом узле или давление в пуле | Перезапустить init; поднять `pids.max` пула или задать `SANDBOX_SHELL_PIDS` |
| Сборки делают `make -j1` или во все 64 ядра | Внутри bwrap не видно cgroup | Экспортируемый `OMP_NUM_THREADS` чинит `-j$(nproc)`; `SANDBOX_SHELL_NO_CPU_ENV=1` для отмены |
| Старые листовые cgroup `ts-*` копятся | Принудительный `kill -9` песочницы пропустил trap EXIT | `rmdir` листов с пустым `cgroup.procs` под `pool/` (они пусты, терять нечего) |
| `pgrep -f` находит «процессы», которых нет | Он матчится на shell wrapper'а, в cmdline которого есть шаблон; внутри bwrap `/proc/PID/cgroup` читается как `/` | Читайте `cgroup.procs` листа со стороны хоста |
| `cannot create cgroup …/tool-sandbox/pool`, или пул есть, но ничего не ограничено | Делегированное поддерево привязано к **uid** (`user-<uid>.slice/user@<uid>.service`); предположение о фиксированном пути поместило пул одного пользователя туда, где пул другого никогда не бывает, — а неверный путь не ошибка, а просто отсутствующий пул | Определяется по работающему uid (`tool-sandbox --cgroup-base` его показывает; внутри user namespace внешний uid берётся из `uid_map`, поскольку `id -u` там читает 0). Для нестандартного slice задайте `CGROUP_BASE` или `cgroup_base` в конфиге |
| `/run/user/$UID` заполняется, или `/tmp` сессии забит чужим мусором | Общий `/tmp` сессии живёт именно там и по замыслу переживает вызовы; `mem`/`memory.max` tmpfs не ограничивают. | Смотрите через `du -sh $XDG_RUNTIME_DIR/tool-sandbox/sessions/*.tmp`, мёртвые сессии снимайте через `--kill-session` (стартующая сессия метёт каталоги, у которых мастер исчез) |
| В wrapper'е с **`--session` каждый** tool-вызов умирает с `bwrap: --setenv takes two arguments`, хотя read/write инструменты продолжают работать | bwrap не получил свой argv целиком: payload `RUN` до версии v2 разделял argv как `\0\0`, поэтому он **молча обрезался на первом пустом элементе** — а голый `--env=K=` это ровно `--setenv K ""`. `sandbox-shell` отправлял `--env=OPENCODE_TERMINAL=`, когда эта переменная не была задана, так что любой лаунчер кроме opencode (который её экспортирует) убивал собственную сессию первым же вызовом | Payload `RUN` v2 несёт счётчики элементов (см. `ts-exec.rs`); клиент пробует мастера через `PING` и либо использует старое кодирование, либо отказывается громко, а `sandbox-shell` больше не пересылает пустые значения. Сессии, заведённые старым бинарником, нужно пересоздать: `tool-sandbox --kill-session=NAME` |

Диагностика троттлинга — пройдите по цепочке предков и прочитайте счётчики:

```bash
base=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/tool-sandbox
for c in "$base/.." "$base" "$base/pool"; do
  printf '%-60s cpu.max=%s memory.max=%s\n' "${c}" "$(cat $c/cpu.max)" "$(cat $c/memory.max)"
done
grep -E 'nr_periods|nr_throttled|throttled_usec' "$base/cpu.stat"
```

`nr_throttled`, близкий к `nr_periods` на *предке*, означает, что вас
ограничивают выше листов. Атрибуция OOM: `dmesg | grep 'Memory cgroup out of
memory'` — путь cgroup в сообщении различает wrapper (`app.slice/run-*`) и
листовой вызов (`pool/ts-*`).

## Лицензия

GPL-3.0-or-later — см. [`LICENSE`](LICENSE); каждый исходный файл несёт
соответствующий заголовок `SPDX-License-Identifier`.

Исключение: каталог `patches/` содержит эталонные снимки патчей, производных от
сторонних проектов, которые остаются под собственными лицензиями — qwen-code
это Apache-2.0, deepseek-harness — MIT. Они приведены здесь исключительно для
документации.

## Автор

Создано для изоляции tool-вызовов LLM на NixOS.

**Всё в этом репозитории — этот README, shell-скрипты, `ts-exec.rs`, тесты и
эталонные копии патчей — сгенерировано полностью моделями Qwen и DeepSeek**
(через агентскую обвязку автора); ни одна строка не написана руками.

## Благодарности

Благодарности «Смаке» и «Трастпонт» за предоставленные вычислительные мощности.
