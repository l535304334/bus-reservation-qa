# 班线预订契约与只读对账口径

> 适用对象：`jiangnan-travel/` 上游快照（`jiangnan-travel/jiangnan-travel/pom.xml`，HEAD `c5147934`，只读）中的城际班线模块。
> 本文所有源码行号均在本机快照上实际核对过；若上游更新，须以 `git diff`/重新核对结果修订本文件。SQL 的真实路径是 `jiangnan-travel/jiangnan-travel/src/main/resources/sql/`（`docs/env-notes.md` 与 `docs/interface.md` 中简写的 `<upstream>/sql/` 指同一目录）。
> 本文只描述被测系统的行为与测试侧口径，不改变上游实现；`reservation-qa` 的判分以本文和计划文档 §5 为准。

## 1. 接口与认证矩阵

| 接口 | 方法 | 认证/角色 | 说明 |
|---|---|---|---|
| `/api/bus-line/list` | GET | 公开 | 启用中的班线列表，可按 `startCity`/`endCity` 精确筛选 |
| `/api/bus-line/{id}` | GET | 公开（认携带 USER token） | 班线详情 + 启用中班次；仅 USER 能读到自己的 `reservationId` |
| `/api/bus-line/reserve` | POST | `ROLE_USER` | 免支付预订；同人同班次幂等返回原记录 |
| `/api/bus-line/purchase` | POST | `ROLE_USER` | 与 `/reserve` 完全同一处理方法（兼容别名） |
| `/api/bus-line/reservations` | GET | `ROLE_USER` | 本人最近预订历史（最多 100 条） |
| `/api/bus-line/plan` | POST | `ROLE_USER` | 只读推荐/规划，不锁座；不在本次判分范围 |
| `/api/user/login-password` | POST | 公开 | 乘客密码登录 |
| `/api/admin/login` | POST | 公开 | 管理员登录 |
| `/api/admin/**` | 多方法 | `ROLE_ADMIN` | 管理员接口；班线/班次见 §4.4 |

认证与授权有两层：`SecurityConfig` 的 URL 规则（`SecurityConfig.java:39-105`）与方法级 `@PreAuthorize`（`BusLineController.java:48-56`、`AdminManageController.java:22-27`）同时生效。`/api/bus-line/reservations` 在两个地方都要求 USER；`GET /api/bus-line/{id}` 在 URL 层放行，但控制器只在 `ROLE_USER` 时把 principal 当 `userId` 使用（`BusLineController.java:41-45`），因此管理员或匿名访问不会带出任何人的 `reservationId`。

依据：
- `jiangnan-travel/jiangnan-travel/src/main/java/com/jiangnan/travel/security/SecurityConfig.java:39-105`
- `jiangnan-travel/jiangnan-travel/src/main/java/com/jiangnan/travel/controller/BusLineController.java:32-64`
- `jiangnan-travel/jiangnan-travel/src/main/java/com/jiangnan/travel/controller/AdminManageController.java:22-27,225-296`

## 2. Result 结构、HTTP 状态与业务码

统一响应体（`common/Result.java:10-34`）：

```json
{ "code": 200, "message": "操作成功", "data": { } }
```

- 成功：`code=200`、`message="操作成功"`、`data` 为业务对象（部分写接口为 `null`）。
- 失败：`code` 为业务码，`message` 为可读原因，`data` 为 `null` 或被省略。
- `spring.jackson.default-property-inclusion: non_null`（`application.yml:40-43`），所以空 `data` 字段通常不出现；`SecurityConfig` 的 401/403 由独立 `ObjectMapper` 写出（`SecurityConfig.java:121-138`），可能显式带 `"data":null`。测试不要依赖空字段一定出现。
- 业务码到 HTTP 状态的映射在 `GlobalExceptionHandler.toHttpStatus`（`GlobalExceptionHandler.java:22-27`）：
  - `400..599` 原样作为 HTTP 状态；
  - `4000..4999`（风控）→ HTTP 403；
  - `>=9000`（系统/限流）→ HTTP 429；
  - 其余（如 `1001`、`1004`、`5001`、`6001`）→ 默认 HTTP 400，`body.code` 保留原业务码。

班线场景常见结果：

| 场景 | HTTP | `body.code` | `body.message`（源码原文） | 依据 |
|---|---|---|---|---|
| 预订成功 | 200 | 200 | `操作成功` | `BusLineServiceImpl.java:120-128` |
| 请求体缺 `scheduleId`、为 null/≤0 | 400 | 400 | `班次编号无效` | `BusLineController.java:58-62` |
| 请求体不是合法 JSON/类型不符 | 400 | 400 | `请求体格式错误` / 校验错误 | `GlobalExceptionHandler.java:79-99` |
| 班次不存在 | 404 | 404 | `班次不存在` | `BusLineServiceImpl.java:96-97` |
| 班线/班次已停运（且无既有预订） | 404 | 404 | `班次不可预订` | `BusLineServiceImpl.java:101-105` |
| 余座 ≤ 0（无既有预订） | 400 | 400 | `该班次已无可预订座位` | `BusLineServiceImpl.java:106-108` |
| 班线不存在 | 404 | 404 | `班线不存在` | `BusLineServiceImpl.java:55-57` |
| 已有预订时改班线名/起终点 | 400 | 400 | `已有预订的班线不可改名或更换起终点` | `BusLineServiceImpl.java:150-155` |
| 已有预订时改班次时刻 | 400 | 400 | `已有预订的班次不可修改时刻` | `BusLineServiceImpl.java:186-190` |
| 总票数小于已占座 | 400 | 400 | `座位总量不可小于已占用座位` | `BusLineServiceImpl.java:191-193` |
| 无 token / token 无效/过期 | 401 | 401 | `未登录或登录已过期` | `SecurityConfig.java:120-128` |
| 角色不符（如 USER 访问管理端） | 403 | 403 | `无权限访问` | `SecurityConfig.java:130-138`、`GlobalExceptionHandler.java:65-70` |
| 被安全链直接拒绝 | 403 | 403 | `无权限访问` | 同上（两者都写 403/403） |
| IP 限流或登录失败次数超限 | 429 | 9002 | `请求过于频繁，请稍后重试` | `RateLimitConfig.java:56-62`、`LoginAttemptLimiter.java:21-25`、`ErrorCode.java:56` |
| 未捕获异常 | 500 | 500 | `服务器内部错误` | `GlobalExceptionHandler.java:114-120` |
| 路由不存在 | 404 | 404 | `资源不存在` | `GlobalExceptionHandler.java:108-112` |
| 方法不允许 | 405 | 405 | `不支持的请求方法: ...` | `GlobalExceptionHandler.java:101-106` |
| 服务不可用（风控之外的业务码 503） | 503 | 503 | `服务暂不可用，请稍后重试` | `ErrorCode.java:12`、`toHttpStatus` |

关键判分口径：
- **429 不是 400**，业务码是 `9002` 而非 `429`；**401/403 的 `body.code` 与 HTTP 状态一致**。
- **404 不等于售罄**：停运走 404 `班次不可预订`；售罄走 400 `该班次已无可预订座位`。只看到 400 时还要核对 `message` 才可归类为“售罄”。
- 500 是未捕获异常（例如唯一键冲突未被行锁序列化而直接抛出，或数据库/通知写入失败）；**500 不得计为售罄或成功**。
- 登录接口另有：未知手机号 `HTTP 400 / code 1001 / 用户不存在`；密码错误 `HTTP 401 / code 401 / 用户名或密码错误`；账号禁用 `HTTP 400 / code 1004`；风控冻结 `HTTP 403 / code 4003`；管理员未知用户名或密码错误均为 `HTTP 401 / code 401`（`UserServiceImpl.java:125-140`、`AdminServiceImpl.java:38-45`、`GlobalExceptionHandler.java:22-27`）。

## 3. 乘客侧接口

### 3.1 `POST /api/bus-line/reserve` 与 `POST /api/bus-line/purchase`

- 请求：`Content-Type: application/json`，body 必须含数值型 `scheduleId`（示例 `{"scheduleId": 123}`）。两个路径映射到同一个 `reserve` 方法（`BusLineController.java:55-64`），语义完全一致。
- 认证：`Authorization: Bearer <USER JWT>`；无 token 为 401（`SecurityConfig.java:61`），管理员/司机 token 为 403。
- 响应 `data` 为 `BusLineVO.ScheduleVO`（`BusLineVO.java:57-78`）：

```json
{
  "id": 123,
  "departTime": "08:00",
  "arriveTime": "09:00",
  "ticketCount": 1,
  "remaining": 0,
  "reservationId": 456,
  "status": 1
}
```

  `id` 即 `scheduleId`；`reservationId` 即 `t_bus_reservation.id`。

服务端事务（`BusLineServiceImpl.reserve`，`BusLineServiceImpl.java:93-129`，`@Transactional(rollbackFor = Exception.class)`）：
1. `SELECT ... FROM t_bus_schedule WHERE id=? FOR UPDATE`（`BusScheduleMapper.java:12-14`），不存在 → 404。
2. 对 `t_bus_line` 按 `line_id` 加 `FOR UPDATE`（`BusLineMapper.java:12-14`；`BusLineServiceImpl.java:98`）。
3. 按 `(schedule_id, user_id)` 查询是否已有预订（普通一致性读，`BusLineServiceImpl.java:99-100`）。
4. **没有既有预订**时：要求班线存在且 `line.status=1`、`schedule.status=1`，否则 404 `班次不可预订`；要求 `remaining != null && remaining > 0`，否则 400 `该班次已无可预订座位`；随后 `remaining = remaining - 1` 并更新、插入 `t_bus_reservation`、写一条 `BUS_RESERVED` 通知（同事务）（`BusLineServiceImpl.java:101-119`）。
5. **已有预订**时：跳过状态与余座检查，直接返回既有记录（`BusLineServiceImpl.java:101,120-128`）。因此同一个人对同一班次的重复请求，即使班次已售罄或已停运，也会得到 200 和原 `reservationId`（`status`/`remaining` 为当前值）；这是幂等语义，不是重复占座。
6. 并发时由班次行锁串行化，`uq_reservation_schedule_user` 唯一键兜底（`init.sql:478-485`）；正常路径不应出现唯一键 500。行锁释放后，等待方的一致性读看到已提交数据，从而“同人第二次请求返回同一 ID”或“另一人看到售罄”。

判定表（`reservationId` 仅对“有既有记录”或“本次新插入”的请求出现）：

| 请求场景 | 结果 |
|---|---|
| 首次有效请求，班次启用且有座 | 200，`remaining` 减 1，`reservationId` 为新记录 |
| 同一用户再次请求（已在 `t_bus_reservation`） | 200，同一 `reservationId`，不再减座；不检查班次是否停运/售罄 |
| 另一用户请求，剩余 0 或已被他人占完 | 400，`该班次已无可预订座位`（不得算成功） |
| 另一用户请求，班次停运但仍有剩座 | 404 `班次不可预订`（不是售罄） |
| 班次不存在 | 404 `班次不存在` |
| 未登录或 token 失效 | 401，不写库 |
| 非 USER 角色 | 403，不写库 |
| 限流 | 429 `code=9002`，不写库（拦截发生在控制器之前） |

补充：请求体若缺少 `scheduleId` 或值 ≤0，仍先经过安全链，再在控制器抛 400（`BusLineController.java:61-62`），所以已登录请求也可能因参数失败得到 400；这类 400 不是售罄。

### 3.2 `GET /api/bus-line/list`

- 公开；查询参数 `startCity`、`endCity` 可选，空串不参与筛选（`BusLineServiceImpl.java:41-46`）。
- 只返回 `t_bus_line.status=1`，按 `id` 升序（`BusLineServiceImpl.java:37-39`）；返回列表元素为 `BusLineVO` 但不含 `schedules`（`BusLineServiceImpl.java:48-50,214-232`），字段：`id,lineName,startCity,endCity,busType,busTypeName,duration,price,distance,status`。
- 筛选是等值匹配，不是模糊搜索。

### 3.3 `GET /api/bus-line/{id}`

- 公开；`id` 为班线 ID。班线不存在或 `line.status=0` → 404 `班线不存在`（`BusLineServiceImpl.java:55-58`）；即**班线停运后详情直接 404**。
- 详情中的 `schedules` 只包含该班线下 `status=1` 的班次，按 `departTime` 升序（`BusLineServiceImpl.java:60-64`）；**停运班次不会出现在详情里**。
- 每项 `ScheduleVO` 字段：`id, departTime, arriveTime, ticketCount, remaining, reservationId, status`（`BusLineVO.java:57-78`）。
- `reservationId`：仅当请求者是 `ROLE_USER` 且该班次存在属于他的预订时才有值；匿名、管理员、司机均不带（`BusLineController.java:41-45`、`BusLineServiceImpl.java:66-70`）。不会泄露他人的预订 ID。
- `departTime`/`arriveTime` 在详情中是 `LocalTime.toString()` 生成的字符串（`BusLineServiceImpl.java:75-76`），整点/整分通常显示为 `"08:00"`（省略秒）；下方历史接口的 `departTime` 是 `LocalTime` 直接 JSON 序列化，显示为 `"08:00:00"`。断言时不要硬编码二者完全相同的字符串，用 `^08:00` 或解析为 `LocalTime` 比较。
- 查询参数类型错误（如 `/api/bus-line/abc`）→ 400 `请求参数类型错误: id`。

### 3.4 `GET /api/bus-line/reservations`

- 必须 `ROLE_USER`（无 token 401，非 USER 403）。
- 返回当前用户最近的预订历史，最多 100 条（`BusReservationMapper.java:22-32` 的 `ORDER BY r.id DESC LIMIT 100`）。
- 查询为 `t_bus_reservation JOIN t_bus_schedule JOIN t_bus_line`，仅按 `r.user_id` 过滤；元素字段（`BusLineVO.java:80-81`）：
  `reservationId, scheduleId, lineName, departTime, arriveTime, status`。
- `status` 是计算值：仅当 `s.status=1 AND l.status=1` 时为 1，否则为 0（`BusReservationMapper.java:25`）。**停运班次或停运班线的历史记录仍然返回，`status=0`，`departTime` 保持原值**；停运不删除记录，也不恢复余座。
- 这是 K10“停运后查历史”的正确接口；**不要用 `GET /api/bus-line/{id}` 验证 K10**（详情会 404 或隐藏停运班次）。同时 K10 应断言另一乘客的 `/reservations` 中不含该 `reservationId`。
- 历史接口的 `departTime` 形如 `"08:00:00"`（JSON 序列化 `LocalTime`），与详情中的 `"08:00"` 可能需要不同断言。

## 4. 登录、JWT 与管理员班线/班次接口

### 4.1 `POST /api/user/login-password`

- 请求：`{"phone":"...","password":"..."}`；`phone` `@NotBlank` + `@Pattern("^1[3-9]\\d{9}$")`，`password` `@NotBlank`（`PasswordLoginRequest.java:12-19`）。
- 成功：HTTP 200，`Result<LoginVO>`，`data.token` 为 JWT；同时有 `userId,phone,nickname,avatar` 等（`LoginVO.java:14-28`、`UserServiceImpl.java:147-154`）。**不要带 `X-Jiangnan-Role` 请求头**：带该头时登录会改为下发 `jn_user` Cookie 并把 `token` 置空（`BrowserSession.java:65-80`），Bearer 流程会拿不到 token。
- 校验失败：400/400。未知手机号：400/1001；密码错误：401/401；连续失败保护见 §7.2。
- 返回的 token 仅用于 `Authorization: Bearer <token>`；不要写入日志、报告、异常栈。

### 4.2 `POST /api/admin/login`

- 请求：`{"username":"...","password":"..."}`，两者 `@NotBlank`（`AdminLoginRequest.java:11-18`）。
- 成功：HTTP 200，`data.token` 为 ADMIN JWT；`data.phone` 为管理员用户名（`AdminServiceImpl.java:48-51`）。同样不要带 `X-Jiangnan-Role`。
- 管理员不存在/已禁用：401/401；密码错误：401/401 `用户名或密码错误`（`AdminServiceImpl.java:38-45`）。管理员登录也走登录失败限流（§7.2）。

### 4.3 JWT 结构、校验与角色

- 载荷（`JwtUtil.java:26-37`）：`sub` = 用户/管理员数字 ID；`role` = `USER` / `ADMIN` / `DRIVER`；`phone`（管理员为用户名）；`jti` = UUID；`iat`；`exp`。
- 签名：`Keys.hmacShaKeyFor(secret.getBytes(UTF_8))`，即 HMAC-SHA 家族，算法由密钥长度决定；`JWT_SECRET` 必须 ≥32 字节（`JwtUtil.java:22-24`、`application.yml:72-74`）。
- 有效期：`jwt.expiration=86400000` ms，即 24 小时（`application.yml:72-74`）。
- 提取：只接受 `Authorization: Bearer ` 前缀（区分大小写），否则视为无 token（`JwtAuthFilter.java:63-69`）；JWT 解析/黑名单/账号状态任一失败都会按匿名处理（`JwtAuthFilter.java:38-58`），最终由入口点返回 401。
- 角色：仅取 JWT 的 `role` claim 并加 `ROLE_` 前缀（`JwtAuthFilter.java:43-51`）；不是查数据库角色。用户 token 访问 `/api/admin/**` 或管理员 token 访问 `/api/user/**` 均 403。
- 本工程只走 Bearer；Cookie/`X-Jiangnan-Role` 浏览器会话机制存在但不作为判分入口。

### 4.4 管理员班线/班次接口（`/api/admin`，均需 ADMIN）

控制器位置：`AdminManageController.java:225-296`；类级别 `@PreAuthorize("hasRole('ADMIN')")`（`AdminManageController.java:22-27`）。请求/响应失败码同 §2。

| 接口 | 请求 | 行为与响应 |
|---|---|---|
| `GET /api/admin/bus-lines?page=1&size=20` | 可选 `page>=1`、`size` | 分页返回全部班线（含停运），按 `createTime` 倒序（`BusLineServiceImpl.java:132-137`） |
| `POST /api/admin/bus-lines/create` | `BusLineSaveRequest`（`BusLineSaveRequest.java:15-42`）：`startCity/endCity/lineName` 非空、`price>0`；`busType/duration/distance/status` 可选 | 插入班线；成功为 `Result.ok("创建成功")`，`data` 为空（`AdminManageController.java:233-240`、`BusLineServiceImpl.java:140-143`）。`duration` 未传时数据库 `NOT NULL` 可能触发 500，创建时务必带上 |
| `PUT /api/admin/bus-lines/{id}` | 同上 | 若 `lineName/startCity/endCity` 任一改变且该班线任一时刻存在预订 → 400 `已有预订的班线不可改名或更换起终点`；否则更新（`BusLineServiceImpl.java:146-157`）。不存在 → 404 |
| `DELETE /api/admin/bus-lines/{id}` | 无 | 软停运 `status=0`（“已停运”）；不删班次或预订（`BusLineServiceImpl.java:160-166`） |
| `GET /api/admin/bus/schedules?lineId=` | `lineId` 必填 | 返回该班线全部班次（含停运），按 `departTime` 升序；班线不存在 → 404（`BusLineServiceImpl.java:169-173`） |
| `POST /api/admin/bus/schedules` | `BusScheduleRequest`（`BusScheduleRequest.java:9-15`）：`lineId>=1`、`departTime/arriveTime` 非空、`ticketCount` 1..200、`status` 0..1 | 新建班次并置 `remaining=ticketCount`（`BusLineServiceImpl.java:182-201`）；`data` 为 `BusSchedule` |
| `PUT /api/admin/bus/schedules/{id}` | 同上 | 已占座 `occupied=ticketCount-remaining`；`occupied>0` 且 `departTime`/`arriveTime` 改变 → 400 `已有预订的班次不可修改时刻`；`ticketCount<occupied` → 400；否则 `remaining=ticketCount-occupied`（`BusLineServiceImpl.java:186-201`）。`lineId` 与班次不符/不存在 → 404 |
| `DELETE /api/admin/bus/schedules/{id}` | 无 | 软停运 `status=0`，保留预订与 `remaining`（`BusLineServiceImpl.java:206-212`）；成功 `Result.ok()`，`data` 为空 |

管理员停运班次后：已有预订者再次调用 `/reserve` 仍得到 200 原记录（`status=0`）；其他用户得到 404 `班次不可预订`；历史 `/reservations` 保留且 `status=0`。K10 的 `DELETE /api/admin/bus/schedules/{id}` 计入 `attempts`（`role="Admin"`）。

## 5. 有效记录、有效预订与余座来源

### 5.1 有效记录条件

- `t_bus_reservation` 是“某乘客在某班次有一笔预订”的唯一事实来源；表只有 `(id, schedule_id, user_id, create_time)`，**没有状态、支付、取消、改签、软删列**（`init.sql:478-485`、`migration_order_consistency.sql:45-52`、`BusReservation.java:8-15`）。
- 一条记录有效 ⇔ 该行真实存在于 `t_bus_reservation`，且 `schedule_id` 匹配被核对班次、`user_id` 匹配对应测试乘客。停运（`s.status=0`/`l.status=0`）不删除记录、不改变其有效性；历史接口的 `status=0` 只是当前可售状态的投影，不表示记录作废。
- “响应中的 `reservationId` 有效”必须同时满足：它是 `t_bus_reservation.id` 中真实存在的一行，且该行 `schedule_id` 等于请求班次、`user_id` 等于请求者；不能只看 HTTP 200 或只看响应 JSON。
- “已提交”指该行能被一条**新的只读连接**读到：`LedgerReader.snapshot()` 使用 `READ ONLY` 一致性快照，`countRows()`/`findRow()` 使用新连接自动提交。K07 中转发器断连前的提交确认由新只读连接按上游返回的 `reservationId` 读回该行（`findRow(scheduleId, reservationId)`），核对 `id` 且 `user_id` 等于请求 JWT 的 `sub`（≤3s 轮询）；掉线后的判定再用 `snapshot()` 读回行并核对 `id`、`schedule_id`、`user_id`。后端 200 与独立精确读回同时成立才作为 K07 首请求已提交的证据；若只拿到 200 但 3s 内读不到或归属不符，`commitObserved=false`、转发器原样返回上游响应、该轮不可判通过。
- 预订本无“有效/无效”的取消场景；不要把“没有响应”当作“没有记录”（K07），也不要把“有 200 响应”当作“新增记录”（同人重试返回旧记录；应比较数据库行数与 ID）。

### 5.2 余座来源

- 余座唯一持久来源：`t_bus_schedule.remaining`（`init.sql:465-476`）；没有独立座位表，也没有缓存该字段（`BusLineServiceImpl` 无缓存注解，`dashboard` 缓存与班线无关）。
- 写入路径：
  - 新建班次：`remaining = ticketCount`（`BusLineServiceImpl.java:198`；夹具插入时直接给定 `ticketCount=1, remaining=1`，`ReadinessFixturesTest.java:92-99`）。
  - 预订成功：在同一事务中 `remaining = remaining - 1`（`BusLineServiceImpl.java:109-115`）。
  - 管理员改班次：`remaining = ticketCount - (旧ticketCount - 旧remaining)`（`BusLineServiceImpl.java:186,198`）。
  - 停运班线/班次、改班线、同人重试：**不修改剩余座位**（`BusLineServiceImpl.java:120-128,160-166,206-212`）。
- 读取路径：详情 `schedules[].remaining`（`BusLineServiceImpl.java:77-78`）；预订响应 `remaining`（`BusLineServiceImpl.java:120-128`）；`/list` 不含 `remaining`。
- 由此，对“夹具刚创建、无其他写入”的新班次：`初始 remaining - 新增有效记录数 = 最终 remaining`。`remaining` 并非读到即由预订行实时聚合；核对时必须同时读 `remaining` 与“预订行集合”，不能假定数据库会自动修复二者不一致。

### 5.3 只读对账要回答的问题

- 该班次 `t_bus_reservation` 总行数、去重 `user_id` 数、每乘客行数（是否出现同人重复行）。
- 每行的 `id`/`schedule_id`/`user_id`/`create_time`，以及 winner/loser 的归属。
- 班次的 `ticket_count`、`remaining`、`status`，以及班线 `status`。
- 响应中的 `reservationId`、`remaining`、`status` 是否与数据库一致；K03/K07/K08 的“唯一获胜者/唯一记录”是否成立。
- K10 的“停运后状态 0、原发车时间保留、他人不可见”；K11 的四类错误快照由判定器拒绝。

## 6. 表结构与索引（MySQL 8，InnoDB，utf8mb4）

定义在 `jiangnan-travel/jiangnan-travel/src/main/resources/sql/init.sql:446-485`；`migration_order_consistency.sql:45-52` 再次 `CREATE TABLE IF NOT EXISTS`，确保增量库也有该表。

### 6.1 `t_bus_line`（班线）

| 列 | 类型 | 约束/默认 |
|---|---|---|
| `id` | BIGINT | PK, AUTO_INCREMENT |
| `line_name` | VARCHAR(100) | NOT NULL |
| `start_city` | VARCHAR(30) | NOT NULL |
| `end_city` | VARCHAR(30) | NOT NULL |
| `bus_type` | VARCHAR(20) | DEFAULT `'regular'` |
| `duration` | INT | NOT NULL |
| `price` | DECIMAL(10,2) | NOT NULL |
| `distance` | INT | DEFAULT 0 |
| `status` | TINYINT | DEFAULT 1（1 启用，0 停运） |
| `create_time` | DATETIME | DEFAULT CURRENT_TIMESTAMP |

索引：`PRIMARY KEY(id)`、`INDEX idx_cities(start_city,end_city)`（`init.sql:448-460`）。无 `deleted` 列。

### 6.2 `t_bus_schedule`（班次）

| 列 | 类型 | 约束/默认 |
|---|---|---|
| `id` | BIGINT | PK, AUTO_INCREMENT |
| `line_id` | BIGINT | NOT NULL |
| `depart_time` | TIME | NOT NULL |
| `arrive_time` | TIME | NOT NULL |
| `ticket_count` | INT | DEFAULT 45 |
| `remaining` | INT | DEFAULT 45 |
| `status` | TINYINT | DEFAULT 1（1 运营，0 停运） |
| `create_time` | DATETIME | DEFAULT CURRENT_TIMESTAMP |

索引/约束：`PRIMARY KEY(id)`、`INDEX idx_line(line_id)`、`CONSTRAINT fk_bus_line FOREIGN KEY (line_id) REFERENCES t_bus_line(id)`（`init.sql:465-476`）。无 `depart_time`/`status`/`remaining` 索引；无 `deleted` 列。

### 6.3 `t_bus_reservation`（预订记录）

| 列 | 类型 | 约束/默认 |
|---|---|---|
| `id` | BIGINT | PK, AUTO_INCREMENT |
| `schedule_id` | BIGINT | NOT NULL |
| `user_id` | BIGINT | NOT NULL |
| `create_time` | DATETIME | NOT NULL DEFAULT CURRENT_TIMESTAMP |

索引：
- `UNIQUE INDEX uq_reservation_schedule_user(schedule_id, user_id)`（`init.sql:483`、`migration_order_consistency.sql:50`）
- `INDEX idx_reservation_user(user_id, create_time)`（`init.sql:484`、`migration_order_consistency.sql:51`）

没有外键、没有 `status`/`update_time`/`deleted` 列、没有 `schedule_id` 单列普通索引之外的其他二级索引。注意：唯一键列序是 `(schedule_id, user_id)`，因此按 `schedule_id` 查总行数、按用户分组、按 `(schedule_id,user_id)` 查单条都能用该索引；按 `user_id` 查历史用 `idx_reservation_user`。

## 7. 限流、登录失败保护与鉴权细节

### 7.1 IP 限流

- 拦截器注册在 `/api/**`（排除 Swagger 等），`RateLimitConfig.java:27-32`；计数在 `HandlerInterceptor.preHandle`（`RateLimitConfig.java:50-64`），位于 Spring Security 过滤器链之后、控制器之前。
- 键：`rate:limit:` + 客户端 IP，默认取 `request.getRemoteAddr()`；仅当 `jiangnan-security.trust-reverse-proxy=true` 时才使用 `X-Real-IP`（`RateLimitConfig.java:22-23,67-70`、`application.yml:107-108`）。本工程直接以回环访问，所有经同一入口的请求共用 `rate:limit:127.0.0.1`。
- 窗口：固定 60 秒；首次 `INCR` 返回 1 时设置 `EXPIRE 60`，后续请求不再续期，计数 `> limit` 即抛 `RATE_LIMIT`（`RateLimitConfig.java:37-38,56-62`）。因此窗口从该键的第一个请求开始算，不是滑动窗口。
- 阈值：默认 60 次/分钟（`RateLimitConfig.java:24-25`）；启动参数 `--jiangnan-security.requests-per-minute=600`（`docs/env-notes.md:39`、`docs/interface.md:46`）使验收实例为 600 次/分钟。
- 实测（`fix02` `probe` 套件，2026-12-28 23:22）：连续 700 次 `GET /api/bus-line/list`，前 600 次 200、第 601–700 次 429/`9002`（100 次拒绝、0 次其他响应），清键后恢复 200；详见 `reports\fix02-probe\probe.json`。
- 超限响应：HTTP 429，`body={code:9002,message:"请求过于频繁，请稍后重试"}`。被 Security 直接拒绝的 401/403 不进入 Handler 拦截器，因此不计入 IP 计数；进入控制器的成功与业务失败请求（含 400/404）都计数。
- 清键命令（仅用于 K12 前后或排障）：`redis-cli -h 127.0.0.1 -p 16389 del rate:limit:127.0.0.1`（`docs/env-notes.md:31`）。

### 7.2 登录失败保护（与 IP 限流独立）

- `LoginAttemptLimiter`：`MAX_ATTEMPTS=5`，失败计数 TTL 900 秒（`LoginAttemptLimiter.java:15-18`）；`check()` 发现计数 ≥5 即抛 `RATE_LIMIT` → HTTP 429 / `code=9002`（`LoginAttemptLimiter.java:21-25`）。
- 用户 key：`login:attempt:<phone>`（`UserServiceImpl.java:44,122`）；管理员 key：`login:admin:<id>` 或 `login:admin:unknown:<username小写>`（`AdminServiceImpl.java:29,35-36`）。
- 失败时 `INCR` 并首次置 900 秒 TTL；成功时 `DEL` 清除（`LoginAttemptLimiter.java:28-34`）。未知手机号的失败会计数；用户禁用（1004）与风控冻结（4003）在密码检查前抛出，不增加失败计数（`UserServiceImpl.java:127-140`）。
- 判定影响：大量负向登录用例可能触发 429；测试账号应使用有效密码，K12 限流场景应明确区分 IP 限流与登录失败限流，不要用连续错误密码“碰”出 429。

### 7.3 鉴权边界小结

- `401`：无/坏/过期 token；登录密码错误；登录失败次数超限是 429 而非 401。
- `403`：角色不符（安全链或方法级 `AccessDeniedException`）、风控业务码 4xxx、浏览器 Origin 校验失败。
- 公开接口：`/api/bus-line/list`、`/api/bus-line/{id}`、`/api/user/login-password`、`/api/admin/login` 等（`SecurityConfig.java:42-62`）。
- 管理端：`/api/admin/**` 全部 ADMIN；登录路径例外放行（`SecurityConfig.java:48,72`）。

## 8. 只读对账 SQL 口径与 EXPLAIN 说明

### 8.1 连接与事务规则

- 使用独立只读账号（`QA_READONLY_DB_*`，`docs/interface.md:81`）和新连接；**不要复用应用连接或夹具写连接**。
- `LedgerReader.snapshot()` 每次新建只读连接：`SET TRANSACTION ISOLATION LEVEL REPEATABLE READ` → `START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY` → 同一事务内读 Q1（班次+班线）与 Q2（该班次预订行）→ `COMMIT`，随后关闭连接；`countRows()`/`countRowsForUser()`/`findRow()` 每次新建连接自动提交。判定/复核均重新开连接，不在长事务里沿用旧一致性读视图（REPEATABLE READ 下会看不到后续提交）。K07 断连前的提交确认由 `DropReply` 用新只读连接按 `(scheduleId, reservationId)` 读回并核对 `user_id == JWT sub`；掉线后的 ID/归属核对再由 `snapshot()` 全局复核。
- 全部业务 SQL 参数化（`?` 绑定 `scheduleId`/`lineId`/`userId`），禁止拼接用户输入；读失败必须抛出并阻断判定（`LedgerReadException`，失败码 `K12_LEDGER_READ_FAILED`），不得把空结果当成“0 条”。`writeExplain` 生成的审计文件为便于人工阅读使用数值字面量，仅拼接内部生成的 `long` 型 ID，不接收任何用户文本。
- 查询目标表：`t_bus_reservation`、`t_bus_schedule`、`t_bus_line`；不扫描 `t_order`/支付/优惠券等无关表。

### 8.2 参数化查询集合（按需使用）

设目标 `scheduleId = ?`、对应 `lineId = ?`。实现对应关系：`snapshot()` 执行 Q1 的 JOIN 版本与 Q2（三列）；`writeExplain` 输出“班次+班线 JOIN、Q2 行、按 `user_id = ?` 计数、`COUNT(*)/COUNT(DISTINCT)`、班次行”5 条查询的 EXPLAIN 与三张表的 `SHOW INDEX`；Q3–Q7 为口径与补充核对，可按需执行。

```sql
-- Q1 班次与初始/最终余座（决定基线、余座与状态）
SELECT id, line_id, ticket_count, remaining, status
FROM t_bus_schedule
WHERE id = ?;

-- Q1（snapshot 实现版本：一次读出班次与班线状态/名称）
SELECT s.id, s.line_id, s.ticket_count, s.remaining, s.status,
       s.depart_time, s.arrive_time,
       l.status AS line_status, l.line_name, l.start_city, l.end_city
FROM t_bus_schedule s
JOIN t_bus_line l ON l.id = s.line_id
WHERE s.id = ?;

-- Q2 该班次全部有效预订（行=有效记录；按 user_id 排序与 uq_reservation_schedule_user 一致，避免 filesort）
-- 实现说明：snapshot() 在 Java 内再按 id 升序排序后输出 ledger.csv/report.json（LedgerReader.java:60-84）
SELECT id, schedule_id, user_id, create_time
FROM t_bus_reservation
WHERE schedule_id = ?
ORDER BY user_id;

-- Q3 总行数与不同乘客数（用于守恒/唯一性）
SELECT COUNT(*) AS total_rows, COUNT(DISTINCT user_id) AS distinct_users
FROM t_bus_reservation
WHERE schedule_id = ?;

-- Q4 每乘客行数（检查同人重复；正常应全部为 1）
SELECT user_id, COUNT(*) AS cnt
FROM t_bus_reservation
WHERE schedule_id = ?
GROUP BY user_id
HAVING cnt > 1;

-- Q5 按响应 reservationId 反查归属（响应 ID 交叉验证）
SELECT id, schedule_id, user_id
FROM t_bus_reservation
WHERE id = ?;

-- Q6 班线状态（K10/停运态）
SELECT id, status
FROM t_bus_line
WHERE id = ?;

-- Q7 历史接口同口径（可选：验证本人 ≤100 条、归属与 status 语义）
SELECT r.id AS reservationId, r.schedule_id, r.user_id,
       CASE WHEN s.status = 1 AND l.status = 1 THEN 1 ELSE 0 END AS status
FROM t_bus_reservation r
JOIN t_bus_schedule s ON s.id = r.schedule_id
JOIN t_bus_line l ON l.id = s.line_id
WHERE r.user_id = ?
ORDER BY r.id DESC
LIMIT 100;
```

`Q3`/`Q4` 可合并或分别执行；`Q7` 用于解释历史接口，不替代 Q2 的全量对账。若需同时确认响应中 `remaining` 的来源，用 Q1 与 Q2 组合，而不是相信响应 JSON。

### 8.3 守恒与判定公式

对每轮（轮开始前已读回初始值）：

```text
baselineCount   = 轮开始前 Q3.total_rows（新夹具班次应为 0）
initialRemaining = 轮开始前 Q1.remaining
finalCount      = 轮结束后 Q3.total_rows
finalRemaining  = 轮结束后 Q1.remaining
新增有效记录数  = finalCount - baselineCount
守恒：initialRemaining - 新增有效记录数 == finalRemaining
```

- K03（一座 A/A/B）：初始 `remaining=1`、`baselineCount=0`；结束后 `finalCount=1`、`distinctUsers=1`、`finalRemaining=0`；Q4 为空；获胜者（A 或 B）的响应 ID 必须出现在 Q2 中且 `reservationId` 等于 Q2 唯一行 `id`；败者无对应行。
- K07（A 掉线后重试）：掉线后 `finalCount=baselineCount` 不变、`initialRemaining` 不变；重试后新增 1 行、`remaining` 减 1；重试响应 ID、Q2 唯一行 ID、K07 首次提交读回 ID 三者一致；Q4 为空。
- K08（A 转发前中断再重试）：中断后 `finalCount=baselineCount`、`remaining` 不变，且 relay 无 `upstreamSuccess`；重试后新增恰好 1 行、`remaining` 减 1，ID 一致。
- K05：售罄后另一人得到 400 且 Q2 行数不变；获胜者本人重试仍是 200 同一 ID、行数不变（同人幂等）。
- K10：停运后 Q1 `status=0`、`remaining` 保留、Q2 行仍在；Q6 可能因仅停班次而为 1；`/reservations` 中该行 `status=0`、`departTime` 原值保留；另一人的 `/reservations` 无此 ID。
- K09：`/reserve` 与 `/purchase` 交替后 Q2 仅 1 行，两入口的同一用户响应 ID 一致。

禁止：
- 用“200 响应条数”当作“新增预订数”；
- 把 429、超时、断连（非 K07/K08 注入）计为售罄或成功；
- 用应用日志、响应 JSON 或夹具账号的写连接代替独立只读对账；
- 在连接断开/读失败时沿用上一轮或空结果下结论。

### 8.4 EXPLAIN 说明

`LedgerReader.writeExplain` 对 5 条审计 SQL（班次+班线 JOIN、Q2 行列表、按 `user_id = ?` 计数、`COUNT(*)/COUNT(DISTINCT)`、班次行）执行 `EXPLAIN`，并对 `t_bus_reservation`、`t_bus_schedule`、`t_bus_line` 执行 `SHOW INDEX`，证据写入 `reports/<runId>/ledger-explain.txt`；每条 EXPLAIN 记录 `id, select_type, table, type, possible_keys, key, key_len, ref, rows, filtered, Extra`。按表定义预期的访问路径：

| 查询 | 预期 `key` | 预期 `type` | 预期 `Extra` | 说明 |
|---|---|---|---|---|
| 班次+班线 JOIN `s.id=?` | `PRIMARY`（s、l 各一次） | `const` | — | 主键点查；`l.id=s.line_id` 为等值连接 |
| Q2 `WHERE schedule_id=? ORDER BY user_id` | `uq_reservation_schedule_user` | `ref` | `Using index`（覆盖索引；`Extra` 不应出现 `Using filesort`） | 按 `schedule_id` 前缀定位并按 `user_id` 顺序读出；对外仍按 `id` 升序（Java 端排序，`LedgerReader.java:83-84`）。若优化器因极小表选择 `ALL`，需在说明中如实记录；第二轮验收曾指出旧 `ORDER BY id` 产生 `Using filesort`（P3-09），现已整改 |
| 按 `user_id=?` 计数 `COUNT(*)` | `uq_reservation_schedule_user` | `ref` | `Using index` | `(schedule_id,user_id)` 覆盖计数 |
| `COUNT(*)`/`COUNT(DISTINCT user_id) WHERE schedule_id=?` | `uq_reservation_schedule_user` | `ref` | `Using index` | 覆盖索引可完成计数/去重 |
| 班次行 `WHERE id=?` | `PRIMARY` | `const` | — | 主键点查 |

`SHOW INDEX` 应能看到：`t_bus_reservation` 的 `PRIMARY(id)`、`uq_reservation_schedule_user(schedule_id,user_id)`（`Non_unique=0`）、`idx_reservation_user(user_id,create_time)`；`t_bus_schedule` 的 `PRIMARY(id)`、`idx_line(line_id)`；`t_bus_line` 的 `PRIMARY(id)`、`idx_cities(start_city,end_city)`（`t_bus_line` 没有 `line_name` 唯一索引，见 `init.sql:448-460`）。`writeExplain` 的 `allOk` 为 false 时必须在报告/证据中体现，不得静默忽略。`writeExplain` 的 Q2 与 `snapshot()` 使用同一 SQL（`ORDER BY user_id`）；第二轮验收（`20261228-172727`）指出旧版 `ORDER BY id` 的 `ledger-explain.txt` 含 `Using filesort`，已整改，新 RunId 应以 `ledger-explain.txt` 中 Q2 的 `Extra` 不含 `Using filesort` 为准。

说明与要求：
- `uq_reservation_schedule_user` 是唯一键、列序 `(schedule_id,user_id)`，所以按 `schedule_id` 过滤能利用最左前缀；`Q4` 按同一键序分组，通常不需要额外排序。
- 表很小时 MySQL 优化器可能选择 `ALL`（全表扫描）或 `index`；**EXPLAIN 是实测证据，不是强制优化器一定走 `ref`**。判定要求是：查询使用参数化 SQL、确实可用索引完成；若实际 `key`/`type` 与预期不同，要保留真实输出并在报告中解释（例如“数据量仅 1 行，优化器选择 ALL，Q2 的访问路径仍由 `uq_reservation_schedule_user` 定义支撑”），不得伪造 `key`。若大表场景出现 `ALL` 且无合理解释，作为性能/索引问题记录。
- `t_bus_schedule` 的 `idx_line(line_id)` 与本轮按主键 `id` 的查询无关；`t_bus_line` 的 `idx_cities` 仅服务列表筛选。不要用 `FOR UPDATE` 的加锁读去生成“对账 EXPLAIN”，对账应使用普通只读查询。
- 保留 `ledger-explain.txt` 原始输出；报告中引用该文件路径，不只写结论。

## 9. 证据与脱敏约束

- 只把匿名角色（`A`/`B`/`Admin`）、`scheduleId`/`lineId`/`reservationId`、时间、HTTP/业务码、余座与判定写入 `attempts.jsonl`、`relay-events.jsonl`、`ledger.csv`、`report.*`；**不得写手机号、密码、JWT、Cookie、请求头原文或完整登录响应**。
- 登录准备（取 token）不进入 `attempts`；场景摘要只记 `loginOk=true/false`（`docs/interface.md:84`、`docs/interface.md:97`）。若登录失败，场景直接失败并记录原因，不继续发预订请求。
- `relay` 事件只记 `role`、`scheduleId`、`reservationId`、上游 HTTP/业务码、`commitObserved`、延迟与脱敏后的 `detail`，不记 token/body。
- 报告产出后做脱敏自检（`ReportWriter` 职责，`docs/interface.md:97`）；发现任何疑似凭据时以“未脱敏”失败处理，不得发布该报告。

## 10. 实现核对清单（源码核对 + `smoke02` + `full01`/`full02` 历史 + `full03` 前一轮终验 + `fix01` 第二轮终验 + `fix02` 第三轮终验）

截至 2026-12-28 20:05，harness 代码与脚本的实现状态如下；`[x]` 表示已按源码核对且有实跑证据（`smoke02`、`full01`、`full02`、`full03` 或 `fix01`）。前一轮终验 `full03` 第 4 次启动成功（13:50:56 启动、13:53:18 就绪，后端 PID 14808；MySQL 13316、Redis 16389、API 18088；前 3 次启动失败仅作备注，日志随 RunId 复用被回收，见 `failure-analysis.md` §6）：`verify -Suite full` 于 14:05:35–14:11:24 完成（349.42s）：**整体退出码 0，7/7 步骤 PASS**（上游 `bus_line_test` 4/4、`test-suite` 145/145、夹具 K01–K11 全通过、四个负向 `ledger-disconnect`/`empty-label`/`upstream-500`/`rate-limit` 均按预期非零退出并带 `K12_NEGATIVE_CONFIRMED` 与原因码、无 `K12_NOT_REJECTED`）；随后 `verify -Suite selftest` 于 14:11:34–14:11:59 完成（24.75s）：**整体退出码 0，5/5 步骤 PASS**（K11 自检 4/4 坏快照拒绝 + 基线通过 + 四负向）。`full03\reports\full03\report.json` summary：`scenariosTotal=11`、`scenariosPassed=11`、`scenariosFailed=0`、`attemptsTotal=149`、`outcomes={UNAUTHENTICATED:1,SUCCESS:83,SOLD_OUT:45,CLIENT_ERROR:20}`、`ledgerRows=57`、`dbNewRowsTotal=59`（口径见 `ReportWriter.java:337-363` 与 `EvidenceRecorder.java:67,69,114`，为各行 `newRows` 之和）、`invariantViolations=0`、`k03ValidRounds=30`、`k03InvalidRounds=0`、`k07ValidTriggers=10`、`k07InvalidTriggers=0`、`relayEvents=50`、`ledgerExplainOk=true`（`ledgerExplainScheduleId=5`）、`redactionOk=true`；`k11-snapshots\` 已生成 `base`+`bad1`–`bad4`（5 文件）；`negative-empty-label\` 探针为 `probe-1798438275220`、`probe-1798438309903`。抽检：`check-snapshot.ps1` 对 `base.json` 判 `ACCEPTED`、对 `bad1-duplicate-row.json` 判 `REJECTED rules=R03_SINGLE_RESERVATION_PER_PASSENGER`（均 exit 0）；`reconstruct-round.ps1` 重建 K03/K07/K08/K10 各第 1 轮均 exit 0 且核对 `PASS（一致）`。`stop.ps1` 于 14:14:17 优雅停止（`ok=true`、`cleanupRequested=false`、四端口释放、PID 14808/15836/29116/26144 退出）；`manifest.ps1 -RunId full03` 已生成清单（仓库 53 文件（含 评审记录（本地归档））、运行侧 82 文件；最终字节数与 SHA 以定稿后重跑的 `docs/SHA256SUMS.md` 及 `full03\evidence\SHA256SUMS.txt` 为准）。证据：`$env:USERPROFILE\karate-qa-runs\full03\evidence\verify-full.{md,json,run.log}`、`verify-selftest.{md,json,run.log}`、`full-harness.log`、`negative-*.{log,exit}`、`reconstruct-*`、`snapcheck-console.log`、`stop.json`、`SHA256SUMS.txt`；报告 `reports\full03\report.json`、`reports\full03\selftest\report.json`、`reports\upstream\test-report-1798438238530.json`。此前 `full02` 的 `full`/`selftest` 均 PASS（`outcomes={UNAUTHENTICATED:1,SUCCESS:84,SOLD_OUT:44,CLIENT_ERROR:20}`），`full01` 的 full 7/7 PASS、`selftest` 曾因 `negative-empty-label` 报 `REPORT_DIR_EXISTS` 1/5 失败（修复后由 `full02`/`full03` 复验；旧记录保留在 `full01\evidence\verify-selftest.*`）。失败与修复经过见 `failure-analysis.md` §6。

**第二轮独立验收后的整改（2026-12-28 傍晚，详见 本地归档评审记录）**：第二轮验收 （本地归档）（87.5 分，P2=1、P3=9）指出 `ledger-explain.txt` 的 Q2 因 `ORDER BY id` 出现 `Using filesort`（P3-09）等问题。整改：`LedgerReader.snapshot()` 与 `writeExplain` 的 Q2 改为 `ORDER BY user_id`（走 `uq_reservation_schedule_user`），对外仍在 Java 内按 `id` 升序排序（`LedgerReader.java:60-84,195-196`），因此本文件 §8.2 的 Q2 口径与 §8.4 EXPLAIN 预期已同步更新；按建议 `ReservationTest` 拆为 K01–K11 + `k12NegativeSelfTest` 独立 `@Test`、`SnapshotCheckTest` 改用 `Assumptions`、`preflight` 支持 `-RunId`、`start.ps1` 示例更新（本地归档评审记录）。上述源码改动发生在 `full03` 之后，**已由 `fix01` 全链路复验**：`fix01-chain.log` 记录 preflight 25/25、`start` 8/8（19:41:03→19:43:34，首次成功）、`verify smoke` exit 0（110 attempts）、`verify full` exit 0 7/7（328.25s）、`verify selftest` exit 0 5/5（27.93s）、`stop` 19:50:09 优雅停止；`fix01\reports\fix01\report.json` summary：11/11、attempts 149、outcomes `{UNAUTHENTICATED:1,SUCCESS:83,SOLD_OUT:45,CLIENT_ERROR:20}`、ledgerRows 57、dbNewRowsTotal 59、invariantViolations 0、k03 30/0、k07 10/0、relayEvents 50、ledgerExplainOk=true（scheduleId=45）、redactionOk=true；Q2 `ledger-explain.txt` 为 `Using index`（无 filesort）。旧 `full03` 证据保留为历史，最终终验以 `fix01` 为准（详见 本地归档评审记录`failure-analysis.md` §6）。

- [x] `attempts.jsonl` 字段：`ApiClient.toAttemptFields` 输出 `allowClientError`、`roundValid`、`relayEvent` 等白名单字段，不写 token/手机号；`relay-events.jsonl` 由 `DropReply.emit` 写入，另含内部 `relayError` 事件（非三类业务事件，报告中单列）。
- [x] 时间预算与无隐式重试：`QaConfig` 默认 `QA_BARRIER_TIMEOUT_MS=5000`、`QA_REQUEST_TIMEOUT_MS=10000`、`QA_ROUND_TIMEOUT_MS=30000`；`ApiClient` 每次只发一次请求、不重试；`RaceClient` 屏障超时后放行已就绪线程但整轮标记无效，`overlapped` 仅在全部尝试已完成时计算。
- [x] 夹具与只读对账基础：`LedgerReader.snapshot()` 新连接一致性快照读取 Q1/Q2；`countRows` 新连接自动提交；读失败抛 `K12_LEDGER_READ_FAILED`；`writeExplain` 输出 EXPLAIN 与 `SHOW INDEX`。
- [x] 转发器：仅 `127.0.0.1:18089 → 127.0.0.1:18088`、仅 `POST /api/bus-line/reserve`；K07 按上游 `reservationId` 用新只读连接 `findRow(scheduleId, reservationId)` 精确读回并核对 `user_id == JWT sub` 后才 `upstreamSuccess(commitObserved=true)` + `clientError` + RST；3s 内未确认时原样返回上游响应、`commitObserved=false`（无 `clientError`，该轮无效）；K08 先 `clientError(dropped-before-forward)` 再断连、不转发；`dropsRemaining` 用尽后透传并记 `retry`。
- [x] K03/K07/K08 场景引擎与 Oracle 端到端（`smoke02` + `full01` + `full03` + `fix01`）：`verify -Suite smoke` exit 0，K03 30/30 有效、K07 10/10 有效、`commitObserved` 10/10、同 ID 10/10、`overlapped=30/30`、`ledgerExplainOk=true`、`redactionOk=true`；`full01`/`full03`/`fix01` 中 K01–K08 均通过（K03 30 轮有效/0 无效；K07 10 轮有效/0 无效；K08 10 轮有效，`upstreamSuccessIdx=-1`），轮次创建、基线读回、`roundValid`、补跑与报告输出已由实跑验证（`full03\reports\full03\report.json`、`full03\evidence\verify-full.md`；`fix01` 复验：`fix01\reports\fix01\report.json`、`fix01\evidence\verify-full.md`）。
- [x] K03 角色构成（初版 A/B → A/A/B）：初版 `runK03` 只并发 A、B 两角色，与计划 `:65` 的 A/A/B 不符（源码核对阶段发现，无失败证据）；已改为 A、A、B 三角色并保持“若 A 赢则两个 200 同 ID、B 赢则一个 200”的判定。`smoke02`、`full01`、`full02`、`full03`、`fix01` 五次实跑中 K03 均 30 轮有效/0 无效（`full03` 第 1 轮 3 个 attempt 为 A/A/B，A 两次 200/200 同 ID=4、B 400/400，`race.overlapped=true`、`windowOverlapMs=21`；`ledger.csv`：`newRows=1`、`successResponses=2`、`http400=1`）；详见 `failure-analysis.md` §3.8、§6。
- [x] K10/K11（`smoke02` full 通过，`full01`/`full03`/`fix01` 复验通过）：K10 1 轮有效（`A-reserve`、`B-reserve`、`Admin-admin-retire` 均 200，`verdict=true`；`full03` 第 1 轮 `scheduleId=59`、初始余座 2、A:60/B:61 两笔成功、最终余座 0）；K11 通过 4 组内存合成坏快照且基线通过；`rounds/K10.json` 已落盘；`full03` 与 `fix01` 均已产出 `k11-snapshots\` 5 个文件。
- [x] K09 与负向 `empty-label`（`full01` 起通过，`full02`/`full03`/`fix01` 复验）：`smoke02` full 暴露的两处 harness 缺陷（K09 `ReportWriter.sanitize` 对不可变集合原地替换抛 `UnsupportedOperationException`；`empty-label` 负向模式 `this.report` 为 null 抛 NPE）已分别修复于 `Redactor.sanitize`（`Redactor.java:15,27-65`）与 `K12Negative.java:46-77`（旧实现分别在 `ReportWriter.sanitize`、`ScenarioEngine.negativeEmptyLabel`），并在 `full01` 复验通过：K09 通过、`empty-label` 非零退出且原因标记 `K12_EMPTY_LABEL` 命中。其余 3 个负向（`ledger-disconnect`、`upstream-500`、`rate-limit`）在 `full01`/`full03` 再次通过，K12 原因码与确认标记为 `K12_LEDGER_READ_FAILED`、`K12_EMPTY_LABEL`、`K12_UPSTREAM_FAILURE`（兼容 `K12_UPSTREAM_500`）、`K12_RATE_LIMITED`（兼容 `K12_RATE_LIMIT`）；`rate-limit` 为真实 HTTP 429 + `code=9002`。
- [x] 429/断连只按各自类别记录：`smoke02` full 中 K07/K08 首次断连 20 次记 `CLIENT_ERROR`、未计入成功或售罄（outcomes：`SUCCESS 85 / SOLD_OUT 43 / CLIENT_ERROR 20 / UNAUTHENTICATED 1`，`invariantViolations=0`）；`full01` outcomes：`SUCCESS 88 / SOLD_OUT 40 / CLIENT_ERROR 20 / UNAUTHENTICATED 1`；`full02` outcomes：`SUCCESS 84 / SOLD_OUT 44 / CLIENT_ERROR 20 / UNAUTHENTICATED 1`；`full03` outcomes：`SUCCESS 83 / SOLD_OUT 45 / CLIENT_ERROR 20 / UNAUTHENTICATED 1`；`fix01` outcomes：`UNAUTHENTICATED 1 / SUCCESS 83 / SOLD_OUT 45 / CLIENT_ERROR 20`（无 TIMEOUT），`invariantViolations=0`；`rate-limit` 负向以 429/9002 拒绝；超时在各次实跑均未触发，其分类逻辑保留在源码核对中；对账读失败由 `K12_LEDGER_READ_FAILED` 负向验证阻断判定。
- [x] `full01` 的 selftest 碰撞与 `probe-<epochMillis>` 修复：`full01` 先跑 full（生成 `reports/full01/negative-empty-label/`），再跑 selftest 时 `empty-label` 旧实现复用同一固定目录，报 `REPORT_DIR_EXISTS`，selftest 1/5 失败（其余 4 项 PASS）。修复：`negativeEmptyLabel` 每次在 `negative-empty-label/` 下用唯一 `probe-<epochMillis>/` 新建 `ReportWriter(cfg, dir)`（当前位于 `K12Negative.java:46-52`；旧实现为 `ScenarioEngine.negativeEmptyLabel`），旧探针保留；`full02` 生成 `probe-1798435680872`、`probe-1798435718571`，`full03` 生成 `probe-1798438275220`、`probe-1798438309903`，`fix01` 生成 `probe-1798458553702`、`probe-1798458581655`，三次 selftest 均 5/5 PASS。`full01` 的失败记录与证据未删除，详见 `failure-analysis.md` §6。
- [x] RunId 校验：脚本层 `^[a-z0-9][a-z0-9_]{2,31}$` 且 `-cmatch`（`_common.ps1:191-195`）；`qaFull01`（含大写）曾在夹具阶段被 `qa_[a-z0-9_]+` 拒绝，该 RunId 作废；`full-01` 等含连字符名称现会在 `start.ps1` 启动前被拒；`full02`/`full03`/`fix01` 使用合法小写 RunId 启动成功（`full03` 前 3 次启动失败仅作备注，第 4 次成功；`fix01` 首次启动即成功）；`preflight.ps1` 已支持 `-RunId`（`preflight.ps1:7,203-222`），`fix01` 预检 25/25 PASS。
- [x] K11 快照落盘与独立复核（`full03` + `fix01`）：`reports\full03\k11-snapshots\` 与 `reports\fix01\k11-snapshots\` 含 `base.json`、`bad1-duplicate-row.json`、`bad2-remaining.json`、`bad3-cross-user.json`、`bad4-duplicate-id.json`；`check-snapshot.ps1 -File …\base.json -Expect accepted` → exit 0、`SNAPSHOT_VERDICT: ACCEPTED`；`bad1-duplicate-row.json -Expect rejected` → exit 0、`SNAPSHOT_VERDICT: REJECTED rules=R03_SINGLE_RESERVATION_PER_PASSENGER`（`full03\evidence\snapcheck-console.log`）；`fix01` 抽检结果：`check-snapshot.ps1` accepted/rejected 均 exit 0（`fix01\evidence\snapcheck-{accepted,rejected}.log`），`reconstruct-round.ps1` 对 K03/K07/K08/K10 第 1 轮均 exit 0 且核对 `PASS（一致）`（`fix01\evidence\reconstruct-K0{3,7,8,10}-r1.md`，4 个结果文件）。

- [x] 第二轮整改的 `fix01` 复验（P3-02/P3-04/P3-05/P3-06/P3-08/P3-09；详见 本地归档评审记录§11、`failure-analysis.md` §3.8/§6）：`preflight` 25/25 PASS；`start` 首次 8/8、捕获输出且未挂起（`fix01\logs\start.log` 22 行、exit 0；`_common.ps1:640-641,655,695,722,736,741,763-767`）；`verify full` exit 0 7/7（328.25s）、`selftest` exit 0 5/5（27.93s）、`smoke` exit 0（110 attempts）；`reports\fix01\junit\full\TEST-qa.ReservationTest.xml` tests=12（11 通过 + `k12NegativeSelfTest` skipped）、`TEST-qa.SnapshotCheckTest.xml` tests=1 skipped=1。
- [x] `fix01` 独立抽检与分享扫描：`check-snapshot.ps1` 对 `base.json` → `ACCEPTED`、`bad1-duplicate-row.json` → `REJECTED rules=R03_SINGLE_RESERVATION_PER_PASSENGER`（均 exit 0；`fix01\evidence\snapcheck-accepted.log`、`snapcheck-rejected.log`）；`reconstruct-round.ps1 -RunId fix01 -CaseId K03/K07/K08/K10 -Round 1` 均 exit 0 且核对 `PASS（一致）`；`share-scan.ps1` 仓库 73 文件 0 命中（exit 0）、运行目录 0 凭据/手机号、仅 userpath 命中（严格模式 245 文件/216 处 exit 1；`-AllowLocalPaths` 252 文件/225 处仅提示；计数随证据增长，以 txt 为准）；口径与 SHA-256 十六进制串误报修复见 `failure-analysis.md` §3.9、§6。`fix01\logs\mvn-unit.log` 脱敏后 `phone=0`、`bcrypt=0`（`verify.ps1:464-467`）。
- [x] `fix01` 终态与清单：`stop.ps1` 19:50:09 优雅停止（`ok=true`、`stopped`、四端口释放、PID 33992/12156/7852/29268 退出）；`manifest.ps1` 生成双清单（`docs/SHA256SUMS.md` 仓库侧、`fix01\evidence\SHA256SUMS.txt` 运行侧），**最终字节数/SHA 以定稿后重跑的清单为准**；P2-01 的 Git 基线已初始化（提交哈希见 `git log`，未 push）；`target` 清理（20:20）与定稿后 manifest 重跑已完成。

**第三轮独立验收后的整改与 `fix02` 终验（2026-12-28 22:11–23:30，详见 本地归档评审记录§12、`failure-analysis.md` §6）**：第三轮验收四份报告 （本地归档）（`01-独立验收总报告.md` 等，正式结论 **93.0/100 优秀、Formal PASS**，P0/P1/P2=0、P3 新增 0，保留 R-01..R-05，**无必须整改项**）对 `2722171`/`593b081` 基线复跑；开发方按 R-01..R-05 补强后以 `fix02` 全链路复验（`23:06:43–23:24:00`）：

- [x] R-01 网络级外联（仅补强，非网络级证据）：`netwatch.ps1` 在 `full`/`probe` 期间抽样本机实例进程的 `Established` 连接，外部非回环连接 0（`fix02\evidence\netwatch-full.json` samples=105/externalTotal=0/maxEstablished=57；`netwatch-probe.json` samples=5/0/56）；物理断网/DNS/防火墙级禁用第三方服务仍未实测，仍为未覆盖边界。
- [x] R-02 真实限流与超时（`fix02` 实测）：`verify -Suite probe` exit 0、1/1 步 PASS（20.6s，23:22:56–23:23:17）；`probe.json`：`realRateLimit{700 请求/600 允许/100 拒绝/0 其他/首次 429 下标 601/9002 样本×3/清键恢复 200}`、`realTimeout{timeoutMs 1500/elapsedMs 1506/outcome TIMEOUT/HttpTimeoutException/请求超时(1500ms)}`；`evidence\probe-harness.log` 含两枚确认标记；`reports\fix02\report.json` attempts 149（SUCCESS 87/SOLD_OUT 41/CLIENT_ERROR 20/UNAUTHENTICATED 1）、timeout 仍 0；提交后超时重试/重复扣座仍为未覆盖边界。
- [x] R-03 真实并发/行锁：不宣称生产性能或行锁覆盖；`fix02` K03 30 轮有效/0 无效、K07 10/0、K08 10 轮有效、K09 4 次一致、K10 1 轮有效（11/11、invariantViolations 0、relayEvents 50、ledgerExplainOk=true、redactionOk=true）。
- [x] R-04 运行目录本机路径与重建证据：运行侧 `share-scan.ps1` 严格模式仍可见本机用户目录路径（属运行实例/证据的本机路径；发布仓库不写本机用户目录明文，扫描 0 命中）；`fix02` 已补 `reconstruct-K0{3,7,8,10}-r1.{md,log}`（此前 `fix01` 仅 `.md`）；2026-12-29 重生成四份 `.log`（调用方重定向并加 `# command/# startedAt/# durationMs/# exitCode` 头尾，exitCode 均 0；`fix02` 复扫 269 文件/352 处 userpath，凭据/手机号 0）。
- [ ] R-05 个人贡献与 Git（**未关闭**）：Git 基线本地提交、无 remote、未 push；自 `2722171` 起记录交付提交；`fix02` 探针初版在 `daa9a9a`（旧 `startsWith("+")` 逻辑，首跑失败），修复（`matches(":\\d+")`、复用 `probeClient`、`rejectedWithOtherCode`）在 `c089b51`，`fix02` 探针 23:22 实跑用的是修复后工作区代码；文档与清单收尾及 2026-12-29 复核整改另提交并入 HEAD（以 `git log` 为准）；`git status` 与跟踪范围见 本地归档评审记录。Git 不能证明个人独立贡献占比，**个人贡献占比说明待作者本人书面补充（不代写）**。
- [x] 新增/变更：`ResilienceProbeTest.java`（2 `@Test`）、`netwatch.ps1`、`ci-local.ps1`、`fixtures/k11-snapshots/`（5 文件）、`verify.ps1 -Suite probe` 与 `-Dtest` 过滤/标记校验/netwatch 启停、`ApiClient` 单请求超时重载（`requestTimeoutMs`）、`QaConfig` 允许 `suite=probe`、`preflight` 通过环境预检同时校验上游快照 `git status --porcelain` 干净（P2-01 防回归）；`fix02` full 7/7（388.49s）、selftest 5/5（51.31s）、probe 1/1（20.6s）、preflight 25/25、start 8/8（后端 PID 23228，23:12:03 就绪）、stop 23:24:00 干净；证据 50+ 文件、`manifest` 双清单见 本地归档评审记录。2026-12-29 最终独立复核整改：manifest 控制台日志移至 `fix02\manifest-console.log`（evidence 外），`manifest.ps1` 运行侧防御性排除 `evidence\manifest-console.log`，重跑运行侧 112 文件/0 mismatch（字节数以清单表头为准）、仓库侧 81 文件；`reconstruct-*.log` 重生成含命令/时间/耗时/退出码；本地归档评审记录/`env-notes.md`/`interface.md`/`replay.md`/`README.md` 同步该口径。
