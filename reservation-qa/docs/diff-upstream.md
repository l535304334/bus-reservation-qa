# 上游 Node 测试与本工程 Karate 判分的差异

> 上游基线：`jiangnan-travel/tests/*.mjs`（Node 22+ 原生 `fetch`/`WebSocket`），以及独立的浏览器 E2E `jiangnan-travel/e2e/`。上游快照只读；本文引用的 `tests/README.md` 与 `test-suite.mjs` 行号均按当前快照核对。
> 本工程判分：`reservation-qa` 的 Karate + JUnit 5 夹具，场景编号 K01–K12（计划文档 §5）。`verify.ps1 -Suite full` 会先跑上游基线，再跑本工程判分（`docs/interface.md:56-65,104-106`）；两者是“保留基线 + 增量专项”的关系，不是互相替代。

## 1. 上游测试全景

### 1.1 编排方式

- 默认 `node tests/test-suite.mjs`：按 4 组运行 16–17 个脚本（`test-suite.mjs:28-66`；`bus_line_test.mjs` 仅在设置了 `JIANGNAN_TEST_BUS_LINE`/`JIANGNAN_TEST_BUS_SCHEDULE` 时加入，`test-suite.mjs:49`）。组别为：核心链路 7 个、业务专项 5 个（满足条件时加 bus_line 为 6 个）、安全与边界 3 个、风控 1 个。默认不包含 `order_consistency_test.mjs`。
- `node tests/test-suite.mjs --readiness`：隔离验收入口（`test-suite.mjs:15-25,76-84`）。强制 `JIANGNAN_API_BASE` 为 `http://127.0.0.1:<port>` 且 12 个专项数据变量齐全（`test-suite.mjs:18-24`）；按“免支付与权限 5 个 → 并发与库存 2 个（order_consistency + bus_line）→ 三端业务 9 个”运行，共 16 个脚本；**不包含** `jwt_security_test.mjs`、`input_security_test.mjs`；有显式“跳过”也会使退出码为 1（`test-suite.mjs:186`）。`--readiness` 不接受 `--no-payment`/`--skip-security`（`test-suite.mjs:16-17`）。
- 默认把每个子进程的请求间隔设为 `JIANGNAN_TEST_REQUEST_INTERVAL_MS=1100`（`test-suite.mjs:99`，另见 `tests/README.md:77`），以适配默认 60 次/分钟的服务限流；`test-suite.mjs` 顺序执行脚本，非 readiness 模式脚本间额外等待 2 秒（`test-suite.mjs:137-146`）。
- 上游报告：子进程原始 stdout/stderr + 汇总 JSON `test-report-<timestamp>.json`（`test-suite.mjs:174-183`）；退出码：`totalFailed>0`，或 readiness 下 `skipped>0`（`test-suite.mjs:186`）。
- `tests/README.md:37` 的隔离验收启动参数为 `--jiangnan-security.requests-per-minute=600`；但 `test-suite` 仍保留 1100ms 间隔（`test-suite.mjs:99`），且 `--readiness` 要求不缩减范围。本工程 `verify full` 运行上游时使用 `readiness.env`/`readiness2.env` 两套夹具（`docs/interface.md:59-60,104-106`）。
- 浏览器 E2E：`jiangnan-travel/e2e/tests/core-flow.spec.js` 用 Playwright 覆盖前端页面（包括 `/bus-line` 页面与 `/api/bus-line/plan`，`core-flow.spec.js:212-262`；退役支付入口检查 `:112`）。它不在 `test-suite.mjs` 里，由 `tests/README.md:39-47` 的独立步骤运行；本工程不做前端/浏览器测试（`docs/env-notes.md:40`、计划 §2）。

### 1.2 各脚本覆盖矩阵

“本工程对应”列只列 K01–K12 中真正有交集的场景；未列出的即本工程未覆盖。

| 上游脚本 | 覆盖要点（关键行） | 本工程对应 | 关系 |
|---|---|---|---|
| `bus_line_test.mjs` | 一座班次 A/A/B 并发（14-22）；重试同 ID、余座 0、另一人 400（24-28）；本人/他人详情可见性、无 token 401（30-35）；已占座改时刻/改线路 400（36-43）；停运后历史 status 0、原发车时间、他人历史隔离（44-51） | K01、K02、K03、K05、K06、K10（K07 的重试同 ID 部分同主题） | **核心重复 + 深度增强**（见 §3）；K04/K07/K08/K09/K11/K12 为新增 |
| `auth_boundary_test.mjs` | 用户/司机/管理员登录；错误密码 401；缺参 400；无 token 401；错误 token 401；跨角色 403（19-48） | K01 仅覆盖“未登录预订 401”；K12 覆盖限流 429 | 部分重复（仅 401 基本面）；完整认证/角色矩阵未覆盖 |
| `jwt_security_test.mjs` | 无/空/随机 token、篡改 `sub`、`alg=none` 伪造 ADMIN、合法 token 200（31-58） | 仅 K01 的“无 token”与 K12 的 429；不含篡改/alg=none | 未覆盖（安全专项不属本工程判分重点） |
| `input_security_test.mjs` | 登录 SQL 注入、注册 XSS、订单地址 XSS/SQL、地标 SQL 注入、券列表、地址 XSS、评价 XSS（22-81） | 无（本工程只对预订输入做边界） | 未覆盖；本工程不重复输入安全扫描 |
| `order_consistency_test.mjs` | 订单幂等/重复提交、预估与优惠券报价、完成并发、账单、券与活动库存并发（6-112） | 无 | 不同业务；可与 K03 的“并发+对账”方法互参，但不是重复覆盖 |
| `order_flow_test.mjs` | 预估、创建订单、无效车型、缺起点、列表、取消（18-119） | 无 | 未覆盖（订单域） |
| `driver_flow_test.mjs` | 司机上线/位置/附近订单/接单/到达/开始/完成/营收（19-85） | 无 | 未覆盖（司机域） |
| `payment_review_test.mjs` | 免支付行程完成、账单、评价、司机评分（6-57） | 无 | 未覆盖（订单/支付域） |
| `payment_security_test.mjs` | 旧支付、模拟回调、支付查询、会员购买、新发票申请等退役接口 404，订单仍待接单（4-40） | 无 | 未覆盖（支付域） |
| `dispatch_order_lifecycle_test.mjs` | 管理员派单、司机接单/完成、拒单后无司机/改派（6-72） | 无 | 未覆盖（派单域） |
| `cancel_refund_test.mjs` | 待接单/已接单/已开始/已完成订单取消规则、取消率风控（37-92） | 无 | 未覆盖（订单/风控域） |
| `coupon_lifecycle_test.mjs` | 公开券列表、领券、我的券、重复领取 5101、用券下单、无 token 401（18-87） | 无 | 未覆盖（优惠券域） |
| `vip_test.mjs` | 会员等级/权益、我的会员、参考费用折扣、需登录（4-34） | 无 | 未覆盖（会员域） |
| `notification_test.mjs` | 通知列表/未读数、跨用户标记已读隔离、标记已读/全部已读（18-91） | 无 | 未覆盖（通知域） |
| `address_test.mjs` | 地址新增/列表/删除/删不存在 404/无 token 401（18-58） | 无 | 未覆盖（地址域） |
| `idor_security_test.mjs` | 订单、评价、地址、历史发票的账号归属；缺历史发票时跳过（6-55） | K06/K10 覆盖了班线预订的归属/历史隔离 | 主题相近但对象不同；不重复 |
| `risk_rules_test.mjs` | R1 高频下单预警、R2 高频取消第 6 次拦截 4001、R3 超短距离预警（35-91） | 无 | 未覆盖（风控域） |
| `comprehensive_api_test.mjs` | 公开接口冒烟（含 `/api/bus-line/list`，30-47）、三端接口、AI 状态/热点/聊天（93-103）、管理员班线列表（166-167）等 | 无（本工程 K 场景只做班线预订专项；`list` 仅作为公共前置/环境就绪探针出现，不单独判分） | 未覆盖；不把接口冒烟当业务专项 |

### 1.3 上游基线的价值与局限

- 价值：先用真实 HTTP 走通“一座竞争 + 重复预订 + 归属 + 停运历史”，并保留为回归基线；其 `tests/README.md:62-68,83-88` 明确了各模块和一座班次的数据前提，适合作为对新环境的快速冒烟。
- 局限（仅就 `bus_line_test.mjs` 而言，非贬低其价值）：
  - 只有 **1 轮** `A、A、B`，用 `Promise.all` 发起（`bus_line_test.mjs:14`），没有同步屏障、单调时钟和重叠判定；无法证明“三请求在客户端同时在途”，更无法证明服务端锁等待。
  - 只从 HTTP 响应断言（`expectSuccess`/`status`/`remaining`/`reservationId`），**不查数据库**；`A` 赢时只取第一个 200 的 `original` 并验证 replay ID（`bus_line_test.mjs:19-26`），没有逐一比较两个 A 的 200 是否同 ID（虽然响应模式隐含该要求）。
  - 没有故障注入：不覆盖“已提交但丢响应”（K07）与“转发前中断”（K08）；不区分 429/超时/断连/500 的业务含义，遇到非 400 只会让断言失败。
  - 没有对请求/响应/尝试做结构化留档，也没有预登记轮次、补跑上限、失败保留、对账 SQL/EXPLAIN、脱敏自检等证据链。
  - 仅测 `/api/bus-line/reserve`，没有自动化测试 `/api/bus-line/purchase`（`README.md:88` 只作文字说明；全仓 `grep` 仅有 `bus_line_test.mjs` 使用 `/reserve`，`comprehensive_api_test` 只测 `list` 与管理员 `bus-lines` 列表）。
  - 依赖固定夹具：一座班次来自 `ReadinessFixturesTest` 的一次性数据（`ReadinessFixturesTest.java:92-99`），运行后即被消耗；重复运行须重建隔离库（`tests/README.md:20,81`），不像本工程每轮新建班次。

## 2. 本工程 Karate 判分的新增能力

### 2.1 场景级新增

| 能力 | 对应场景 | 上游是否有 |
|---|---|---|
| 受控“提交后丢响应”：上游 200 且独立只读读回已提交后断连，再由同一人重试同 ID | K07 | 无 |
| 受控“转发前中断”：零写入后重试，恰好一笔 | K08 | 无 |
| 多轮同步竞争：A/A/B 每轮新建一座班次，≥30 个有效轮次，屏障 5s、单请求 10s、整轮 30s | K03 | 无（仅 1 轮 Promise.all） |
| 两座场景 A/A/B：两名乘客各一笔，A 的 ID 一致 | K04 | 无 |
| 售罄后另一人重试核对为售罄原因 400，且无新写入 | K05 | 仅 `bus_line_test.mjs:27` 的附带检查 |
| 双入口 `/reserve` 与 `/purchase` 交替提交，同人同班次仅一笔 | K09 | 无（README 文字说明，无测试） |
| 停运后历史：`/reservations` 的 `status=0` 与原发车时间、他人不可见；详情不再显示退役班次 | K10 | 仅 `bus_line_test.mjs:44-50` 的历史部分，且不查详情/数据库 |
| 人工构造错误快照（重复记录、余座错误、他人可见、不同 ID）逐类拒绝并输出规则 ID | K11 | 无 |
| 四个负向自测（只读连接断开、空标签、上游 500、真实 429）须由外层确认非零退出与原因码 | K12 | 无 |
| 认证边界：未登录预订 401 且库无变化 | K01 | 仅 `bus_line_test.mjs:34` 的 401，不查库 |
| 首订 + 重复两次：同 ID、余座 0、一条记录 | K02 | 仅中段 replay，不查库 |
| 本人/他人详情与历史交叉验证，按轮对账 | K06 | 有 API 层版本，无 DB 对账 |

### 2.2 方法与证据层面的新增

1. **同步屏障与时间可复核**：独立线程/独立连接、5s 屏障、10s 单请求超时、30s 整轮预算、`System.nanoTime` 单调毫秒字段 `sentMonoMs`/`doneMonoMs`；逐 attempt 记录角色、HTTP/业务码、余座、预订 ID、异常分类、`roundValid`（见 `sequence.md` §1）。上游只有 `Promise.all` 和 `Date.now()` 不可见的编排，无逐次时序字段。
2. **客户端窗口重叠判定**：以 `max(sentMonoMs) < min(doneMonoMs)` 判定三请求同时“在途”，未形成重叠的轮次单列、不计有效轮；同时明确“重叠 ≠ 数据库锁等待”（`sequence.md` §5）。
3. **独立只读对账**：`LedgerReader` 用只读账号/新连接执行参数化 SQL，核对行数、去重乘客、每乘客行数、余座、响应 ID 归属与守恒 `初始余座 − 新增有效记录数 = 最终余座`；记录 `ledger.csv`、`ledger-explain.txt`（真实 EXPLAIN 输出）与每轮 `rounds/<case>.json`。上游没有数据库层断言。
4. **响应只作证据之一**：Oracle 同时要求响应模式、独立只读读回、relay 事件（K07/K08）与不变量一致；同一用户两个 200 必须同 ID、败者必须无行、唯一乘客；空证据/空集不允许通过（`docs/interface.md:96`、计划 §5）。
5. **显式故障注入与事件链**：`DropReply` 固定监听 `127.0.0.1:18089`、唯一上游 `127.0.0.1:18088`、只转发 `POST /api/bus-line/reserve`；`arm(mode, scheduleId, dropCount=1)`；`relay-events.jsonl` 记录 `upstreamSuccess`/`clientError`/`retry`（`sequence.md` §1.3–1.5）。上游没有任何故障注入或事件日志。
6. **无隐式重试**：每个 attempt 一次请求；唯一的重试是 K07/K08 的显式 `retry`；429/超时/非预期断连不自动重试，只作无效/失败记录。上游测试没有把这一约束写成契约，也没有超时控制。
7. **轮次与补跑治理**：预登记轮数（K03 30、K07 10 次成功触发、K08 10，均见 `QA_K03_ROUNDS`/`QA_K07_TRIGGERS`/`QA_K08_ROUNDS`）、补跑上限默认 5 轮（验收上限 5）、失败保留、不得用后续成功覆盖失败；K03 至少 30 个有效轮、K07 至少 10 次成功触发（计划 §5 末尾）；无效轮原因分类（未重叠、超时、429、relay 未触发、对账/读失败）。上游单次执行、无轮次概念。
8. **K12 负向自测的外部校验**：四个负向子进程必须非零退出，且输出 `K12_NEGATIVE_CONFIRMED:<kind> | <reasonCode> | <detail>`、不含 `K12_NOT_REJECTED`；`verify.ps1` 检查退出码与原因码，防止“测试把错误吞掉后仍算通过”。上游脚本失败只是进程失败，没有“验证测试能抓住假成功”的自测。
9. **报告/脱敏/可追溯**：`attempts.jsonl`、`relay-events.jsonl`、`ledger.csv`、`ledger-explain.txt`、`rounds/*.json`、`report.html`、`report.json`、JUnit XML；匿名角色 `A/B/Admin`，不落 token/密码/手机号，产出后脱敏自检（`docs/interface.md:86-99`）。上游有汇总 JSON 与 stdout，但不含数据库证据、relay 事件与脱敏自检。
10. **按轮夹具隔离**：每轮新建班线/班次并读回初值，避免上游“一次性一座班次被消耗后须重建整库”的限制；失败现场保留，不覆盖历史数据。

### 2.3 与上游共享的判分语义（应保持一致）

- 预订成功条件：HTTP 200 且 `body.code=200`；同人同班次返回同一 `reservationId` 且不重复扣座（`BusLineServiceImpl.java:99-128`）。
- 一座 A/A/B 的合法响应模式：A 赢时两个 200 同 ID、B 400；B 赢时 B 一个 200、A 两个 400（`bus_line_test.mjs:14-22` 的模式，本工程 K03 按其严格化）。
- 败者“售罄”的签名：HTTP 400 且 `message` 含 `已无可预订座位`（`BusLineServiceImpl.java:106-108`）；**404 `班次不可预订` 不是售罄**（`:101-105`）。
- 停运后：记录保留、历史 `status=0`、原 `departTime` 保留；历史接口最多 100 条（`BusReservationMapper.java:22-32`）；详情只展示启用班次（`BusLineServiceImpl.java:60-64`）。
- 已有预订时改班次时刻/改班线名或起终点 → 400（`BusLineServiceImpl.java:150-155,186-190`）；上游 `bus_line_test.mjs:36-43` 覆盖了该管理边界，本工程 K01–K12 未单列，由 `verify full` 的上游基线回归继续覆盖。

## 3. 重复覆盖与差异细化

| 主题 | 上游 `bus_line_test.mjs` | 本工程 Karate | 差异/结论 |
|---|---|---|---|
| 未登录预订 | 第 34 行：`reserve(null).status === 401`，仅一次 | K01：401 且断言库无变化 | 少量重复；本工程补数据库零写入 |
| 首订与重复 | 第 24-28 行：重试同 ID、余座 0、另一人 400 | K02：A 首订 + 重复两次，同一 ID、余座 0、一条记录 | 本工程更完整地覆盖“两次重复”与 DB 行数 |
| 一座 A/A/B | 第 14-22 行：1 轮 `Promise.all`；断言 200 数量、其余 400、首个 200 的 remaining=0 | K03：≥30 个有效轮、屏障、重叠判定、逐 attempt 分类、DB 对账、唯一获胜者模式 | 方法级别新增；保留同一响应语义 |
| 两座 A/A/B | 无 | K04：两名乘客各一笔、A 的 ID 一致 | 新增 |
| 售罄后另一人 | 第 27 行：`reserve(loser).status === 400`，不检查 message | K05：独立 probe，断言 400 且 message 为售罄、无新行 | 增强（上游未区分 400 原因） |
| 本人/他人可见 | 第 30-34 行：详情 `reservationId`；第 45-50 行：历史归属 | K06：详情 + 历史 + 独立 DB 归属；K10：停运后状态/时间/他人不可见 | 重复主题，增强证据与数据库核对 |
| 停运历史 | 第 44-50 行：DELETE 停运、历史 status 0、`departTime` 匹配 `^08:00`、他人历史不含 | K10：`/reservations` 同语义 + 详情不再显示退役班次 + DB 行保留/余座不变 | 增强；注意上游只查 `/reservations`，本工程不要把详情“不显示”误判为失败 |
| 已占座改时刻/改线路 | 第 36-43 行：两个 400 | 未单列 K 场景 | 由 `verify full` 上游基线继续覆盖；不把它们算作 Karate 新增 |
| 已提交丢响应后重试 | 无 | K07：`DROP_AFTER_COMMIT` + 独立读回 + 显式 retry；断言 ID 相同、仅一行 | 新增；与上游 replay 同 ID 语义相近但故障链不同 |
| 转发前中断 | 无 | K08：`DROP_BEFORE_FORWARD` + 零写入 + 重试恰好一笔 | 新增 |
| `/purchase` 别名 | 无自动化 | K09：`/reserve` 与 `/purchase` 交替，同人一笔 | 新增；补上 README 文字说明未覆盖的空白 |
| 停运班线（非仅班次） | 无（只 DELETE 班次） | K10 只调用 `DELETE /api/admin/bus/schedules/{id}` 停运班次；班线停运（详情 404、历史 status=0）仅见 `contract.md` 契约核对，未纳入 K10 自动场景 | 上游仅覆盖班次停运；班线停运为契约补充，不冒充上游覆盖 |
| 429/超时/500 | 未显式分类；非 400 即失败；超时会让脚本抛错 | 显式 outcome 分类；不计售罄/成功；单列计数；K12 真实 429 | 新增的可靠性判定维度 |
| 数据库证据 | 无 | 只读对账、SQL 口径、EXPLAIN、守恒、响应↔DB ID | 新增 |
| 失败自测 | 无 | K11 判定器变异 + K12 四个负向 | 新增 |
| 报告 | stdout + `test-report-*.json` | attempts/relay/ledger/EXPLAIN/rounds/HTML/JSON/JUnit + 脱敏 | 新增证据链 |

## 4. 本工程不覆盖的范围（与上游对照）

以下是上游 Node 测试（或独立 E2E）覆盖、而本工程 Karate 判分**有意不覆盖**的领域；它们仍可由上游回归基线和独立 E2E 覆盖，但不应在 `reservation-qa` 报告里声称已验证：

1. **前端与浏览器**：Vue3/Vite 页面、`/bus-line` 预订页、管理后台页、`e2e/tests/core-flow.spec.js`（Playwright）；`docs/env-notes.md:40` 明确上游前端不在本次范围，计划 §2“首版不做管理后台、通用压测平台、支付或 AI 依赖”。
2. **AI**：`/api/ai/hotspots`、`/api/ai/status`、`/api/ai/chat` 及 503 降级（`comprehensive_api_test.mjs:93-103`；`tests/README.md:79`）；本工程不依赖外部模型、不验证 AI。
3. **支付/退款/会员购买/发票**：`payment_review_test.mjs`、`payment_security_test.mjs`、`vip_test.mjs`（退役支付接口 404、账单、会员购买等）；免支付班线预订不涉及支付。
4. **订单全生命周期**：下单/预估/派单/接单/到达/开始/完成/取消/评价/风控/账单/发票/通知/地址/优惠券（`order_flow`、`driver_flow`、`dispatch_order_lifecycle`、`cancel_refund`、`coupon_lifecycle`、`risk_rules`、`notification`、`address`、`order_consistency`、`vip`、`payment_review`、`comprehensive_api`、`idor_security` 的订单/评价/发票部分）。
5. **完整认证与输入安全矩阵**：`auth_boundary_test.mjs` 的跨角色、`jwt_security_test.mjs` 的篡改/`alg=none`、`input_security_test.mjs` 的 SQLi/XSS、`idor_security_test.mjs` 的订单/发票归属；本工程只有 K01（未登录预订 401）与 K06/K10（班线预订归属）、K12（限流 429），不替代这些安全测试。尤其 `verify full` 的 `--readiness` 路径不运行 `jwt_security_test` 与 `input_security_test`。
6. **WebSocket/实时消息、前端 E2E 的浏览器行为**：`tests/README.md:5,79` 说明实时消息脚本使用 Node 内置 WebSocket、WebSocket 归属通过 Playwright 运行；本工程不覆盖。
7. **故障与容量的其他维度**：数据库宕机/只读断连之外的 DB 故障、Redis 宕机（K12 仅预置限流键）、后端崩溃/重启、死锁、网络分区、时钟回拨、多实例、连接池耗尽、>3 路并发、长时间运行/吞吐压测；本工程只对 K03 的三路同步竞争和 K07/K08 两种转发器故障负责，不推算生产吞吐。
8. **数据边界**：历史接口超过 100 条的截断、`/list` 分页/筛选全组合、班次时间跨零点/时区、过期 token（上游与本工程均未把过期 token 作为独立用例）、管理端并发修改与预订的交叉竞争；这些不在 K01–K12 内。若实测追加，应新增场景或列入 `failure-analysis.md`/REVIEW，不混入现有场景结论。

## 5. 边界对照表

| 维度 | 上游 Node（bus_line 及编排） | 本工程 Karate 判分 | 说明 |
|---|---|---|---|
| 并发发起 | `Promise.all` 三个 `fetch`（`bus_line_test.mjs:14`） | 独立线程/连接 + CountDownLatch 屏障 5s（`sequence.md` §4） | 上游是“尽量同时”，本工程要求屏障与公共重叠 |
| 并发轮数 | 1 轮 | K03 ≥30 有效轮；K07 ≥10 次成功触发；K08 预登记 10；补跑上限默认 5（验收上限 5） | 上游一次性，本工程统计有效轮/违背/超时/429 |
| 请求超时 | 未设置（fetch 默认，可能久等） | 单请求 10s；整轮 30s | 超时记 `TIMEOUT`，不计售罄/成功 |
| 时钟 | 无显式单调时钟 | `sentMonoMs`/`doneMonoMs`（`System.nanoTime`） | 只用于同 JVM/轮内比较 |
| 故障注入 | 无 | `DropReply`：`DROP_AFTER_COMMIT`、`DROP_BEFORE_FORWARD`，`arm(..., dropCount=1)` | 仅 K07/K08；其他场景不注入 |
| 转发 | 直连 | K07/K08 经 18089 转发，固定 18088 上游，仅转发 `POST /api/bus-line/reserve` | 转发器不重试、不做开放代理 |
| 数据库 | 不查询 | 新只读连接参数化查询；Q1–Q7；EXPLAIN；守恒 | 响应仅作证据之一 |
| 响应失败分类 | `status !== 400` 即 fail；无 429/超时分类 | `outcome` 分类：`SOLD_OUT`/`BUSINESS_REJECT`/`RATE_LIMITED`/`NOT_FOUND`/`CLIENT_ERROR`/`TIMEOUT`/`UPSTREAM_ERROR`… | 400 需核对 message 才是售罄 |
| 隐式重试 | 未约定；每个请求一次 fetch | 明确禁止；仅 K07/K08 显式 `retry`；429/超时/断连不自动重试 | `retry` 在 relay 事件与 attempts 双记录 |
| 入口 | 仅 `/api/bus-line/reserve` | K09 覆盖 `/reserve` 与 `/purchase`；其余用 `/reserve` | 两入口同一处理方法 |
| 认证 | `bus_line_test.mjs:34` 只测无 token 401；安全专项另脚本 | K01 未登录 401 + 库不变；K12 429；K06/K10 归属 | 完整 401/403 矩阵由上游 security 脚本覆盖，不属于本工程 |
| 管理修改边界 | 已占座改时刻/改线路 400（`bus_line_test.mjs:36-43`） | 未单列；由上游基线继续覆盖 | 不把上游的功劳记到 Karate 上 |
| 停运 | 只停班次；`/reservations` 历史 | 停运班次 + 详情不显示退役班次 + `/reservations` + DB；契约同时核对班线停运 | 上游与 Karate 场景范围不同 |
| 数据准备 | `ReadinessFixturesTest` 一次性一座班次（`ReadinessFixturesTest.java:92-99`）；重复运行需新库 | 每轮新建班线+班次，读回初值；`readiness.env`/`readiness2.env` 两套夹具供上游与判分 | `docs/interface.md:104-106` |
| 限流 | `test-suite` 默认 1100ms 间隔（`test-suite.mjs:99`） | 600 次/分钟实例；K12 预置键触发真实 429；429 单列无效 | 两者都需避免把限流误当业务结果 |
| 报告 | stdout + 汇总 JSON | attempts/relay/ledger/EXPLAIN/rounds/HTML/JSON/JUnit；匿名标签 + 脱敏自检 | `docs/interface.md:86-99` |
| 失败策略 | 断言失败/进程非零；readiness 跳过也失败 | 断言、无效轮、补跑上限、K12 外层校验、失败不覆盖 | 失败保留是硬要求 |
| 浏览器/前端 | Playwright E2E 独立运行 | 不做 | 计划明确不做前端/管理后台 |
| 退出码 | 由脚本/编排器决定（`test-suite.mjs:186`） | `verify.ps1` 汇总检查：K12 子进程非零 + 原因码；`full` 上游失败则整体失败（除已归类环境/既有问题） | `docs/interface.md:62-66` |

## 6. 结论

- **保留上游**：`bus_line_test.mjs` 作为基线回归（真实接口、固定一座数据、停运/归属检查）；`test-suite.mjs --readiness` 作为跨模块隔离验收。`verify.ps1 -Suite full` 先跑它们，再做 Karate 专项；上游失败不能被 Karate 的成功掩盖。
- **本工程的增量价值**在于四件事：受控丢响应/转发前中断（K07/K08）、多轮同步竞争与客户端重叠判定（K03/K04）、响应与数据库的双向对账及守恒（全部 K 场景）、用 K11/K12 证明判分器能抓住“假成功”。这些是上游脚本没有的能力。
- **不要重复计算**：K01/K02/K03/K05/K06/K10 与 `bus_line_test.mjs` 有语义重叠，但本工程通过数据库、轮次、分类与证据链把强度提高；`auth_boundary`/`jwt`/`input`/订单/支付/AI/前端等上游覆盖不在本工程判分范围，报告中应明确写“未覆盖/由上游或其他套件覆盖”，不能把上游基线或未运行的脚本算作 Karate 的通过项。
- **未覆盖即如实报告**：若评审需要完整的安全/前端/支付结论，应另行运行上游 `node tests/test-suite.mjs`（默认组含 jwt/input）与 Playwright E2E，或在 REVIEW 中单列，不要扩展 K01–K12 的名义范围。
