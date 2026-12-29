# 本机环境实测笔记（部署约束与坑位）

> 记录 2026-12-28 在本机实测得到的环境事实，供脚本实现与复现排查使用；已包含第二轮验收整改后的补充（`fix01` 复验）与第三轮验收整改后的补充（`fix02` 复验，见 §8）。所有路径均为开发机事实，脚本应从 PATH/参数/默认值探测，避免硬编码不可移植路径（可用"探测到的已知位置"作为回退）。工具版本已在 `full03`、`fix01` 与 `fix02` 的 `verify-full.json.tools` 中三次实测一致（Java 17.0.19、Maven 3.9.14、Node 22.19.0、MySQL 8.0.42、Redis 3.0.504；详见 `versions.md`）。

## 1. 已探测工具与版本

| 组件 | 位置/版本 |
|---|---|
| Java | 17.0.19（`java` 在 PATH） |
| Maven | 3.9.14，`C:\Code\apache-maven-3.9.14\bin\mvn.cmd` |
| Node | 双版本：交互 shell 可能命中 DSH shim 的 v24.21.0；脚本 `Resolve-Node` 优先 `C:\Program Files\nodejs\node.exe` 的 **v22.19.0**（`verify` 记录为 22.19.0；两者均满足上游 Node 22+） |
| Git | 2.54.0 |
| MySQL | 8.0.42 at `C:\MySQL\mysql-8.0.42-winx64`（服务未启动、Manual，勿使用系统服务/3306） |
| Redis | 3.0.504 at `C:\Program Files\Redis\redis-server.exe`（服务未启动、Manual，勿使用系统 6379） |

## 2. MySQL 8 on Windows 的注意事项（实测）

- **datadir 不能用含中文/非 ASCII 的路径**：Windows 上 mysqld 会把非 ASCII 路径替换为 `??`，`--initialize` 报 `Can't create/write to file ... is_writable`。运行根默认 `$env:USERPROFILE\karate-qa-runs`（ASCII、无空格、仓库外；用 junction 也不行，因为真实路径仍含中文）。`preflight.ps1` 必须校验运行根为 ASCII 且不含空格；若用户自定义 `-RunsRoot` 不满足则 FAIL。
- `my.ini` 建议：`basedir`、`datadir`、`port=13316`、`bind-address=127.0.0.1`、`mysqlx=0`、`character-set-server=utf8mb4`、`collation-server=utf8mb4_general_ci`、`log-error=<run>/mysql/logs/mysqld.err`、`pid-file=<run>/mysql/mysqld.pid`、`sql-mode=STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION`、`default-time-zone=+08:00`。
- **不要写 `skip-name-resolve`**：否则 `root@localhost` 无法经 `127.0.0.1` 登录（ERROR 1130 Host '127.0.0.1' is not allowed）。去掉后正常。
- 首次 `mysqld --defaults-file=... --initialize-insecure`（root 空密码），随后立刻用 `mysql --protocol=TCP --host=127.0.0.1 --port=13316 --user=root --skip-password` 执行 `ALTER USER 'root'@'localhost' IDENTIFIED BY '<随机密码>'`。
- 所有连接必须 `--protocol=TCP --host=127.0.0.1 --port=<port>`；**不要**写 `-h127.0.0.1`（PowerShell 参数解析会把 host 截成 `127`）；密码写 `--defaults-extra-file=<cnf>`（`[client]` 段 host/port/user/password/protocol），禁止命令行 `--password=`。
- mysql 客户端提示 `Using a password on the command line interface can be insecure` 会写入 stderr（不含密码），可重定向到日志；PowerShell 中重定向原生程序 stderr 可能产生 NativeCommandError 记录，建议用 `cmd /c` 或 `Start-Process -RedirectStandardError` 或 `2>&1` 配合 `$ErrorActionPreference` 处理。
- 账号 host 用 `127.0.0.1`；GRANT 库名要反引号且下划线转义：`` `qa\_dev01\_it`.* ``。
- mysqld 在 Windows 上有父监控进程 + 子进程；监听 PID 与 pid 文件为子进程。优雅停止用 `mysqladmin --defaults-extra-file=<root.cnf> shutdown`；停止后核对端口释放与进程消失。

## 3. Redis 3.0.504 注意事项（实测）

- 版本很旧，**不认识 `protected-mode`**（报 `unknown conf file parameter : protected-mode` 后退出）。可用配置：`bind 127.0.0.1`、`port 16389`、`dir <run>/redis/data`、`dbfilename dump.rdb`、`logfile <run>/redis/logs/redis.log`、`save 900 1`、`appendonly no`。不要写 `protected-mode no`、不要用 `requirepass`（上游默认不设密码，设置后上游连接需同步密码，保持简单）。
- 启动：`Start-Process redis-server.exe -ArgumentList "<run>/redis/redis.conf" -RedirectStandardOutput/-RedirectStandardError`；就绪探测 `redis-cli -h 127.0.0.1 -p 16389 ping` = `PONG`。
- 限流键：`rate:limit:127.0.0.1`，可用 `redis-cli -h 127.0.0.1 -p 16389 del rate:limit:127.0.0.1` 清理。

## 4. 上游工程实测

- 仓库根 `<ProjectRoot>\jiangnan-travel`，HEAD `c5147934...`；真实 Maven 工程 `<ProjectRoot>\jiangnan-travel\jiangnan-travel\pom.xml`。
- `mvn -B -ntp -f <ProjectRoot>\jiangnan-travel\jiangnan-travel\pom.xml clean verify` 在 unit 库 + 独立 Redis 下实测 **BUILD SUCCESS**：`Tests run: 89, Failures: 0, Errors: 0, Skipped: 1`（1 skipped 为未设 `JIANGNAN_FIXTURE_ENV_FILE` 时的 `ReadinessFixturesTest`）。耗时约 70s（含首次依赖下载）。
- 后端产物：`<upstream>\jiangnan-travel\target\jiangnan-travel-1.0.0-SNAPSHOT.jar`。
- `ReadinessFixturesTest` 只在设置 `JIANGNAN_FIXTURE_ENV_FILE`（绝对路径且文件不存在）时运行；要求 `DB_NAME` 匹配 `qa_[a-z0-9_]+`、`DB_PORT` 一致、host 为 `mysql/127.0.0.1/localhost`；建议用 `-Dtest=ReadinessFixturesTest -DfailIfNoTests=false` 单独运行，环境变量指向 it 库与 fix 账号。它使用 Spring 上下文，Redis 需已启动。
- 上游后端启动参数（CI 同款）：`--server.address=127.0.0.1 --server.port=18088 --jiangnan-security.requests-per-minute=600 --mybatis-plus.configuration.log-impl=org.apache.ibatis.logging.nologging.NoLoggingImpl`。
- 上游前端（Vue3/437 文件/Vite 159925 字节）不在本次范围；计划明确不做前端页面/浏览器测试。`vite-plugin-mock` 未安装，故未安装前端依赖。
- 上游环境变量：`DB_HOST/DB_PORT/DB_NAME/DB_USER/DB_PASS`、`SPRING_DATA_REDIS_HOST/PORT`、`JWT_SECRET`（>=32 字节）、`SPRING_PROFILES_ACTIVE`、`ADMIN_BOOTSTRAP_*`、`DEEPSEEK_API_KEY`、`SMS_GATEWAY_URL/TOKEN`、`AMAP_WEB_API_KEY`、`JIANGNAN_API_BASE`、`JIANGNAN_TEST_REPORT_DIR`、`JIANGNAN_FIXTURE_ENV_FILE`。

## 5. 已实测可用的最小启动片段（供脚本实现参考，非最终脚本）

- MySQL 实例（dev01）曾在 `13316` 运行，Redis 在 `16389` 运行，数据位于 `$env:USERPROFILE\karate-qa-runs\dev01`；该实例仅用于开发联调，最终交付验收使用新 RunId（最终为 `fix01`）并保留证据；验收实例停止后，端口与进程状态以现场核对（`stop.json`/`instance.json`）为准。
- 8 个 SQL 顺序：`init.sql`、`seed_data.sql`、`migration_v1.1.sql`、`migration_v1.2.sql`、`migration_state_machine.sql`、`migration_optimize.sql`、`migration_runtime_schema.sql`、`migration_order_consistency.sql`（位于 `jiangnan-travel/jiangnan-travel/src/main/resources/sql/`，脚本 `_common.ps1:21` 的 `QaUpstreamSqlDir`）。替换 `\bsmart_travel\b` → 目标库名后导入；每库 34 张表。`init.sql` 自身的 `CREATE DATABASE`/`USE` 语句也被替换为 `qa_<run>_unit`/`qa_<run>_it`；做一次 `smart_travel` 残留扫描确认。
- 测试账号/管理员凭据由 `ReadinessFixturesTest` 写入 `secrets/readiness.env`，不要自行猜测或复用其他运行的账号。

## 6. 脚本编写的通用要求

- 所有命令带超时/就绪轮询；失败时输出对应日志尾部（backend.log、mysqld.err 等）便于排查。
- 日志与证据写入运行实例目录，不写入系统目录；`secrets/` 与 `readiness.env` 应限制为当前用户可读（icacls 仅当前用户 + SYSTEM/Administrators，或至少移除继承并只给当前用户）；日志中不得出现密码明文（环境变量与 cnf 文件不落日志；mvn 日志中避免打印密码；MySQL 客户端提示不含密码）。
- 运行前校验端口未被占用；发现残留进程时由用户/操作者决定，不自动杀无关进程；`-Cleanup` 必须显式给出且仅删除 `<RunsRoot>\<RunId>`。
- 输出中文，与计划文档/RUNBOOK 口径一致；每个脚本提供 `-Help`/注释示例。

## 7. 第二轮整改后的补充（2026-12-28 傍晚，`fix01` 实测）

- **`start` 直接捕获输出已可用（P3-04）**：`_common.ps1` 使用 Win32 `CreateProcessW` + `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` 精确控制句柄继承（`_common.ps1:640-641,655,695,722,736,741,763-767`；`Start-QaDetached` 位于 `:763-767`）。`fix01` 用捕获方式首次启动即成功（`start` 8/8、19:41:03→19:43:34，`logs\start.log` 22 行、exit 0），不再需要“文件重定向绕过父进程管道挂起”；未新增 `-Detach` 参数。
- **分享前扫描与脱敏（P3-09）**：新增 `scripts\share-scan.ps1`。`verify.ps1` 会把上游/mvn-unit 日志中的 `phone/bcrypt/token/jwt/PrivateKey` 计数写回并脱敏（`verify.ps1:464-467`；`fix01\logs\mvn-unit.log` 脱敏后 `phone=0`、`bcrypt=0`）。`share-scan.ps1` 仓库 73 文件 0 命中；运行目录 `fix01` 0 凭据/手机号、仅本机 userpath（`-AllowLocalPaths` 仅提示，严格模式 exit 1 仅 userpath；文件数与 userpath 计数随证据/清单文件增长，以 `fix01\evidence\share-scan-*.txt` 为准）。手机号正则已改为边界感知 `(?<![0-9A-Za-z])1[3-9]\d{9}(?![0-9A-Za-z])`，避免误报 SHA-256 十六进制串内的 11 位数字；误报与分享口径详见 `failure-analysis.md` §3.9、`README.md` 脱敏说明。
- **发布卫生与 Git**：根 `.gitignore` 与 `LICENSE` 已存在；Git 基线已初始化（提交哈希见 `git log`，未 push）；`reservation-qa\target\` 与上游 `target\` 已清理（20:20），定稿后 `manifest.ps1 -RunId fix01` 已重跑（仓库 72 文件、运行 97 文件，字节数/SHA 以两份清单为准）刷新 `docs\SHA256SUMS.md` 与 `fix01\evidence\SHA256SUMS.txt`。`manifest.ps1` 已改为不写绝对路径（仓库侧相对仓库根，运行侧相对运行根）。

## 8. 第三轮验收整改后的补充（2026-12-28 22:11–23:30，`fix02` 实测）

- **R-02 真实限流与读超时**：新增 `verify.ps1 -Suite probe`（`QA_SUITE=probe`，仅跑 `qa.ResilienceProbeTest`，`-Dtest` 过滤）。`fix02` 实测：700 次 `GET /api/bus-line/list`，前 600 次 200、第 601–700 次 429/`9002`（100 拒绝、0 其他），清键后恢复 200；本地静默 `ServerSocket` 触发 1500ms 读超时 `HttpTimeoutException`（`请求超时(1500ms)`）；`probe.json`/`probe.md` 落 `reports\<id>-probe\`，`PROBE_RATE_LIMIT_CONFIRMED`/`PROBE_TIMEOUT_CONFIRMED` 两枚标记经 `verify.ps1` 校验（`evidence\probe-harness.log`）。**教训**：`redis-cli DEL` 的 RESP 回复是 `:1`，不是 `+OK`；探针需兼容 `:1` 并复用同一 `ApiClient` 连接池，否则限流键未清理且 `Established` 连接数异常升高（详见 `failure-analysis.md` §6 `fix02` 行）。
- **R-01 出站连接抽样**：新增 `netwatch.ps1`，由 `verify.ps1` 在 `full`/`probe` 期间自动起停；`fix02` 实测 `netwatch-full.json` samples=105/externalTotal=0/maxEstablished=57、`netwatch-probe.json` 5/0/56（字段 `samples`/`externalTotal`/`maxEstablished`/`pids`/`boundary`/`jsonl`）。仅用于说明验收期间未观察到外部非回环 `Established` 连接，**不等同**物理断网/DNS/防火墙级禁用证明（本地归档评审记录 R-01）。
- **`ci-local.ps1` 离线自检**：无实例依赖，依次执行 ① `mvn -o -B -ntp -f pom.xml test-compile`；② 对 `fixtures\k11-snapshots\` 的 5 份快照逐一调用 `check-snapshot.ps1`（`base.json` 期望 accepted、`bad1`–`bad4` 期望 rejected）；③ `share-scan.ps1` 仓库扫描（6 目标/82 文件/0 命中，明细写 `target\ci\ci-share-scan.txt`）；7 步全过 exit 0。`fix02` 落盘 `evidence\ci-local.txt`（7 步 PASS）。`ci-local.ps1` 仅接受 `-Mvn` 参数；**不**包含环境/端口检查、上游 Node 回归、`git diff --check`、Shell/Java 语法检查或 `mvn test` 日志脱敏（这些分别由 `preflight.ps1`、`verify.ps1`、`share-scan.ps1` 覆盖）；首次运行因文档含本机用户目录明文被 `share-scan` 判 FAIL，脱敏后复跑通过（见 `failure-analysis.md` §6）。
- **preflight 新检查**：除原有 25 项外，`preflight.ps1` 还会校验上游快照工作树 `git status --porcelain` 干净（P2-01 防回归）；`fix02` 预检 25/25 PASS（`evidence\preflight.log`）。
- **重建证据与 R-04**：`fix02` 起 `reconstruct-round.ps1` 重建四轮同时保留 `.md` 与 `.log`（`evidence\reconstruct-K0{3,7,8,10}-r1.{md,log}`）；`fix01` 历史仅 `.md`。2026-12-29 重生成四份 `.log`：由调用方重定向并加 `# command`/`# startedAt`/`# durationMs`/`# exitCode` 头尾（exitCode 均 0），修正此前 `.log` 仅为 `.md` 去 BOM 副本、无法独立验证退出码的缺陷。运行目录 `share-scan` 严格模式命中本机用户目录路径（属运行证据的本机路径；计数以 `fix02\evidence\share-scan-fix02*.txt` 为准；2026-12-29 复扫 269 文件/352 处 userpath、凭据/手机号 0），发布仓库扫描 0 命中；对外分享运行目录时用 `-AllowLocalPaths` 记录为提示或先脱敏。
- **`fix02` 终态**：`preflight` 25/25、`start` 8/8（23:06:51→23:12:03，后端 PID 23228）、`full` 7/7（388.49s）、`selftest` 5/5（51.31s）、`probe` 1/1（20.6s）、`stop` 23:24:00 优雅（四端口释放）；`share-scan` 仓库 82 文件 0 命中；`manifest.ps1 -RunId fix02` 已重跑（2026-12-29 最终：仓库侧 81 文件、运行侧 112 文件/0 mismatch（字节数以清单表头为准）；字节数/SHA 以 `docs\SHA256SUMS.md` 与 `fix02\evidence\SHA256SUMS.txt` 表头为准）。manifest 控制台日志重定向至 `fix02\manifest-console.log`（evidence 之外），`manifest.ps1` 对 `evidence\manifest-console.log` 防御性排除（防自引用；最终独立复核曾发现该日志被纳入清单致 1/113 不匹配）；Git 未 push。`fix02-chain.log` 未单独落盘，证据以 `fix02\evidence\` 各文件为准。
