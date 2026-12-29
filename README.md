# bus-reservation-qa

> 面向开源城际出行系统 [jiangnan-travel](https://github.com/l535304334/jiangnan-travel)（MIT）的**班线预订可靠性测试工程**。  
> 以黑盒方式接入真实 HTTP 接口、隔离的 MySQL 8 / Redis 实例与可控故障代理，验证并发竞争、幂等重试、丢响应恢复、跨用户隔离、停运历史与防“假通过”判定闭环。  
> 被测上游源码以只读方式引用，不在本仓库内分发，不向业务代码注入任何故障开关。

## 核心亮点

- **真实基础设施隔离**：每轮 `RunId` 独立初始化 MySQL 8（`127.0.0.1:13316`）与 Redis（`127.0.0.1:16389`），单测库与联调库分离，迁移/应用/夹具/只读对账账号权限分离（只读账号写操作被 MySQL 拒绝）。
- **受控故障注入代理（`DropReply`）**：监听 `127.0.0.1:18089`，支持两种模式：
  - `drop-after-commit`：转发并收到上游 `200`、再经**独立只读连接确认已落库**后，向客户端发送 TCP RST 丢弃响应；
  - `drop-before-forward`：在转发上游前直接断开连接，验证零写入与重试恢复。
- **多轮并发屏障与窗口重叠统计（`RaceClient`）**：双 `CountDownLatch`（`ready`/`go`）统一放行，单调时钟记录 `sentMonoMs` / `doneMonoMs`，统计客户端在途窗口重叠并明确区分“窗口重叠 ≠ 数据库行锁等待”。
- **纯函数判定器与反假通过闭环（`Oracle` / K11 / K12）**：
  - `LedgerReader` 以 `START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY` 读取已提交快照；
  - **K11**：4 组预置坏快照 + 合法基线校验判定器必须拒绝并输出对应规则 ID（同时提供离线夹具 `reservation-qa/fixtures/k11-snapshots/` 与 `check-snapshot.ps1`）；
  - **K12**：断只读连接、空标签、上游 500、限流 4 类负向在独立子进程执行，外层强制校验**非零退出 + `K12_*` 原因码**。
- **真实限流/超时探针（`-Suite probe`）**：独立套件实测后端 600 次/分钟固定窗口限流（前 600 允许、601 起 `429/9002`、清键恢复 `200`）与 1500ms 客户端超时分类（`HttpTimeoutException`）。
- **凭据脱敏与完整性校验**：写入前递归替换凭据，收尾容错解码并扫描全部报告与日志（含 `backend.log`、`report.json`、`report.html`、数据库口令）；提供 `share-scan.ps1` 与相对路径 `SHA256SUMS.md`。

## 目录结构

```text
bus-reservation-qa/
├─ README.md                              # 项目说明（本文件）
├─ LICENSE                                # MIT（含上游声明）
├─ .gitignore                             # 发布忽略规则
├─ .github/workflows/ci.yml               # GitHub Actions 离线检查工作流
└─ reservation-qa/                        # Karate 1.5.1 + Java 17 测试工程
   ├─ pom.xml
   ├─ README.md                           # 详细部署、命令与边界说明
   ├─ docs/
   │  ├─ contract.md                      # 接口契约、错误码、表结构与对账口径
   │  ├─ diff-upstream.md                 # 与上游 Node 测试的差异与新增能力
   │  ├─ env-notes.md                     # Windows 实测环境与路径/代码页坑位
   │  ├─ failure-analysis.md              # 历史失败归因与验证记录
   │  ├─ interface.md                     # 内部脚本/套件/报告接口契约
   │  ├─ replay.md                        # 干净重建、抽轮复跑与快照复验指南
   │  ├─ sequence.md                      # K03/K07/K08 时序与判定规则说明
   │  ├─ versions.md                      # 工具链与依赖版本锁表
   │  └─ SHA256SUMS.md                    # 仓库侧完整性清单
   ├─ fixtures/k11-snapshots/             # K11 离线快照夹具（base + bad1..bad4）
   ├─ scripts/                            # preflight/start/verify/stop/manifest/ci-local/share-scan/netwatch/check-snapshot/reconstruct-round
   └─ src/test/
      ├─ java/qa/                         # 场景编排、DropReply、RaceClient、LedgerReader、Oracle、Redactor、ReportWriter、探针等
      └─ resources/                       # karate-config.js、logback-test.xml、features/k01..k11.feature
```

> 运行时需将只读被测仓库 `jiangnan-travel` 置于本仓库根目录同级（`./jiangnan-travel/`，由 `.gitignore` 排除）；运行证据默认落在仓库外的 `$env:USERPROFILE\karate-qa-runs\<RunId>\`（可用 `-RunsRoot` 覆盖，需为 ASCII 且无空格路径）。

## 快速开始

### 前置条件

- Windows 10/11 + PowerShell 7+
- JDK 17、Maven 3.9.x、Node.js 22+
- MySQL 8.0.x 二进制（实测 8.0.42）、Redis for Windows（实测 3.0.504）
- 固定回环端口空闲：`13316`（MySQL）、`16389`（Redis）、`18088`（API）、`18089`（Relay）

### 常用命令

```powershell
# 离线检查（不启 MySQL/Redis/后端：离线编译 + K11 夹具判定 + 敏感信息扫描）
pwsh -NoProfile -File reservation-qa\scripts\ci-local.ps1

# 完整本机隔离实例联调（需先准备只读上游快照 ./jiangnan-travel）
pwsh -NoProfile -File reservation-qa\scripts\preflight.ps1 -RunId myrun01
pwsh -NoProfile -File reservation-qa\scripts\start.ps1 -RunId myrun01
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite smoke
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite full
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite selftest
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite probe
pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -RunId myrun01
```

> `RunId` 规则：`^[a-z0-9][a-z0-9_]{2,31}$`；同一 `RunId` 下 `full` 需在 `selftest` 之前执行；`smoke` 与 `probe` 使用独立报告目录。

## 测试矩阵（K01–K12 + Probe）

| 编号 | 场景 | 核心断言 / 不变量 |
|---|---|---|
| K01 | 未认证预订 | `401`，零写入，余座不变 |
| K02 | 同乘客串行重复预订 | 三次均 `200` 且返回同一 `reservationId`，余座 `0`、恰 `1` 行 |
| K03 | 单座 `A / A / B` 并发（30 轮） | A 赢：A 两笔 `200` 同 ID、B `400` 售罄；B 赢：仅 B `200`、A 两笔 `400` 售罄；客户端窗口重叠 |
| K04 | 双座 `A / A / B` 并发 | 三次全 `200`，A 两笔同 ID、B 一笔；共 `2` 行、余座 `0` |
| K05 | 售罄后重试 | 另一人 `400`（售罄）零新增写入；获胜者本人再订仍返回原 ID |
| K06 | 结果归属可见性 | 本人详情/历史可见自己的 ID，他人不可见 |
| K07 | 提交后丢响应再重试（10 次） | 上游成功 + 只读确认已落库后 RST 断连；重试返回同一 ID，恰 `1` 行 |
| K08 | 转发前中断再重试（10 轮） | 中断后零写入、余座不变；重试后恰 `1` 行 |
| K09 | 新旧入口交替提交 | `/reserve` 与 `/purchase` 语义一致，同一人同 ID |
| K10 | 停运后查历史 | 历史保留且 `status=0`、原发车时间不变，详情不可见，互不泄露 |
| K11 | 合成坏快照判定器自检 | 合法基线通过；重复行/余座错误/跨用户可见/同人不同 ID 四类坏快照均被拒绝并给出规则 ID |
| K12 | 负向防假通过自检 | 断只读连接、空标签、上游 500、限流 4 类子进程必须**非零退出**且命中 `K12_*` 原因码 |
| Probe | 真实限流与超时探针 | 600 次/分钟限流（601 起 `429/9002`、清键恢复 `200`）与 1500ms 客户端超时（`HttpTimeoutException`） |

## 代表性实测结果（本机隔离实例）

- **全链路**：`preflight` 25/25 PASS、`start` exit 0（上游 Maven 单测 89 通过 / 0 失败 / 1 跳过）、`verify full` 7/7 PASS（上游 `bus_line_test.mjs` 4/4 + `test-suite.mjs --readiness` 145/145 + K01–K11 11/11 + K12 4/4）、`verify probe` 1/1 PASS、`stop` exit 0（四端口全释放）。
- **并发与对账**：K03 30/30 有效重叠、K07 10/10 三态连续、K08 10/10 零写入恢复、`invariantViolations=0`；Q2 对账查询走唯一索引 `uq_reservation_schedule_user`（`Extra=Using index`，无 `Using filesort`）。
- **脱敏与安全**：`redactionScan.ok=true`（`filesScanned=34`，`needleCount=7` 含数据库口令，`skippedCount=0`，覆盖 `backend.log`、`report.json`、`report.html`）；仓库侧 `share-scan.ps1` 0 命中。
- **离线 CI**：`ci-local.ps1` 7/7 步 PASS（零 `unchecked` 编译警告、5 份 K11 夹具通过、`share-scan` 0 命中）。

## 已知边界与不主张项

- **不主张观测到 InnoDB 行锁等待**：只证明客户端在途窗口重叠 + 数据库不变量，未采集 `performance_schema.data_lock_waits`。
- **不推算生产吞吐/SLA**：所有延时统计（最近秩中位数与 P95）仅描述本机单实例小样本演练。
- **故障注入边界**：K07/K08 为本地回环代理合成故障，探针超时为本地 TCP 黑洞桩，不代表生产网络环境或上游慢查询。
- **网络观察边界**：`netwatch.ps1` 为 2s 周期 `Get-NetTCPConnection` 抽样（实测 `externalTotal=0`），不等同物理断网/抓包审计。
- **未覆盖范围**：前端 UI / E2E、真实支付退款、AI 对话、真实短信/地图外部调用。

## 文档索引

- 工程详细说明：[reservation-qa/README.md](reservation-qa/README.md)
- 脚本参数与退出码：[reservation-qa/scripts/README.md](reservation-qa/scripts/README.md)
- 接口契约与 SQL 口径：[reservation-qa/docs/contract.md](reservation-qa/docs/contract.md)
- 与上游测试的差异：[reservation-qa/docs/diff-upstream.md](reservation-qa/docs/diff-upstream.md)
- 时序与判定规则：[reservation-qa/docs/sequence.md](reservation-qa/docs/sequence.md)
- 干净重建与复跑指南：[reservation-qa/docs/replay.md](reservation-qa/docs/replay.md)
- 版本锁表：[reservation-qa/docs/versions.md](reservation-qa/docs/versions.md)
- Windows 环境笔记：[reservation-qa/docs/env-notes.md](reservation-qa/docs/env-notes.md)
- 失败归因与实测记录：[reservation-qa/docs/failure-analysis.md](reservation-qa/docs/failure-analysis.md)
- 仓库完整性清单：[reservation-qa/docs/SHA256SUMS.md](reservation-qa/docs/SHA256SUMS.md)

## 许可

本项目以 [MIT License](LICENSE) 发布。被测对象 `jiangnan-travel` 为公开 MIT 许可项目，本仓库不包含其源码，仅作只读引用与黑盒测试。
