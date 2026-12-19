# Github 自托管运行器 维护脚本

## Python 管理器

推荐使用 `python3 manager.py` 管理新建或显式导入的 runner。需要 **Linux、Python 3.12+ 和 tmux**，自动安装包选择支持 x64/arm64。管理器不运行守护进程；命令结束后 runner 留在 tmux 中运行。原 Bash 脚本保留供未迁移的 runner 使用。

业务参数通过命令行或保存的配置传递，不读取 `RUNNER_URL`、`RUNNER_TOKEN`、`RUNNER_FILE` 等环境变量。以下命令中的 `demo` 是组名，名称允许字母、数字、下划线和连字符，首字符必须是字母或数字。

### 创建与扩容

```bash
python3 manager.py create \
  --url https://github.com/OWNER/REPO \
  --token '<token>' \
  --dir /path/to/runners \
  --count 10 --labels label1,label2 \
  --runner-file /path/to/actions-runner-linux-x64-2.333.0.tar.gz \
  demo

# 扩容到 11 个；不是再增加 11 个
python3 manager.py create --count 11 --token '<token>' demo
```

首次创建必须提供 `--dir`、`--url`、`--count` 和 `--token`。`--labels` 可省略；目录、URL、标签、运行代理和安装包信息会保存。同组后续 create 可省略这些参数；显式指定与现有配置冲突的值会报错。相同目标重复 create 不新增实例，缩容必须使用 remove。创建不会自动启动新增实例。

实例从 0 编号，名称为 `<组名>-<短hostname>-<补零索引>`，宽度取决于最大下标。因此 10→11 会把 `demo-host-0` 改为 `demo-host-00`，100→101 会把 `demo-host-00` 改为 `demo-host-000`。跨位数变更会等待受影响的 runner 停止，注销旧名称、重命名目录、重新注册，并恢复原先运行的保留实例。工作目录和日志随实例目录保留。

注册和注销都统一使用 `--token`，来自 GitHub runner 配置页面；跨位数操作将同一值传入两个步骤，具体权限由 GitHub 校验。管理器不保存或打印 token；token 过期或权限不足时，提供新的 token 重试同一命令即可。命令行参数可能被同机进程列表查看。

### 启动、状态与停止

```bash
python3 manager.py start demo       # omit demo to start all groups on this host
python3 manager.py status demo
python3 manager.py status          # 本机各组汇总
python3 manager.py status -v demo   # 每个 runner 的状态、当前/上次任务
python3 manager.py status -vv demo  # 每个字段单独一行
python3 manager.py status -vvv demo # 额外显示非 stopped runner 的最后 5 行 tmux 日志
python3 manager.py info demo       # 版本、路径、tmux
python3 manager.py status --json
python3 manager.py status --verbose --json demo
python3 manager.py status -vv --remote host-a --remote user@host-b
python3 manager.py stop --timeout 3600 demo  # omit demo to stop all groups
python3 manager.py stop --force demo
python3 manager.py restart-failure demo     # omit demo to inspect all groups
python3 manager.py update demo             # omit demo to update all groups
```

每组使用一个独立 session，每个 runner 一个 window。`start` 和 `stop` 省略组名时操作本机所有组，并跳过已经处于目标状态的 runner；`update` 省略组名时更新本机所有组，并跳过已经使用目标安装包的组。info 展示实际 session/pane，可使用 `tmux attach -t <session>` 查看。管理器通过元数据和进程识别实例，不依赖 window 编号、标题或 pane 排列。runner 退出后保留 window 供诊断，stop 会清理已停止的受管理 window。重复 start 不创建重复进程，重复 stop 成功返回。

普通 `status` 只显示主机组数及各组 started、stopped、failure 汇总，不列出实例：

```text
host: 1 groups
  demo: 2 started, 1 stopped, 1 failure / 4 total
```

`status -v`（或 `--verbose`）显示状态分布和各 runner 的单行任务摘要：

```text
host: 1 groups
  demo: 2 started (1 idle, 1 running), 1 stopped, 1 failure / 4 total
    demo-host-0: RUNNING 00:03:15 @ build
    demo-host-1: IDLE Success @ test
    demo-host-2: STOPPED
    demo-host-3: FAILURE Runner exited with status 1
```

`status -vv` 将任务字段分行显示，`-vvv` 在此基础上增加非 STOPPED runner 的最后 5 行 tmux 日志（忽略窗格末尾空白行）：

```text
host: 1 groups
  demo: 2 started (1 idle, 1 running), 1 stopped, 1 failure / 4 total
    demo-host-0: RUNNING
      Task: build
      Elapsed: 00:03:15
    demo-host-1: IDLE
      Last task: test
      Result: Success
    demo-host-2: STOPPED
    demo-host-3: FAILURE
      Reason: Runner exited with status 1
```

`Elapsed` 从当前任务的 `Running job` 时间计算。`Result` 将 Succeeded、Failed、Canceled 分别显示为 Success、Failed、Cancelled；上次任务失败不代表 runner 故障，仍显示 IDLE。无法确定运行状态、检查失败或进程异常退出时显示 FAILURE，并提供原因；无历史任务或日志时显示 `-`。JSON 保留底层 `busy` / `idle` / `stopped` / `unknown` / `error` 状态及未完成操作摘要；`-v` 起包含 `started_at`、`current_task`、`elapsed`（秒）、`last_task`、`result`，`-vvv` 额外包含非 stopped runner 的 `tail`。

安装信息独立通过 `info [组名]` 查看，也支持 `--json`：

```text
host:
  demo:
    demo-host-0: 2.333.0 /path/to/runners/demo-host-0 ci-host-demo-12345678 %0
    demo-host-1: 2.333.0 /path/to/runners/demo-host-1 -
```

`status --remote HOST` 通过 SSH 查询指定主机，不同时查询本机；可重复指定多个 `--remote`，并传递组名及 verbosity。远端默认使用与本机相同的 `manager.py` 绝对路径，需要 SSH 非交互认证和相应 Python 环境；路径含空格时会正确转义。单个主机失败不会阻止其他主机查询，但最终返回非零退出码。`--json` 单主机返回对象，多主机返回成功主机的对象列表，错误写入 stderr。

stop、update、remove 和需要重命名的 create 默认等待任务结束，再发送 Ctrl-C，并确认进程退出。`--timeout` 指定本次停止阶段的总等待秒数，不指定则无限等待；超时保留进度。`--force` 允许立即中断任务，10 秒宽限期后强制终止受管理进程。

`restart-failure` 只重启 status 归类为 `FAILURE` 的 runner；`IDLE`、`RUNNING` 和 `STOPPED` runner 保持原状。

runner 启动 shell 会尽力设置较低的 Linux `oom_score_adj`，tmux server、runner 及其已存在的子进程也会在探测时调整；系统不允许普通用户降低该值时会继续正常运行，不影响生命周期操作。

忙闲判断结合本地进程和最近输出。`unknown` 表示无法确认，此时默认继续等待；本地判断不能完全消除刚结束任务又立即接到新任务的竞争。进程若在管理器之外运行，会拒绝继续修改对应目录。

进程检查只针对当前用户，其他用户运行的 runner 不会阻止本用户管理实例。

### 安装包、更新与代理

```bash
python3 manager.py update demo
python3 manager.py update --runner-file /path/to/actions-runner-linux-x64-2.334.0.tar.gz demo

python3 manager.py create \
  --url https://github.com/OWNER/REPO --token '<token>' \
  --dir /path/to/runners --count 4 --labels label1,label2 \
  --proxy-command 'proxychains -q' demo
```

`--runner-file` 使用匹配本机平台的本地安装包，并纳入入口目录的 `.cache/`。没有该参数时，create 优先选择缓存中的最高稳定版本，无缓存才下载；update 总是查询最新稳定 Release，缓存命中则复用。已有组扩容复用组引用的安装包；没有可复用缓存的导入组按缓存规则选择，并统一更新已有实例，使组内所有 runner 使用同一个包。

下载会校验 GitHub Release 提供的 SHA-256；没有可验证摘要时拒绝自动安装，需自行提供可信本地包。本地包按内容摘要缓存，不代表管理器验证了其发布者身份。解压拒绝路径逃逸和不安全链接。

更新先准备安装包，再停止受影响实例、覆盖程序文件并恢复原运行集合。相同版本且内容相同的重复更新不重启；注册文件、工作目录和日志保留。每实例有独立 `bin`，`externals` 链接到缓存中的版本目录。旧缓存可使用 `clean` 清理；新注册 runner 使用 `--disableupdate`，由 manager 统一更新。

`--proxy-command` 是注册、注销和 runner 运行时的命令前缀，会保存在组配置中。下载不使用该参数，也不读取 HTTP 代理环境配置；需要代理下载时自行执行 `proxychains python3 manager.py ...`。前缀按参数列表执行，不支持管道、重定向或 shell 变量展开。

### 清理未引用的安装包

```bash
python3 manager.py clean --dry-run
python3 manager.py clean
```

`clean` 扫描入口目录下所有 `state/*.json`，保留所有主机的组和未完成操作仍引用的包，清除未引用的顶层 `packages` 条目及 `.cache/` 内容，包括归档、解压目录、遗留下载和临时文件。仅存在于 `packages` 字典中但没有组或操作引用的条目不算在用。更新未完成时同时保留原组安装包和目标安装包。重复清理无额外效果；`--dry-run` 只预览，不写状态或锁文件。

清理持有跨主机共享缓存的独占锁；创建、更新等修改命令持有共享锁，避免清理尚未写入引用的新包。存在无法读取、格式错误或引用缺失的状态文件时，清理会在删除前报错。缓存中的目录符号链接不会被递归跟随。

### 缩容与清空

```bash
# 最终保留 8 个，删除下标 8 及之后的实例
python3 manager.py remove --count 8 --token '<token>' demo

# 清空并删除组配置
python3 manager.py remove --count 0 --token '<token>' demo
```

**`remove --count N` 表示最终保留 N 个，不是本次删除 N 个。** 只从末尾移除，不支持范围删除；重复执行不会继续删除。若最终数量使下标位宽改变，保留实例也会注销并重新注册。移除会删除对应实例目录，包括工作目录和日志；共享缓存保留。

### 导入旧 runner

先使用旧安全停止脚本停止该组，然后导入：

```bash
./stop_runners_safe.sh --config xs.json#runner
python3 manager.py import --config xs.json#runner
# 可选：覆盖旧 JSON 中的 labels
python3 manager.py import --config xs.json#builder --labels bosc,open,builder
# 若旧 runner 使用代理，导入时同时传 --proxy-command 'proxychains -q'
python3 manager.py start xs-runner
```

没有旧配置文件时，手动提供组名、runner 所在的父目录和数量：

```bash
python3 manager.py import --dir /path/to/runners --count 4 \
  --labels label1,label2 --proxy-command 'proxychains -q' demo
python3 manager.py import --dry-run --dir /path/to/runners --count 4 demo
```

`--dir` 下应已存在 `<组名>-<短hostname>-<补零索引>` 目录，索引从 0 开始，补零规则与 create 相同。不使用 `--config` 时，组名、`--dir` 和 `--count` 必填；`--labels`、`--url`、`--proxy-command` 可选，labels 默认空列表，URL 默认读取 `.runner`。也可以将 `--config` 作为默认配置，并用显式参数覆盖组名、目录、数量或标签。

使用 `--config` 时，组名默认取旧配置的 `basename`，不是 JSON key；配置示例中的实际名称以 `xs.json` 为准。import 检查目录、名称、注册信息和进程，发现运行进程或信息冲突时拒绝；组内 runner 必须使用同一安装包。URL 默认从 `.runner` 读取，缺失时可提供 `--url`。支持 GitHub runner 生成的带 UTF-8 BOM 的 JSON 文件。导入不注销、不重命名、不启动，标签默认读取旧 JSON 的 `labels`（逗号分隔字符串或字符串列表），缺失时为空；`--labels` 可选，用于覆盖该值。导入后不要再用旧脚本操作该组；旧 runner 的自动更新设置不会被 import 改写。

### 预览操作

```bash
python3 manager.py create --dry-run --count 11 demo
python3 manager.py --dry-run remove --count 8 demo
python3 manager.py update --dry-run demo
python3 manager.py import --dry-run --config xs.json#builder
```

所有命令支持 `--dry-run`，放在子命令前后均可。修改命令只读取配置、目录、安装包摘要和 tmux 状态，输出 `[DRY RUN]` 操作清单，不写状态、锁文件或所有权标记，不下载、解压或执行 runner 程序，不发送信号、不更改 tmux 或 GitHub 注册。预览无需 token，提供的 token 不会输出；实际执行注册或移除仍需有效 token。

预览会标明跨位数重命名、注销及重新注册、末尾目录删除、原运行状态恢复，以及未完成操作的剩余阶段。自动更新只预览“查询最新 Release、按需下载”的动作，不联网查询版本；同版本是否需要更新在实际执行时确定。status 本身只读，添加该选项后仍正常显示状态。预览不持有修改锁，实际执行时会重新检查状态和冲突。

### 持久化与失败恢复

入口目录的 `state/<短hostname>/info.json` 保存主机包索引，`state/<短hostname>/groups/<组名>.json` 保存组配置和操作进度，保证同一状态目录内 `(hostname, name)` 唯一。每组有独立锁，因此一组 update 等待 stop 时，另一组仍可 start/stop；包索引通过单独锁原子更新。旧版 `state/<短hostname>.json` 会在首次读取时先备份为 `.bak.tar.gz`，再自动拆分迁移。JSON 原子写入，目录通过所有权标记校验。status 可在修改期间读取操作进度。

状态格式为 schema 4，兼容读取 schema 1、2、3，并在下次保存时自动转换。顶层 `packages` 以 SHA-256 为键，集中保存 `platform`、`version`、`root` 和来源 `source`。每组使用一个 `package` SHA 引用，更新按整组进行；未被引用的元数据由 `clean` 清理。旧状态中无法通过未完成操作解释的混合安装包会报错，需先用旧版管理器统一更新该组。

不保存 instance 列表：索引由 `count` 推导为 `0..count-1`，名称根据组名、hostname 和当前数量推导，仍按最大下标的位宽补零；路径为 `<directory>/<name>`。未完成操作继续保存新旧名称、路径和阶段，以支持跨位数重命名期间的恢复；更新全部完成后才切换组的 package 引用。status JSON 仍提供推导后的实例列表、名称、路径和版本。

导入时若能确认实例对应已有缓存包，则复用该包的 SHA；否则记录为 `source: imported`，以本地 `Runner.Listener` 摘要标识，保留版本和平台，不将其当作可安装的归档包。旧导入记录的本地文件已丢失时，以原导入元数据摘要迁移。

外部操作前记录目标和阶段，逐实例保存进度。命令中断后重新执行相同操作和目标即可恢复，可以调整 `--timeout`、`--force` 或重新提供 token。未完成操作会阻止该组执行其他修改命令。已经完成的远端操作不会自动回滚。

如果 GitHub 注册成功但本地注册文件不完整，或注销过程中本地文件仅被部分删除，管理器会保留现场并报错。此时先核对 GitHub runner 列表及本地 `.runner` / `.credentials`，修复身份信息后重试；不要盲目删改状态文件或使用 `--replace` 覆盖未知 runner。state、缓存和运行目录应由同一个可信用户管理，不要在运行中手动改名或替换为符号链接。

验收建议：先在临时目录和隔离 tmux socket 中使用伪 config/run 脚本验证重复执行、10↔11 / 100↔101 位宽变化、忙任务等待、超时和中断恢复；再使用临时 GitHub 仓库验证真实注册、重注册及注销，确认没有遗留旧名称。不要直接使用生产 runner 做故障注入。

## 旧 Bash 脚本

已移动至 ./legacy 文件夹。

此文件夹包含一系列用于维护 Self-hosted Runner 的妙妙脚本，能够有效降低维护 runner 的工作强度，提升幸福感。

## 配置

新版本的脚本已支持从 json 文件中读取配置（包括前缀 `-r`、运行目录 `-d` 和数量 `-n`，以及 `RUNNER_LABELS`，其余 RUNNER_FILE 等配置仍通过环境变量配置）

示例 `xs.json`：
```json
{
    "runner": {
        "basename": "runner",
        "directory": "/nfs/home/ci-runner",
        "count": "16",
        "labels": "bosc,runner"
    },
    "builder": {
        "basename": "builder",
        "directory": "/nfs/home/ci-runner",
        "count": "4",
        "labels": "bosc,builder"
    }
}
```

随后通过 `--config <json_path>#<key>` 参数使用，如 `./start_runner.sh --config xs.json#runner` 等效于 `./start_runner.sh -r runner -d /nfs/home/ci-runner -n 16`。

**注意**：`--config` 和其它参数是按顺序解析的，后面的参数会覆盖前面的配置。例如 `./start_runner.sh -n 10 --config xs.json#runner` 会完全使用 `xs.json` 的配置（n=16），而 `./start_runner.sh --config xs.json#runner -n 10` 会使用 `xs.json` 的配置，但 runner 数量被命令行覆盖为n=10。

## 创建 runners
`create_runners.sh` 脚本用于创建 self-hosted runner。需要根据 GitHub 上 Add new self-hosted runner 页面的指示设置环境变量 `RUNNER_URL`、`RUNNER_TOKEN`。需要下载 Runner Package 并将地址设为 `RUNNER_FILE` 环境变量。需要根据需要设置 `RUNNER_LABELS` 环境变量（逗号分隔）。

> 这里使用环境变量而不是参数，是为了让 `config.sh` 脚本统一处理所有脚本的参数。

### 示例
在 Open 服务器上：
```shell
~/xstop \
RUNNER_URL="https://github.com/OpenXiangShan/XiangShan" \
RUNNER_TOKEN="<token_from_github_new_self-hosted_runner_page>" \
RUNNER_LABELS="bosc,open" \
RUNNER_FILE=~/actions-runner-linux-x64-2.333.0.tar.gz \
~/env-scripts/ci-runner/create_runners.sh -r xs -d /local/ci-runner -n 6
```

在 Node 服务器上：
```shell
~/xstop \
RUNNER_URL="https://github.com/OpenXiangShan/XiangShan" \
RUNNER_TOKEN="<token_from_github_new_self-hosted_runner_page>" \
RUNNER_LABELS="bosc,node" \
RUNNER_FILE=~/actions-runner-linux-x64-2.333.0.tar.gz \
~/env-scripts/ci-runner/create_runners.sh -r xs -d /home/cirunner -n 10
```

```shell
~/xstop \
RUNNER_URL="https://github.com/OpenXiangShan/XiangShan" \
RUNNER_TOKEN="<token_from_github_new_self-hosted_runner_page>" \
RUNNER_LABELS="eda,perf,node" \
RUNNER_FILE=~/actions-runner-linux-x64-2.333.0.tar.gz \
~/env-scripts/ci-runner/create_runners.sh -r xs-eda -d $HOME/ci-runner-xs-eda -n 4
```

## 批量启动 runners
`start_runners.sh` 脚本用于批量启动 self-hosted runner，它可以创建 tmux 会话（Session）和一系列窗格（Pane），并在每个窗格中启动一个 Runner 进程。

### 实例
在 Open 服务器上：
```shell
~/xstop ~/env-scripts/ci-runner/start_runners.sh -r xs -d /local/ci-runner -n 6
```
在 Node 服务器上：
```shell
~/xstop ~/env-scripts/ci-runner/start_runners.sh -r xs -d /home/cirunner -n 10
~/xstop ~/env-scripts/ci-runner/start_runners.sh -r xs-eda -d $HOME/ci-runner-xs-eda -n 4
```


## 批量关闭 runners
`stop_runners.sh` 脚本用于批量关闭 self-hosted runner，它可以为指定 Runner 系列的 tmux 窗格逐个发送 `Ctrl-C` 终止 Runner 进程，并关闭对应的 tmux 会话。

### 实例
在 Open 服务器上：
```shell
~/xstop ~/env-scripts/ci-runner/stop_runners.sh -r xs -d /local/ci-runner -n 6
```
在 Node 服务器上：
```shell
~/xstop ~/env-scripts/ci-runner/stop_runners.sh -r xs -d /home/cirunner -n 10
~/xstop ~/env-scripts/ci-runner/stop_runners.sh -r xs-eda -d $HOME/ci-runner-xs-eda -n 4
```

## 批量更新 runners
`update_runners_safe.sh` 脚本用于手动更新 self-hosted runner。需要下载 Runner Package 并将地址设为 `RUNNER_FILE` 环境变量。

不建议直接使用 `update_runners.sh`，其会强制对 runner 做更新，可能会中断正在运行的 CI 任务。`_safe` 版本会首先对 tmux session 进行检查，逐渐将所有处于 idle 状态的 runner 停止，直至所有 runner 都停止后，调用 `update_runners.sh` 进行更新，并自动调用 `start_runners.sh` 重启 runner。

建议配合 tmux 使用 `update_runners_safe.sh`，因为它可能会等待很久才能等到所有 runner 都 idle。

建议不要同时对所有 CI 服务器进行更新，这会导致更新期间可用的 runner 数量过少。

### 实例
在 Open 服务器上：
```shell
tmux create-session -s runner-update
RUNNER_FILE=$HOME/actions-runner-linux-x64-2.333.0.tar.gz \
~/env-scripts/ci-runner/update_runners_safe.sh -r xs -d /local/ci-runner -n 6
```
在 Node 服务器上：
```shell
tmux create-session -s runner-update
RUNNER_FILE=$HOME/actions-runner-linux-x64-2.333.0.tar.gz \
~/env-scripts/ci-runner/update_runners_safe.sh -r xs -d /home/cirunner -n 10
```
