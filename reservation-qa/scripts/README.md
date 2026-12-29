# 部署与验证脚本（reservation-qa/scripts）

本目录提供从零部署、验证、停止/清理 Karate 班线预订可靠性测试运行实例的 PowerShell 7 脚本：

| 脚本 | 用途 |
|---|---|
| `_common.ps1` | 公共函数（日志、进程、端口、HTTP、MySQL/Redis 工具探测、ACL、env/JSON 读写等），被其余脚本 dot-source |
| `preflight.ps1` | 只读预检：工具链版本、固定端口占用、上游快照完整性与 git 状态、运行根 ASCII/可写/位置，以及可选的 `-RunId` 合法性/目录状态、harness 布局 |
| `start.ps1` | 从零生成全部配置与数据目录，启动独立 MySQL/Redis，执行迁移与夹具，构建/启动后端，产出一份完整运行实例 |
| `verify.ps1` | 在已启动实例上运行判分夹具（smoke/full/selftest/negative）、上游回归套件（upstream）与韧性探针（probe），产出证据；`full`/`probe` 期间自动启停 `netwatch.ps1` 记录出站连接抽样 |
| `stop.ps1` | 优雅停止实例（`mysqladmin shutdown` / `redis-cli shutdown nosave` / 终止后端），可选清理运行目录 |
| `manifest.ps1` | 只读生成两份 SHA-256 清单：仓库侧 `docs/SHA256SUMS.md`（发布基线：`reservation-qa/**` + 根 `README.md`/`.gitignore`/`LICENSE` + `.github/workflows/ci.yml`）与运行侧 `<run>/evidence/SHA256SUMS.txt`（不读取/不哈希 secrets 与凭据文件） |
| `share-scan.ps1` | 分享/发布前只读敏感信息扫描（私钥、bcrypt、JWT、Bearer、手机号、本机用户路径）；默认目标含 `reservation-qa/**`、根 4 个发布文件与 `.github/workflows/ci.yml`；不进入 `secrets/`、不读取凭据类文件 |
| `check-snapshot.ps1` | 用与 K01–K11 相同的 `qa.Oracle` 判定器独立复验一份 K11 快照 JSON（支持 `-Expect accepted|rejected`） |
| `reconstruct-round.ps1` | 从 `attempts.jsonl`/`rounds/*.json`/`ledger.csv`/`relay-events.jsonl` 独立重建并核对指定轮次（K03/K07/K08/K10 等） |
| `netwatch.ps1` | 出站连接抽样观察（仅 `verify.ps1` 自动调用）：每 2s 读取 `Get-NetTCPConnection -State Established`，按 `instance.json` 中 mysql/redis/backend PID 统计本机回环以外的远端连接，写 JSON/JSONL；**是抽样观察，不是抓包、不强制禁止出站** |
| `ci-local.ps1` | 本地离线自检（不启实例）：7 步 = `mvn -o -B -ntp -f pom.xml test-compile` + 5 份 K11 夹具快照判定（`check-snapshot.ps1`）+ `share-scan.ps1` 仓库扫描（6 目标/82 文件/0 命中，明细写 `target/ci/ci-share-scan.txt`）；仅支持 `-Mvn`；不含环境/端口检查、上游 Node 回归、`git diff --check`、Shell/Java 语法检查或 `mvn test` 日志脱敏（这些由 `preflight.ps1`/`verify.ps1`/`share-scan.ps1` 覆盖） |

所有脚本：`$ErrorActionPreference='Stop'`、逐步检查退出码、中文日志、不向终端/日志打印明文密码。运行实例默认位于仓库之外的 ASCII 路径，避免 MySQL 8 (Windows) 不支持中文 datadir 的问题。

## 前置条件

- Windows 10/11，**PowerShell 7**（`pwsh`）
- **JDK 17**（`JAVA_HOME` 指向 JDK 17；后端运行与 Maven 构建均使用它）
- **Maven 3.9.x**（默认探测 `C:\Code\apache-maven-3.9.14\bin\mvn.cmd`，也可用 `MAVEN_HOME` 环境变量或 PATH）
- **MySQL 8.0.x**（默认 `C:\MySQL\mysql-8.0.42-winx64\bin`，可用 `MYSQL_HOME` 覆盖）
- **Redis for Windows**（`redis-server.exe` / `redis-cli.exe`，默认 `C:\Program Files\Redis`，可用 `REDIS_HOME` 覆盖）
- **Node.js 22+**（仅 `verify.ps1 -Suite full|upstream` 需要；上游 `tests/` 仅用 Node 内置模块，无需 `npm install`，可用 `NODE_HOME` 覆盖）
- 端口 `13316`（MySQL）、`16389`（Redis）、`18088`（后端 API）、`18089`（Relay）空闲；`start.ps1` 启动前会检查占用

## 运行根与 RunId

- 运行根默认 `$env:USERPROFILE\karate-qa-runs`（仓库外、ASCII 路径），可用 `-RunsRoot <path>` 或环境变量 `QA_RUNS_ROOT` 覆盖。本文档中 `<运行根>` 即指此默认路径或自定义 `-RunsRoot`。
- `RunId` 规则：`^[a-z0-9][a-z0-9_]{2,31}$`（如 `qa01`、`infra01`；**必须小写且不含连字符**）。库名为 `qa_<runId>_unit` / `qa_<runId>_it`，上游夹具守卫 `ReadinessFixturesTest` 要求 `database.matches("qa_[a-z0-9_]+")`，因此 `qaFull01`、`full-01` 这类 RunId 会被脚本提前拒绝。一个 RunId 对应 `<runsRoot>\<runId>\` 一个独立实例。
- `dev01` 是预留开发实例名称，**受保护**：`stop.ps1` 拒绝停止/清理它（`-All` 时自动跳过）；`start.ps1` 也不建议使用该 RunId。

## 快速开始

```powershell
Set-Location <项目根>\reservation-qa

# 1) 从零启动实例（约 3–4 分钟：建库→迁移→上游单测→夹具→后端就绪）
pwsh -NoProfile -File scripts\preflight.ps1 -RunId qa01
pwsh -NoProfile -File scripts\start.ps1 -RunId qa01

# 2) 判分夹具 + 上游回归（full 已包含上游两步；推荐顺序：full → selftest；smoke 用独立报告目录，可任意时刻跑）
pwsh -NoProfile -File scripts\verify.ps1 -RunId qa01 -Suite full
pwsh -NoProfile -File scripts\verify.ps1 -RunId qa01 -Suite selftest
pwsh -NoProfile -File scripts\verify.ps1 -RunId qa01 -Suite smoke
pwsh -NoProfile -File scripts\verify.ps1 -RunId qa01 -Suite probe   # 真实限流/真实超时探针（独立报告目录 reports\<id>-probe）

# 2b) 离线自检（不启动实例；会生成 reservation-qa\target\，发布前清理）
pwsh -NoProfile -File scripts\ci-local.ps1

# 3) 仅跑上游回归（注意：会消耗 readiness.env / readiness2.env 夹具，之后同一实例的 full 上游步骤会失败）
pwsh -NoProfile -File scripts\verify.ps1 -RunId qa01 -Suite upstream

# 4) 停止（保留目录与证据）
pwsh -NoProfile -File scripts\stop.ps1 -RunId qa01

# 5) 停止并清理运行目录（仅当进程/端口全部释放后才会删除；可重复执行）
pwsh -NoProfile -File scripts\stop.ps1 -RunId qa01 -Cleanup

# 其他
pwsh -NoProfile -File scripts\stop.ps1 -All            # 停止 runsRoot 下所有含 instance.json 的实例（跳过 dev01）
pwsh -NoProfile -File scripts\stop.ps1 -All -Cleanup   # 全部停止并清理
```

## 实例目录结构（`<runsRoot>\<runId>\`）

```
instance.json              # 实例契约：ports/databases/accounts/pids/secrets/reports/backend/steps/stop ...
logs\{start,stop}.log      # start/stop 控制台日志
secrets\                   # 仅当前用户+SYSTEM+Administrators 可读写（icacls ACL），0600 等效
  run.env                  # QA_*/MYSQL_* 键与随机密码（不打印）
  root.cnf / bootstrap.cnf / migrate.cnf / app.cnf / fixture.cnf / readonly.cnf
  readiness.env            # 夹具运行 #1 产物（8 个 JIANGNAN_E2E_* + 20 个 JIANGNAN_TEST_*）
  readiness2.env           # 夹具运行 #2 产物
mysql\{my.ini,data,logs,pid} / redis\{redis.conf,data,logs,pid}
reports\<runId>\           # full 报告：attempts.jsonl / report.json / report.html / rounds/；selftest/、negative-<kind>/（harness 追加）；junit\<suite>\（surefire XML 派生副本）
reports\<runId>-smoke\     # smoke 独立报告目录：attempts.jsonl / report.json / ... / junit\smoke\
reports\<runId>-probe\     # probe 独立报告目录：probe.json / probe.md / junit\probe\
reports\upstream\          # 上游 bus_line_test.log / test-suite-readiness.log / 上游 JSON 报告
evidence\                  # start 证据、verify-<suite>.json/md/run.log 与各步骤原始日志、netwatch-<suite>.json{,.jsonl}、stop.json
```

仓库侧另有离线夹具 `reservation-qa\fixtures\k11-snapshots\`（`base.json` + `bad1`–`bad4` 5 份）与 `.github\workflows\ci.yml`（等价离线工作流；未 push、未在远端实跑）。

## preflight.ps1

`pwsh -NoProfile -File scripts\preflight.ps1 [-RunsRoot <path>] [-JsonOut <path>] [-SkipHarness] [-RunId <id>]`

只读预检（不启动/停止任何服务）：工具链（Java 17+、Maven、Node ≥ 22、MySQL 8、Redis）、固定端口 `13316/16389/18088/18089` 空闲、上游快照完整性与 `git status --porcelain` 干净（上游工作树无改动）、运行根 ASCII/无空格/可写/位于仓库与上游之外、`reservation-qa` 布局（pom/scripts/harness 类与 feature）。

- `-RunId <id>` 可选：校验 RunId（`^[a-z0-9][a-z0-9_]{2,31}$`，非法 → FAIL 且 exit 1）并预检目标运行目录（已存在 → WARN 但预检仍通过，`start.ps1` 会拒绝覆盖已有目录）；`-JsonOut` 增加 `runIdRequested/runId/runIdValid/warnCount`。不传 `-RunId` 时行为不变。
- 退出码：全部检查通过（允许 WARN）→ 0；任一 FAIL → 1。

## start.ps1

`pwsh -NoProfile -File scripts\start.ps1 -RunId <id> [-RunsRoot <path>]`

流程：预检（工具/端口/runsRoot）→ 生成目录与随机密码（写 `secrets\run.env` 与 6 个 `.cnf`，ACL 收紧）→ 初始化 MySQL datadir → 启动 mysqld（13316）→ 启动 Redis（16389）→ 建库（`qa_<id>_unit` / `qa_<id>_it`）与最小权限账号 → 执行上游 SQL（`init.sql` + `migration_optimize.sql` 等，每库 34 表校验）→ 上游单测（工作目录 `<upstream>\jiangnan-travel`，`mvn -B -ntp -f pom.xml clean verify`；unit 库 + 独立 Redis；`-NoBuild` 可跳过复用现有 jar）→ 夹具 `ReadinessFixturesTest` 两次（产出 `readiness.env` / `readiness2.env`）→ 启动后端 `java -jar <upstream>\jiangnan-travel\target\jiangnan-travel-1.0.0-SNAPSHOT.jar`（参数见 `docs/interface.md` §2.7）并轮询就绪 → 写 `instance.json`（`status=running`）。

- 成功：exit 0；失败：`instance.json` 记录 `status=failed` 与错误步骤，已启动进程尽量清理，exit 1（已存在同名目录时先停止/清理旧实例，不静默覆盖）。
- 已启动实例的进程、端口、账号、凭据全部由本脚本从零生成，不依赖手工配置。
- **运行注意（P3-04）**：从父进程直接捕获 `start.ps1` 的 stdout/stderr 管道时，Windows 上若子进程继承管道且长时间不退出，调用方可能挂起；请将输出重定向到文件（如 `*> <日志文件>`）或使用支持脱离/独立会话的启动方式，并勿在 `start.ps1` 外层套 `| Select-Object` 之类会阻塞到进程结束的管道。`_common.ps1` 已加入 Win32 `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` 句柄继承修复；本脚本未提供 `-Detach` 参数。

## verify.ps1

`pwsh -NoProfile -File scripts\verify.ps1 -RunId <id> -Suite <smoke|full|selftest|upstream|probe> [-RunsRoot <path>]`

| 套件 | 执行内容 |
|---|---|
| `smoke` | `QA_SUITE=smoke`（K03+K07，期望 exit 0） |
| `full` | 上游 `node tests/bus_line_test.mjs`（`readiness.env`）→ 上游 `node tests/test-suite.mjs --readiness`（`readiness2.env`）→ `QA_SUITE=full`（K01–K11）→ 四个负向自测 |
| `selftest` | `QA_SUITE=selftest`（K11 自检）+ 四个负向自测 |
| `upstream` | 仅上游 `bus_line_test.mjs` + `test-suite.mjs --readiness` |
| `probe` | `QA_SUITE=probe`，只运行 `qa.ResilienceProbeTest`（`-Dtest` 过滤）：真实触发固定窗口限流（600 允许/100 拒绝 9002/清键恢复 200）与真实客户端超时（1500ms 黑洞 TCP）；期望 exit 0、`PROBE_RATE_LIMIT_CONFIRMED`、`PROBE_TIMEOUT_CONFIRMED`；不影响 K01–K12 用例计数 |

- 运行前校验 `instance.json` 的 `status=running`、RunId/目录一致、后端 `GET /api/bus-line/list` 存活；结束后再次探活并比对 `instance.json` 的 SHA-256（**不停止、不重启、不修改实例**）。
- 判分夹具通过 `mvn -B -ntp -f pom.xml test` 启动（cwd=`reservation-qa`；`probe` 追加 `-Dtest=qa.ResilienceProbeTest`），注入环境变量：`run.env` 全量 + `readiness.env` 的 `JIANGNAN_*` + `QA_RUN_ID/QA_RUN_DIR/QA_REPORT_DIR/QA_API_BASE/QA_RELAY_BASE/QA_FIXTURE_DB_*/QA_READONLY_DB_*/QA_REDIS_HOST/QA_REDIS_PORT/QA_FIXTURE_ENV_FILE/QA_BACKEND_LOG/QA_SUITE`（`negative` 另含 `QA_NEGATIVE=<kind>`；`probe` 的实际超时由 `ResilienceProbeTest` 以 `new ApiClient(cfg, 1500L)` 显式设定，不依赖环境变量）。
- 报告目录约定（harness 的 `ReportWriter` 拒绝**非空**报告目录）：
  - `full` → `QA_REPORT_DIR=reports/<runId>/`（attempts.jsonl / ledger.csv / report.json / report.html / rounds/ 直接落在该目录）；运行 full 前 verify **不会**在 `reports/<runId>/` 下预建任何文件或子目录（junit/ 只在复制 XML 时懒创建），保证首次 full 目录为空。
  - `selftest`/`negative` → `QA_REPORT_DIR=reports/<runId>/`，harness 自动追加 `selftest/` 或 `negative-<kind>/` 子目录。因此**同一实例内应先跑 full，再跑 selftest/negative**；若顺序颠倒，full 会因 `reports/<runId>/` 非空返回 `REPORT_DIR_EXISTS`（换新 RunId 或 `stop.ps1 -Cleanup` 后重新 start）。
  - `negative-empty-label` 例外：每次运行在 `reports/<runId>/negative-empty-label/` 下新建唯一 `probe-<epochMillis>/` 子目录（`ReportWriter(cfg, dir)` 局部实例），因此同一 RunId 的 `full → selftest`（或重复负向）不会因 `negative-empty-label/` 已存在而 `REPORT_DIR_EXISTS`；其余负向（`ledger-disconnect`、`upstream-500`、`rate-limit`）仍使用固定 `negative-<kind>/` 目录。
  - `smoke` → `QA_REPORT_DIR=reports/<runId>-smoke/`（**独立目录**，junit 在 `reports/<runId>-smoke/junit/smoke/`）；不污染 `reports/<runId>/`，所以同一实例上 smoke 与 full 可任意顺序执行。
  - `probe` → `QA_REPORT_DIR=reports/<runId>-probe/`（独立目录；`probe.json`、`probe.md`、`junit/probe/`）；不污染 `reports/<runId>/`，可与 full/selftest 顺序执行。
  - **不自动清理报告目录**：同一目录非空时 harness 返回 `REPORT_DIR_EXISTS`，证据如实记录（verify 不会删除旧报告）。`negative-<kind>/negative-result.json` 等报告产物始终保留；verify 只清/写自己复制的 surefire XML 派生副本子目录 `junit/<suite>/`（原文件保留在 `target/surefire-reports`）。
- 上游脚本在 `jiangnan-travel\` 仓库根执行：`bus_line_test.mjs` 用 `readiness.env`（#1），`test-suite.mjs --readiness` 用 `readiness2.env`（#2），均注入 `JIANGNAN_API_BASE=http://127.0.0.1:18088` + `JIANGNAN_TEST_REPORT_DIR=<run>\reports\upstream`。harness（smoke/full/selftest/negative）使用 `readiness.env`（#1）的 `JIANGNAN_*`。上游夹具为一次性数据（班次余 1 座、限领券等），**同一实例上 `upstream`/`full` 只应跑一次**。
- 负向自测（`QA_NEGATIVE=<kind>`，期望子进程**非零退出**且日志含 `K12_NEGATIVE_CONFIRMED:<kind>` 与对应原因标记，且不得出现 `K12_NOT_REJECTED`）：
  - `ledger-disconnect` → `K12_LEDGER_READ_FAILED`
  - `empty-label` → `K12_EMPTY_LABEL`
  - `upstream-500` → `K12_UPSTREAM_FAILURE`（兼容旧名 `K12_UPSTREAM_500`）
  - `rate-limit` → `K12_RATE_LIMITED`（兼容旧名 `K12_RATE_LIMIT`）
- surefire XML 仅复制本次运行新增/更新的文件：`full`/`selftest`/`negative-<kind>` → `reports/<runId>/junit/<suite>/`；`smoke` → `reports/<runId>-smoke/junit/smoke/`；不删除 `target/surefire-reports`。
- `full`/`probe` 期间：`verify.ps1` 启动 `netwatch.ps1`（2s 间隔，读取 `instance.json` 中 mysql/redis/backend PID，统计非 `127.*`/`::1` 的 Established 连接），结束写 `evidence\netwatch-<suite>.json{,.jsonl}` 并记入 `verify-<suite>.json` 的 `notes`；`probe` 的 harness 步骤后校验 `PROBE_*_CONFIRMED` 标记。
- 证据：`<run>\evidence\verify-<suite>.json`（机器可读：步骤、退出码、标记、后端前后探活、instance.json 哈希比对、失败项）、`verify-<suite>.md`（表格摘要）、`verify-<suite>.run.log`（控制台日志）以及 `evidence\smoke-harness.log|full-harness.log|selftest-harness.log|negative-<kind>.log` 和对应 `.exit`（退出码）。
- 退出码：全部步骤通过且后置守卫通过 → 0；任一步骤失败/超时/致命错误/守卫失败 → 1。子进程超时会被终止并按失败记录。
- 若 harness 尚未就绪（`ReservationTest` 缺失），`mvn test` 可能报 `No tests were executed` 或非零退出，verify 会如实记录失败并在 `summary` 中提示。

## stop.ps1

`pwsh -NoProfile -File scripts\stop.ps1 -RunId <id> [-Cleanup] [-RunsRoot <path>]`  
`pwsh -NoProfile -File scripts\stop.ps1 -All [-Cleanup] [-RunsRoot <path>]`

停止顺序与安全守卫：

1. 读取并校验 `instance.json`（runId 与目录一致、路径位于 `runsRoot/<runId>`）；`instance.json` 不可读/不一致 → 非 0 并**保留现场**。
2. 后端：核对 PID 命令行含本实例 jar 或 `--server.port=18088` 后终止（PID 不匹配则拒绝，不误杀）。
3. Redis：核对命令行含 `redis-server` 与本实例 `redis.conf` 后执行 `redis-cli -h 127.0.0.1 -p 16389 shutdown nosave`；仅在归属已确认且优雅停止未奏效时兜底强杀。
4. MySQL：核对存活 mysqld（**注意：MySQL 8 on Windows 为“父监控进程 + 子服务进程”双进程**，`instance.mysql.pid` 为父进程，`mysqld.pid` 与 13316 监听者为子进程）命令行均含本实例 `my.ini` 后执行 `mysqladmin --defaults-extra-file=<secrets/root.cnf> --protocol=TCP shutdown`；**失败不强杀 mysqld**，保留现场并非 0。
5. 校验 4 个端口（13316/16389/18088/18089）释放与全部相关 PID 消失；全部通过才把 `instance.json` 更新为 `status=stopped`、`stoppedAt`、`stop{portsReleased,pidsGone,steps,cleanup}` 并写 `evidence\stop.json`。
6. `-Cleanup`：仅当停止校验全部通过才删除 `<runsRoot>\<runId>`（删除前再次做路径守卫：位于 runsRoot 下、目录名 == RunId、非 runsRoot 本身）；停止未通过时拒绝清理。
7. 幂等：实例目录不存在（已清理/未启动）→ exit 0；目录存在但无 `instance.json` → 非 0 并保留现场（需人工确认后处理）。
8. 退出码：0=全部成功/无需操作；1=失败/拒绝/清理失败；2=用法错误（缺参数、RunId 非法、`-All` 与 `-RunId` 同用）。

## manifest.ps1

`pwsh -NoProfile -File scripts\manifest.ps1 -RunId <id> [-RepoRoot <reservation-qa>] [-RunsRoot <path>] [-RepoOut <path>] [-RunOut <path>]`

只读哈希（仅读取并计算 SHA-256/字节数；不删除、不改写任何既有产物），生成两份清单：

- **仓库侧**（默认 `reservation-qa/docs/SHA256SUMS.md`，Markdown）：覆盖**发布基线**——`reservation-qa/**`（递归，排除任意层级 `target/`、`.git/`、`reports/`、`evidence/`，以及防御性排除 `secrets/` 与 `*.cnf`/`*.env`/`*.pem`/`*.key`、符号链接/重解析点与清单自身）＋项目根级发布文件 `README.md`、`.gitignore`、`LICENSE`（存在时纳入）＋ `.github/workflows/ci.yml`（存在时纳入）。**不纳入**：`_local_archive/`、`jiangnan-travel/`（上游只读快照）、`reservation-qa/evidence/`（运行产物）。清单头使用项目根说明而非本机绝对路径，并如实列出不纳入项与缺失的根文件。相对路径基于项目根，列出生成时间、基准目录、范围、排除项/实际排除统计与表格（相对路径 | 字节数 | SHA-256）。
- **运行侧**（默认 `<runsRoot>\<runId>\evidence\SHA256SUMS.txt`，TSV 文本）：覆盖该实例 `evidence/` 与 `reports/` 下全部文件（递归），**不枚举、不读取 `secrets/` 目录**；任意层级 `secrets/` 目录、凭据类 `*.cnf`/`*.env`/`*.pem`/`*.key`、重解析点、清单自身、`evidence\manifest-console.log`（防御性排除，防自引用）一律跳过并记录在排除统计中。头注释行给出生成时间/runId/基准目录/范围/格式/排除项/文件数与总字节数；数据行按相对路径排序：`<相对路径>\t<字节数>\t<sha256（小写）>`。脚本内含守卫：拒绝把清单写入 `<runDir>\secrets`，拒绝写 `instance.json`，发现待哈希路径含 `secrets` 即中止。**调用建议**：manifest 的控制台输出重定向到 evidence 之外（如 `<run>\manifest-console.log`）；若误重定向进 `evidence\manifest-console.log`，脚本会将其排除，清单不再自引用，但更推荐日志不落入 evidence。

其他约定：

- 校验 `-RunId` 符合 `^[a-z0-9][a-z0-9_]{2,31}$` 且 `<runDir>\instance.json` 的 `runId` 与其一致（不一致/缺失即失败，不生成清单）。
- 两份清单均先写同目录临时文件再原子改名；失败清理临时文件、不留下半成品。退出码：0=成功；1=失败（参数/路径/实例校验失败、无文件可哈希、写入失败）。
- 干跑：用 `-RepoOut` / `-RunOut` 指向临时输出路径（如 `$env:USERPROFILE\karate-qa-runs\_manifest-dryrun\...`），不会触碰 `docs/SHA256SUMS.md` 或运行实例；干跑后校验实例 `evidence/`、`reports/` 树指纹未变。
- 建议在冻结交付物后生成（仓库侧清单在最终编辑之后重生成；`full02` 等证据齐备后再对目标 RunId 生成运行侧清单），只对通过验收的最终实例生成正式运行侧清单；重跑后应校验运行侧清单 0 mismatch（`fix02` 最终为 112 文件（字节数以清单表头为准）；仓库侧 81 文件）。

## share-scan.ps1

`pwsh -NoProfile -File scripts\share-scan.ps1 [-Path <path>...] [-RunId <id>] [-RunsRoot <path>] [-IncludeAcceptance] [-AllowLocalPaths] [-Out <file>] [-MaxFindings <n>]`

只读分享/发布前扫描（不修改/不删除任何文件；不进入 `secrets/`、不读取 `*.cnf`/`*.env`/`*.pem`/`*.key`；命中只输出文件:行号与模式名，不打印原文）：

- **默认目标**：`reservation-qa/**`（排除 `target/`、`evidence/`、`reports/`、`secrets/`、依赖/IDE 目录与凭据类文件）＋项目根级发布文件 `README.md`、`LICENSE`、`.gitignore` ＋ `.github/workflows/ci.yml`。不默认扫描归档或运行目录。
- `-RunId <id>` 追加运行实例（扫描 `evidence/`、`reports/`、`instance.json` 等，跳过 `secrets/`）；`-Path <path>...` 追加任意文件/目录；`-IncludeAcceptance` 追加 `_local_archive/acceptance-reports/`（存在时）。
- 六类模式：`private-key`（PEM 私钥）、`bcrypt`、`jwt`、`bearer`、`cnphone`（大陆手机号）、`userpath`（本机用户目录路径，`<盘符>:\Users\<用户名>` 或 `/Users/<用户名>`）。
- `-AllowLocalPaths`：本机用户路径只作提示、不计失败（用于本机运行目录/验收报告等不外发产物）；凭据/手机号命中仍计失败。
- 退出码：0=通过（无敏感命中，或仅本机路径命中且已 `-AllowLocalPaths`）；1=发现敏感信息；2=参数/路径错误。
- 限制：仅按已知格式正则逐行扫描，无法发现“无固定格式的已知明文口令”；不读取 `secrets/` 做内存值对照。`-Out` 可落盘完整输出（UTF-8 无 BOM）。

## check-snapshot.ps1

`pwsh -NoProfile -File scripts\check-snapshot.ps1 -File <snapshot.json> [-Expect rejected|accepted] [-Mvn <path>] [-TimeoutSec 240]`

只读复验 K11 快照：调用 `qa.SnapshotCheckTest`（同一 `qa.Oracle` 判定器）对指定快照 JSON 评估，打印 `SNAPSHOT_VERDICT: ACCEPTED|REJECTED`（坏快照附带命中规则 ID），判定与 `-Expect` 一致且 Maven 成功 → exit 0，否则 exit 1。默认 `-Expect rejected`；基线快照用 `-Expect accepted`。不访问数据库/实例；Maven 会写 `target/` 与 surefire 报告。示例：`-File "$env:USERPROFILE\karate-qa-runs\full03\reports\full03\k11-snapshots\base.json" -Expect accepted`。

## reconstruct-round.ps1

`pwsh -NoProfile -File scripts\reconstruct-round.ps1 -RunId <id> -CaseId <K03|K07|K08|K10> -Round <n> [-RunsRoot <path>] [-ReportDir <dir>] [-Out <md>]`

只读重建：读取 `<run>/reports/<runId>/` 的 `attempts.jsonl`、`rounds/<CaseId>.json`、`ledger.csv`、`relay-events.jsonl`，从事件独立推算该轮最终余座/新增行数/成功响应身份，再与 `ledger.csv` 账目交叉核对，输出重建明细与 `PASS/FAIL`，可 `-Out` 写 Markdown（本脚本无 `-Log` 参数；`fix02` 抽轮的 `.log` 由调用方将控制台输出重定向并加 `# command`/`# startedAt`/`# durationMs`/`# exitCode` 头尾，2026-12-29 重生成，exitCode 均 0；故同时留存 `.md`+`.log`）。不读取数据库、不访问网络、不修改既有证据；`-RunsRoot` 默认 `$env:USERPROFILE\karate-qa-runs`（空即默认），`-ReportDir` 可显式指定报告目录。

## netwatch.ps1

`pwsh -NoProfile -File scripts\netwatch.ps1 -RunDir <dir> -OutFile <json> -StopFile <file> [-IntervalSec 2] [-MaxSeconds 3600]`

出站连接抽样观察：读取 `<RunDir>\instance.json` 中 mysql/redis/backend 的 PID，每 `IntervalSec` 秒执行 `Get-NetTCPConnection -State Established`，把远端不是 `127.*`/`::1`/`0.0.0.0`/`::` 的连接记为 external；`verify.ps1` 在 `full`/`probe` 期间自动启停并传 `-OutFile evidence\netwatch-<suite>.json`、`-StopFile` 作为停止信号。输出 JSON `boundary` 明确“2s 抽样、非抓包、非强制禁出站、短于采样间隔的连接可能漏检”。**不构成网络级断网证明，也不推断生产连接行为。**

## ci-local.ps1

`pwsh -NoProfile -File scripts\ci-local.ps1 [-Mvn <path>]`

本地离线自检，不启动实例、不接受除 `-Mvn` 外的参数；依次 7 步：① `mvn -o -B -ntp -f pom.xml test-compile`；②–⑥ 对 `fixtures\k11-snapshots\` 的 5 份快照逐一调用 `check-snapshot.ps1`（`base.json` 期望 accepted、`bad1`–`bad4` 期望 rejected）；⑦ `share-scan.ps1` 仓库扫描（输出写 `target\ci\ci-share-scan.txt`）。任一失败 exit 1，全部通过 exit 0。**不**覆盖环境/端口检查、上游 Node 回归、`git diff --check`、Shell/Java 语法检查或 `mvn test` 日志脱敏（分别由 `preflight.ps1`、`verify.ps1`、`share-scan.ps1` 覆盖）；首次运行因文档含本机用户目录明文被 `share-scan` 判 FAIL，脱敏后复跑 7 步 PASS（`fix02\evidence\ci-local.txt`）。`.github\workflows\ci.yml` 是本地等价工作流，**未 push、未在远端实跑**。

## 常见问题

- **端口被占用**：`start.ps1` 会在预检阶段报告占用端口；若是旧实例未停，先 `stop.ps1 -RunId <old> -Cleanup`，再检查 `Get-NetTCPConnection -LocalPort <port> -State Listen`。不要手工杀未知进程。
- **`dev01` 被保护**：`stop.ps1 -RunId dev01` 会被拒绝；`-All` 会跳过它。需要清理 dev01 时由 Lead 自行处理（或重命名其目录后再按受保护流程确认）。
- **`REPORT_DIR_EXISTS`**：报告目录非空（同 RunId 重复跑了同一套件/上游夹具已消耗，或先跑了 selftest/negative 再跑 full）。处理：换新 RunId 重新 `start.ps1`；或停止+清理旧实例后重新开始。verify 不会自动删除报告。
- **`negative-empty-label` 报告目录**：不再与 full 的 `negative-empty-label/` 直接冲突（每次使用 `probe-<epochMillis>/`）；其他 `negative-<kind>/` 仍是固定目录，同 RunId 重复运行仍会报 `REPORT_DIR_EXISTS`。
- **`verify` 退出码为 1 但无进程失败**：检查 `evidence\verify-<suite>.md` 的失败项与原始日志；常见原因：harness 尚未提供 `ReservationTest`、夹具数据耗尽（`upstream` 会消耗 readiness 数据，不应在同一实例重复跑 multiple 次 full/upstream）、负向标记缺失。
- **18089 未监听**：Relay 端口可能按需监听；`stop.ps1` 只校验其最终释放。
- **实例重置**：`stop.ps1 -RunId <id> -Cleanup` 后重新 `start.ps1 -RunId <id>`（或换 RunId）。

## 相关文档

- `docs/interface.md`：部署、环境、验证契约与报告格式（权威）
- `docs/env-notes.md`：环境实测笔记
- 根 `README.md`：项目总览与快速开始

## 发布范围（本地归档与运行证据不入库）

根 `.gitignore` 的跟踪范围与 `manifest.ps1` 仓库侧一致：**入库** = 根 `README.md`、`LICENSE`、`.gitignore`、`.github/workflows/ci.yml` 与 `reservation-qa/**`（排除 `target/`、`evidence/`、`reports/`、`secrets/` 等）；**排除** = `jiangnan-travel/`、`_local_archive/`、`reservation-qa/target/`、`reservation-qa/evidence/`、`reservation-qa/reports/`、`*.log`、`secrets/`、`*.cnf`/`*.env`/`*.pem`/`*.key`、运行根 `karate-qa-runs/`。分享运行日志前先运行 `share-scan.ps1`。
