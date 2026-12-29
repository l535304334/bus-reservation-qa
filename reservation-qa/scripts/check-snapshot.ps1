#Requires -Version 7.0
<#!
.SYNOPSIS
用 K01–K11 同一判定器（qa.Oracle）独立复验一份合成快照（可篡改快照验证判定器会失败）。
.DESCRIPTION
只读脚本：读取指定的快照 JSON（可从 <RunDir>/reports/<RunId>/k11-snapshots/ 复制后修改），
调用 qa.SnapshotCheckTest 运行 Oracle.evaluate，打印 SNAPSHOT_VERDICT 并以 0/1 退出：
- 判定结果与 -Expect 一致 → exit 0；
- 不一致或 Maven 执行失败 → exit 1。
不改写数据库/实例；仅 Maven 会重编译/运行测试并写 target/ 与 surefire 报告。
.PARAMETER File
待复验的快照 JSON 文件（如 full03/reports/full03/k11-snapshots/base.json 的副本）。
.PARAMETER Expect
期望判定：rejected（默认；坏快照应被拒绝）或 accepted（合法基线应通过）。
.EXAMPLE
pwsh -NoProfile -File scripts\check-snapshot.ps1 -File "$env:USERPROFILE\karate-qa-runs\full03\reports\full03\k11-snapshots\base.json" -Expect accepted
.EXAMPLE
（复制 base.json 后把 finalRemaining 改为 1，验证被 R01 等规则拒绝）
pwsh -NoProfile -File scripts\check-snapshot.ps1 -File .\mutated.json -Expect rejected
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$File,
  [ValidateSet('rejected', 'accepted')][string]$Expect = 'rejected',
  [string]$Mvn = '',
  [int]$TimeoutSec = 240
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$pom = Join-Path $repo 'pom.xml'
if (-not (Test-Path -LiteralPath $File)) { Write-Output "[FAIL] 快照文件不存在: $File"; exit 1 }
$snap = (Resolve-Path -LiteralPath $File).Path
if (-not $Mvn) {
  $cand = @((Get-Command mvn.cmd -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source), 'C:\Code\apache-maven-3.9.14\bin\mvn.cmd') | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
  if (-not $cand) { Write-Output '[FAIL] 找不到 mvn.cmd，可用 -Mvn 指定'; exit 1 }
  $Mvn = $cand[0]
}
# 环境坑：本机 mvn.cmd 在参数含非 ASCII 路径时可能引导失败，因此把快照复制到 ASCII 临时路径，
# 并以相对 `-f pom.xml` 在仓库目录内执行（不修改原快照）。
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-snapshot-" + [guid]::NewGuid().ToString('N') + '.json')
Copy-Item -LiteralPath $snap -Destination $tmp -Force
try {
  Push-Location $repo
  $out = & $Mvn -B -ntp -o -f pom.xml test '-Dtest=qa.SnapshotCheckTest' "-Dqa.snapshotFile=$tmp" "-Dqa.snapshotExpect=$Expect" 2>&1 | Out-String
  $ec = $LASTEXITCODE
} finally {
  Pop-Location
  Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}
$verdict = ($out -split "`r?`n" | Where-Object { $_ -match 'SNAPSHOT_VERDICT:' } | Select-Object -Last 1)
if (-not $verdict) { $verdict = '（未找到 SNAPSHOT_VERDICT 行）' }
Write-Output $verdict.Trim()
if ($ec -eq 0 -and $verdict -match 'SNAPSHOT_VERDICT:\s+(ACCEPTED|REJECTED)') {
  $actual = $Matches[1].ToLowerInvariant()
  $want = if ($Expect -eq 'accepted') { 'accepted' } else { 'rejected' }
  if ($actual -eq $want) { Write-Output "RESULT: PASS（期望 $Expect，实际 $actual，快照 $snap）"; exit 0 }
  Write-Output "RESULT: FAIL（期望 $Expect，实际 $actual，快照 $snap）"; exit 1
}
Write-Output "RESULT: FAIL（Maven exit=$ec，期望 $Expect）"
Write-Output ($out -split "`r?`n" | Where-Object { $_ -match 'ERROR|FAIL|Tests run|期望' } | Select-Object -Last 8 | Out-String)
exit 1
