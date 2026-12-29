# 内部接口契约（脚本 / 测试夹具 / 判分 / 报告）

> 本文件是 `reservation-qa` 内各组件之间的实现约定，随开发同步更新。面向使用者的说明见 [`README.md`](../README.md)、[`docs/replay.md`](replay.md) 与 [`scripts/README.md`](../scripts/README.md)。

## 1. 仓库与路径约定

- 工程仓库根：`<ProjectRoot>\reservation-qa`（由 `scripts/*.ps1` 通过 `$PSScriptRoot` 推导，不硬编码绝对路径）。采用标准 Maven 布局：`pom.xml`、`src/test/java/qa/`、`src/test/resources/features/`、`src/test/resources/negative/`、`src/test/resources/karate-config.js`、`src/test/resources/logback-test.xml`。
- 上游快照：`<ProjectRoot>\jiangnan-travel`（只读，不修改）。上游真实 Maven 工程在其内的 `jiangnan-travel\pom.xml`。
- 运行根（不在工程仓库与上游快照内）：默认 `$env:USERPROFILE\karate-qa-runs`，可用 `-RunsRoot` 覆盖。
- 运行实例目录：`<RunsRoot>\<RunId>`。

### 运行实例目录结构

```
<RunId>/
  instance.json                 # 实例元数据（见下），最后写入，存在且 status=running 才允许 verify/stop
  secrets/run.env               # 端口、库名、账号、密码、JWT_SECRET（仅本机使用）
  secrets/*.cnf                 # MySQL defaults-extra-file（root/migrate/app/fixture/readonly）
  secrets/readiness.env         # ReadinessFixturesTest 产出（测试账号/管理员/班线/班次）
  secrets/readiness2.env        # 第二次夹具产物（供 readiness 套件专用；见 §5）
  mysql/my.ini, mysql/data/, mysql/logs/mysqld.err, mysql/mysqld.pid
  redis/redis.conf, redis/data/, redis/logs/redis.log
  logs/                         # mvn-unit.log、fixtures.log、backend.log、各套件日志、*.exit
  reports/<runId>/              # full 判分夹具输出：attempts.jsonl、ledger.csv、ledger-explain.txt、relay-events.jsonl、report.html、report.json、rounds/（K01–K10）、k11-snapshots/（base + bad1–bad4）
  reports/<runId>/selftest/     # selftest 输出（K11；同样生成 k11-snapshots/）
  reports/<runId>/negative-empty-label/probe-<epochMillis>/  # empty-label 探针（每次新建，保留不覆盖）
  reports/<runId>/negative-<kind>/  # 其余负向（ledger-disconnect/upstream-500/rate-limit）的固定报告目录（含 negative-result.json 等）
  reports/<runId>/junit/<suite>/# full/selftest/negative-<kind> 的 surefire XML 派生副本（由 verify 懒创建；probe 的 XML 在 reports/<runId>-probe/junit/probe/）
  reports/<runId>-smoke/        # smoke 独立报告目录（K03+K07、junit/smoke/）；与 reports/<runId>/ 互不污染
  reports/<runId>-probe/        # probe 独立报告目录（probe.json/probe.md、probe-junit 在 junit/probe/）；与 reports/<runId>/ 互不污染
  reports/upstream/             # 上游 Node 测试报告（*_test 原始输出 + test-report-*.json）
  evidence/                     # verify 脚本证据：verify-<suite>.json/md/run.log、各命令原始日志与 .exit 退出码、snapcheck-console.log、reconstruct-*.md/.log（早先 full03/fix01 为 .md，fix02 起同时保留 .log；.log 由调用方重定向并含 # command/# startedAt/# durationMs/# exitCode 头尾，2026-12-29 重生成）、netwatch-<suite>.json、ci-local.txt、probe-harness.*、stop.json、SHA256SUMS.txt（manifest.ps1）
```

固定端口（仅 127.0.0.1）：MySQL `13316`、Redis `16389`、后端 API `18088`、测试转发器 `18089`。

### RunId、报告目录与 `REPORT_DIR_EXISTS` 语义

- 脚本层 RunId 规则（`_common.ps1:44` 定义 `$script:QaRunIdPattern`，`_common.ps1:191-195` 的 `Test-RunIdValid` 用 `-cmatch` 校验；`preflight.ps1`/`start.ps1`/`verify.ps1`/`stop.ps1` 均调用）：`^[a-z0-9][a-z0-9_]{2,31}$`，**只允许小写字母、数字、下划线，不含连字符**；例如 `qa01`、`infra01`、`full03`、`fix01` 合法，`qaFull01`、`full-01` 被拒绝。原因：两库名为 `qa_<runId>_unit` / `qa_<runId>_it`，上游 `ReadinessFixturesTest` 守卫 `database.matches("qa_[a-z0-9_]+")`，大写/连字符会通过脚本校验却在夹具阶段失败（`qaFull01` 即因此作废，见 `docs/failure-analysis.md`）。直接以环境变量调用 harness 时 `QaConfig.java:71-73` 另做宽松兜底 `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`；正式脚本入口以严格规则为准。`preflight.ps1 -RunId <id>` 会在启动前检查 RunId 合法性与目标目录是否已存在（`preflight.ps1:219-236`）。
- 报告目录**不自动清理**：`ReportWriter`（`ReportWriter.java:70-94`）在目标报告目录已存在且非空时抛 `REPORT_DIR_EXISTS`，`verify.ps1` 如实记录该退出码与日志。同一 RunId 下重复运行同一套件、或先跑 selftest/negative 再跑 full，都会因目录非空被拒；处理方式是换新 RunId（或停止并清理旧实例后重新 start）。
- 套件→目录：`full` → `reports/<runId>/`；`selftest` → `reports/<runId>/selftest/`；`negative-<kind>` → `reports/<runId>/negative-<kind>/`；`smoke` → 独立 `reports/<runId>-smoke/`；`probe` → 独立 `reports/<runId>-probe/`。因此同一实例上推荐先 `full` 再 `selftest` 再 `probe`；`smoke`、`probe` 与 `full` 可任意顺序。
- 负向 `empty-label` 的落盘位置：`QA_SUITE=negative` 时 `QaConfig` 把 `reportDir` 设为 `reports/<runId>/negative-empty-label`（`QaConfig.java:84-91`），`K12Negative.negativeEmptyLabel()` 每次在其下新建唯一探针目录 `probe-<epochMillis>`（`K12Negative.java:46-52`，`ReportWriter(cfg, dir)` 重载，`ReportWriter.java:78-80`），因此同一 RunId 下 full→selftest 不会再因 `negative-empty-label/` 已存在而碰撞；旧探针目录保留不覆盖。其余负向（`ledger-disconnect`/`upstream-500`/`rate-limit`）写固定 `negative-<kind>/` 报告目录及 `evidence/negative-<kind>.log/.exit`；重复运行仍由 evidence 与退出码如实记录。

## 2. 脚本契约（`reservation-qa/scripts/`）

所有脚本 `-ErrorAction Stop`，执行前做路径/参数校验；不修改系统环境、不注册服务、不写系统目录、不动本机 3306/6379、不修改上游快照。

### preflight.ps1
`preflight.ps1 [-RunsRoot <path>] [-JsonOut <path>] [-SkipHarness] [-RunId <id>]`：只读检查 Java 17+、Maven、Node >= 22、MySQL 8 二进制、Redis 二进制、四个端口空闲、上游快照存在且工作树干净、运行根路径可写且为 ASCII/无空格（避免 MySQL 8 Windows 非 ASCII datadir 缺陷）、`pom.xml`/`scripts`/harness 类与 feature 存在。可选 `-RunId` 校验 `^[a-z0-9][a-z0-9_]{2,31}$` 并预检目标运行目录（已存在记 WARN 但预检仍通过，`start.ps1` 会拒绝覆盖；RunId 非法 FAIL 且 exit 1；`preflight.ps1:203-236`）；`-SkipHarness` 跳过 harness 布局检查。`-JsonOut` 增加 `runIdRequested/runId/runIdValid` 等字段。全部通过（允许 WARN）退出 0，任一 FAIL 退出 1。输出带 PASS/WARN/FAIL 的表格与版本信息。

### start.ps1
`start.ps1 -RunId <id> [-RunsRoot <path>] [-NoBuild]`（`-NoBuild` 跳过上游 `clean verify` 重建，复用已有 JAR；`start.ps1:24-26,101-102`）：
1. 校验 RunId `^[a-z0-9][a-z0-9_]{2,31}$`（大小写敏感，不含连字符），运行实例目录不存在（若目录已存在则拒绝，避免复用旧数据；`full03` 的失败重试是 `stop -Cleanup` 清理后重新 start）；生成 `instance.json`（status=starting）。
2. 初始化并启动独立 MySQL（`mysqld --defaults-file=<run>/mysql/my.ini`，首次 `--initialize-insecure` 后立即设 root 密码）；创建两库 `qa_<run>_unit`、`qa_<run>_it`（utf8mb4_general_ci）及五个最小权限账号（mig/app/fix/ro，root 仅 bootstrap 用）。
3. 启动独立 Redis（`redis-server.exe <run>/redis/redis.conf`）。
4. 按顺序一次性应用 8 个 SQL：`init.sql`、`seed_data.sql`、`migration_v1.1.sql`、`migration_v1.2.sql`、`migration_state_machine.sql`、`migration_optimize.sql`、`migration_runtime_schema.sql`、`migration_order_consistency.sql`；改写 `\bsmart_travel\b` 为 `qa_<run>_unit` 后导入 unit 库（用于单测），再改写为 `qa_<run>_it` 后导入 it 库（用于联调）；验证每库 34 张表、无 `smart_travel` 残留、`USE`/`CREATE DATABASE` 目标正确。
5. 上游单测：`mvn -B -ntp -f <upstream>/jiangnan-travel/pom.xml clean verify`（环境变量指向 unit 库与独立 Redis），日志 `logs/mvn-unit.log`，退出码写 `logs/mvn-unit.exit`；失败则中止。
6. 夹具：`mvn -B -ntp -f <pom> test -Dtest=ReadinessFixturesTest -DfailIfNoTests=false`，环境变量指向 it 库、fix 账号、`JIANGNAN_FIXTURE_ENV_FILE=<run>/secrets/readiness.env`；日志 `logs/fixtures.log`。再执行一次写 `readiness2.env`（独立第二组夹具，供 readiness 套件使用）。
7. 启动后端：`java -jar <upstream>/jiangnan-travel/target/jiangnan-travel-1.0.0-SNAPSHOT.jar --server.address=127.0.0.1 --server.port=18088 --jiangnan-security.requests-per-minute=600 --mybatis-plus.configuration.log-impl=org.apache.ibatis.logging.nologging.NoLoggingImpl`（JAR 以相对路径传给 `java`，配合 `MAVEN_OPTS` 规避中文路径不可访问；`full03` 即改用相对 JAR 路径后启动成功），环境变量指向 it 库、app 账号、独立 Redis、JWT_SECRET；日志 `logs/backend.log`，PID 记入 instance.json；轮询 `GET http://127.0.0.1:18088/api/bus-line/list` 返回 HTTP 200 且 JSON 为止（超时 180s，失败则输出后端日志尾部并中止）。
8. 写完整 `instance.json`（status=running）与提示；退出 0。

后台子进程句柄：`_common.ps1:640-641,655,695,763-767` 使用 Win32 `CreateProcessW` + `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`，后台子进程仅继承三个重定向日志句柄，降低 `start.ps1 | ...` 管道挂起风险（P3-04）；脚本不提供 `-Detach`，保守仍建议输出重定向到文件。完整流程与失败清理语义见 `scripts/README.md`。

### stop.ps1
`stop.ps1 [-RunId <id>] [-RunsRoot <path>] [-Cleanup] [-All]`：读取 `instance.json` 校验 RunId/路径后，按 后端 → Redis → MySQL 顺序优雅停止（后端用记录的 PID 并核对命令行含本实例 JAR 或 `--server.port=18088`，不匹配则拒绝；Redis `redis-cli shutdown nosave`；MySQL 注意 Windows 下为“父监控进程 + 子服务进程”双进程，核对命令行含本实例 `my.ini` 后 `mysqladmin shutdown`，失败不强杀、保留现场并非 0）；停止后校验 4 个端口释放与相关 PID 消失，写 `evidence/stop.json` 并更新 `instance.json`（`status=stopped`、`stop{portsReleased,pidsGone,...}`）；默认保留数据；`-Cleanup` 仅在停止校验全部通过后删除整个运行实例目录（要求显式同时给出 `-RunId`，删除前再次校验位于 RunsRoot 下且目录名 == RunId）；`-All` 停止 RunsRoot 下所有含 `instance.json` 的实例并**跳过受保护的 `dev01`**（单实例停止/清理 `dev01` 会被直接拒绝）；目录不存在退出 0，目录存在但无 `instance.json` 非 0 并保留现场；退出码 0/1/2（成功/失败/用法错误）。

### verify.ps1
`verify.ps1 -RunId <id> -Suite <smoke|full|selftest|upstream|probe> [-RunsRoot <path>]`：
- 校验 RunId（规则同上）、`instance.json` status=running、RunId/目录一致、后端 API 存活；记录工具版本到 `evidence/verify-<suite>.json` 的 `tools` 字段；结束后再探活并比对 `instance.json` 的 SHA-256（不停止、不重启、不修改实例）。
- 环境变量注入 harness（见 §3）；调用 `mvn -B -ntp -f <repo>/pom.xml test`；日志 `evidence/<suite>-harness.log`，退出码写 `evidence/<suite>-harness.exit`；并把 `target/surefire-reports/*.xml` 复制到对应 `junit/<suite>/` 派生目录（只复制本次新增/更新的 XML，不删除原始目录）。
- 报告目录：`full` → `QA_REPORT_DIR=<run>/reports/<runId>`；`selftest`/`negative` → 同一基址，由 harness 追加 `selftest/` 或 `negative-<kind>/`；`smoke` → `<run>/reports/<runId>-smoke`；`probe` → `<run>/reports/<runId>-probe`（均独立目录，不污染 `reports/<runId>`）。`full` 前不预建 `reports/<runId>/` 下任何文件或子目录，`junit/<suite>/` 由复制时懒创建，保证首次 full 目录为空；`probe` 的 surefire XML 落在 `reports/<runId>-probe/junit/probe/`。
- 套件定义：
  - `smoke`：仅 `QA_SUITE=smoke`（K03、K07，期望退出码 0）。
  - `full`：
    1. 上游班线测试：`node tests/bus_line_test.mjs`（cwd 上游仓库根，使用 `readiness.env`，报告目录 `reports/upstream/`；原始 stdout/stderr 保存为 `reports/upstream/bus_line_test.log`）；
    2. 上游 readiness 套件：`node tests/test-suite.mjs --readiness`（使用 `readiness2.env`，报告目录 `reports/upstream/`；原始输出保存为 `reports/upstream/test-suite-readiness.log`）；
    3. 本工程判分夹具：`QA_SUITE=full`（K01–K11，期望退出码 0）；
    4. 负向自测：依次以 `QA_SUITE=negative QA_NEGATIVE=<ledger-disconnect|empty-label|upstream-500|rate-limit>` 运行，期望每个子进程退出码非 0 且日志包含 `K12_NEGATIVE_CONFIRMED:<kind>`、对应 `K12_*` 原因标记，且不出现 `K12_NOT_REJECTED`；
  - `selftest`：仅 3+4（K11 + 四个负向自测）；K11/negative 通过 harness 追加子目录落盘；`empty-label` 另在 `probe-<epochMillis>/` 留探针记录。
  - `upstream`：仅 1+2。
  - `probe`（R-02 补强）：`QA_SUITE=probe`，harness 仅跑 `qa.ResilienceProbeTest`（`-Dtest` 过滤）两项实测——真实 600 次/分钟限流（`QA_REQUEST_TIMEOUT_MS` 在 probe 中默认 1500ms）与真实读超时；要求退出码 0、`evidence/probe-harness.log` 同时出现 `PROBE_RATE_LIMIT_CONFIRMED` 与 `PROBE_TIMEOUT_CONFIRMED`，并把 `probe.json`/`probe.md` 写入 `reports/<runId>-probe/`；`netwatch` 抽样记录 `netwatch-probe.json`。
  - `full`/`probe` 额外启动 `netwatch.ps1` 连续抽样本机与实例进程的出站连接（`Established` 远端非回环计数），摘要写入 `evidence/netwatch-<suite>.json`，供 R-01 边界说明引用。
- 负向原因码（`verify.ps1:321-333`）：`ledger-disconnect` → `K12_LEDGER_READ_FAILED`；`empty-label` → `K12_EMPTY_LABEL`；`upstream-500` → `K12_UPSTREAM_FAILURE`（兼容 `K12_UPSTREAM_500`）；`rate-limit` → `K12_RATE_LIMITED`（兼容 `K12_RATE_LIMIT`）。
- 脱敏（P3-09）：`verify.ps1:464-467` 在解析与展示上游/mvn-unit 日志前做幂等脱敏，按 `phone/bcrypt/token/jwt/PrivateKey` 计数并写回日志与 `verify-*.json` 的备注；`share-scan.ps1` 用于提交/分享前的整体复扫。
- 独立报告目录另含 `probe-harness.log/.exit`；`probe` 套件的 `verify-probe.json` 记录 `markers` 与 `netwatch` 摘要（样本数/外部连接数/最大 Established）。`full`/`probe` 的 `verify-*.json` 还记录 `netwatch` 摘要。
- 所有步骤结果（命令、退出码、期望、实际、日志路径、时间、版本）写入 `evidence/verify-<suite>.json`，同时写 `evidence/verify-<suite>.md` 摘要与 `verify-<suite>.run.log`；整体退出码：本工程各期望及后置守卫全部匹配退出 0，否则 1；`REPORT_DIR_EXISTS` 如实记录（不自动清理旧报告）。

### manifest.ps1
`manifest.ps1 -RunId <id> [-RepoRoot <reservation-qa>] [-RunsRoot <path>] [-RepoOut <path>] [-RunOut <path>]`：只读生成两份相对路径 SHA-256 清单（仅写清单文件、不删除/改写既有产物；不枚举不读取 `secrets/` 与 `*.cnf/*.env/*.pem/*.key`）：
- 仓库侧 `docs/SHA256SUMS.md`：发布基线 = 根 `README.md`/本地归档评审记录/`LICENSE`/`.gitignore` + `reservation-qa/**`（递归，排除 `target/`、`.git/`、`reports/`、`evidence/`、`secrets/`），不纳入 `（本地归档计划文档）`、`jiangnan-travel/`、（本地归档）、`reservation-qa/evidence/`；表头以项目根/运行根说明代替本机绝对路径。
- 运行侧 `evidence/SHA256SUMS.txt`：`evidence/` 与 `reports/` 下全部文件（TSV：`相对路径\t字节\tSHA-256`，头注释含生成时间/RunId/范围/统计/排除项）。
- 退出码 0=成功、1=失败；`-RepoOut`/`-RunOut` 可指向临时路径干跑。文档定稿后需重跑刷新，见 `scripts/README.md:145-159`。

### share-scan.ps1
`share-scan.ps1 [-Path <path>...] [-RunId <id>] [-RunsRoot <path>] [-IncludeAcceptance] [-AllowLocalPaths] [-Out <file>] [-MaxFindings <n>]`：分享/发布前只读扫描（不进入 `secrets/`、不读取凭据类文件；命中仅输出文件:行号与模式名，不打印原文）。默认范围 = `reservation-qa/**`（排除 `target/`、`evidence/`、`reports/`、`secrets/` 等）+ 根发布文件；`-RunId` 追加运行实例 `evidence/`/`reports/`；六类模式 `private-key`/`bcrypt`/`jwt`/`bearer`/`cnphone`/`userpath`；`-AllowLocalPaths` 仅把本机用户路径计为提示；退出码 0=通过、1=发现敏感信息、2=参数/路径错误。

### check-snapshot.ps1
`check-snapshot.ps1 -File <snapshot.json> [-Expect rejected|accepted] [-Mvn <path>] [-TimeoutSec 240]`：只读复验 K11 快照，调用 `qa.SnapshotCheckTest`（同一 `qa.Oracle` 判定器）评估并打印 `SNAPSHOT_VERDICT: ACCEPTED|REJECTED`（坏快照附命中规则 ID）；判定与 `-Expect` 一致且 Maven 成功则 exit 0。默认 `-Expect rejected`，基线快照用 `-Expect accepted`；不访问数据库/实例，但 Maven 会写 `target/` 与 surefire 报告。`SnapshotCheckTest.java:26-32` 在未提供 `-Dqa.snapshotFile` 时用 `Assumptions` 跳过，不再空跑通过。

### reconstruct-round.ps1
`reconstruct-round.ps1 -RunId <id> -CaseId <K03|K07|K08|K10> -Round <n> [-RunsRoot <path>] [-ReportDir <dir>] [-Out <md>]`：只读重建并核对指定轮次——读取 `attempts.jsonl`、`rounds/<CaseId>.json`、`ledger.csv`、`relay-events.jsonl`，从事件独立推算最终余座/新增行数/成功响应身份，再与账目交叉核对，输出 `PASS/FAIL` 明细（可 `-Out` 写 Markdown）；不读数据库、不访问网络、不修改既有证据。`-RunsRoot` 默认 `$env:USERPROFILE\karate-qa-runs`（空即默认）。

### netwatch.ps1
`netwatch.ps1 -RunDir <实例目录> -OutFile <json> -StopFile <文件> [-IntervalSec 2] [-MaxSeconds 3600]`：`verify.ps1` 在 `full`/`probe` 期间后台启动的只读抽样器。读取 `instance.json` 的 MySQL/Redis/后端 PID，周期枚举 `Get-NetTCPConnection -State Established`，按 PID 匹配本机监听端口归为内部，其余远端非 `127.*`/`::1`/`0.0.0.0`/`::` 的连接计为外部；输出 JSON 摘要（`samples`、`externalTotal`、`maxEstablished`、`pids`、`boundary`、`jsonl`）并保留逐样本记录；停止由 `StopFile` 触发。不建立连接、不修改实例。

### ci-local.ps1
`ci-local.ps1 [-Mvn <path>]`：无外部依赖、不启动实例的本地离线检查，依次执行 7 步：① `mvn -o -B -ntp -f pom.xml test-compile`；②–⑥ 对 `fixtures/k11-snapshots/` 的 5 份快照逐一调用 `check-snapshot.ps1`（`base.json` 期望 accepted，`bad1`–`bad4` 期望 rejected）；⑦ `share-scan.ps1` 仓库扫描（6 目标，明细写 `target/ci/ci-share-scan.txt`）。任一失败 exit 1、全部通过 exit 0；只支持 `-Mvn` 覆盖 Maven 路径。**不包含**环境/端口检查、上游 Node 回归、`git diff --check`、Shell/Java 语法检查或 `mvn test` 日志脱敏（分别由 `preflight.ps1`、`verify.ps1`、`share-scan.ps1` 覆盖）。`fix02` 落盘 `evidence/ci-local.txt`（7 步 PASS）。

## 3. 判分夹具（harness）环境变量契约

| 变量 | 说明 |
|---|---|
| `QA_SUITE` | `smoke` / `full` / `selftest` / `negative` / `probe`（默认 `full`；`probe` 仅运行 `ResilienceProbeTest`） |
| `QA_NEGATIVE` | `negative` 子进程用：`ledger-disconnect` / `empty-label` / `upstream-500` / `rate-limit` |
| `QA_RUN_ID` | 运行实例 ID（报告与证据引用） |
| `QA_RUN_DIR` | 运行实例目录（读 `secrets/`、日志） |
| `QA_REPORT_DIR` | 报告输出目录，默认 `<QA_RUN_DIR>/reports/<QA_RUN_ID>`；`QA_SUITE=selftest` 追加 `selftest/`，`QA_SUITE=negative` 追加 `negative-<kind>/`（`QaConfig.java:80-91`）；`smoke` 由 `verify.ps1` 显式设为 `<run>/reports/<runId>-smoke` |
| `QA_API_BASE` | 后端 API 基址，默认 `http://127.0.0.1:18088` |
| `QA_RELAY_BASE` | 测试转发器基址，默认 `http://127.0.0.1:18089` |
| `QA_FIXTURE_ENV_FILE` | 夹具 env 文件，默认 `<QA_RUN_DIR>/secrets/readiness.env` |
| `QA_FIXTURE_DB_HOST/PORT/NAME/USER/PASS` | 夹具写库账号（fix 账号，仅 it 库 DML） |
| `QA_READONLY_DB_HOST/PORT/NAME/USER/PASS` | 只读对账账号（ro 账号） |
| `QA_BACKEND_LOG` | 后端日志路径，默认 `<QA_RUN_DIR>/logs/backend.log` |
| `QA_REDIS_HOST/PORT/DB` | 独立 Redis（默认 `127.0.0.1:16389` db 0；拒绝 6379；用于 K12 rate-limit 负向设置/清理 `rate:limit:<ip>`） |
| `QA_K03_ROUNDS` | K03 有效轮数，默认 `30`（`QaConfig.java:133,138`，最小 30） |
| `QA_K07_TRIGGERS` | K07 丢响应触发次数，默认 `10`（`:134`，最小 10） |
| `QA_K08_ROUNDS` | K08 转发前中断轮数，默认 `10`（`:135`，最小 10） |
| `QA_MAX_EXTRA_ROUNDS` | 补跑上限，默认 `5`（`:136`，允许 0..20；不计入有效轮数，补跑不覆盖原失败） |
| `QA_BARRIER_TIMEOUT_MS` | 屏障等待，默认 `5000`（`:140`） |
| `QA_REQUEST_TIMEOUT_MS` | 单请求超时，默认 `10000`（`:141`）；`probe` 套件默认 1500ms（真实超时探针） |
| `QA_ROUND_TIMEOUT_MS` | 整轮超时，默认 `30000`（`:142`） |

夹具读取 `QA_FIXTURE_ENV_FILE` 中的 `JIANGNAN_TEST_*` 凭据：A=`JIANGNAN_TEST_PASSENGER`、B=`JIANGNAN_TEST_OTHER_PASSENGER`、密码=`JIANGNAN_TEST_PASSWORD`、管理员=`JIANGNAN_TEST_ADMIN`/`JIANGNAN_TEST_ADMIN_PASSWORD`。禁止将密码/token 写进日志或报告。

配置校验（`QaConfig.java:93-123,249-282`）：`QA_RUN_DIR`/`QA_REPORT_DIR` 不得位于仓库工作目录内；`QA_API_BASE`/`QA_RELAY_BASE` 只允许回环地址，转发器必须为 `127.0.0.1:18089` 且不得与后端混用；数据库只允许本机非默认端口、库名 `qa_*`；夹具库与只读库必须指向同一联调库；A/B 手机号不得相同。任一不满足抛 `QA_CONFIG_INVALID`。

## 4. 判分与报告（harness）

- 技术栈：Java 17 + JUnit 5 + Karate 1.5.1（`io.karatelabs:karate-junit5`）+ MySQL JDBC（只读对账、夹具写库）+ JDK `HttpClient`/`HttpServer`。不新增数据库/外部测试框架。
- 测试代码只调用 `qa` 包内的测试辅助类；Karate feature 只断言 helper 返回的**匿名**结果（不得接触真实 token 或凭据）。
- 关键类（`src/test/java/qa/`，第二轮整改后的拆分；行数为当前实测）：
  - `QaConfig`：读取 §3 环境变量与夹具/env 文件，校验回环/库名/超时阈值（`QaConfig.java:60-147,249-282`）。
  - `Fixture.java`：夹具（每轮新建班线+班次、写后读回初值、记录 ID）——K01–K08 由 `ScenarioSupport` 复用，K09/K10 由对应 Case 构建专用夹具。
  - `RaceClient.java`：独立线程/独立请求、`CountDownLatch` 屏障同时释放（`RaceClient.java:51-54`）、单调时钟、`HttpClient` 不设重试、保留每次尝试；重叠判定 `overlapped = max(sentMonoMs) < min(doneMonoMs)`（`RaceClient.java:109-118`）。
  - `DropReply.java`：测试侧 18089 转发器（固定本机端点与指定路由；提交后丢响应 / 转发前中断）；`strictReadback` 时在上游提交后以独立只读连接读回一次，确认“上游成功 + 已提交”才丢响应，失败则透传（详见 `contract.md` §9）。
  - `LedgerReader.java`：新只读连接查询班次/余座/预订记录、参数化 SQL、EXPLAIN、InnoDB 行锁等待采样；`snapshot` / `writeExplain` 对 `t_bus_line`、`t_bus_schedule`、`t_bus_reservation` 的返回行均 `ORDER BY user_id`（`LedgerReader.java:96-284`），Java 内按 `id` 排序（`LedgerReader.java:310-341`）；`findRow` 独立读回（`LedgerReader.java:343-352`）；失败抛 `LedgerReadException`。
  - `Oracle.java`：纯函数判定（守恒、余座、唯一性、响应 ID、历史归属、K11 快照；空证据/空集拒绝）。
  - `ReportWriter.java`（约 395 行，输出与校验协调）：`attempts.jsonl`、`ledger.csv`、`ledger-explain.txt`、`report.html`、`report.json`、`rounds/<case>.json`、`relay-events.jsonl`、`k11-snapshots/`；目录创建/非空拒绝 `REPORT_DIR_EXISTS`（`ReportWriter.java:70-94`）；脱敏 `Redactor`（119 行）；HTML 渲染 `HtmlRenderer`（284 行）；延迟/结果分层 `LatencyCalculator`（97 行）。
  - `ScenarioEngine.java`（111 行，仅编排与负向入口 `runNegative` L89）+ `ScenarioSupport.java`（333 行，轮次执行/账目/断言助手）+ `K01Case` 至 `K11SelfCheck`（各场景实现）+ `EvidenceRecorder.java`（257 行）；`K12Negative.java`（负向自检）。
  - `ReservationTest.java`（181 行）：JUnit 5 入口，`@TestMethodOrder(OrderAnnotation)`，12 个 `@Test`（`k01`–`k11` + `k12NegativeSelfTest`，`ReservationTest.java:107-180`）；套件选择由 `ReservationTest.java:93-95` 的 `Assumptions.assumeTrue` + `suiteCases()`（非本套件场景 skipped）与 Karate `Runner.tags("@" + suite)`（`ReservationTest.java:97-98`）过滤 feature 标签完成（feature 首行 `@full`，场景标签如 `@smoke @full`/`@selftest @full`；源码无 `@Tag`）；`@AfterAll` 调用 `scenario.finishReport(cfg)`；断言套件内场景全部通过。
  - `SnapshotCheckTest.java`（44 行）：单一 `@Test`，只读取 `-Dqa.snapshotFile`/`-Dqa.snapshotExpect` 用 `Oracle` 判定并打印；未提供参数时 `Assumptions` 跳过（`SnapshotCheckTest.java:26-32`），供 `check-snapshot.ps1` 调用。
- `ResilienceProbeTest.java`（R-02 补强，2 个 `@Test`）：仅 `QA_SUITE=probe` 时执行，其余套件经 `Assumptions` 跳过。① 真实限流：以 `ApiClient.raw()` 连续向 `GET /api/bus-line/list` 发 700 次请求（实例限流 600 次/分钟，单请求超时 1500ms），断言前 600 次 200、第 601–700 次 429/`code=9002`、无其他结果，实测后清理 `rate:limit:127.0.0.1` 再验证恢复 200；② 真实读超时：自建本地 `ServerSocket` 接受连接后静默不响应，`ApiClient.raw()` 在 1500ms 超时，断言 `elapsedMs ≈ timeoutMs`、`outcome=TIMEOUT`、`errorClass=HttpTimeoutException`。结果写 `probe.json`/`probe.md` 并打印 `PROBE_RATE_LIMIT_CONFIRMED`/`PROBE_TIMEOUT_CONFIRMED` 标记。**边界**：只覆盖“读超时”，不覆盖“提交后超时重试/重复扣座”（见 本地归档评审记录 R-01/R-02）。
- K11 夹具：`reservation-qa/fixtures/k11-snapshots/`（`base.json` + `bad1-duplicate-row.json`/`bad2-remaining.json`/`bad3-cross-user.json`/`bad4-duplicate-id.json`）供离线 `check-snapshot.ps1` 与 `ci-local.ps1` 使用；与运行期 `reports/<runId>/k11-snapshots/` 同构。
- 场景编号与要求见计划文档 §5.1（K01–K12）；每个场景写入 `rounds/<scenario>.json` 与 `attempts.jsonl`；HTML 报告（`HtmlRenderer`）含逐场景结果、轮次、余座变化、观测与证据文件引用、判定说明。
- 负向自检（`K12Negative`）：`ledger-disconnect`（只读连接断开后读账失败，`K12_LEDGER_READ_FAILED`）、`empty-label`（空标签探针 `probe-<epochMillis>/` 触发 `BlankLabelException`，`K12_EMPTY_LABEL`）、`upstream-500`（本地假上游 500 → `UPSTREAM_ERROR`，`K12_UPSTREAM_FAILURE`）、`rate-limit`（Redis 设 `rate:limit:127.0.0.1` 后 list 返回 429/9002，`K12_RATE_LIMITED`）。每个负向进程确认失败原因后仍以 `QaFailure(reasonCode)` 非零退出，并打印 `K12_NEGATIVE_CONFIRMED:<kind> | <reasonCode> | <detail>`（`K12Negative.java:87,97,127`）。

## 5. 上游回归命令与夹具使用

- 上游依赖：Node 22+，仅 `tests/test-helper.mjs` 用内置 `fetch`。
- `tests/bus_line_test.mjs` 会消耗一张"未来发车、仅余 1 座"的班次；`tests/test-suite.mjs --readiness` 内部也运行 `bus_line_test.mjs`，且要求 12 个 `JIANGNAN_TEST_*` 数据变量、跳过即失败。
- 因此：`start.ps1` 生成 `readiness.env`（夹具 #1）与 `readiness2.env`（夹具 #2）；`full/upstream` 先用 #1 运行独立 `bus_line_test.mjs`，再用 #2 运行 `test-suite.mjs --readiness`；两文件中的 A/B/管理员账号均可用于本工程判分夹具（默认用 #1）。
- 上游脚本的命令需在**上游仓库根**执行：`node tests/bus_line_test.mjs`、`node tests/test-suite.mjs --readiness`；环境变量从对应 env 文件加载，并设置 `JIANGNAN_API_BASE=http://127.0.0.1:18088`、`JIANGNAN_TEST_REPORT_DIR=<run>/reports/upstream/`。

## 6. 原生上游行为基线（判分依据摘要）

- `t_bus_reservation` 仅 `(id, schedule_id, user_id, create_time)`；无状态/支付/取消列。
- `reserve/purchase` 响应 `Result{code=200,message="操作成功",data=ScheduleVO{id,departTime,arriveTime,ticketCount,remaining,reservationId,status}}`。
- 有效请求：A 首订成功 200 且余座减 1；同 A 重复请求 200 返回同一 `reservationId` 且不重复扣座；A/B 并发抢最后 1 座仅 1 个 200（A 赢时两个 200 同 ID，B 赢时 B 一个 200）；其余请求 400。
- 无"改派/改签/取消/转赠/重复支付"接口；已有预订的班线不可改名或更换起终点，已占用班次不可改时刻。
- 认证：`Authorization: Bearer <jwt>`；用户 `POST /api/user/login-password {phone,password}`；管理员 `POST /api/admin/login {username,password}`；401 返回 `Result.fail(401,"未登录或登录已过期")`。
- 限流：`/api/**` 按 IP 60s 窗口（`rate:limit:<ip>`），超过返回 429。
- `probe` 实测（`fix02`，2026-12-28 23:22）：600 次允许、第 601 次起 429/`9002`（共 100 次拒绝、0 其他响应），清键后恢复 200；真实读超时 1500ms 命中 `HttpTimeoutException`。详见 本地归档评审记录`reports\fix02-probe\probe.json`。
