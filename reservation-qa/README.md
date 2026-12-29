# reservation-qa

`bus-reservation-qa` 的核心测试子工程，使用 Karate 1.5.1、JUnit 5 与 Java 17 编写，配合 PowerShell 脚本管理隔离的 MySQL 8、Redis 及被测后端进程，针对 [jiangnan-travel](https://github.com/l535304334/jiangnan-travel) 的班线预订链路做黑盒可靠性验证。

## 目录结构

```text
reservation-qa/
├─ pom.xml
├─ docs/                    # contract / diff-upstream / env-notes / failure-analysis / interface / replay / sequence / versions
├─ fixtures/k11-snapshots/  # K11 离线快照夹具（base + bad1..bad4）
├─ scripts/                 # 预检、启停、验证、快照复验、轮次重建与敏感信息扫描脚本
└─ src/test/
   ├─ java/qa/              # 场景编排、DropReply、RaceClient、ApiClient、Fixture、LedgerReader、Oracle、报告与探针
   └─ resources/            # karate-config.js、logback-test.xml、features/k01..k11.feature
```

## 前置条件

- Windows 10/11、PowerShell 7+
- JDK 17、Maven 3.9.x、Node.js 22+（仅运行上游基线脚本时需要）
- MySQL 8.0.x 与 Redis for Windows 可执行文件
- 回环端口空闲：`13316`（MySQL）、`16389`（Redis）、`18088`（API）、`18089`（Relay）
- 运行根目录（默认 `$env:USERPROFILE\karate-qa-runs`，可通过 `-RunsRoot` 覆盖）需为 ASCII 且无空格路径
- 同级目录 `./jiangnan-travel/` 放置只读上游快照（保持 Git 工作树干净；其 Node 测试无需 `npm install`）

## 运行方式

在仓库根目录执行：

```powershell
# 离线检查（编译 + K11 快照夹具 + 敏感信息扫描）
pwsh -NoProfile -File reservation-qa\scripts\ci-local.ps1

# 完整本地实例流程
pwsh -NoProfile -File reservation-qa\scripts\preflight.ps1 -RunId myrun01
pwsh -NoProfile -File reservation-qa\scripts\start.ps1 -RunId myrun01
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite smoke
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite full
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite selftest
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite probe
pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -RunId myrun01
```

| 套件 | 报告目录 | 说明 |
|---|---|---|
| `smoke` | `reports\<runId>-smoke` | K03、K07 |
| `full` | `reports\<runId>` | 上游基线回归、K01–K11、四个 K12 负向用例 |
| `selftest` | `reports\<runId>\selftest` | K11 判定器自检、四个 K12 负向用例 |
| `probe` | `reports\<runId>-probe` | 固定窗口限流（600/min）与客户端超时（1500ms）探针 |
| `upstream` | `reports\upstream` | 仅运行上游 `bus_line_test.mjs` 与 `test-suite.mjs --readiness` |

> `RunId` 规则：`^[a-z0-9][a-z0-9_]{2,31}$`。同一 `RunId` 下 `full` 需先于 `selftest` 执行；由于上游夹具为一次性数据，再次全量运行请换新 `RunId`。`stop.ps1` 默认保留运行报告与证据，加 `-Cleanup` 会删除该实例目录。

## 测试场景（K01–K12）

| 编号 | 场景 | 核心检查 | 实现位置 |
|---|---|---|---|
| K01 | 未认证预订 | 返回 `401`，无写入、余座不变 | `k01.feature`、`K01Case` |
| K02 | 同乘客重复预订 | 串行三次均返回 `200` 且同一 `reservationId`，余座 `0`、仅 `1` 行 | `k02.feature`、`K02Case` |
| K03 | 单座 `A / A / B` 并发 | A 赢：A 两笔 `200` 同 ID、B `400` 售罄；B 赢：仅 B `200`、A 两笔 `400` 售罄；窗口重叠 | `k03.feature`、`K03Case`、`RaceClient` |
| K04 | 双座 `A / A / B` 并发 | 三次全 `200`，A 两笔同 ID、B 一笔，共 `2` 行、余座 `0` | `k04.feature`、`K04Case` |
| K05 | 售罄后重试 | 其他人得 `400`（售罄）且无新增；获胜者重试仍返回原 ID | `k05.feature`、`K05Case` |
| K06 | 归属可见性 | 本人详情/历史可见自己的 ID，他人不可见 | `k06.feature`、`K06Case` |
| K07 | 提交后丢响应再重试 | 确认落库后断开客户端连接（`drop-after-commit`）；重试返回同一 ID，恰 `1` 行 | `k07.feature`、`K07Case`、`DropReply` |
| K08 | 转发前中断再重试 | 转发前断开（`drop-before-forward`），确认零写入；重试后恰 `1` 行 | `k08.feature`、`K08Case`、`DropReply` |
| K09 | 新旧入口交替提交 | `/reserve` 与 `/purchase` 语义一致，同一用户返回同一 ID | `k09.feature`、`K09Case` |
| K10 | 停运后查历史 | 历史保留且 `status=0`、原发车时间不变，详情不展示，互不泄露 | `k10.feature`、`K10Case` |
| K11 | 坏快照自检 | 重复行、余座错误、跨用户可见、同人不同 ID 四类快照均被 `Oracle` 拒绝 | `k11.feature`、`K11SelfCheck`、`Oracle` |
| K12 | 负向用例 | 断只读连接、空标签、上游 500、限流 4 类子进程必须非零退出且命中 `K12_*` | `K12Negative`、`verify.ps1` |

## 脱敏与报告

- 写入报告前会替换配置中的手机号、账号密码及数据库口令。
- 报告收尾阶段会对生成的 JSON/HTML 报告及运行日志（包括非 UTF-8 编码的后端日志）进行扫描，发现疑似凭据或令牌即判失败。
- 对外分享前可运行 `reservation-qa\scripts\share-scan.ps1` 做敏感信息与本机路径检查。

## 已知边界

- 未采集 MySQL `performance_schema.data_lock_waits`，并发场景只验证请求窗口重叠与最终数据一致性。
- 延时统计仅反映本机小样本演练，不代表生产吞吐量或延迟分布。
- 上游基线回归包含 `bus_line_test.mjs` 与 `test-suite.mjs --readiness`，未覆盖前端 UI、真实支付及外部第三方服务。
- `probe` 套件中的超时验证基于本地 TCP 黑洞桩，用于检查客户端超时分类，不模拟上游慢查询。
- `netwatch.ps1` 为 2s 周期 `Get-NetTCPConnection` 抽样，不等同抓包或网络隔离审计。

## 相关文档

- 仓库总览：[../README.md](../README.md)
- 接口契约与 SQL 口径：[docs/contract.md](docs/contract.md)
- 上游脚本差异：[docs/diff-upstream.md](docs/diff-upstream.md)
- 时序与判定说明：[docs/sequence.md](docs/sequence.md)
- 重建与复跑指南：[docs/replay.md](docs/replay.md)
- 环境实测笔记：[docs/env-notes.md](docs/env-notes.md)
- 内部接口说明：[docs/interface.md](docs/interface.md)
- 依赖版本记录：[docs/versions.md](docs/versions.md)
- 失败归因分析：[docs/failure-analysis.md](docs/failure-analysis.md)
- 脚本使用说明：[scripts/README.md](scripts/README.md)

## 许可

以仓库根 [LICENSE](../LICENSE)（MIT）发布，不包含上游 `jiangnan-travel` 源码。
