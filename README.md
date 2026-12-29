# bus-reservation-qa

针对城际班线预订系统 [jiangnan-travel](https://github.com/l535304334/jiangnan-travel) 的后端接口可靠性测试工程，基于 Karate 1.5.1、Java 17、MySQL 8 与 Redis，用于验证并发抢座、重复提交幂等、弱网丢响应恢复、跨用户隔离以及限流/超时等边界场景。

## 背景

在城际班线预订场景里，常规接口测试通常只验证“返回 HTTP 200”。但在真实业务中，更难排查的是下面这些问题：

- 乘客点击预订后网络断开，前端没拿到订单号，服务端到底有没有落库？
- 乘客重试时，返回的是不是同一笔预订？会不会重复扣座？
- 多人同时抢最后一座时，余座与有效记录数是否守恒？
- 接口异常（500、限流、超时、对账连接断开）会不会被误判成“售罄”或“通过”？

本项目围绕这些问题搭建了一套独立的黑盒测试工程，在不改动被测业务代码的前提下，用真实数据库/缓存和可控故障代理完成验证。

## 核心设计

- **并发竞争与重试验证**：`RaceClient` 使用双 `CountDownLatch` 让多个线程同时放行请求，并用单调时钟记录发起与完成时间，统计请求在途时间窗口是否重叠。
- **本地故障转发代理（`DropReply`）**：监听 `127.0.0.1:18089`，支持两种故障模式：
  - `drop-after-commit`：请求转发到上游并返回 `200`、再经独立只读数据库连接确认记录已提交后，直接断开客户端连接（模拟服务端落库后丢响应）。
  - `drop-before-forward`：在转发到上游前直接断开连接（模拟请求未送达时的零写入与重试恢复）。
- **只读数据库对账与判定器（`Oracle`）**：`LedgerReader` 使用 `START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY` 读取已提交快照，校验余座守恒、记录归属与 ID 一致性；同时配合坏快照自检（K11）和独立子进程负向用例（K12），验证判定逻辑本身不会静默放过错误。
- **隔离运行环境**：PowerShell 脚本自动在仓库外初始化独立的 MySQL 8、Redis 与被测后端实例（回环端口 `13316` / `16389` / `18088` / `18089`），避免污染本机默认服务与数据。

## 测试场景

| 编号 | 场景 | 预期结果 |
|---|---|---|
| K01 | 未认证预订 | 返回 `401`，数据库无写入，余座不变 |
| K02 | 同乘客串行重复预订 | 三次请求均返回 `200` 且 `reservationId` 相同，仅 `1` 条记录、余座 `0` |
| K03 | 单座 `A / A / B` 并发（30 轮） | 恰好一个获胜者（A 赢则 A 两笔 `200` 同 ID、B `400` 售罄；B 赢则仅 B `200`、A 两笔 `400` 售罄），窗口重叠 |
| K04 | 双座 `A / A / B` 并发 | 三次全 `200`，A 两笔同 ID、B 一笔，共 `2` 条记录、余座 `0` |
| K05 | 售罄后重试 | 其他乘客返回 `400`（售罄）且无新写入；获胜者重试仍返回原 ID |
| K06 | 跨用户可见性 | 本人详情和历史可见自己的 ID，其他乘客不可见 |
| K07 | 提交后丢响应再重试（10 次） | 首次客户端断连但库内已落库，重试返回相同 ID，始终仅 `1` 条记录 |
| K08 | 转发前中断再重试（10 轮） | 中断后零写入、余座不变，重试后恰好 `1` 条记录 |
| K09 | 新旧入口交替提交 | `/reserve` 与 `/purchase` 语义一致，同一用户返回相同 ID |
| K10 | 停运后查历史 | 历史保留且 `status=0`、原发车时间不变，详情不再展示，互不泄露 |
| K11 | 坏快照判定器自检 | 重复行、余座错误、跨用户可见、同人不同 ID 四类坏快照均被拒绝并输出规则 ID |
| K12 | 负向用例自检 | 断只读连接、空标签、上游 500、限流 4 类子进程必须非零退出且命中对应 `K12_*` 原因码 |
| Probe | 限流与超时探针 | 验证 600 次/分钟固定窗口限流（触发 `429/9002`，清键恢复 `200`）与 1500ms 客户端超时分类 |

## 项目结构

```text
bus-reservation-qa/
├─ .github/workflows/ci.yml       # GitHub Actions 离线检查（编译、K11 夹具、敏感信息扫描）
├─ reservation-qa/
│  ├─ pom.xml
│  ├─ README.md                   # 子工程详细说明
│  ├─ docs/                       # 接口契约、时序说明、环境笔记、复现指南与版本记录
│  ├─ fixtures/k11-snapshots/     # K11 离线快照夹具（base + bad1..bad4）
│  ├─ scripts/                    # 环境预检、启动、验证、停止、离线检查与轮次重建脚本
│  └─ src/test/
│     ├─ java/qa/                 # 场景编排、并发客户端、DropReply、Oracle、只读对账与报告生成
│     └─ resources/               # karate-config.js、logback-test.xml、features/k01..k11.feature
├─ LICENSE
└─ README.md
```

## 快速开始

### 环境要求

- Windows 10/11、PowerShell 7+
- JDK 17、Maven 3.9.x、Node.js 22+
- MySQL 8.0.x、Redis for Windows（`redis-server.exe` / `redis-cli.exe`）
- 空闲回环端口：`13316`（MySQL）、`16389`（Redis）、`18088`（API）、`18089`（Relay）

### 1. 离线检查（无需启动数据库）

```powershell
pwsh -NoProfile -File reservation-qa\scripts\ci-local.ps1
```

会依次执行离线编译、5 份 K11 快照夹具判定和敏感信息扫描。

### 2. 完整本地联调

先将只读被测仓库 `jiangnan-travel` 克隆到本项目根目录同级（`./jiangnan-travel/`，已在 `.gitignore` 中忽略）：

```powershell
pwsh -NoProfile -File reservation-qa\scripts\preflight.ps1 -RunId myrun01
pwsh -NoProfile -File reservation-qa\scripts\start.ps1 -RunId myrun01
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite smoke
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite full
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite selftest
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId myrun01 -Suite probe
pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -RunId myrun01
```

运行数据与测试报告默认保存在仓库外的 `$env:USERPROFILE\karate-qa-runs\<RunId>\`（可用 `-RunsRoot` 指定其他 ASCII 无空格路径）。`RunId` 仅允许小写字母、数字和下划线（3–32 位），同一实例上 `full` 需在 `selftest` 之前执行。

## 适用范围与说明

- 本工程面向本机单实例联调与功能可靠性验证，延时统计仅反映小样本本地环境，不用于推导生产吞吐量或 SLA。
- 并发用例证明的是客户端请求窗口重叠和数据库最终一致性，未采集 MySQL `performance_schema.data_lock_waits` 行锁等待指标。
- 范围集中在班线预订后端 API 与数据库/缓存状态，不覆盖前端 UI、真实支付渠道或短信/地图等外部第三方服务。

## 相关文档

- 子工程详细说明：[reservation-qa/README.md](reservation-qa/README.md)
- 脚本参数与退出码：[reservation-qa/scripts/README.md](reservation-qa/scripts/README.md)
- 接口契约与 SQL 口径：[reservation-qa/docs/contract.md](reservation-qa/docs/contract.md)
- 与上游测试脚本的差异：[reservation-qa/docs/diff-upstream.md](reservation-qa/docs/diff-upstream.md)
- K03/K07/K08 时序说明：[reservation-qa/docs/sequence.md](reservation-qa/docs/sequence.md)
- 重建与复跑指南：[reservation-qa/docs/replay.md](reservation-qa/docs/replay.md)
- Windows 环境与常见问题：[reservation-qa/docs/env-notes.md](reservation-qa/docs/env-notes.md)
- 工具链与依赖版本：[reservation-qa/docs/versions.md](reservation-qa/docs/versions.md)

## 许可

本项目基于 [MIT License](LICENSE) 开源。被测对象 [jiangnan-travel](https://github.com/l535304334/jiangnan-travel) 同为 MIT 许可项目，本仓库不包含其源码。
