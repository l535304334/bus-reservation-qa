# reservation-qa — bus-reservation-qa 测试工程说明

> 面向开源城际出行系统 [jiangnan-travel](https://github.com/l535304334/jiangnan-travel) 的班线预订可靠性/幂等/并发/安全边界黑盒验收工程。被测对象以只读方式置于仓库根目录同级 `jiangnan-travel/`；本工程不修改上游业务代码，只通过真实 HTTP、隔离 MySQL/Redis 与可控故障代理完成可复核验证。

> **路径约定**：`<项目根>` = 本文件上级目录（仓库根）；`<运行根>` 默认为 `$env:USERPROFILE\karate-qa-runs`（可用 `-RunsRoot` 覆盖，必须为 ASCII 且无空格路径）；`<RunId>` 为实际运行实例名。

- 失败归因与实测台账：[docs/failure-analysis.md](docs/failure-analysis.md)
- 接口、错误码、数据结构与索引口径：[docs/contract.md](docs/contract.md)
- 上游 Node 测试与本工程 Karate 的差异：[docs/diff-upstream.md](docs/diff-upstream.md)
- K03/K07/K08 时序说明：[docs/sequence.md](docs/sequence.md)
- 版本锁表与核实方式：[docs/versions.md](docs/versions.md)
- 干净目录重建与复跑：[docs/replay.md](docs/replay.md)
- 环境实测笔记：[docs/env-notes.md](docs/env-notes.md)
- 脚本契约：[scripts/README.md](scripts/README.md)
- 内部接口契约：[docs/interface.md](docs/interface.md)
- 仓库总览：[../README.md](../README.md)

## 1. 项目简介

本工程验证"班线预订"核心链路的可靠性，不做前端页面、AI 推荐、支付渠道、优惠券核销或通知模块的 UI 端到端覆盖。基线回归运行上游 `bus_line_test.mjs` 与 `test-suite.mjs --readiness`。

| 维度 | 做法 |
|---|---|
| 被测接口 | `POST /api/bus-line/reserve`（旧入口）、`POST /api/bus-line/purchase`（新入口）、`GET /api/bus-line/list`、`GET /api/bus-line/{id}`、`GET /api/bus-line/reservations`、`POST /api/user/login-password`、`POST /api/admin/login` 及管理员班线/班次接口（夹具准备与 K10 停运用） |
| 真实系统 | 上游 JAR 运行在独立实例（API `18088`）；独立 MySQL 8.0.42（`13316`）与 Redis 3.0.504（`16389`）；每实例独立数据目录与随机凭据，不碰系统 `3306`/`6379` |
| 故障注入 | 本地 Java Relay（`18089`，由 harness 按场景在进程内启动），支持 `drop-after-commit`（转发并确认落库后 RST 丢响应）与 `drop-before-forward`（转发前断开）；Relay 与客户端均禁用隐式重试 |
| 判定 | `attempts.jsonl` 账目 + 只读一致性快照 SQL（`ledger-explain.txt`）+ 轮次不变量（`rounds/*.json`）+ `LedgerReader`/`Oracle` 纯函数判定；超时、限流、断连均不得计为成功或售罄 |
| 自检 | K11 合成坏快照由判定器拒绝；K12 四个负向由外层 `verify.ps1` 核对非零退出码、`K12_*` 原因码与 `K12_NEGATIVE_CONFIRMED:` 标记 |

## 2. 前置条件

- Windows 10/11；PowerShell 7+；JDK 17；Maven 3.9.x；Node.js 22+（仅上游 Node 测试）。
- MySQL 8.0.x 可执行文件（实测 8.0.42）；Redis for Windows（实测 3.0.504）。
- 固定回环端口空闲：`13316`（MySQL）、`16389`（Redis）、`18088`（后端 API）、`18089`（Relay）。
- 运行根目录（`-RunsRoot`，默认 `$env:USERPROFILE\karate-qa-runs`）必须是 **ASCII 且无空格**路径，当前用户可写。
- 上游快照 `jiangnan-travel/` 只读，需保持干净 Git 工作树；其 `tests/` 仅使用 Node 内置模块，无需 `npm install`。
- 无需管理员权限；`start.ps1` / `stop.ps1` 仅管理 `instance.json` 记录的进程与端口，并保护 `dev01`。

详细环境坑位见 [docs/env-notes.md](docs/env-notes.md)。

## 3. 从零部署与验证

在仓库根目录执行：

```powershell
# 0) 只读预检：工具链、端口、上游快照、运行根、RunId 可用性、仓库布局
pwsh -NoProfile -File reservation-qa\scripts\preflight.ps1 -RunId myrun01

# 1) 启动独立实例（初始化 MySQL/Redis → 8 个 SQL 导入 unit/it 两库 → 上游单测/JAR → 夹具 → 后端就绪）
pwsh -NoProfile -File reservation-qa\scripts\start.ps1 -RunId myrun01

# 2) 冒烟（K03 30 轮 + K07 10 次触发；独立报告目录 reports\<RunId>-smoke）
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite smoke

# 3) 全量（上游 bus_line_test + test-suite readiness → K01–K11 全量 → 四个 K12 负向）
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite full

# 4) 判定器自检（K11 合成快照 + 四个 K12 负向；在同一 RunId 上需在 full 之后执行）
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite selftest

# 5) 韧性探针（真实 600/min 限流 + 真实 1500ms 客户端超时；独立报告目录 reports\<RunId>-probe）
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite probe

# 6) 优雅停止（保留证据；添加 -Cleanup 会删除整个实例目录）
pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -RunId myrun01

# 可选：离线检查（编译 + 5 份 K11 夹具判定 + share-scan，不启实例）
pwsh -NoProfile -File reservation-qa\scripts\ci-local.ps1
```

**RunId 规则**：`^[a-z0-9][a-z0-9_]{2,31}$`（仅小写字母、数字、下划线，3–32 字符）。

| 套件 | 报告目录 | 内容 | 退出码 |
|---|---|---|---|
| `smoke` | `reports\<runId>-smoke` | K03、K07（2 场景） | 全过 0 |
| `full` | `reports\<runId>` | 上游两套回归、K01–K11、四个 K12 负向 | 全过 0 |
| `selftest` | `reports\<runId>\selftest` + 负向目录 | K11 自检、四个 K12 负向 | 全过 0 |
| `probe` | `reports\<runId>-probe` | 真实 600/min 限流与 1500ms 黑洞超时 | 全过 0 |
| `upstream` | `reports\upstream` | 仅上游两步 | 全过 0 |

上游夹具为一次性数据，同一实例上 `upstream`/`full` 仅应运行一次；重新全量验证请换新 `RunId`。

## 4. 目录结构

```text
reservation-qa/
├─ README.md  pom.xml
├─ docs/                    # contract / diff-upstream / env-notes / failure-analysis / interface / replay / sequence / versions / SHA256SUMS
├─ fixtures/k11-snapshots/  # K11 合法基线 + 4 份坏快照（离线 CI 夹具）
├─ scripts/                 # _common / preflight / start / verify / stop / manifest / reconstruct-round / check-snapshot / share-scan / netwatch / ci-local / README
└─ src/test/
   ├─ java/qa/              # ReservationTest / ScenarioEngine / ScenarioSupport / K01–K11 / K12Negative / DropReply / RaceClient / ApiClient / Fixture / Oracle / LedgerReader / ReportWriter / Redactor / HtmlRenderer / LatencyCalculator / SnapshotCheckTest / ResilienceProbeTest 等
   └─ resources/            # karate-config.js / logback-test.xml / features/k01..k11.feature
```

## 5. K01–K12 对照表

| 编号 | 场景/操作 | 必查结果（不变量） | 主要位置 |
|---|---|---|---|
| K01 | 未认证预订 | `401`，身份未认证，零写入；不创建/不扣余座 | `k01.feature`、`K01Case` |
| K02 | 同乘客重复预订（串行多次） | 同一班次同一人仅一笔、同一 `reservationId`，余座只扣一次，重复请求均返回 `200/200` 与同一 ID | `k02.feature`、`K02Case` |
| K03 | 单座，A、A、B 并发 | 恰好一个获胜者：A 赢则 A 两笔均 200 且同 ID、B 一笔 400 售罄；B 赢则仅 B 一笔 200、A 两笔均 400 售罄；余座 0、1 行；客户端窗口重叠 | `k03.feature`、`K03Case`、`RaceClient` |
| K04 | 双座，A、A、B 并发 | 三次全部成功：A 两笔同 ID、B 一笔；共 2 行、余座 0、不超卖 | `k04.feature`、`K04Case` |
| K05 | 售罄后重试 | 一座 A 订到、B 得 `400/400`（售罄）、A 再订仍返回原 ID；零新增写入；不能把 429/超时/断连当作售罄 | `k05.feature`、`K05Case` |
| K06 | 获胜者与他人分别查详情/历史 | 本人可见自己的 ID；他人查不到该笔；无越权 | `k06.feature`、`K06Case` |
| K07 | 提交后丢响应，再同人重试 | 首请求客户端失败但上游已落库（`drop-after-commit`、`commitObserved=true`）；重试返回同一 `reservationId`；最终 1 行、余座只扣 1 | `k07.feature`、`K07Case`、`DropReply` |
| K08 | 转发前中断，再重试 | 中断后零写入、`remaining` 不变（无 `upstreamSuccess`）；重试后恰好一笔 | `k08.feature`、`K08Case`、`DropReply` |
| K09 | 新旧入口交替提交 | 双座班次 A、B 交替调用 `/reserve` 与 `/purchase`：两入口语义一致、同一用户返回同一 ID、A/B 各占 1 座、2 行、余座 0 | `k09.feature`、`K09Case` |
| K10 | 停运后查历史 | 双座班次 A、B 各预订后管理员 DELETE 停运：历史保留（`status=0`、原发车时间、本人记录），详情不再展示该班次，A/B 互不可见对方 ID | `k10.feature`、`K10Case` |
| K11 | 人工四类坏快照 | 判定器分别拒绝重复记录、余座错误、他人可见、不同 ID；输出对应规则 ID；不改真实表 | `k11.feature`、`K11SelfCheck`、`Oracle`、`SnapshotCheckTest` |
| K12 | 断只读连接/空标签/上游 500/限流 | 必须失败或被阻塞、外层子进程非零；由外层核对 `K12_*` 原因码；不计为售罄或成功 | `K12Negative`、`ScenarioEngine`、`verify.ps1` |

## 6. 脱敏与安全说明

- 证据写入前由 `Redactor.sanitize` 递归替换配置中的手机号、口令与账号信息。
- `QaConfig.secretValues` 包含 `aPhone`、`bPhone`、`userPassword`、`adminUser`、`adminPassword`、`fixtureDbPassword` 与 `roDbPassword`（共 7 项）。
- `ReportWriter.finish` 在 `report.json` 与 `report.html` 落盘后再执行 `Redactor.scanRedaction`，以容错 UTF-8 解码扫描全部报告与日志（含 `backend.log`、`report.json`、`report.html`），并显式输出 `skippedFiles`（不静默吞错）。
- 分享仓库前可运行 `scripts\share-scan.ps1`（默认 0 命中）；运行实例目录中的本机路径可通过 `-AllowLocalPaths` 提示确认。

## 7. 已知限制

1. **不主张观测到 InnoDB 行锁等待**：仅证明客户端在途窗口重叠 + 数据库不变量，未采集 `performance_schema.data_lock_waits`。
2. **不做生产吞吐/容量推算**：延时统计（最近秩中位数与 P95）仅描述本机单实例小样本演练。
3. **上游回归只跑两条基线**：`bus_line_test.mjs` 与 `test-suite.mjs --readiness`，未包含 `jwt_security_test.mjs` 与 `input_security_test.mjs`。
4. **不做前端/浏览器/E2E**：覆盖边界为 HTTP API 与 DB/Redis 状态。
5. **故障注入为本机回环合成故障**：`probe` 套件超时使用本地 TCP 黑洞桩，不代表上游慢查询或生产网络延迟。
6. **`netwatch.ps1` 为抽样观察**：2s 周期 `Get-NetTCPConnection` 抽样，不等同物理断网或抓包审计。

## 8. 许可

以仓库根 [LICENSE](../LICENSE)（MIT）发布。上游 `jiangnan-travel` 原始 MIT 声明独立保留，本仓库不包含上游源码。
