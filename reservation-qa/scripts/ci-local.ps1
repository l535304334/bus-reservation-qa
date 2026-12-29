#Requires -Version 7.0
<#
.SYNOPSIS
本地等价执行 .github/workflows/ci.yml 的离线检查（不启动 MySQL/Redis/后端，不联网）。

.DESCRIPTION
依次执行（任一步失败则退出 1；成功输出 [OK] 并退出 0）：
1) Maven 离线 test-compile（mvn -o -B -ntp -f pom.xml test-compile）；
2) 5 份 K11 快照的 Oracle 独立判定（scripts/check-snapshot.ps1）：
   base.json 期望 accepted；bad1-duplicate-row / bad2-remaining / bad3-cross-user / bad4-duplicate-id 期望 rejected；
3) 发布仓库范围敏感信息扫描（scripts/share-scan.ps1，默认目标，期望 0 命中）。
扫描输出写入 reservation-qa\target\ci\ci-share-scan.txt（target 已被 .gitignore 忽略）。
说明：本脚本只覆盖无需运行实例的检查；完整 K01–K12、限流/超时探针与净空观测需要
start.ps1 启动隔离实例后由 verify.ps1 -Suite full|selftest|probe 执行。
.EXAMPLE
pwsh -NoProfile -File scripts\ci-local.ps1
#>
[CmdletBinding()]
param(
  [string]$Mvn = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }

$repo = Split-Path -Parent $PSScriptRoot
$outDir = Join-Path $repo 'target\ci'
[void](New-Item -ItemType Directory -Path $outDir -Force)
$script:FailedSteps = 0

function Invoke-CiStep {
  param([string]$Name, [scriptblock]$Body)
  Write-Host "==> $Name"
  try {
    & $Body
  } catch {
    Write-Host "[FAIL] $Name : $($_.Exception.Message)"
    $script:FailedSteps++
  }
}

Invoke-CiStep 'mvn -o test-compile' {
  Push-Location $repo
  try {
    if ($Mvn) { & $Mvn -B -ntp -o -f pom.xml test-compile } else { & mvn -B -ntp -o -f pom.xml test-compile }
    if ($LASTEXITCODE -ne 0) { throw "mvn test-compile exit=$LASTEXITCODE" }
  } finally { Pop-Location }
}

$fixtures = Join-Path $repo 'fixtures\k11-snapshots'
$cases = @(
  @{ File = 'base.json'; Expect = 'accepted' },
  @{ File = 'bad1-duplicate-row.json'; Expect = 'rejected' },
  @{ File = 'bad2-remaining.json'; Expect = 'rejected' },
  @{ File = 'bad3-cross-user.json'; Expect = 'rejected' },
  @{ File = 'bad4-duplicate-id.json'; Expect = 'rejected' }
)
foreach ($c in $cases) {
  $case = $c
  Invoke-CiStep "snapshot $($case.File) expect $($case.Expect)" {
    $cargs = @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'check-snapshot.ps1'), '-File', (Join-Path $fixtures $case.File), '-Expect', $case.Expect)
    if ($Mvn) { $cargs += @('-Mvn', $Mvn) }
    & pwsh @cargs
    if ($LASTEXITCODE -ne 0) { throw "check-snapshot exit=$LASTEXITCODE" }
  }
}

Invoke-CiStep 'share-scan repo' {
  $out = Join-Path $outDir 'ci-share-scan.txt'
  & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'share-scan.ps1') -Out $out
  if ($LASTEXITCODE -ne 0) { throw "share-scan exit=$LASTEXITCODE" }
}

if ($script:FailedSteps -gt 0) {
  Write-Host "[FAIL] ci-local: $($script:FailedSteps) step(s) failed"
  exit 1
}
Write-Host '[OK] ci-local: all checks passed'
exit 0
