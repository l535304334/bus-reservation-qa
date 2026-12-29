# 版本锁表与核实记录

> 核实时间：2026-12-28 13:37–13:39（本机）；终验复核 14:11–14:15（`full03`）；第二轮独立验收 `accept02`/`accept03`（17:27–17:56）复核相同工具版本（（本地归档） §2）；第二轮整改后的终验 `fix01` 于 19:41–19:50 完成；第三轮独立验收 `accept04`/`accept05`（22:11–22:34）复核相同工具版本（（本地归档））；第三轮整改后的最终终验 `fix02` 于 23:06–23:24 完成，`verify-full.json.tools`/`verify-probe.json.tools` 与 `instance.json` 再次核实相同版本（`fix02\evidence\verify-full.json`、`fix02\instance.json`）。本文记录本次交付**实际使用并核实**的版本，不声称它们是唯一可用组合，也不声称构建可逐字节复现。
> 证据路径约定：`<运行根>\<RunId>\...`（运行根默认 `$env:USERPROFILE\karate-qa-runs`）为运行实例目录（`fix02` 为最终终验；`fix01` 为第二轮终验；`full01`、`full02`、`full03`、独立验收 `accept02`/`accept03`、`accept04`/`accept05` 为历史记录）；`reservation-qa\` 为测试工程；`jiangnan-travel\` 为只读上游快照。
>
> 核实方法：源码/POM 锁定值 + 运行时探测（`verify.ps1` 写入的 `verify-full.json.tools`）+ 构建/测试产物（`instance.json`、JAR、surefire 报告 classpath、Maven 本地仓库实际解析目录）。不依赖口头记忆；每条均给出处。

## 1. 本工程与运行时

| 组件 | 版本（锁定/实测） | 用途 | 核实方式与证据 |
|---|---|---|---|
| 操作系统 | Windows 11 家庭版 中文版，build 26200 | 运行平台 | `Get-CimInstance Win32_OperatingSystem`（13:35 核对）；不属于工程锁版本，仅记录本次运行环境。README 前置条件为 Windows 10/11。 |
| PowerShell | 7.6.10 | 全部部署/验证脚本 | `$PSVersionTable.PSVersion`；`scripts/*.ps1` 头部有 `#requires -Version 7.0`（`_common.ps1`）。 |
| JDK | 17.0.19 | 编译 `release 17`、运行后端 JAR | `fix02\evidence\verify-full.json.tools.java = "java 17.0.19"`（历史 `fix01`/`full03` 相同）；`reservation-qa\pom.xml:17,90-93`；上游 `jiangnan-travel\jiangnan-travel\pom.xml:21`。 |
| Maven | 3.9.14 | 构建本工程与上游快照 | `verify-full.json.tools.maven = "maven 3.9.14"`；`C:\Code\apache-maven-3.9.14\bin\mvn.cmd`；本地仓库 `C:\Code\apache-maven-3.9.14\repo`。 |
| Node.js | 22.19.0 | 仅运行上游 Node 基线测试 | `fix02\evidence\verify-full.json.tools.node = "node 22.19.0"`；`C:\Program Files\nodejs\node.exe --version`；`_common.ps1:419-433` 的 `Resolve-Node` 优先该路径。交互 shell 中 PATH 的 `node` 是 DSH shim（v24.21.0），**不是** `verify` 实际使用的 Node；见 §3 说明。 |
| MySQL Server | 8.0.42 | 被测业务库 `smart_travel`（实例端口 13316） | `fix02\evidence\verify-full.json.tools.mysql = "mysql 8.0.42"`；`C:\MySQL\mysql-8.0.42-winx64\bin\mysqld.exe --version`；`fix02\instance.json.mysql.version = "8.0.42"`。 |
| Redis Server | 3.0.504 | 登录失败计数与限流键（实例端口 16389） | `fix02\evidence\verify-full.json.tools.redis = "redis 3.0.504"`；`redis-cli INFO server` 的 `redis_version:3.0.504`；`fix02\instance.json.redis.version = "3.0.504"`。 |

### 1.1 构建/测试依赖（`reservation-qa\pom.xml`）

| 组件 | 版本 | 用途 | 证据 |
|---|---|---|---|
| 工程坐标 | `com.qa.reservation:reservation-qa:1.0.0` | 测试工程（仅测试代码，不打包为服务） | `pom.xml:7-12` |
| Karate | 1.5.1（`karate-junit5`） | API/并发场景与断言 | `pom.xml:18,32-37`；surefire classpath `karate-core-1.5.1.jar`、`karate-junit5-1.5.1.jar`；仓库 `io\karatelabs\karate-core\1.5.1` |
| JUnit Jupiter | 5.10.2 | 测试入口、`@Tag`、参数化/生命周期 | `pom.xml:20,39-44`；classpath `junit-jupiter-5.10.2.jar` 等；仓库 `org\junit\jupiter\junit-jupiter\5.10.2` |
| Jackson Databind | 2.18.1 | 证据 JSON 读写、快照/轮次账目序列化 | `pom.xml:19,46-51`；classpath `jackson-databind-2.18.1.jar`；仓库 `com\fasterxml\jackson\core\jackson-databind\2.18.1` |
| MySQL Connector/J | 8.4.0 | 测试侧只读/夹具核对连接 | `pom.xml:21,53-58`；classpath `mysql-connector-j-8.4.0.jar`；仓库 `com\mysql\mysql-connector-j\8.4.0`（`tools.mysql` 是服务端版本，二者不要混淆） |
| SLF4J API | 2.0.13 | 日志门面 | `pom.xml:22,60-65`；仓库 `org\slf4j\slf4j-api\2.0.13` |
| Logback Classic | 1.5.6 | 测试运行日志 | `pom.xml:23,66-71`；classpath；仓库 `ch\qos\logback\logback-classic\1.5.6` |
| Maven Surefire | 3.2.5 | 运行 JUnit/Karate 并输出 `TEST-qa.ReservationTest.xml` | `pom.xml:24,95-108`；仓库 `org\apache\maven\plugins\maven-surefire-plugin\3.2.5` |
| Maven Compiler / Resources / Clean 插件 | 3.13.0 / 3.3.1 / 3.3.2 | 构建生命周期 | `pom.xml:25-27,76-94`；仓库 `maven-compiler-plugin\3.13.0`、`maven-resources-plugin\3.3.1`、`maven-clean-plugin\3.3.2` 均存在 |

> 以上运行时依赖版本不是服务端依赖；被测服务运行在 `jiangnan-travel` 的 JAR 中，其依赖见 §2。Karate 1.5.1、JUnit 5.10.2 等的实际版本同时由运行证据 `fix02\reports\fix02\junit\full\TEST-qa.ReservationTest.xml` 的 `java.class.path` 实测印证（例：`...\karate-core-1.5.1.jar`、`...\junit-jupiter-5.10.2.jar`、`...\jackson-databind-2.18.1.jar`、`...\mysql-connector-j-8.4.0.jar`、`...\logback-classic-1.5.6.jar`、`...\slf4j-api-2.0.13.jar`）；`fix02` 的 `TEST-qa.ResilienceProbeTest.xml` 同在 `junit\full\` 与 `reports\fix02-probe\junit\probe\`。`reservation-qa\target\` 是构建产物、不入库与清单，已于发布前清理（见 本地归档评审记录§12.4）；运行证据中的 JUnit XML 保留 classpath，因此无需依赖 `target/` 复核。

## 2. 上游快照（`jiangnan-travel\`，只读，不升级）

| 组件 | 版本/标识 | 证据 |
|---|---|---|
| 上游 Git 提交 | `c51479347d2866d69d9927d05d613ee59e115bb7` | `git -C jiangnan-travel rev-parse HEAD`（13:35 核对）；与计划/验收指令的基线一致 |
| Spring Boot Parent | 3.2.6 | `jiangnan-travel\jiangnan-travel\pom.xml:7-12` |
| Java 编译目标 | 17 | `jiangnan-travel\jiangnan-travel\pom.xml:21`；实际由 JDK 17.0.19 构建 |
| MyBatis-Plus | 3.5.7 | `jiangnan-travel\jiangnan-travel\pom.xml:22` |
| Knife4j | 4.5.0 | 同上 `:23` |
| Redisson | 3.32.0 | 同上 `:24` |
| jjwt | 0.12.5 | 同上 `:26` |
| 被测 JAR | `jiangnan-travel-1.0.0-SNAPSHOT.jar`，85,326,582 字节；`fix02` 构建于 2026-12-28 23:12 前 | `fix02\instance.json.build.jarSha256 = 6cdadec52f48c71af56a3252aa5ee02bd1c9c28b85e9d7a939a49acc3ad98aa1`；历史 `fix01` 为 `448924d8...`、`full01` 为 `225857ca...`、`full02` 为 `42cf348a...`、`full03` 为 `86e26069...`（85,326,582 字节；各次构建 SHA 不同，见 §3）。`target/` 被仓库侧 SHA 清单排除；JAR SHA/大小由运行侧 `instance.json.build` 与 `verify-full.json` 记录 |
| 上游 Node 测试 | `jiangnan-travel\tests\` 共 20 个 `*.mjs`：18 个测试脚本 + `test-helper.mjs` + `test-suite.mjs`；`--readiness` 实际编排 16 个脚本、145 项（`bus_line_test.mjs` 4 组断言）；仅依赖 Node 内置模块，无 `package.json`/`node_modules` | `jiangnan-travel\tests\` 目录；`verify-full.json.steps.upstream-test-suite-readiness` 记录 145/145 通过、`tests/README.md`；`_common.ps1` 探测到 Node 22.19.0 |
| 上游 SQL | 8 个文件按序导入（`init.sql`、`seed_data.sql`、`migration_v1.1.sql`、`migration_v1.2.sql`、`migration_state_machine.sql`、`migration_optimize.sql`、`migration_runtime_schema.sql`、`migration_order_consistency.sql`），实得 34 张 BASE TABLE | 实际路径 `jiangnan-travel\jiangnan-travel\src\main\resources\sql\`；`_common.ps1:21` `QaUpstreamSqlDir`、`_common.ps1:31-40` `QaSqlOrder`、`:41` `QaExpectedTableCount=34`；`fix02\logs\start.log` 记录两库均“8 个 SQL 导入成功，34 表校验通过，无 smart_travel 残留”（`fix02\instance.json` 步骤同样留证） |

## 3. 版本漂移防线与如实说明

已落实的锁定/核对手段：

1. **本工程依赖集中锁定**：`reservation-qa\pom.xml:14-28` 用 properties 统一版本，插件的 `test` 直接绑定 Surefire 3.2.5 与 JUnit 5.10.2。
2. **工具版本随实例留痕**：`verify.ps1` 启动时探测 `java/maven/node/mysql/redis` 并写入 `verify-full.json.tools`（本次为 `17.0.19 / 3.9.14 / 22.19.0 / 8.0.42 / 3.0.504`；`verify-probe.json.tools` 同）。
3. **构建产物随实例留痕**：`instance.json.build.jarSha256` 与实例 JAR 记录；`full01`/`full02`/`full03`/`fix01`/`fix02` 的 JAR SHA 不同，说明上游快照目录内构建**不是逐字节可复现**的，本交付不主张构建可复现，只主张同一实例运行期间 JAR 不变（`fix02`：`6cdadec52f48c71af56a3252aa5ee02bd1c9c28b85e9d7a939a49acc3ad98aa1`）。
4. **上游基线固定**：记录 Git HEAD `c51479347d2866d69d9927d05d613ee59e115bb7`；`jiangnan-travel\` 在工程中只读。
5. **依赖版本可回查**：Maven 本地仓库目录 + Surefire classpath 实测双证据（见 §1.1）。

需要如实说明的边界/坑位：

- **Node 双版本**：交互 shell 的 `node` 可能命中 DSH shim（实测 `v24.21.0`，位于 `%APPDATA%\dsh-desktop\harness\.desktop-bin\node.cmd`）；`_common.ps1:419-433` 的 `Resolve-Node` 优先 `C:\Program Files\nodejs\node.exe`（22.19.0），`verify` 记录的也是 22.19.0。上游基线 145/145 与 4/4 在该 Node 下通过；升级 Node 后需重跑 `verify -Suite full` 复核。
- **MySQL Connector/J 8.4.0 与服务端 8.0.42 是两件事**：前者是本工程 `pom.xml:21` 的测试侧驱动，后者是被测实例服务端（`tools.mysql`）。
- **未做 `mvn dependency:tree` 全量依赖核对**：版本以 POM 锁定 + Surefire classpath + 仓库实际目录为准；传递依赖由 Maven 解析，不在本表逐一列出。
- **JAR 不可逐字节复现**：`full01`（`225857ca…`）、`full02`（`42cf348a…`）、`full03`（`86e26069…`）、`fix01`（`448924d8…`）与 `fix02`（`6cdadec5…`）的 SHA 各不相同，原因是上游构建（时间戳/打包）非可复现构建；不影响测试口径。最终终验的 JAR 以 `fix02\instance.json.build.jarSha256` 为准；`target/` 为构建产物，发布前清理。
- **Redis 3.0.504**：无 `protected-mode`，仅监听 `127.0.0.1:16389`；上游代码与限流语义基于该版本，不用系统 6379 服务。
- **`fix02` 为最终终验（第三轮整改后）；`fix01` 为第二轮终验；`full03` 为第一轮终验**：`fix02` 于 2026-12-28 23:06:51 首次启动即成功（8/8 步骤，23:12:03 就绪，`preflight` 25/25），`verify full`（7/7）、`verify selftest`（5/5）、`verify probe`（1/1）均 exit 0，`stop` 23:24:00 优雅完成。`fix01` 于 2026-12-28 19:41:03 首次启动即成功（8/8 步骤，19:43:34 就绪，`preflight` 25/25），`verify smoke`、`verify full`（7/7）、`verify selftest`（5/5）均 exit 0，`stop` 19:50:09 优雅完成。`full03` 启动曾有 3 次失败（13:35、13:41、13:46；MySQL 提前退出、Maven 编译 `Error while storing the mojo status: Input length = 1`、后端中文绝对路径 JAR 不可访问），改用相对 JAR 路径 + `MAVEN_OPTS` 后第 4 次成功（13:53:18）；失败日志随 `stop -Cleanup` 回收，仅作过程备注（见 `failure-analysis.md` §6）。本表以 `fix02` 的 `verify-full.json.tools` 与 `instance.json` 为准，`fix01`/`full03`/`full02`/`full01` 作为历史记录保留。
- 本表不记录任何密码、JWT 或手机号；实例凭据只存在于 `<运行根>\<RunId>\secrets\`（仅当前用户可读）。
- **第二轮验收与傍晚整改**：`accept02`/`accept03` 在 2026-12-28 17:27–17:56 复跑，工具版本与上表一致（OS build 26200、PS 7.6.10、JDK 17.0.19、Maven 3.9.14、Node 22.19.0、MySQL 8.0.42、Redis 3.0.504；Karate 1.5.1、JUnit 5.10.2、Jackson 2.18.1、Connector/J 8.4.0、logback 1.5.6、surefire 3.2.5）；详见 （本地归档） §2。傍晚对 harness/脚本的整改（见 本地归档评审记录）不改变任何依赖版本锁；整改后 `fix01` 全链路复验通过（见 本地归档评审记录`failure-analysis.md` §6），工具版本与上表一致。发布卫生（P2-01：`target` 清理、manifest 刷新、Git 基线）已完成：`target` 于 20:20 清理、定稿后已重跑 manifest、本地 Git 基线提交见 `git log`（未 push）。
- **第二轮验收与傍晚整改**：`accept02`/`accept03` 在 2026-12-28 17:27–17:56 复跑，工具版本与上表一致（OS build 26200、PS 7.6.10、JDK 17.0.19、Maven 3.9.14、Node 22.19.0、MySQL 8.0.42、Redis 3.0.504；Karate 1.5.1、JUnit 5.10.2、Jackson 2.18.1、Connector/J 8.4.0、logback 1.5.6、surefire 3.2.5）；详见 （本地归档） §2。傍晚对 harness/脚本的整改（见 本地归档评审记录）不改变任何依赖版本锁；整改后 `fix01` 全链路复验通过（见 本地归档评审记录`failure-analysis.md` §6），工具版本与上表一致。发布卫生（P2-01：`target` 清理、manifest 刷新、Git 基线）已完成：`target` 于 20:20 清理、定稿后已重跑 manifest、本地 Git 基线提交见 `git log`（未 push）。
- **第三轮验收与整改**：`accept04`/`accept05` 在 2026-12-28 22:11–22:34 复跑，工具版本与上表一致（详见 （本地归档） §2）；第三轮整改新增 `ResilienceProbeTest`/`netwatch.ps1`/`ci-local.ps1` 与 `verify -Suite probe`，**不新增任何依赖版本**（仍为 Karate 1.5.1、JUnit 5.10.2、Jackson 2.18.1、Connector/J 8.4.0、logback 1.5.6、surefire 3.2.5）；`fix02` 全链路复验通过（`preflight` 25/25、`full` 7/7、`selftest` 5/5、`probe` 1/1、`stop` 优雅；`verify-full.json.tools` 与 `verify-probe.json.tools` 一致）。`target` 再次清理与 `manifest.ps1 -RunId fix02` 重跑在发布前完成，本地 Git 提交、未 push。

## 4. 版本复核命令（只读）

```powershell
# 1) 工具版本（不启动实例）
java -version; mvn -v; & 'C:\Program Files\nodejs\node.exe' --version
& 'C:\MySQL\mysql-8.0.42-winx64\bin\mysqld.exe' --version
& 'C:\Program Files\Redis\redis-server.exe' --version

# 2) 已运行实例的实际工具版本与构建 SHA（最终终验 fix02；历史 fix01/full03 路径类似）
$run="$env:USERPROFILE\karate-qa-runs\fix02"
(Get-Content "$run\evidence\verify-full.json" -Raw | ConvertFrom-Json).tools
(Get-Content "$run\instance.json" -Raw | ConvertFrom-Json).build

# 3) classpath 实测版本（核对运行证据中的 JUnit XML；不依赖构建产物 target/）
Select-String -Path "$run\reports\fix02\junit\full\TEST-qa.ReservationTest.xml" -Pattern 'karate-core|junit-jupiter-|jackson-databind|mysql-connector-j|logback-classic' | Select-Object -First 3

# 4) 上游快照基线
git -C jiangnan-travel rev-parse HEAD
```

> `fix02` 的 `verify-full.json`/`verify-probe.json` 在 `fix02\evidence\`。注意：`stop.ps1`（不带 `-Cleanup`）保留全部证据；`stop.ps1 -Cleanup` 会在优雅停止校验通过后**删除整个 `<runsRoot>\<runId>` 目录（含 reports/evidence）**，因此需要留证时不要带 `-Cleanup`。`fix02`、`fix01`、`full03`、`full02`、`full01` 均为普通停止（`cleanupRequested=false`），证据与报告均保留；独立验收 `accept02`/`accept03`、`accept04`/`accept05` 亦为普通停止并保留证据。`reservation-qa\target\` 为构建产物，发布前清理、不纳入仓库与清单。
