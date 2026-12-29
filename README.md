# 班线预订可靠性测试工程

基于 **Karate 1.5.1**、**Java 17**、**MySQL 8** 与 **Redis** 的本地可复现班线预订可靠性测试工程。面向城际出行系统 [jiangnan-travel](https://github.com/l535304334/jiangnan-travel)，解决接口自动化中“只断言 HTTP 200、却忽略高并发超卖、落库后丢响应重试及异常被误判为售罄”的常见盲区。

项目直接运行原版 `jiangnan-travel` 后端（不改业务源码），自研并发起跑屏障客户端、可控丢响应 TCP/HTTP 代理、只读一致性快照对账、纯函数规则判定器、限流/超时探针与隔离运行脚本，交付覆盖 K01–K12 的黑盒测试套件与自包含 HTML 测试报告。全部测试使用合成账号与动态班次，不含任何真实用户信息。

## 报告预览

### 总览与场景矩阵
展示场景通过数、K03/K07 有效轮次、成功响应数与新增有效记录数对比、不变量违规数、正常请求延时（P50 / P95）及 K01–K11 执行明细。

![测试报告总览](reservation-qa/docs/assets/report-overview.png)

### 判定器自检与延时统计
展示 K11 四类合成坏快照被 `Oracle` 拒绝及命中的规则 ID，以及按故障组拆分的最近秩延时统计。

![判定器自检与延时统计](reservation-qa/docs/assets/report-k11-latency.png)

## 核心特性

- **并发竞争与幂等校验**：`RaceClient` 使用双 `CountDownLatch`（`ready` / `go`）统一放行并发请求，并用单调时钟记录在途时间窗口重叠。单座竞争（K03，30 轮）同时覆盖 A 赢（两笔 `200` 同 ID、B 得 `400` 售罄）与 B 赢（仅 B `200`、A 两笔 `400` 售罄）两种合法形状，区分“成功响应数”与“数据库新增有效记录数”。
- **可控丢响应与断连代理**：`DropReply` 监听 `127.0.0.1:18089`，禁用隐式重试并记录 `upstreamSuccess → clientError → retry` 事件链。`drop-after-commit` 在上游返回 `200` 且经独立只读连接确认落库后发送 TCP RST 丢弃响应；`drop-before-forward` 在转发前直接断开连接，用于验证零写入与重试恢复。
- **只读一致性对账与纯函数判定**：`LedgerReader` 每次新建只读连接并开启 `START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY` 读取班次与预订记录，查询按 `user_id` 走唯一索引 `uq_reservation_schedule_user`（无 `Using filesort`）；`Oracle` 作为纯函数核对守恒式 `初始余座 - 新增有效记录数 = 最终余座` 及跨用户可见性等规则。
- **判定器自检与韧性探针**：K11 通过 4 组预置坏快照与合法基线验证 `Oracle` 拒绝并输出对应规则 ID，并提供 `check-snapshot.ps1` 离线复验；K12 在独立子进程触发断只读连接、空标签、上游 500 与限流，外层强制校验非零退出与 `K12_*` 原因码；独立 `probe` 套件实测 600 次/分钟固定窗口限流（`429/9002`）与 1500ms 客户端超时分类。
- **隔离运行环境与脱敏安全**：全部运行数据与报告默认保存在仓库外的 `%USERPROFILE%\karate-qa-runs\<RunId>`（仅监听 `127.0.0.1`），按 `RunId` 隔离 MySQL 8、Redis 与后端进程，拆分迁移/应用/夹具/只读四类数据库账号。报告写出后自动以容错解码扫描报告与日志中的手机号、密码、数据库口令及令牌片段。

## 技术栈

- **测试框架**：Karate `1.5.1`（`karate-junit5`）、JUnit Jupiter `5.10.2`、Maven Surefire `3.2.5`
- **基础依赖**：Jackson `2.18.1`、MySQL Connector/J `8.4.0`、SLF4J `2.0.13` / Logback `1.5.6`
- **运行环境**：Eclipse Temurin JDK `17.0.19`、Apache Maven `3.9.14`、Node.js `22.19.0`
- **中间件**：MySQL Community Server `8.0.42`、Redis for Windows `3.0.504`
- **自动化脚本**：PowerShell `7+`

## 项目结构

```text
.
├── .github/workflows/ci.yml        # GitHub Actions 离线检查（编译、K11 夹具、敏感信息扫描）
├── reservation-qa/
│   ├── pom.xml                     # Maven 依赖与 Surefire 配置
│   ├── README.md                   # 子工程说明与常用命令
│   ├── docs/                       # 接口契约、时序说明、环境笔记、复现指南与版本记录
│   │   └── assets/                 # README 报告预览截图
│   ├── fixtures/k11-snapshots/     # K11 离线快照夹具（base + bad1..bad4）
│   ├── scripts/                    # 预检、启停、验证、快照复验、轮次重建与脱敏扫描脚本
│   └── src/test/
│       ├── java/qa/                # 场景编排、DropReply、RaceClient、LedgerReader、Oracle、报告与探针
│       └── resources/              # karate-config.js、logback-test.xml、features/k01..k11.feature
├── LICENSE
└── README.md
```

## 快速开始

> 适用环境：Windows 10/11（PowerShell 7+）、JDK 17、Maven 3.9+、Node.js 22+、MySQL 8.0.x、Redis for Windows。默认端口为 MySQL `13316`、Redis `16389`、API `18088`、Relay `18089`。

### 1. 运行离线检查

无需启动数据库或后端，依次执行离线编译、5 份 K11 快照夹具判定与仓库敏感信息扫描：

```powershell
pwsh -NoProfile -File reservation-qa\scripts\ci-local.ps1
```

### 2. 准备只读上游快照

将公开仓库 [jiangnan-travel](https://github.com/l535304334/jiangnan-travel) 克隆到本项目根目录同级（`./jiangnan-travel/`，已在 `.gitignore` 中忽略，保持工作树干净）：

```powershell
git clone https://github.com/l535304334/jiangnan-travel.git jiangnan-travel
```

### 3. 启动隔离实例并执行测试

```powershell
pwsh -NoProfile -File reservation-qa\scripts\preflight.ps1 -RunId demo01
pwsh -NoProfile -File reservation-qa\scripts\start.ps1 -RunId demo01

pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId demo01 -Suite smoke
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId demo01 -Suite full
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId demo01 -Suite selftest
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId demo01 -Suite probe
```

`RunId` 仅允许小写字母、数字和下划线（3–32 位）。同一实例上 `full` 需在 `selftest` 之前运行；测试报告与原始账目保存在 `%USERPROFILE%\karate-qa-runs\demo01\reports\demo01\`（可通过 `-RunsRoot` 指定其他 ASCII 无空格路径）。

### 4. 抽轮核对、快照复验与停止

```powershell
# 从事件日志独立重建指定轮次并与 ledger.csv 核对
pwsh -NoProfile -File reservation-qa\scripts\reconstruct-round.ps1 -RunId demo01 -CaseId K03 -Round 17

# 用 Oracle 判定器离线复验单份快照
pwsh -NoProfile -File reservation-qa\scripts\check-snapshot.ps1 -File reservation-qa\fixtures\k11-snapshots\bad2-remaining.json -Expect rejected

# 停止实例（保留报告与证据；如需删除实例目录请加 -Cleanup）
pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -RunId demo01
```

## 测试场景与延时参考

| 编号 | 场景 | 核心验证点 |
|---|---|---|
| K01 | 未认证预订 | 返回 `401`，数据库零写入、余座不变 |
| K02 | 同乘客重复预订 | 串行三次均返回 `200` 且同一 `reservationId`，余座 `0`、仅 `1` 行 |
| K03 | 单座 `A / A / B` 并发（30 轮） | 恰好一个获胜者，请求在途窗口重叠，余座 `0`、仅 `1` 行 |
| K04 | 双座 `A / A / B` 并发 | 三次全 `200`，A 两笔同 ID、B 一笔，共 `2` 行、余座 `0` |
| K05 | 售罄后重试 | 他人返回 `400`（售罄）零新增；获胜者再订返回原 ID |
| K06 | 归属可见性 | 本人详情和历史可见自己的 ID，他人不可见 |
| K07 | 提交后丢响应再重试（10 次） | 确认落库后 RST 断连；重试返回同一 ID，始终 `1` 行 |
| K08 | 转发前中断再重试（10 轮） | 中断后零写入、余座不变；重试后恰 `1` 行 |
| K09 | 新旧入口交替提交 | `/reserve` 与 `/purchase` 语义一致，同一用户同 ID |
| K10 | 停运后查历史 | 历史保留且 `status=0`、原发车时间不变，详情不展示 |
| K11 | 坏快照自检 | 重复行、余座错误、跨用户可见、同人不同 ID 四类坏快照均被拒绝 |
| K12 | 负向用例 | 断只读连接、空标签、上游 500、限流 4 类子进程必须非零退出且命中 `K12_*` |
| Probe | 限流与超时探针 | 600 次/分钟限流（601 起 `429/9002`，清键恢复 `200`）与 1500ms 客户端超时分类 |

基于普通 Windows 开发机本地单实例（`fix03`）按最近秩算法统计的参考延时（`overall` n=149）：

- 正常请求（`normal`，n=129）：中位约 **22 ms**，P95 约 **32 ms**
- 提交后丢响应首次尝试（`fault-drop-after-commit`，n=10）：中位约 **25 ms**（含上游落库与独立读回）
- 转发前断连首次尝试（`fault-drop-before-forward`，n=10）：中位约 **3 ms**

> 上述数据仅反映本机小样本演练环境，不用于推导生产吞吐量或 SLA。

## 详细文档

| 文档 | 内容 |
|---|---|
| [reservation-qa/README.md](reservation-qa/README.md) | 子工程说明、套件矩阵与常用命令 |
| [reservation-qa/docs/contract.md](reservation-qa/docs/contract.md) | 接口契约、错误码、表结构与只读对账口径 |
| [reservation-qa/docs/diff-upstream.md](reservation-qa/docs/diff-upstream.md) | 与上游 Node 测试脚本的差异与新增能力 |
| [reservation-qa/docs/sequence.md](reservation-qa/docs/sequence.md) | K03/K07/K08 时序说明与判定规则 |
| [reservation-qa/docs/replay.md](reservation-qa/docs/replay.md) | 干净目录重建、抽轮复跑与快照复验指南 |
| [reservation-qa/docs/env-notes.md](reservation-qa/docs/env-notes.md) | Windows 实测环境与路径/编码注意点 |
| [reservation-qa/docs/interface.md](reservation-qa/docs/interface.md) | 内部脚本、套件与报告格式说明 |
| [reservation-qa/docs/versions.md](reservation-qa/docs/versions.md) | 工具链与依赖版本记录 |
| [reservation-qa/docs/failure-analysis.md](reservation-qa/docs/failure-analysis.md) | 常见失败归因与实测记录 |
| [reservation-qa/scripts/README.md](reservation-qa/scripts/README.md) | 全部 PowerShell 脚本参数与退出码 |

## 已知边界

- 仅用于本机 `127.0.0.1` 联调与学习验证，聚焦班线预订后端 API 与数据库/缓存状态，未覆盖前端 UI、真实支付渠道或外部第三方服务。
- 并发用例证明的是客户端请求窗口重叠与数据库最终一致性，未采集 MySQL `performance_schema.data_lock_waits` 行锁等待指标。
- `probe` 套件中的超时验证基于本地 TCP 黑洞桩（测客户端超时分类），`netwatch.ps1` 为 2s 周期抽样，不等同上游慢查询模拟或抓包级网络隔离审计。

## 开源许可

本仓库自研测试代码、脚本与文档采用 [MIT License](LICENSE)。

本项目运行时依赖以下未修改的第三方组件，它们均存放在仓库外运行目录或通过 Maven 本地缓存获取，不随本仓库分发：

- [jiangnan-travel](https://github.com/l535304334/jiangnan-travel)（MIT）
- MySQL Community Server（GPL-2.0）
- Eclipse Temurin JDK（GPL-2.0-only with Classpath Exception）
