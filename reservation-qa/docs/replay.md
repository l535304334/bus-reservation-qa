# 重建、复跑与清理（复现指南）

> 目标：让验证方能从干净目录重建同口径实例、复跑关键场景、独立重建一轮账目、篡改一份合成快照验证判定器会"亮红灯"，并按约定清理。  
> 原则：不改上游快照、不复用/覆盖旧失败证据、不泄露凭据、不把未实跑结果写成结论。下文 `<项目根>` 指本工程根目录（即 `reservation-qa\` 的父目录，PowerShell 中可用 `Split-Path -Parent (Get-Location)` 得到）；`<运行根>` 默认 `$env:USERPROFILE\karate-qa-runs`，`-RunsRoot` 可换任意 **ASCII** 路径。

## 0. 事实与前提

- 上游快照：`jiangnan-travel\`（只读）。本次基线 Git HEAD `c51479347d2866d69d9927d05d613ee59e115bb7`；上游 Node 测试在 `jiangnan-travel\tests\`，SQL 在 `jiangnan-travel\jiangnan-travel\src\main\resources\sql\`（两者不在同一层，见 `docs/env-notes.md`）。
- 每次 `start.ps1` 生成：新随机凭据（`secrets/run.env` 等，不打印）、新库 `qa_<runId>_unit` / `qa_<runId>_it`（各导入 8 个 SQL、34 张 BASE TABLE）、新 Redis 实例、两套随机夹具 `readiness.env` / `readiness2.env`、新 Relay（按场景启动）。
- **夹具是一次性数据**：`test-suite.mjs --readiness` 与 `bus_line_test.mjs` 会消耗 `readiness.env`/`readiness2.env` 里的班次（余 1 座等）。同一实例上 `upstream`/`full` **只应跑一次**；再次全量验证请换新 RunId（即新实例、新种）。
- K03/K07 的"种子"是运行期随机生成的：每轮 `Fixture` 新建班线 + 班次（`lineName=QA-K03-r<n>-<随机>` 等），读回初始 `remaining` 后开始；轮次记录 `rounds/*.json` 保存 `scheduleId/lineId/lineName/初始 remaining/rows`。因此"换新种子复跑"= **换新 RunId 重新 start 并跑 `smoke` 或 `full`**，不能复用旧 RunId 的库/手机号/班次。
- 旧失败记录（`full01` 的 selftest `REPORT_DIR_EXISTS`、`smoke02` 的 K09/empty-label、`smoke01`/`qaFull01` 的实例事故、第二轮验收整改前的记录）一律保留，不删除、不覆盖；重建只在新 RunId 下进行。**最终终验为 `fix02`**（2026-12-28 23:06–23:24，第三轮验收 R-01..R-05 补强后；preflight 25/25、start 8/8、full 7/7、selftest 5/5、probe 1/1 全 PASS，stop 优雅）。`fix01` 为第二轮验收整改终验（2026-12-28 19:41–19:50，smoke 2/2、full 7/7、selftest 5/5）；`full03` 为前一轮终验（full/selftest 均 PASS），其前 3 次启动失败日志因复用 RunId 被 `stop -Cleanup` 回收，未留路径，仅在 `docs/failure-analysis.md` §6 备注；`full03`、`fix01` 证据保留为历史。
- 运行根默认 `$env:USERPROFILE\karate-qa-runs`；实例目录含 `instance.json`、`secrets/`（仅当前用户可读）、`logs/`、`mysql/`、`redis/`、`reports/`、`evidence/`。`secrets/` 不进入清单、不作为交付物。

## 1. 先核对基线（只读）

```powershell
cd '<项目根>'

# 上游基线提交（应输出 c51479347d2866d69d9927d05d613ee59e115bb7）
git -C jiangnan-travel rev-parse HEAD

# 仓库/文档 SHA 清单：对照 docs/SHA256SUMS.md（由 manifest.ps1 生成；不含 target/、secrets/）
# 若要重新生成到临时位置做对照（不改动默认清单），可对任一现存 RunId 干跑：
pwsh -NoProfile -File reservation-qa\scripts\manifest.ps1 -RunId fix01 `
  -RepoOut "$env:TEMP\repo-sha.md" -RunOut "$env:TEMP\fix01-run-sha.txt"
Get-Content "$env:TEMP\repo-sha.md" -TotalCount 30
```

说明：`docs/SHA256SUMS.md` 是某一时点的仓库清单；若其后新增/修订了文档（如本指南、`README.md`、`versions.md`），请以最终交付时重新生成的清单为准（见 §5），不要用旧清单反推旧文件被篡改。`manifest.ps1` 仅读文件算 SHA-256，跳过 `secrets/` 与 `*.cnf/*.env/*.pem/*.key`。

`full03` 终验后曾以旧范围实跑 `manifest.ps1 -RunId full03`（仓库侧 53 文件、运行侧 82 文件，历史）。第二轮整改后清单范围收紧为“发布基线”（`reservation-qa/**` + 根 `README.md`/本地归档评审记录/`.gitignore`/`LICENSE`；不再纳入根输入计划/指令 md、`jiangnan-travel/`、（本地归档）、`reservation-qa/evidence/`），并已实跑 `manifest.ps1 -RunId fix01`（19:50:10 初跑 exit 0）：当时仓库侧 72 文件/819,314 B、运行侧 88 文件/1,345,018 B。**Git 基线已初始化（提交哈希见 `git log`，未 push）；`target\` 清理与定稿后重跑 `manifest.ps1 -RunId fix02`（第三轮终验）已完成；最终文件数、字节数与 SHA 以重跑后的 `reservation-qa\docs\SHA256SUMS.md` 与 `fix02\evidence\SHA256SUMS.txt` 表头为准**。`target/` 被清单排除，JAR 的 SHA/大小由运行侧 `instance.json.build` 记录。

预检（不写盘、不起进程）：

```powershell
pwsh -NoProfile -File reservation-qa\scripts\preflight.ps1 -RunId fix02   # 也可省略 -RunId；指定时校验目标实例目录/端口
```

预检失败时先修环境（端口占用/工具缺失/运行根不可写/上游目录不完整）；不要用"跳过预检直接 start"绕过。

## 2. 干净目录重建（新 RunId + 新 RunsRoot）

选择新的 ASCII 运行根与全新 RunId（示例；不要用 `dev01`）：

```powershell
$rr = 'C:\qa-replay-runs'     # 新运行根，ASCII、当前用户可写；例如空目录或新目录
$id = 'replay01'              # 必须匹配 ^[a-z0-9][a-z0-9_]{2,31}$（小写，仅 _，3–32 位）

# 1) 预检（针对新运行根；端口/上游/工具与默认运行根共用）
pwsh -NoProfile -File reservation-qa\scripts\preflight.ps1 -RunsRoot $rr

# 2) 启动（全新实例；不要加 -NoBuild，让它按上游 pom 重新构建并执行上游单测）
pwsh -NoProfile -File reservation-qa\scripts\start.ps1 -RunId $id -RunsRoot $rr
```

`start.ps1` 的顺序（对应 `instance.json.steps`，日志 `logs\start.log`、`logs\fixtures*.log`）：

1. 生成 `secrets/`（随机数据库/应用/只读/夹具账号、JWT、Redis 等；仅当前用户可读，不回显）。
2. 初始化并启动独立 MySQL（`127.0.0.1:13316`，`datadir` 在运行根下，必须 ASCII）。
3. 启动独立 Redis（`127.0.0.1:16389`）。
4. 导入 8 个 SQL 到 `qa_<runId>_unit` 与 `qa_<runId>_it`；断言 34 张 BASE TABLE 且无 `smart_travel`。
5. 上游单测/构建（`mvn clean verify`，unit 库 + 独立 Redis），产出 `jiangnan-travel\target\jiangnan-travel-1.0.0-SNAPSHOT.jar`，记录 `build.jarSha256`。
6. 跑两次夹具，生成 `secrets\readiness.env`（#1）与 `secrets\readiness2.env`（#2），并写 `logs\fixtures*.log`。
7. 启动后端（`127.0.0.1:18088`）并过就绪门禁。
8. 写 `instance.json`（`status=running`、`readyAt`、`build.jarSha256`、`steps`、`backend.pid` 等）。

完成判定：`instance.json.status = running`、有 `readyAt`、`backend.readyBodyBytes` 有值、`logs\start.log` 末行 8/8 完成；不要只看进程存在。

跑验证（同一实例同一 RunId；`full` 先于 `selftest`，`probe` 可任意顺序但建议最后）：

```powershell
# 可选：先冒烟（K03+K07；独立报告目录 reports\<id>-smoke，不占用 full 目录）
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId $id -RunsRoot $rr -Suite smoke

# 全量：上游 bus_line_test → 上游 test-suite --readiness（145 项）→ K01–K11 → 四个 K12 负向
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId $id -RunsRoot $rr -Suite full

# 判定器自检：K11 合成快照 + 四个 K12 负向（在同一 RunId 上必须晚于 full）
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId $id -RunsRoot $rr -Suite selftest

# R-02 韧性探针：真实 600 次/分钟限流 + 真实读超时（独立报告目录 reports\<id>-probe）
pwsh -NoProfile -File reservation-qa\scripts\verify.ps1 -RunId $id -RunsRoot $rr -Suite probe
```

期望（与 `fix02` 同口径）：`full` exit 0（7 步全 PASS；上游 4/4 断言、145/145；夹具 11/11；四负向按预期非零且带 `K12_*`）；`selftest` exit 0（5/5：K11 4/4 被拒、四负向 PASS）；`probe` exit 0（1/1、两个 `PROBE_*_CONFIRMED` 标记、真实限流 600 允许/100 拒绝、真实超时 1500ms）；`smoke` exit 0（2/2、110 attempts，报告在 `reports\<id>-smoke\`）。`fix02` 全链路实测：preflight 25/25（23:06:43→23:06:51）、start 8/8（23:06:51→23:12:03，后端 PID 23228）、`full` 23:12:17→23:18:46（388.49s）、`selftest` 23:19:17→23:20:08（51.31s）、`probe` 23:22:56→23:23:17（20.6s）、stop 23:24:00（ok=true，四端口释放）；`report.json` 11/11、attempts 149（`SUCCESS 87/SOLD_OUT 41/CLIENT_ERROR 20/UNAUTHENTICATED 1`）、invariant 0、timeout 0（保留边界）、k03 30/0、k07 10/0、relayEvents 50、ledgerExplainOk=true（scheduleId=5）、redactionOk=true；`probe.json` 见 §2 探针说明；`netwatch-full.json` samples=105/externalTotal=0/maxEstablished=57，`netwatch-probe.json` 5/0/56。`fix01` 历史实测：`smoke` 20.53s、`full` 328.25s、`selftest` 27.93s，attempts 149（`SUCCESS 83/SOLD_OUT 45/CLIENT_ERROR 20/UNAUTHENTICATED 1`）；`full03` 历史实测为 `full` 349.42s、`selftest` 24.75s。证据：`<rr>\<id>\evidence\verify-{smoke,full,selftest,probe}.{json,md,run.log}`、`full-harness.log`、`probe-harness.log`、`netwatch-*.json`、`negative-*.log`；报告：`<rr>\<id>\reports\<id>\`（smoke 在 `reports\<id>-smoke\`，probe 在 `reports\<id>-probe\`）。

> `probe` 与 `R-02` 说明：`probe` 实测的是**真实限流**（700 次请求，600 允许 / 100 个 429-`9002`）与**真实读超时**（本地静默服务端，1500ms `HttpTimeoutException`）；`report.json` 中 `timeout=0` 仍成立，因为 K01–K11 的 149 次尝试均未超时。提交后超时重试/重复扣座仍属未覆盖边界（本地归档评审记录 R-01/R-02）。`netwatch` 由 `verify.ps1` 在 `full`/`probe` 期间自动起停，输出在本机实例 PID 上抽样的 `Established` 连接摘要，仅用于说明“验收期间未发现外部非回环连接”，不等同物理断网/DNS 级禁用证明。

说明：`verify` 会在 `reports\<id>-smoke`（smoke）或 `reports\<id>`（full）下检查报告目录非空；同 RunId 重复 full 会得到 `REPORT_DIR_EXISTS`，这是设计行为（不自动清理），换新 RunId 或停止清理后重来。`full` 不可在 `selftest` 之后跑（`reports\<id>` 已非空）。

## 3. 抽轮重建账目（从 attempts.jsonl 独立推算一轮）

选一轮（示例采用 `fix02` 的抽样；K03 共 30 轮、K07 共 10 轮，其余见 `rounds\`）。`fix02` 终验已按下列命令重建 K03/K07/K08/K10 各第 1 轮，均 exit 0，输出 `evidence\reconstruct-K0{3,7,8,10}-r1.md` 与同名 `.log`（自 `fix02` 起同时留 `.md`/`.log`；`.log` 由调用方重定向并加 `# command/# startedAt/# durationMs/# exitCode` 头尾，2026-12-29 重生成，exitCode 均 0），核对均为 `PASS（一致）`；`full03`、`fix01` 历史记录为 4 个 `.md`（`fix01` 未单独留存 `.log`）：

```powershell
$ev = "$env:USERPROFILE\karate-qa-runs\fix02\evidence"
pwsh -NoProfile -File reservation-qa\scripts\reconstruct-round.ps1 -RunId fix02 -CaseId K03 -Round 1 -Out "$ev\reconstruct-K03-r1.md"
pwsh -NoProfile -File reservation-qa\scripts\reconstruct-round.ps1 -RunId fix02 -CaseId K07 -Round 1 -Out "$ev\reconstruct-K07-r1.md"
pwsh -NoProfile -File reservation-qa\scripts\reconstruct-round.ps1 -RunId fix02 -CaseId K08 -Round 1 -Out "$ev\reconstruct-K08-r1.md"
pwsh -NoProfile -File reservation-qa\scripts\reconstruct-round.ps1 -RunId fix02 -CaseId K10 -Round 1 -Out "$ev\reconstruct-K10-r1.md"
```

若要在终端同时留日志：`pwsh -NoProfile -File ...\reconstruct-round.ps1 ... *> "$ev\reconstruct-K03-r1.log"`（`fix02` 的 `.log` 即由调用方重定向并加命令/时间/耗时/退出码头尾；2026-12-29 重生成，`fix01` 历史仅 `.md`）。

脚本只读：读 `reports\<RunId>\attempts.jsonl`、`rounds\<CaseId>.json`、`ledger.csv`、`relay-events.jsonl`，不连数据库、不访问网络、不改文件。独立推算口径：

1. 取该 `caseId + round` 的 attempts；**只把 `outcome=SUCCESS` 且带非空 `reservationId` 的尝试**计为成功提交（登录、管理员停班等不带 `reservationId` 的不计）。
2. `predictedNewRows = count(distinct reservationId)`；`predictedFinal = initialRemaining - predictedNewRows`。
3. 与 `rounds\<CaseId>.json` 的 `rows`/`finalRemaining`、`ledger.csv` 该轮的 `newRows`/`finalRemaining`/`verdictOk`/`conservationOk` 交叉核对；并核对 attempts 中每个 `role/phase/outcome` 在轮次记录有对应项。
4. 输出：种子（`scheduleId/lineId/ticketCount/initialRemaining/initialExistingRows`）、账目行、事件表、Relay 事件表（若有）、独立推算与 PASS/FAIL；任何不一致 → exit 1。

例：`fix01` 的 K03 第 1 轮（A、A、B，单座；`scheduleId=45`）账目为：`initialRemaining=1`，A 两次 `SOLD_OUT`（400/400），B 一次 `SUCCESS`（200/200、`reservationId=44`），`rows=[{reservationId:44, owner:"B"}]`，`finalRemaining=0`，`ledger.newRows=1`、`successResponses=1`、`http400=2`。重建输出为 `成功响应数（outcome=SUCCESS）：1；成功 ID 集合：[44]；推算新增有效行：1；推算最终余座：0；与轮次记录/ledger.csv 核对：PASS（一致）`。（`full03` 历史示例为 A 两胜同 ID=4、B 售罄，`successResponses=2`、`http400=1`；谁获胜由并发时序决定，均属合法形状。）

K07 第 1 轮（提交后丢响应 + 重试）的账目关键点（`fix01`，`scheduleId=78`）：attempt 1 为 `role=A, phase=initial, via=relay, outcome=CLIENT_ERROR, http=0`，Relay `event=drop-after-commit, commitObserved=true, reservationId=78`；attempt 2 为 `role=A, phase=retry, via=relay, outcome=SUCCESS, http=200, businessCode=200, reservationId=78`，Relay `event=retry`；最终 `rows` 仅 1 行（ID 78）、`finalRemaining=0`、`newRows=1`；`relay.order="upstreamSuccessIdx=0,clientErrorIdx=1,retryIdx=2"`。重建输出为 `成功 ID 集合：[78]`、`PASS（一致）`。（`full03` 历史示例为 ID 38，结构相同。）

> 若要做"独立于 recorded snapshot 的数据库核对"，需在实例仍运行时用只读账号（`secrets\readonly.cnf` 或 `run.env` 的只读凭据，不打印）执行 `docs/contract.md` §8.4 的只读 SQL：按 `schedule_id` 查 `t_bus_reservation` 行数/行 ID、`t_bus_schedule.remaining`。`fix01`、`full03` 均已停止，离线重建只能核对产物一致性；如需"重建 + DB 实查"组合，请在实例运行期间执行。不要用写账号或 `DELETE/TRUNCATE`。

"新种子复跑 K03/K07"：起新 RunId 后只跑 `-Suite smoke` 即可（smoke 固定为 K03 30 轮 + K07 10 次触发，每轮新建独立班线/班次/随机用户）。无需也不应复用旧 `fix01`/`full03` 的种子；新实例的 `rounds`/`attempts` 会自然体现新 `scheduleId` 与 `lineName`。

## 4. 改一份合成快照，验证 K11 判定器"亮红灯"

`K11SelfCheck` 会把坏快照样本写入报告目录下的 `k11-snapshots\`（`base.json` 与四个 `bad*.json`；`K11SelfCheck.java:67,92`）。`fix02` 终验已生成 `reports\fix02\k11-snapshots\`：`base.json`、`bad1-duplicate-row.json`、`bad2-remaining.json`、`bad3-cross-user.json`、`bad4-duplicate-id.json`（`reports\fix02\selftest\k11-snapshots\` 同样生成）；`fix01`、`full03` 历史运行亦已生成。`full02` 早于该改动，其报告目录没有此目录。另有同构的离线夹具 `reservation-qa\fixtures\k11-snapshots\`（5 文件），供 `check-snapshot.ps1` 与 `ci-local.ps1` 不依赖运行实例地复验。

```powershell
# fix02 已实跑并留证的快照目录（`full` 与 `selftest` 各有一份，任选其一；fix01/full03 历史运行亦同）
$snap = "$env:USERPROFILE\karate-qa-runs\fix02\reports\fix02\k11-snapshots"
Get-ChildItem $snap | Select-Object Name,Length

# 1) 基线应被接受（exit 0 → SNAPSHOT_VERDICT: ACCEPTED rules=）
pwsh -NoProfile -File reservation-qa\scripts\check-snapshot.ps1 -File "$snap\base.json" -Expect accepted

# 2) 内建坏快照 bad1（重复记录）应被拒绝（exit 0 → REJECTED rules=R03_SINGLE_RESERVATION_PER_PASSENGER）
pwsh -NoProfile -File reservation-qa\scripts\check-snapshot.ps1 -File "$snap\bad1-duplicate-row.json" -Expect rejected

# 3) 也可复制一份并自行篡改，使判定器拒绝
$work = Join-Path $env:TEMP 'qa-k11-mutated.json'
Copy-Item -LiteralPath "$snap\base.json" -Destination $work -Force
# 用编辑器/脚本把 finalRemaining 从 0 改为 1（保留 rows / initialRemaining / ticketCount 等字段）
#   仅改这一处即可破坏"已售座位守恒/余座"规则
(Get-Content -Raw -LiteralPath $work) -replace '"finalRemaining"\s*:\s*0', '"finalRemaining": 1' | Set-Content -LiteralPath $work -Encoding UTF8

pwsh -NoProfile -File reservation-qa\scripts\check-snapshot.ps1 -File $work -Expect rejected
```

判定与退出码：`check-snapshot.ps1` 把快照复制为 ASCII 临时文件，调用 Maven 离线执行 `qa.SnapshotCheckTest`（`Oracle.evaluate`），从输出取 `SNAPSHOT_VERDICT: ACCEPTED|REJECTED rules=...`；当判定与 `-Expect` 一致且 Maven exit 0 时脚本 exit 0 并打印 `RESULT: PASS`，否则 exit 1。`fix02` 实测（`fix02\evidence\snapcheck-accepted.log`、`snapcheck-rejected.log`）：`base.json -Expect accepted` → `SNAPSHOT_VERDICT: ACCEPTED`、exit 0；`bad1-duplicate-row.json -Expect rejected` → `SNAPSHOT_VERDICT: REJECTED rules=R03_SINGLE_RESERVATION_PER_PASSENGER`、exit 0；`fix01`、`full03` 历史实测结论相同（`fix01\evidence\snapcheck-*.log`、`full03\evidence\snapcheck-console.log`）。自行篡改 `finalRemaining` 的示例应得到 `REJECTED`（2026-12-28 干跑记录为 `rules=R01_SOLD_SEAT_CONSERVATION,R12_OVER_REMAINING`，具体规则集以实际输出为准；不要只手改期望值）。四个坏快照的预期拒绝规则对应 `selftest` 报告的 `k11` 字段（示例：`bad1`→R03、`bad2`→R01+R12、`bad3`→R06、`bad4`→R14+R05）。该脚本会写 `target/` 与 surefire 报告，但不连库、不改实例。

> 快照由运行实例上 `verify -Suite full` / `selftest` 生成（`fix01` 实跑已产出，`full03` 历史亦已产出）；不要手写一份"像快照"的 JSON 冒充 K11 证据。`_snapcheck-dryrun\` 是 开发阶段干跑留下的最小样例，仅作字段格式参考，不作为交付证据。

## 5. 停止、清理与留证

```powershell
# 普通停止：优雅停后端 → Redis → MySQL，校验端口/PID，写 evidence\stop.json；证据与报告全部保留
pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -RunId $id -RunsRoot $rr

# 停止后校验（期望 ok=true；portsReleased/pidsGone 全 true）
Get-Content "$rr\$id\evidence\stop.json" -Raw

# 需要删除整个实例目录（证据不再保留）时才加 -Cleanup；停止校验不通过会拒绝清理
pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -RunId $id -RunsRoot $rr -Cleanup

# 清理某运行根下全部实例（仍跳过受保护的 dev01；-Cleanup 才删除目录）
pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -All -RunsRoot $rr
# pwsh -NoProfile -File reservation-qa\scripts\stop.ps1 -All -RunsRoot $rr -Cleanup
```

- 清理成功后 `<rr>\<id>` 目录整体不存在（含 `reports/`、`evidence/`）；`reset` 语义即重新 `start` 新 RunId。**要保留证据就不要加 `-Cleanup`**。
- `dev01` 受硬保护：单实例停止/清理 `dev01` 会被拒绝；`-All` 跳过它。
- 实例不存在（已清理或从未启动）：`stop.ps1` exit 0（幂等）；目录存在但 `instance.json` 不可读/不一致：非 0 并保留现场，需人工核对后处理。
- 停止失败（MySQL `mysqladmin` 不退出/端口未释放）时脚本不强杀 MySQL、保留现场并非 0；按 `evidence\stop.json` 的 `errors` 排查，确认 pid/端口归属后再处理，不要误杀无关 `mysqld`。
- 临时文件：`check-snapshot.ps1` 的临时快照与 `reconstruct-round.ps1 -Out` 的输出由操作者自行清理（`%TEMP%`）；不是运行证据。
- 重生成清单（交付/留证时）：停止后运行 `pwsh -NoProfile -File reservation-qa\scripts\manifest.ps1 -RunId <成功RunId> -RunsRoot <rr>`，会刷新 `docs/SHA256SUMS.md` 与 `<rr>\<RunId>\evidence\SHA256SUMS.txt`；确保此前没有带 `-Cleanup` 删除实例。清单范围已按 本地归档评审记录 的 P2-01 收紧（发布基线文件，排除输入文档/验收报告/上游快照/运行产物）；`fix01` 在 19:50:10 按新范围初跑（仓库侧 72 文件/819,314 B、运行侧 88 文件/1,345,018 B），Git 基线已初始化（提交哈希见 `git log`，未 push）；`target\` 清理与定稿后重跑 `manifest.ps1 -RunId fix02` 已完成（最终数字以 `docs/SHA256SUMS.md` 与 `fix02\evidence\SHA256SUMS.txt` 表头为准）；`full03` 曾以旧范围实跑（53/82，历史）。

## 6. 异常清理约定

| 场景 | 约定做法 |
|---|---|
| 启动失败（如 `mysqld 提前退出`、Maven `Error while storing the mojo status`、中文绝对路径 JAR 不可访问、端口被占） | 不手删证据；看 `logs\start.log`、`instance.json.error`、`mysql\logs\mysqld.err`。`start.ps1` 会自动优雅清理其已拉起进程并保留目录；确认无残留后**优先换新 RunId 重试**。若沿用同一 RunId，必须先 `stop.ps1 -Cleanup` 回收旧目录（会删除旧失败日志，`full03` 前 3 次启动失败即因此未留路径，仅作备注）；**不得**删除 `dev01` 或他人的运行目录。 |
| 同一 RunId 报 `REPORT_DIR_EXISTS` | 属正常保护：换新 RunId；或停止后清理旧实例再 `start` 新 RunId。保留旧失败报告，不覆盖。 |
| 脚本/测试进程被外层中断（如管道挂起、作业被终止） | 先检查端口 `13316/16389/18088/18089` 与进程命令行（只处理命令行含本实例路径/端口的 PID）；不要用 `stop.ps1 -All` 误伤 `dev01` 或无关服务；保留 `instance.json` 与日志，记录到 `failure-analysis.md` §6，换新 RunId 重跑。 |
| K12 负向或测试失败 | 视为有效判定结果，不"清理"成通过；保留 `evidence\negative-*.*`、`junit\negative-*\` 与原因码；修复代码/脚本后在新 RunId 复验，旧失败记录保留并在 `failure-analysis.md` 记录原因与复验 RunId。 |
| MySQL 停止失败 | 不强杀；检查 `secrets\root.cnf` 是否缺失、端口监听者是否为 `my.ini` 对应的 mysqld、是否为 Windows 双进程（父+子）。处理前 `Get-CimInstance Win32_Process` 核对命令行；只处理本实例路径的进程。 |
| 残余 `java`/`redis` 进程 | 核对命令行含 `jiangnan-travel-1.0.0-SNAPSHOT.jar`/`--server.port=18088`/本实例 `redis.conf` 后处理；不要按进程名批量杀（本机可能有 `dev01`、ServiceOpsBI 等无关服务）。 |
| 清理后要复跑 | 新 RunId +（可选）新 RunsRoot，从 §2 重新开始；旧 RunId 的证据若已 `-Cleanup` 无法恢复，只能重跑生成新证据。 |

## 7. 复跑验收清单（独立复跑用）

- [ ] 上游 `git rev-parse HEAD` 与基线一致；`preflight.ps1` 全 PASS。
- [ ] 新 RunId 成功 `start`，`instance.json` 的 `jarSha256`、`steps`、`readyAt` 与日志一致；未碰 `dev01`。
- [ ] `verify -Suite full` exit 0；上游 4/4 与 145/145；K01–K11 全过；四负向非零退出且外层确认。
- [ ] `verify -Suite selftest` exit 0（同 RunId，full 之后）；K11 4/4；四负向 PASS。
- [ ] `verify -Suite probe` exit 0；输出含 `PROBE_RATE_LIMIT_CONFIRMED`/`PROBE_TIMEOUT_CONFIRMED`；`probe.json` 显示 600 允许/100 拒绝/恢复 200 与 1500ms 超时；`netwatch-{full,probe}.json` 的外部连接计数（R-01 边界说明）。
- [ ] 可选离线自检：`pwsh -NoProfile -File reservation-qa\scripts\ci-local.ps1` 全步 PASS（无需启动实例；首次会准备离线夹具与 `target/`）。
- [ ] 随机抽 K03/K07 各至少一轮，用 `reconstruct-round.ps1` 重建 PASS；需要时在运行中另用只读 SQL 核对 DB 行数/余座。
- [ ] `check-snapshot.ps1` 对 `base.json -Expect accepted` 返回 `ACCEPTED` 且 exit 0；对 `bad1-duplicate-row.json`（或篡改后的快照）`-Expect rejected` 返回 `REJECTED` 且 exit 0（`fix01` 与 `full03` 均已实跑）。
- [ ] `stop.ps1` 后 `stop.json` 的 `ok=true`、端口与 PID 全释放；留证时未使用 `-Cleanup`。
- [ ] 所有失败/中间记录可追溯，文档与证据路径一致；无密码/token/手机号出现在交付物中；`manifest.ps1` 清单核验通过。
