# 关键场景时序：K07 / K08 / K03

> 本文是 `reservation-qa` 判分夹具（`qa.RaceClient`、`qa.DropReply`、`qa.LedgerReader`、`qa.ScenarioEngine`）的事件约定，与 `docs/interface.md` §3–§5 和计划文档 §4–§5 对齐。
> 上游接口语义见 `docs/contract.md`。时序图中的端口为回环地址：后端 `127.0.0.1:18088`、转发器 `127.0.0.1:18089`、MySQL `127.0.0.1:13316`、Redis `127.0.0.1:16389`。

## 1. 通用约定

### 1.1 三个时间预算与时钟

| 项 | 值 | 语义 |
|---|---|---|
| 屏障等待 | 5 秒 | 并发请求在屏障上等待全部参与者就绪；超过 5 秒仍未齐 → **放行已就绪线程**、置 `barrierTimedOut=true`，本轮无效（`RaceClient` 现行实现；避免挂死）。已放行的请求仍是真实发出的 attempt，必须保留记录 |
| 单请求超时 | 10 秒 | 每一次 HTTP 尝试的连接 + 等待响应/读取结果上限（连接超时另设 5 秒）；超时记 `TIMEOUT`，中止该次尝试 |
| 整轮预算 | 30 秒 | K03 并发轮由 `RaceClient` 从启动参与者到全部尝试返回截断（`roundTimeoutMs=30000`），超时置 `roundTimedOut=true`、本轮无效并收尾；K07/K08 每次尝试仍受 10 秒限制，场景级总预算/超时按 harness 实现与报告为准。夹具创建与基线读回发生在并发开始前，不占用 `RaceClient` 的 30 秒窗口 |

- **单调时钟**：`sentMonoMs`、`doneMonoMs` 使用 `System.nanoTime()` 换算为相对 JVM 启动的毫秒数（单调、不受系统时钟回拨影响），只用于同一 JVM/同一轮内的先后与区间判断；报告顶层另记 UTC 起止时间（epoch）。
- `sentMonoMs`：屏障释放后、把请求交给 HTTP 客户端发出之前的瞬间；`doneMonoMs`：收到完整响应（含读完 body）或观察到异常/超时的瞬间。`durationMs = doneMonoMs - sentMonoMs`（允许极小的时钟舍入差，不用于跨机比较）。
- 屏障、请求超时、整轮超时是三个独立上限；屏障只负责“尽量同时开始”，不保证服务端同时处理。

### 1.2 无隐式重试

- 每一次 **attempt 恰好对应发出一次 HTTP 请求**。判分夹具不使用 HTTP 客户端自动重试，不在 Karate 里用循环掩盖失败，不经过任何会重放 POST 的代理；`DropReply` 对收到的每个请求至多向上游转发一次。
- 唯一的“重试”是 K07/K08 在观察到首请求掉线后，由场景显式发起的 `attempt=2, phase=retry`；它在 `attempts.jsonl` 与 `relay-events.jsonl` 中都有记录（`retry` 事件在该请求到达转发器时写入）。
- 429、超时、非预期断连、5xx **不会自动重试**：它们使本轮无效/失败，保留全部记录；补跑是**新的轮次**（新班次、新 `round`），不是对旧请求的续命。
- 幂等重试（K07/K08 的 `retry`）与并发重放（K03 的 A1/A2）是业务请求本身；不要把它们与“隐式重试”混淆。

### 1.3 转发器 `DropReply`（`127.0.0.1:18089`）

- 由 harness JVM 内的 `qa.DropReply` 启动，仅监听 `127.0.0.1:18089`，唯一上游为 `127.0.0.1:18088`，仅转发 `POST /api/bus-line/reserve`；其他路径 404，非本机目标拒绝，不做通用开放代理。
- 每轮开始前由场景调用 `arm(mode, scheduleId, dropCount=1, caseId, round, roleMap)` 重置状态；只对匹配 `scheduleId` 的 `POST /api/bus-line/reserve` 生效，`dropCount` 用尽后该班次后续请求**正常透传并记 `retry`**（K07/K08 的显式 retry 走透传）。
- `DROP_AFTER_COMMIT`（K07）严格口径：原样转发一次 → 上游返回 `HTTP 200` 且 `data.reservationId` 可解析（`upstreamBusinessCode` 按 200 记）→ 用新只读连接按上游 `reservationId` 轮询 `findRow(scheduleId, reservationId)`（≤3s、25ms 间隔），必须读到该 `id` 且 `user_id` 等于首请求 JWT 的 `sub`，才置 `commitObserved=true` 并记 `upstreamSuccess` → 记 `clientError(detail="dropped-after-commit")` 并用 `SO_LINGER(true,0)` 强断（不返回 HTTP 正文）。若 3s 内读不到该行或 `user_id` 不符：`commitObserved=false`、原样返回上游响应、不发 `clientError`，该轮无效（补跑）。断连前证据是“按 `reservationId`+`user_id` 精确读回已提交行”，不是行数增量，也不是仅凭上游 200。
- `DROP_BEFORE_FORWARD`（K08）：读到请求并记录 `clientError(detail="dropped-before-forward")` 后、转发前直接断连；后端不会收到该请求，不产生 `upstreamSuccess`。
- 两种模式默认只掉线一次；若首请求没有成功提交并确认（K07）或没有发生断连，该轮无效，保留证据，按预登记补跑（默认每场景最多 5 轮；`QA_MAX_EXTRA_ROUNDS` 默认 5，代码允许 0..20，验收使用默认值），不得用后续成功覆盖本次失败。

### 1.4 `attempts.jsonl` 字段（一行一次被测业务 HTTP 请求）

登录准备不入 `attempts`（场景摘要仅记 `loginOk`）；K10 的 `DELETE /api/admin/bus/schedules/{id}` 算一次 `attempt`，`role="Admin"`。

| 字段 | 说明 |
|---|---|
| `runId`, `caseId`, `round` | 运行实例、场景编号（K03/K07/…）、预登记轮号 |
| `attempt` | 轮内尝试序号（K03：1/2/3；K07/K08：1=initial、2=retry） |
| `role` | 仅匿名标签 `A`/`B`/`Admin`；不写手机号、姓名、token |
| `phase` | `initial` / `retry` / `probe` / `reserve` / `purchase` / `reserve-again` / `admin-retire` / `base` |
| `via` | `direct`（直连 18088）或 `relay`（经 18089）；K03 直连，K07/K08 经转发器 |
| `method`, `path` | 例如 `POST /api/bus-line/reserve` |
| `scheduleId`, `lineId` | 本轮夹具的班次/班线 ID |
| `sentMonoMs`, `doneMonoMs`, `durationMs` | 见 §1.1；`doneMonoMs` 对无响应/超时也记录（异常抵达/超时时刻） |
| `clientError`, `timeout` | 布尔；`true` 表示客户端观察到异常/超时 |
| `httpStatus` | 实际 HTTP 状态；**0 = 未收到任何 HTTP 响应**（如 K07/K08 首请求掉线） |
| `businessCode`, `businessMessage` | 响应中的 `code`、`message`；无响应时为空；不记录 token/header |
| `remaining`, `reservationId` | 响应中的余座/预订 ID（如果有）；K07 首请求无响应则为空 |
| `errorClass`, `errorMessage` | 异常类型与脱敏后的短消息（无凭据、无手机号） |
| `outcome` | 见下表；用于统计与 Oracle 分类 |
| `allowClientError` | 仅 K07/K08 的 `initial` 为 `true`（掉线是注入的预期事件）；其余为 `false` |
| `roundValid` | 本轮最终是否计入有效轮；同轮所有 attempts 取同一值；无效轮也保留记录 |
| `relayEvent` | 仅经转发器的尝试填写：首请求按注入模式记 `drop-after-commit`（K07）或 `drop-before-forward`（K08）；用于延时分组（`ReportWriter.java:361-380`）。与 `relay-events.jsonl` 的 `event`（`upstreamSuccess`/`clientError`/`retry`）是两套字段，不要混用 |

> 落盘字段以 `ReportWriter.ATTEMPT_FIELDS` 为准（`ReportWriter.java:42-47`）：上表字段全部在内；场景引擎附加的扩展键（如有）也会原样保留（`ReportWriter.java:102-116`）。`attempts.jsonl` 每行一次被测业务请求，登录与 `arm()` 不入内。

`outcome` 取值（与 harness 定稿一致）：

| outcome | 条件 |
|---|---|
| `SUCCESS` | `httpStatus=200` 且 `businessCode=200` |
| `SOLD_OUT` | `httpStatus=400` 且 `businessMessage` 含 `已无可预订座位`；或 `httpStatus=200` 但 `businessCode≠200` 且含该文案（异常响应，按无效/失败处理）。不能仅凭 400 判定 |
| `BUSINESS_REJECT` | 其他 400，或 `httpStatus=200` 但 `businessCode≠200` 且非售罄文案 |
| `UNAUTHENTICATED` | 401 |
| `FORBIDDEN` | 403 |
| `RATE_LIMITED` | 429（含 `code=9002`） |
| `NOT_FOUND` | 404 |
| `CLIENT_ERROR` | 客户端 IO 异常/断连/无响应（`httpStatus=0`） |
| `TIMEOUT` | 单请求 10s 超时（`httpStatus=0`） |
| `UPSTREAM_ERROR` | 5xx |
| `UNKNOWN` | 其余无法归类情况 |

### 1.5 `relay-events.jsonl` 字段（`reports/<runId>/relay-events.jsonl`）

一行一事件：

```json
{"runId":"...","caseId":"K07","round":1,"seq":3,"event":"upstreamSuccess","role":"A","scheduleId":123,"reservationId":456,"upstreamHttpStatus":200,"upstreamBusinessCode":200,"commitObserved":true,"latencyMs":18,"detail":null}
```

| 字段 | 说明 |
|---|---|
| `runId`, `caseId`, `round`, `seq` | 运行/场景/轮号；`seq` 为转发器进程内单调递增，每次 `arm()` 重置为 0，故同一轮内从 1 递增（`DropReply.java:46,128,348`） |
| `event` | 业务事件为 `upstreamSuccess` / `clientError` / `retry`；转发器自身异常另记内部 `relayError`（`caseId=null`、`round=0`，按 `runId` 归组，不当作三类业务事件；`DropReply.java:191-196`） |
| `role` | `A`/`B`/`Admin`；K07/K08 的 `arm()` 登记 token→role 映射（请求者 A），未知 token 记空串（不应出现；`DropReply.java:117,217`） |
| `scheduleId` | 匹配本次 `arm()` 的班次 |
| `reservationId` | K07 的 `upstreamSuccess` 必填；`retry`/透传可带响应 ID |
| `upstreamHttpStatus`, `upstreamBusinessCode` | K07 的 `upstreamSuccess` 为 `200/200`（实现按 HTTP 200 且 `reservationId` 可解析记事件，业务码固定记 200；判定按 200/200）；K08 无此事件 |
| `commitObserved` | K07 的 `upstreamSuccess` 必须为 `true` 才有效；`false` 表示断连前 ≤3s 内未能用新只读连接按 `(scheduleId, reservationId)` 读回该行并确认 `user_id == JWT sub`（此时不丢响应、原样返回上游响应、无 `clientError`，该轮无效）；K08 无此字段或为不适用 |
| `latencyMs` | 转发器观察到的耗时（仅作辅助，不替代客户端 `durationMs`） |
| `detail` | K07 `clientError` 为 `dropped-after-commit`；K08 为 `dropped-before-forward`；其余说明可留空 |

事件语义与轮次组合：

| 场景 | 必须出现的事件（按发生顺序） | 说明 |
|---|---|---|
| K07 | `upstreamSuccess(commitObserved=true)` → `clientError(dropped-after-commit)` → `retry` | `upstreamSuccess` 表示上游 200 且独立只读连接已按 `reservationId` 读回该行、`user_id` 为请求者；`clientError` 表示向客户端断连；`retry` 表示掉线后同一班次的下一透传请求到达 |
| K08 | `clientError(dropped-before-forward)` → `retry` | 没有 `upstreamSuccess`；后端无该请求 |

K07 一轮 = `upstreamSuccess(commitObserved=true) + clientError + retry`；K08 一轮 = `clientError + retry`（无 `upstreamSuccess`）。缺少任一必需事件、出现 `retry` 但无前置掉线、或 `upstreamSuccess.commitObserved != true`，该轮无效。若只有 `upstreamSuccess(commitObserved=false)`、无 `clientError` 且首请求返回了 200，说明丢响应未注入成功，该轮无效并保留原记录。`relay-events` 与 `attempts` 通过 `(runId, caseId, round, role, scheduleId)` 关联，报告需能相互引用。

## 2. K07：提交后丢响应，再由同一人重试

**目标**：首请求已经在服务端提交并扣座，但客户端没有收到 HTTP 响应；同一乘客显式重试时得到**与首次数据库记录相同的 `reservationId`**，数据库仍只有一条记录。

**前置**：新建“一座”班线+班次（`ticketCount=1, remaining=1`，无既有预订）；A 已登录（登录不写入 `attempts`）；基线 Q1/Q2 读回 `initialRemaining=1, baselineCount=0`；`arm(DROP_AFTER_COMMIT, scheduleId, dropCount=1)`。

```mermaid
sequenceDiagram
    autonumber
    participant H as 场景引擎
    participant A as 乘客A（role A）
    participant R as DropReply 转发器 127.0.0.1:18089
    participant S as 后端 API 127.0.0.1:18088
    participant DB as MySQL 只读对账 ro

    H->>DB: 基线 Q1/Q2 读回 initialRemaining=1, baselineCount=0
    H->>R: arm(DROP_AFTER_COMMIT, scheduleId, dropCount=1)
    H->>A: 发起 attempt=1 phase=initial via=relay
    A->>R: POST /api/bus-line/reserve（Bearer A, scheduleId）
    Note over A: 记 sentMonoMs；单请求 10s，无隐式重试
    R->>S: 原样转发一次（不重试）
    S->>DB: 事务：锁班次/班线行，remaining=0，INSERT reservation，COMMIT
    DB-->>S: 提交成功，reservationId=X
    S-->>R: HTTP 200 code=200 data.reservationId=X, remaining=0
    Note over R: 上游返回 HTTP 200 且 data.reservationId=X（上游业务码按 200 记）
    R->>DB: 新只读连接 findRow(scheduleId, reservationId=X)，核对 user_id==A 的 JWT sub（≤3s、25ms 轮询）
    DB-->>R: 读到行 id=X、schedule_id 匹配、user_id=A
    R-->>R: 记 relay 事件 upstreamSuccess（reservationId=X, commitObserved=true）
    alt commitObserved=true
        R-->>R: 记 relay 事件 clientError（detail=dropped-after-commit）
        R--xA: 不返回正文，SO_LINGER 强断（RST/close）
        A-->>H: 客户端异常：httpStatus=0, clientError=true, outcome=CLIENT_ERROR, allowClientError=true
        H->>H: 记 attempt=1，doneMonoMs=异常时刻；本轮尚未判定
        H->>DB: 新只读连接 snapshot() 读回：应恰好 1 行、id=X、schedule_id 匹配、user_id=A、remaining=0；读不到/归属不符 → 本轮无效
    else commitObserved=false（≤3s 未读到 X，或 user_id 不符）
        R-->>R: 记 upstreamSuccess（commitObserved=false），无 clientError
        R-->>A: 原样返回上游响应（未完成丢响应注入）
        A-->>H: 收到 HTTP 200；本轮无效（不得计为成功，也不得计为“已提交后丢响应”）
    end
    H->>A: 显式重试 attempt=2 phase=retry via=relay（仅一次，非隐式重试）
    A->>R: POST /api/bus-line/reserve（同一 scheduleId，Bearer A）
    R-->>R: 记 relay 事件 retry
    R->>S: 正常透传（dropCount 已用尽）
    S->>DB: 查既有预订（schedule_id,user_id），命中 X；不减座
    S-->>A: HTTP 200 code=200 data.reservationId=X, remaining=0
    A-->>H: doneMonoMs, businessCode=200, reservationId=X
    H->>DB: 新只读连接 Q1/Q2/Q3/Q4
    DB-->>H: finalRemaining=0, finalCount=1, rows=[X], distinctUsers=1
    Note over H: 判定：retry 响应 ID = X = 首次独立读回 ID；无第二行；其余不变量成立 → 本轮成功
```

**判定与失败分支**：

- 通过条件（全部成立）：
  1. `relay-events` 含 `upstreamSuccess`（`upstreamHttpStatus=200`、`upstreamBusinessCode=200`、`commitObserved=true`、`reservationId=X`）与 `clientError`（`detail="dropped-after-commit"`）；`commitObserved=true` 的断连前证据为“新只读连接 `findRow(scheduleId, X)` 读到该行且 `user_id == JWT sub`”；
  2. 首请求在客户端侧是无 HTTP 响应（`httpStatus=0`、`clientError=true`、`outcome=CLIENT_ERROR`），不是 200/400/500，也不是“空 200”；
  3. 掉线后用独立只读连接能读回恰好 1 行，`id=X`，`remaining` 已扣减；
  4. 显式 retry 到达转发器并记录 `retry`，返回 `HTTP 200 / code=200 / reservationId=X`；
  5. 最终 Q2 仍只有一行 `id=X`；`remaining = initialRemaining - 1`；Q4 为空。
- **不计通过**：首请求没有成功提交（无 `upstreamSuccess` 或 `commitObserved=false`）；独立读回失败、读不到 X 或 `user_id` 不符；首请求实际返回了 HTTP 响应（未断连，含 `commitObserved=false` 时原样透传上游响应）；retry 超时/429/5xx/得到不同 ID；最终出现第二行。以上任一条成立 → 本轮无效或失败，保留原记录与证据，按预登记补跑（默认最多 5 轮），不得覆盖为成功。
- 为什么两个 200 也可正确（K03 的 A 赢）与本场景不同：K07 首请求**没有**给客户端 200，只有 retry 返回 200；`X` 由独立读回确认，而不是由响应猜测。
- 相关边界：若首请求提交后、掉线前另一个乘客 B 抢到最后一座，B 应得到 400 售罄；K07 不要求 B 请求，但若附加探针，B 的 400 不能改变“A 已有一行”的事实。

## 3. K08：转发前中断，再重试

**目标**：首请求在到达后端之前就断连，后端零写入；同一乘客重试后恰好产生一条预订。

**前置**：新“一座”班次（`remaining=1`、无预订）；A 已登录；基线 `initialRemaining=1, baselineCount=0`；`arm(DROP_BEFORE_FORWARD, scheduleId, dropCount=1)`。

```mermaid
sequenceDiagram
    autonumber
    participant H as 场景引擎
    participant A as 乘客A（role A）
    participant R as DropReply 转发器 127.0.0.1:18089
    participant S as 后端 API 127.0.0.1:18088
    participant DB as MySQL 只读对账 ro

    H->>DB: 基线 Q1/Q2 读回 initialRemaining=1, baselineCount=0
    H->>R: arm(DROP_BEFORE_FORWARD, scheduleId, dropCount=1)
    H->>A: 发起 attempt=1 phase=initial via=relay
    A->>R: POST /api/bus-line/reserve（Bearer A, scheduleId）
    Note over A: 记 sentMonoMs；单请求 10s，无隐式重试
    R-->>R: 读到请求，记 relay 事件 clientError（detail=dropped-before-forward）
    Note over R,S: 不向上游 S 转发；S 无该请求
    R--xA: 直接断连（无 HTTP 响应）
    A-->>H: 客户端异常：httpStatus=0, clientError=true, outcome=CLIENT_ERROR, allowClientError=true
    H->>DB: 新只读连接 Q1/Q2/Q3
    DB-->>H: finalCount=0, rows=[], remaining 仍为 1
    Note over H: 零写入确认；若发现任何新行或 relay 有 upstreamSuccess → 本轮无效/失败
    H->>A: 显式重试 attempt=2 phase=retry via=relay（仅一次）
    A->>R: POST /api/bus-line/reserve（同一 scheduleId，Bearer A）
    R-->>R: 记 relay 事件 retry
    R->>S: 正常透传
    S->>DB: 事务：锁行，remaining=0，INSERT reservation，COMMIT
    DB-->>S: 提交成功，reservationId=Y
    S-->>A: HTTP 200 code=200 data.reservationId=Y, remaining=0
    A-->>H: doneMonoMs, businessCode=200, reservationId=Y
    H->>DB: 新只读连接 Q1/Q2/Q3/Q4
    DB-->>H: finalCount=1, rows=[Y], finalRemaining=0, distinctUsers=1
    Note over H: 判定：中断后零写入，重试后恰好一笔；retry ID = Y = DB 唯一行 ID → 本轮成功
```

**判定与失败分支**：

- 通过条件：
  1. `relay-events` 最先出现 `clientError(detail="dropped-before-forward")`，且**没有** `upstreamSuccess`；
  2. 首请求客户端侧 `httpStatus=0`、`clientError=true`、`outcome=CLIENT_ERROR`、`allowClientError=true`；
  3. 掉线后独立只读查询 `finalCount=0`、`remaining` 不变（仍为初始值）；后端未产生该请求的写入；
  4. retry 到达转发器并记录 `retry`，返回 `200/200` 且 `reservationId=Y`；
  5. 最终 Q2 恰好 1 行 `id=Y`，`remaining = initialRemaining - 1`，Q4 为空。
- **不计通过**：首请求被意外转发（出现 `upstreamSuccess` 或 DB 新增行）；首请求收到任何 HTTP 状态；掉线后 DB 行数/余座变化；retry 失败或得到不同 ID；最终超过 1 行。保留记录并补跑，不用重试成功覆盖首次异常。
- 与 K07 的本质区别：K07 断连前**已提交**（`upstreamSuccess` + 独立读回），K08 断连前**未发送**（无 `upstreamSuccess` + 零写入）。仅凭客户端都看到断连，无法区分两者；必须靠 relay 事件 + 独立只读对账区分。

## 4. K03：A、A、B 并发抢最后一座

**目标**：在同步屏障下，同一乘客 A 的两个独立请求与乘客 B 的一个请求并发抢 `remaining=1` 的班次；最终只有一个乘客占用座位，且响应模式与数据库状态一致。

**前置**：每轮新建班线+班次（`ticketCount=1, remaining=1`，无既有预订）；A、B 分别登录（不写入 `attempts`）；基线 Q1/Q2 读回 `initialRemaining=1, baselineCount=0`；三请求直连后端（`via=direct`），各自独立连接/线程；不经过 `DropReply`。

**有效轮次要求**：每轮 3 个 `initial` attempts（A1、A2、B）；全部完成且没有 429/超时/非预期断连/5xx；客户端观察到三请求时间窗口有公共重叠；DB 对账与唯一获胜者模式一致。目标 ≥30 个有效轮次；补跑上限 5 轮；失败与无效轮次全部保留。A1、A2 对应 `attempt=1/2`（`role=A`），B 为 `attempt=3`（`role=B`）。

```mermaid
sequenceDiagram
    autonumber
    participant H as 场景引擎
    participant A1 as A1 乘客A 请求1
    participant A2 as A2 乘客A 请求2
    participant B as B 乘客B
    participant S as 后端 API 127.0.0.1:18088
    participant DB as MySQL 只读对账 ro

    H->>DB: 基线 Q1/Q2 读回 initialRemaining=1, baselineCount=0
    H->>A1: 启动线程，屏障等待（最多 5s）
    H->>A2: 启动线程，屏障等待（最多 5s）
    H->>B: 启动线程，屏障等待（最多 5s）
    Note over A1,B: 三请求各自独立连接；屏障释放后各自记 sentMonoMs 并发出；单请求 10s，整轮 30s，无隐式重试
    par 屏障释放后同时发出（三请求并发）
        A1->>S: POST /api/bus-line/reserve（Bearer A, scheduleId）
        A2->>S: POST /api/bus-line/reserve（Bearer A, scheduleId）
        B->>S: POST /api/bus-line/reserve（Bearer B, scheduleId）
    end
    Note over S,DB: 后端按 schedule 行 FOR UPDATE 串行化：首个成功 INSERT 并 remaining=0；等待者获得锁后按最新已提交状态判定
    alt A 赢（A1 或 A2 先提交）
        S-->>A1: 200 code=200 reservationId=X, remaining=0
        S-->>A2: 200 code=200 reservationId=X, remaining=0（同人幂等，不减座）
        S-->>B: 400 code=400 该班次已无可预订座位
    else B 赢
        S-->>A1: 400 code=400 该班次已无可预订座位
        S-->>A2: 400 code=400 该班次已无可预订座位
        S-->>B: 200 code=200 reservationId=Y, remaining=0
    end
    A1-->>H: doneMonoMs + httpStatus/businessCode/remaining/reservationId
    A2-->>H: doneMonoMs + 结果
    B-->>H: doneMonoMs + 结果
    H->>H: 计算三窗口公共重叠 max(sent) < min(done)；未形成重叠 → 单列、不计入有效轮
    H->>DB: 新只读连接 Q1/Q2/Q3/Q4
    DB-->>H: finalRemaining=0, finalCount=1, distinctUsers=1, 唯一 reservationId=winnerID
    H->>H: 校验胜者模式、响应 ID、唯一行/唯一乘客、守恒；无效轮与失败轮单列并保留
```

**有效轮次与判定细节**：

1. **屏障 5s**：三个线程启动后各自到达屏障；全部就绪后同一时刻释放；超过 5s 未齐 → 置 `barrierTimedOut=true`，已就绪线程仍被放行发送，但本轮无效（不把已就绪请求当作并发成功；这些请求仍记入 attempts 并保留）。全部就绪时释放后各线程立即记 `sentMonoMs` 并发送；`attempt` 编号在结果汇总时按 role/请求归属固定，不依赖响应返回顺序。
2. **请求 10s / 整轮 30s**：单请求超时记 `TIMEOUT`；整轮超过 30s 记无效并收尾。**超时中止客户端不等于服务端未提交**；因此超时轮不能算售罄或成功，也不能用其 DB 状态直接证明“未提交”；新轮必须换新班次。
3. **客户端窗口重叠**：三请求的 `[sentMonoMs, doneMonoMs]` 必须存在公共交集，即 `max(sentMonoMs(A1), sentMonoMs(A2), sentMonoMs(B)) < min(doneMonoMs(A1), doneMonoMs(A2), doneMonoMs(B))`。`RaceClient` 仅在全部尝试正常完成（无失败/超时分类）时计算 `overlapped`；有失败或超时时本轮本就无效。只有满足该条件的轮次才计入“同步竞争有效轮”；未形成重叠的轮次单独列出并记录原因（本地调度/线程启动延迟等），不计入 30，也不能用更短的超时强行制造重叠。
4. **胜者与响应模式**（与 `docs/contract.md` 一致）：
   - A 赢：A1、A2 均为 `200/200` 且 `reservationId` 相同，为唯一获胜乘客；B 为 `400` 且 `message` 含 `已无可预订座位`。
   - B 赢：仅 B 为 `200/200`；A1、A2 均为 `400` 且 `message` 含 `已无可预订座位`。
   - 其他模式均为不变量违反或无效轮：同一乘客得到两个不同 ID、A/B 都 200、所有人 400（而初始余座为 1）、500、非售罄的 400、超时、429、连接错误。**500/429/超时/非预期断连不计为售罄或成功**；`SOLD_OUT` 必须同时满足 HTTP 400 与消息含 `已无可预订座位`。
5. **DB 对账**：结束后用新只读连接查询 Q1/Q2/Q3/Q4：`finalCount=1`、`distinctUsers=1`、Q4 为空、`finalRemaining=0`、守恒 `initialRemaining - 1 = finalRemaining`；Q2 唯一行的 `id` 等于获胜响应中的 `reservationId`，`user_id` 等于获胜角色，败者无对应行。响应 ID 必须存在于 Q2，不能只看 200 数量。
6. **计数与补跑**：报告分别统计预登记轮数、有效轮数（≥30 为达标）、不变量违反轮数、超时数、429 数、未形成重叠轮数；失败/无效轮全部保留，补跑是新的轮次，默认最多 5 轮（`QA_MAX_EXTRA_ROUNDS` 默认 5；代码允许配置 0..20，验收使用默认 5）；补跑成功不得覆盖原失败。若预登记+补跑用尽仍不足 30 个有效轮，按未达标报告，不伪造轮次。
7. **同人并发语义**：A 的两个请求都可能是“先到者”；A 赢时后到者走 `reservation != null` 分支，返回同一个 `X` 且不再减座；这不是“扣两次座”。B 赢时 A 的两个请求在拿到锁后都看到 `remaining=0`，均为售罄 400。判定不得假设“A1 一定先于 A2”。

## 5. 客户端窗口重叠 ≠ 数据库锁等待

### 5.1 重叠能证明什么、不能证明什么

- **能证明**：从客户端单调时钟看，三个请求处于同时在途状态（窗口有公共交集），本轮属于“同步发起的并发竞争”，而不是串行脚本碰巧得到同样结果。它是 K03 计入有效轮的必要条件。
- **不能证明**：
  - 请求到达服务端/数据库的先后与重叠程度（网络、线程调度、连接建立都会改变实际到达顺序）；
  - 服务端是否发生了 InnoDB 行锁等待、等待了多久、哪两个事务在等待（客户端只能看到总耗时）；
  - 没有重叠也不等于没有锁等待：客户端窗口错开仍可能在服务端排队；重叠也不等于一定有锁等待（可能一个请求很快返回 400）。
- 因此报告只能写“客户端窗口重叠/本轮有效”，**不得**写“已证明数据库锁等待”或把 `durationMs` 直接称作“锁等待时间”。`docs/contract.md` 中 `FOR UPDATE` 是源码层面的机制说明，不是运行时锁等待的证明。

### 5.2 若要主张锁等待，应如何取证

- MySQL 8 可观测点：`performance_schema.data_lock_waits`、`performance_schema.data_locks`、`information_schema.INNODB_TRX`（`trx_state='LOCK WAIT'`、`trx_wait_started`、`trx_query`）、`SHOW ENGINE INNODB STATUS`（TRANSACTIONS 段的 lock wait 信息）；需要采样/快照才能捕获，且采样本身有时序与开销。
- **当前 `ScenarioEngine` 未调用 `lockWaits()`**（K03 判定只依赖同步重叠、唯一获胜者、记录/响应一致与守恒，不依赖锁等待观测），因此 K03 报告按“未采样/未采集，不主张锁等待”记录，不输出锁等待数值。`LedgerReader.lockWaits()` 仅为可用的辅助读取方法，尝试读取 `SHOW GLOBAL STATUS` 的 `Innodb_row_lock_waits`、`Innodb_row_lock_current_waits`、`Innodb_row_lock_time_avg`；只读账号权限不足或查询失败时返回 `unavailable`，且它是**实例级聚合累计值**，无法归属到某一轮或某一事务，即使调用也只能作为辅助背景，不能证明本轮发生过锁等待。要主张本轮锁等待，需在并发期间对 `performance_schema`/`information_schema` 轮询采样并记录时点、事务与锁对象。未采样时写“未采集，不主张锁等待”，不要伪造 `lockWaitMs`。
- K03 的判定不依赖“必须观测到锁等待”；它依赖：同步重叠（有效轮）、唯一获胜者模式、唯一记录/唯一乘客、响应↔DB 一致、守恒。即使一次采样也没捕获到锁等待，只要上述不变量成立，K03 仍可通过；报告中把“并发有效”和“观测到锁等待”分开表述。

### 5.3 延时统计口径

- 报告如需给延时统计（计划 §5），只统计**明确分组的客户端 `durationMs`**：按故障组（无故障的 K03 / K07 掉线 / K08 断连）分列；每组写明样本量 `n`、统计对象（如全部 attempts 还是仅成功 attempts），不与生产吞吐或跨机数据混比。
- 中位数：升序排列；奇数取中间值，偶数取中间两数算术平均。P95：最近秩（nearest-rank）——升序第 `ceil(0.95 × n)` 个（1-based；`n=0` 时输出“无样本”而不输出 0）。
- 超时/429/断连样本不混入“成功延时”统计；如需展示，单列计数。客户端计时包含连接、排队、服务端处理、响应传输与客户端调度，不能把它全部归因于数据库或锁等待。
