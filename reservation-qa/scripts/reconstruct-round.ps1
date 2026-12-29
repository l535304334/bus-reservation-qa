#Requires -Version 7.0
<#!
.SYNOPSIS
从运行产物（报告目录）重建指定轮次的账目，支持随机抽查核对。
.DESCRIPTION
只读脚本：读取 <RunDir>/reports/<RunId>/ 下的 attempts.jsonl、rounds/<CaseId>.json、
ledger.csv、relay-events.jsonl，从"事件"独立推算一轮的最终余座/新增行数/成功响应身份，
再与 ledger.csv 的账目行交叉核对，输出 Markdown 重建明细与 PASS/FAIL。
不读取数据库、不访问网络、不修改任何文件；证据写入 -Out。
.PARAMETER RunId
运行 ID（如 full02）。
.PARAMETER CaseId
场景 ID（如 K03、K07、K08、K10）。
.PARAMETER Round
轮次号（1 开始）。
.PARAMETER RunsRoot
运行根目录，默认 `$env:USERPROFILE\karate-qa-runs`（经 Join-Path 解析）。
.PARAMETER ReportDir
显式报告目录；默认 <RunsRoot>/<RunId>/reports/<RunId>。
.PARAMETER Out
可选：把 Markdown 输出写入该文件（UTF-8）。默认只输出到标准输出。
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$RunId,
  [Parameter(Mandatory)][string]$CaseId,
  [Parameter(Mandatory)][int]$Round,
  [string]$RunsRoot = '',
  [string]$ReportDir,
  [string]$Out
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($RunId -notmatch '^[a-z0-9][a-z0-9_]{2,31}$') { throw "RunId 非法: $RunId" }
if ($CaseId -notmatch '^K(0[1-9]|1[0-2])$') { throw "CaseId 非法: $CaseId" }
if (-not $RunsRoot) { $RunsRoot = Join-Path $env:USERPROFILE 'karate-qa-runs' }
if (-not $ReportDir) { $ReportDir = Join-Path (Join-Path (Join-Path $RunsRoot $RunId) 'reports') $RunId }
if (-not (Test-Path -LiteralPath $ReportDir)) { throw "报告目录不存在: $ReportDir" }

function Read-JsonLines([string]$p) {
  if (-not (Test-Path -LiteralPath $p)) { throw "缺少产物: $p" }
  @(Get-Content -LiteralPath $p -Encoding UTF8 | Where-Object { $_.Trim().Length -gt 0 } | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
}
function Get-Val($obj, [string]$key) {
  if ($null -eq $obj) { return $null }
  if ($obj -is [System.Collections.IDictionary]) { if ($obj.Contains($key)) { return $obj[$key] } elseif ($obj.ContainsKey($key)) { return $obj[$key] } else { return $null } }
  $p = $obj.PSObject.Properties[$key]
  if ($null -ne $p) { return $p.Value }
  return $null
}

$attempts = Read-JsonLines (Join-Path $ReportDir 'attempts.jsonl')
$relay = Read-JsonLines (Join-Path $ReportDir 'relay-events.jsonl')
$ledgerRows = @(Import-Csv -LiteralPath (Join-Path $ReportDir 'ledger.csv') -Encoding UTF8)
$roundsPath = Join-Path (Join-Path $ReportDir 'rounds') "$CaseId.json"
if (-not (Test-Path -LiteralPath $roundsPath)) { throw "缺少轮次文件: $roundsPath" }
$rounds = @(Get-Content -LiteralPath $roundsPath -Encoding UTF8 -Raw | ConvertFrom-Json)
$r = $rounds | Where-Object { [int]$_.round -eq $Round } | Select-Object -First 1
if ($null -eq $r) { throw "在 $roundsPath 中找不到 $CaseId 第 $Round 轮" }
$rAtt = @(Get-Val $r 'attempts')
$rRows = @(Get-Val $r 'rows')
$seed = [ordered]@{
  scheduleId = [int](Get-Val $r 'scheduleId'); lineId = [int](Get-Val $r 'lineId')
  ticketCount = [int](Get-Val $r 'ticketCount'); initialRemaining = [int](Get-Val $r 'initialRemaining')
  initialExistingRows = [int](Get-Val $r 'initialExistingRows'); finalRemaining = [int](Get-Val $r 'finalRemaining')
  rows = @($rRows | ForEach-Object { [ordered]@{ reservationId = [int](Get-Val $_ 'reservationId'); owner = [string](Get-Val $_ 'owner') } })
}
$att = @($attempts | Where-Object { [string](Get-Val $_ 'caseId') -eq $CaseId -and [int](Get-Val $_ 'round') -eq $Round })
$rv = @($relay | Where-Object { [string](Get-Val $_ 'caseId') -eq $CaseId -and [int](Get-Val $_ 'round') -eq $Round })
$led = $ledgerRows | Where-Object { [string]$_.caseId -eq $CaseId -and [int]$_.round -eq $Round } | Select-Object -First 1
$issues = [System.Collections.Generic.List[string]]::new()
if ($null -eq $led) { $issues.Add('ledger.csv 缺少该轮账目行') }

# 从尝试事件独立推算：只计带 reservationId 的成功提交（登录/管理员停班等不含 ID 的尝试不计入新增行）
$successes = @($att | Where-Object { [string](Get-Val $_ 'outcome') -eq 'SUCCESS' -and $null -ne (Get-Val $_ 'reservationId') -and [string](Get-Val $_ 'reservationId') -ne '' })
$successIds = @($successes | ForEach-Object { [string](Get-Val $_ 'reservationId') } | Sort-Object -Unique)
$predictedNewRows = $successIds.Count
$predictedFinal = $seed.initialRemaining - $predictedNewRows
$observedRowIds = @($rRows | ForEach-Object { [string](Get-Val $_ 'reservationId') } | Sort-Object -Unique)
if ($predictedNewRows -ne $observedRowIds.Count) { $issues.Add("成功响应数($predictedNewRows) 与轮次记录 rows($($observedRowIds.Count)) 不一致") }
if (($successIds -join ',') -ne ($observedRowIds -join ',')) { $issues.Add("成功响应 ID($($successIds -join ',')) 与 rows ID($($observedRowIds -join ',')) 不一致") }
if ($predictedFinal -ne $seed.finalRemaining) { $issues.Add("推算最终余座($predictedFinal) 与轮次记录 finalRemaining($($seed.finalRemaining)) 不一致") }
if ($null -ne $led) {
  if ([int]$led.newRows -ne $predictedNewRows) { $issues.Add("ledger.newRows($($led.newRows)) != 推算新增行数($predictedNewRows)") }
  if ([int]$led.finalRemaining -ne $predictedFinal) { $issues.Add("ledger.finalRemaining($($led.finalRemaining)) != 推算最终余座($predictedFinal)") }
  if ([string]$led.verdictOk -ne 'True') { $issues.Add("ledger.verdictOk=$($led.verdictOk)") }
  if ([string]$led.conservationOk -ne 'True') { $issues.Add("ledger.conservationOk=$($led.conservationOk)") }
}
# 并发/事件一致性（尽力核对，不替代 Oracle 全量不变量）
foreach ($a in $att) {
  $role = [string](Get-Val $a 'role'); $phase = [string](Get-Val $a 'phase')
  $match = @($rAtt | Where-Object { [string](Get-Val $_ 'role') -eq $role -and [string](Get-Val $_ 'phase') -eq $phase -and [string](Get-Val $_ 'outcome') -eq [string](Get-Val $a 'outcome') })
  if ($match.Count -eq 0) { $issues.Add("attempts.jsonl 中 $role/$phase/$([string](Get-Val $a 'outcome')) 在轮次记录中无对应项") }
}

$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine("# 轮次重建：$RunId / $CaseId / 第 $Round 轮")
[void]$sb.AppendLine()
[void]$sb.AppendLine("- 报告目录：``$ReportDir``")
[void]$sb.AppendLine("- 种子：scheduleId=$($seed.scheduleId)，ticketCount=$($seed.ticketCount)，initialRemaining=$($seed.initialRemaining)，initialExistingRows=$($seed.initialExistingRows)")
[void]$sb.AppendLine("- 账目行（ledger.csv）：$(if ($null -eq $led) { '（缺失）' } else { "newRows=$($led.newRows)，finalRemaining=$($led.finalRemaining)，expectedFinalRemaining=$($led.expectedFinalRemaining)，conservationOk=$($led.conservationOk)，verdictOk=$($led.verdictOk)，violationRuleIds=[$($led.violationRuleIds)]" })")
[void]$sb.AppendLine("- 轮次记录 rows：$(($seed.rows | ForEach-Object { "$($_.owner):$($_.reservationId)" }) -join ', ')，finalRemaining=$($seed.finalRemaining)")
[void]$sb.AppendLine()
[void]$sb.AppendLine('## 事件（attempts.jsonl）')
[void]$sb.AppendLine()
[void]$sb.AppendLine('| # | role | phase | via | outcome | http | code | remaining | reservationId | durationMs |')
[void]$sb.AppendLine('|---|---|---|---|---|---|---|---|---|---|')
foreach ($a in ($att | Sort-Object { [int](Get-Val $_ 'attempt') })) {
  [void]$sb.AppendLine("| $([int](Get-Val $a 'attempt')) | $([string](Get-Val $a 'role')) | $([string](Get-Val $a 'phase')) | $([string](Get-Val $a 'via')) | $([string](Get-Val $a 'outcome')) | $([string](Get-Val $a 'httpStatus')) | $([string](Get-Val $a 'businessCode')) | $([string](Get-Val $a 'remaining')) | $([string](Get-Val $a 'reservationId')) | $([string](Get-Val $a 'durationMs')) |")
}
[void]$sb.AppendLine()
if ($rv.Count -gt 0) {
  [void]$sb.AppendLine('## 转发器事件（relay-events.jsonl）')
  [void]$sb.AppendLine()
  [void]$sb.AppendLine('| seq | event | role | reservationId | commitObserved | detail | latencyMs |')
  [void]$sb.AppendLine('|---|---|---|---|---|---|---|')
  foreach ($e in ($rv | Sort-Object { [int](Get-Val $_ 'seq') })) {
    [void]$sb.AppendLine("| $([string](Get-Val $e 'seq')) | $([string](Get-Val $e 'event')) | $([string](Get-Val $e 'role')) | $([string](Get-Val $e 'reservationId')) | $([string](Get-Val $e 'commitObserved')) | $([string](Get-Val $e 'detail')) | $([string](Get-Val $e 'latencyMs')) |")
  }
  [void]$sb.AppendLine()
}
[void]$sb.AppendLine('## 独立推算与交叉核对')
[void]$sb.AppendLine()
[void]$sb.AppendLine("- 成功响应数（outcome=SUCCESS）：$($successes.Count)；成功 ID 集合：[$($successIds -join ', ')]")
[void]$sb.AppendLine("- 推算新增有效行：$predictedNewRows；推算最终余座：$predictedFinal")
[void]$sb.AppendLine("- 与轮次记录/ledger.csv 核对：$(if ($issues.Count -eq 0) { 'PASS（一致）' } else { 'FAIL（' + ($issues -join '；') + '）' })")
[void]$sb.AppendLine()
$text = $sb.ToString()
if ($Out) { $dir = Split-Path -Parent $Out; if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }; Set-Content -LiteralPath $Out -Value $text -Encoding UTF8 }
Write-Output $text.TrimEnd()
if ($issues.Count -gt 0) { exit 1 }
exit 0
