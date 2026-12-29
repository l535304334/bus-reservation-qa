#requires -Version 7.0
<#
.SYNOPSIS
  只读预检：工具链、端口、上游快照、运行根与仓库布局。

.DESCRIPTION
  preflight.ps1 [-RunsRoot <path>] [-JsonOut <path>] [-SkipHarness] [-RunId <id>]

  检查项：
    1. 工具链：Java 17+、Maven、Node >= 22、MySQL 8 二进制、Redis 二进制
    2. 固定端口空闲：13316(MySQL) / 16389(Redis) / 18088(API) / 18089(Relay)
    3. 上游快照存在、git 工作树干净、关键文件齐全
    4. 运行根路径为 ASCII/无空格、可写、位于仓库与上游快照之外；
       可选 -RunId <id> 时预检目标运行目录状态（合法且可用 → PASS；已存在 → WARN 提示但预检仍通过，
       start.ps1 会拒绝覆盖已有目录；RunId 不合法 → FAIL 且退出 1）。不传 -RunId 时行为不变。
    5. reservation-qa 布局：pom.xml、scripts、harness（src/test/java/qa/*.java + src/test/resources/features/*.feature）
  全部通过退出 0，否则退出 1。本脚本只读，不启动/停止任何服务。
#>
[CmdletBinding()]
param(
    [string]$RunsRoot,
    [string]$JsonOut,
    [switch]$SkipHarness,
    [string]$RunId
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
try { $OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }

. (Join-Path $PSScriptRoot '_common.ps1')

$checks = [System.Collections.Generic.List[object]]::new()
function Add-Check {
    param([string]$Id, [string]$Name, [bool]$Ok, [string]$Detail, [ValidateSet('PASS', 'WARN', 'FAIL')][string]$Status = '')
    $status = if ($Status) { $Status } elseif ($Ok) { 'PASS' } else { 'FAIL' }
    $checks.Add([pscustomobject]@{ Id = $Id; Name = $Name; Status = $status; Detail = $Detail })
}

Write-QaBanner 'Karate 班线预订可靠性测试 - 环境预检 (preflight)'
Write-Host "工程根: $($script:QaProjectRoot)"
Write-Host "仓库根: $($script:QaRepoRoot)"
Write-Host "上游快照: $($script:QaUpstreamRoot)"
Write-Host ''

$resolvedRunsRoot = Resolve-RunsRootPath -RunsRoot $RunsRoot
Write-Host "运行根: $resolvedRunsRoot"
Write-Host ''

# ---------- 1. 工具链 ----------
Write-QaStep '1/5 工具链版本'
$versions = [ordered]@{}

# Java
try {
    $java = Resolve-Java
    if (-not $java) {
        Add-Check 'tool.java' 'Java' $false '未找到 java'
    } else {
        $raw = Get-ToolVersionText -FilePath $java -Arguments @('-version')
        $major = 0; $verText = '未知'
        if ($raw -match 'version "([0-9]+)(?:\.([0-9]+))?(?:\.([0-9]+))?') {
            $major = [int]$Matches[1]
            if ($major -eq 1 -and $Matches[2]) { $major = [int]$Matches[2] }
            $verText = $Matches[0] -replace '^version "', '' -replace '"$', ''
            $versions['java'] = $verText
        }
        Add-Check 'tool.java' 'Java 17+' ($major -ge 17) "$verText ($java)"
    }
} catch { Add-Check 'tool.java' 'Java 17+' $false "检测异常: $($_.Exception.Message)" }

# Maven
try {
    $mvn = Resolve-Maven
    if (-not $mvn) {
        Add-Check 'tool.maven' 'Maven' $false '未找到 mvn.cmd'
    } else {
        $raw = Get-ToolVersionText -FilePath $mvn -Arguments @('-v')
        $verText = '未知'; $ok = $false
        if ($raw -match 'Apache Maven ([0-9]+\.[0-9]+\.[0-9]+[^\s]*)') {
            $verText = $Matches[1]
            $p = $Matches[1] -split '\.'
            $ok = (([int]$p[0] -gt 3) -or ([int]$p[0] -eq 3 -and [int]$p[1] -ge 6))
            $versions['maven'] = $verText
        }
        Add-Check 'tool.maven' 'Maven 3.6+' $ok "$verText ($mvn)"
    }
} catch { Add-Check 'tool.maven' 'Maven 3.6+' $false "检测异常: $($_.Exception.Message)" }

# Node
try {
    $node = Resolve-Node
    if (-not $node) {
        Add-Check 'tool.node' 'Node >= 22' $false '未找到 node.exe（优先真实 exe，避免 DSH shim）'
    } else {
        $raw = Get-ToolVersionText -FilePath $node -Arguments @('--version')
        $major = 0; $verText = '未知'
        if ($raw -match 'v?([0-9]+)\.([0-9]+)\.([0-9]+)') {
            $major = [int]$Matches[1]; $verText = "$($Matches[1]).$($Matches[2]).$($Matches[3])"
            $versions['node'] = $verText
        }
        Add-Check 'tool.node' 'Node >= 22' ($major -ge 22) "$verText ($node)"
    }
} catch { Add-Check 'tool.node' 'Node >= 22' $false "检测异常: $($_.Exception.Message)" }

# MySQL
try {
    $my = Resolve-MySqlBinaries
    if (-not $my) {
        Add-Check 'tool.mysql' 'MySQL 8 二进制' $false '未找到 mysqld.exe/mysql.exe/mysqladmin.exe'
    } else {
        $raw = Get-ToolVersionText -FilePath $my.MySqlD -Arguments @('--version')
        $verText = '未知'; $ok = $false
        if ($raw -match 'Ver ([0-9]+\.[0-9]+\.[0-9]+)') {
            $verText = $Matches[1]; $ok = $Matches[1].StartsWith('8.')
            $versions['mysql'] = $verText
        }
        Add-Check 'tool.mysql' 'MySQL 8 二进制' $ok "$verText ($($my.Basedir))"
    }
} catch { Add-Check 'tool.mysql' 'MySQL 8 二进制' $false "检测异常: $($_.Exception.Message)" }

# Redis
try {
    $rd = Resolve-RedisBinaries
    if (-not $rd) {
        Add-Check 'tool.redis' 'Redis 二进制' $false '未找到 redis-server.exe/redis-cli.exe'
    } else {
        $raw = Get-ToolVersionText -FilePath $rd.Server -Arguments @('--version')
        $verText = '未知'
        if ($raw -match 'v=([0-9]+\.[0-9]+\.[0-9]+)') { $verText = $Matches[1]; $versions['redis'] = $verText }
        Add-Check 'tool.redis' 'Redis 二进制' $true "$verText ($(Split-Path -Parent $rd.Server))"
    }
} catch { Add-Check 'tool.redis' 'Redis 二进制' $false "检测异常: $($_.Exception.Message)" }

# ---------- 2. 端口 ----------
Write-QaStep '2/5 固定端口空闲检查 (仅 127.0.0.1)'
$portMap = [ordered]@{
    'port.mysql' = @(13316, 'MySQL')
    'port.redis' = @(16389, 'Redis')
    'port.api'   = @(18088, '后端 API')
    'port.relay' = @(18089, '测试转发器')
}
foreach ($id in $portMap.Keys) {
    $port = [int]$portMap[$id][0]; $label = [string]$portMap[$id][1]
    try {
        $listeners = @(Get-PortListeners -Port $port)
        if ($listeners.Count -eq 0) {
            Add-Check $id "$label 端口 $port" $true '空闲'
        } else {
            $desc = ($listeners | ForEach-Object { "PID=$($_.ProcessId) $($_.Name) @ $($_.Address)" }) -join '; '
            Add-Check $id "$label 端口 $port" $false "被占用: $desc"
        }
    } catch { Add-Check $id "$label 端口 $port" $false "检测异常: $($_.Exception.Message)" }
}

# ---------- 3. 上游快照 ----------
Write-QaStep '3/5 上游快照'
try {
    $upOk = Test-Path -LiteralPath $script:QaUpstreamRoot -PathType Container
    Add-Check 'upstream.exists' '上游快照存在' $upOk $script:QaUpstreamRoot
    if ($upOk) {
        $required = [ordered]@{
            'pom.xml'            = $script:QaUpstreamPom
            'init.sql'           = (Join-Path $script:QaUpstreamSqlDir 'init.sql')
            'tests/bus_line_test.mjs'   = (Join-Path $script:QaUpstreamTestsDir 'bus_line_test.mjs')
            'tests/test-suite.mjs'      = (Join-Path $script:QaUpstreamTestsDir 'test-suite.mjs')
        }
        foreach ($k in $required.Keys) {
            Add-Check "upstream.file.$k" "上游文件 $k" (Test-Path -LiteralPath $required[$k] -PathType Leaf) $required[$k]
        }
        $missingSql = @()
        foreach ($f in $script:QaSqlOrder) {
            $p = Join-Path $script:QaUpstreamSqlDir $f
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $missingSql += $f }
        }
        Add-Check 'upstream.sql' '8 个 SQL 文件齐全' ($missingSql.Count -eq 0) $(if ($missingSql.Count -eq 0) { ($script:QaSqlOrder -join ', ') } else { "缺失: $($missingSql -join ', ')" })

        $gitExe = (Get-Command -Name 'git' -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if (-not $gitExe) {
            Add-Check 'upstream.clean' '上游 git 工作树干净' $false '未找到 git，无法确认工作树状态'
        } else {
            $rTop = Invoke-QaProcess -FilePath $gitExe -Arguments @('-C', $script:QaUpstreamRoot, 'rev-parse', '--show-toplevel') -TimeoutSeconds 30
            $top = ([string]$rTop.Text).Trim()
            $isRepo = ($rTop.ExitCode -eq 0) -and $top
            if ($isRepo) {
                $rSt = Invoke-QaProcess -FilePath $gitExe -Arguments @('-C', $script:QaUpstreamRoot, 'status', '--porcelain') -TimeoutSeconds 30
                $dirty = @(([string]$rSt.Text) -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
                $rHead = Invoke-QaProcess -FilePath $gitExe -Arguments @('-C', $script:QaUpstreamRoot, 'rev-parse', '--short', 'HEAD') -TimeoutSeconds 30
                $head = ([string]$rHead.Text).Trim()
                if ($dirty.Count -eq 0) {
                    Add-Check 'upstream.clean' '上游 git 工作树干净' $true "HEAD=$head，无改动/未跟踪文件"
                } else {
                    Add-Check 'upstream.clean' '上游 git 工作树干净' $false "HEAD=$head，存在 $($dirty.Count) 项改动: $((($dirty | Select-Object -First 5) -join '; '))"
                }
            } else {
                Add-Check 'upstream.clean' '上游 git 工作树干净' $false "不是 git 仓库或无法读取: $top"
            }
        }
    }
} catch { Add-Check 'upstream.error' '上游快照检查' $false "检测异常: $($_.Exception.Message)" }

# ---------- 4. 运行根 ----------
$runIdRequested = -not [string]::IsNullOrEmpty($RunId)
Write-QaStep $(if ($runIdRequested) { "4/5 运行根与目标 RunId 状态（RunId=$RunId）" } else { '4/5 运行根' })
$runIdValid = $null
try {
    $asciiOk = Test-AsciiNoSpace -Path $resolvedRunsRoot
    Add-Check 'runsroot.ascii' '运行根 ASCII 且无空格' $asciiOk $resolvedRunsRoot
    $outside = -not ((Test-PathInside -Child $resolvedRunsRoot -Parent $script:QaRepoRoot) -or (Test-PathInside -Child $resolvedRunsRoot -Parent $script:QaUpstreamRoot))
    Add-Check 'runsroot.outside' '运行根在仓库/上游快照之外' $outside "$resolvedRunsRoot"
    if (-not (Test-Path -LiteralPath $resolvedRunsRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $resolvedRunsRoot -Force)
    }
    $probe = Join-Path $resolvedRunsRoot (".preflight-probe-" + (New-RandomHex -Bytes 4))
    [System.IO.File]::WriteAllText($probe, 'ok')
    Remove-Item -LiteralPath $probe -Force
    Add-Check 'runsroot.writable' '运行根可写' $true "$resolvedRunsRoot"

    # 可选 -RunId：提前暴露“RunId 非法 / 目标目录已存在（重复）”两类问题。
    if ($runIdRequested) {
        $runIdValid = Test-RunIdValid -RunId $RunId
        if (-not $runIdValid) {
            Add-Check 'runid.valid' 'RunId 合法' $false "非法 RunId '$RunId'：需匹配 $($script:QaRunIdPattern)（小写字母/数字/下划线，3–32 位，字母或数字开头）"
        } else {
            Add-Check 'runid.valid' 'RunId 合法' $true $RunId
            $targetRunDir = Join-Path $resolvedRunsRoot $RunId
            if (Test-Path -LiteralPath $targetRunDir) {
                $instStatus = ''
                $instJson = Join-Path $targetRunDir 'instance.json'
                if (Test-Path -LiteralPath $instJson -PathType Leaf) {
                    try { $inst = Read-JsonFile -Path $instJson; $instStatus = [string]$inst.status } catch { }
                }
                $stateText = if ($instStatus) { "instance.json status=$instStatus" } else { '目录非空但无 instance.json' }
                Add-Check 'runid.available' "目标运行目录 $RunId" $true "$targetRunDir —— 警告：目录已存在（$stateText）；重复运行会被 start.ps1 拒绝，请换新 RunId" -Status 'WARN'
            } else {
                Add-Check 'runid.available' "目标运行目录 $RunId" $true "$targetRunDir —— 尚未使用，可用于新实例"
            }
        }
    }
} catch { Add-Check 'runsroot.writable' '运行根可写' $false "检测异常: $($_.Exception.Message)" }

# ---------- 5. 仓库布局 ----------
Write-QaStep '5/5 reservation-qa 仓库布局'
try {
    $layout = [ordered]@{}
    $layout['pom.xml'] = $script:QaRepoPom
    $layout['scripts/_common.ps1'] = (Join-Path $script:QaScriptsDir '_common.ps1')
    $layout['scripts/preflight.ps1'] = (Join-Path $script:QaScriptsDir 'preflight.ps1')
    $layout['scripts/start.ps1'] = (Join-Path $script:QaScriptsDir 'start.ps1')
    $layout['scripts/stop.ps1'] = (Join-Path $script:QaScriptsDir 'stop.ps1')
    $layout['scripts/verify.ps1'] = (Join-Path $script:QaScriptsDir 'verify.ps1')
    $missing = @()
    foreach ($k in $layout.Keys) { if (-not (Test-Path -LiteralPath $layout[$k] -PathType Leaf)) { $missing += $k } }
    Add-Check 'repo.layout' '关键文件 (pom/scripts)' ($missing.Count -eq 0) $(if ($missing.Count -eq 0) { 'pom.xml + scripts 齐全' } else { "缺失: $($missing -join ', ')" })

    if ($SkipHarness) {
        Write-QaLog '已指定 -SkipHarness：跳过 harness 存在性检查（仅用于脚本开发期自测）' 'WARN'
    } else {
        $harnessProbe = @(
            @{ Id = 'harness.pom'; Name = 'harness pom.xml'; Ok = (Test-Path -LiteralPath $script:QaRepoPom -PathType Leaf); Detail = $script:QaRepoPom },
            @{ Id = 'harness.java'; Name = 'harness src/test/java/qa/*.java'; Ok = (@(Get-ChildItem -LiteralPath (Join-Path $script:QaRepoRoot 'src\test\java\qa') -Filter '*.java' -File -ErrorAction SilentlyContinue).Count -gt 0); Detail = (Join-Path $script:QaRepoRoot 'src\test\java\qa') },
            @{ Id = 'harness.feature'; Name = 'harness src/test/resources/features/*.feature'; Ok = (@(Get-ChildItem -LiteralPath (Join-Path $script:QaRepoRoot 'src\test\resources\features') -Filter '*.feature' -File -ErrorAction SilentlyContinue).Count -gt 0); Detail = (Join-Path $script:QaRepoRoot 'src\test\resources\features') }
        )
        foreach ($h in $harnessProbe) { Add-Check $h.Id $h.Name ([bool]$h.Ok) $h.Detail }
    }
} catch { Add-Check 'repo.error' '仓库布局检查' $false "检测异常: $($_.Exception.Message)" }

# ---------- 输出 ----------
Write-Host ''
Write-Host '预检结果：' -ForegroundColor Cyan
$idx = 0
foreach ($c in $checks) {
    $idx++
    $color = switch ($c.Status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
    Write-Host ("  [{0}] {1}  {2}" -f $c.Status, $c.Name, $c.Detail) -ForegroundColor $color
}
$failed = @($checks | Where-Object { $_.Status -eq 'FAIL' })
$warned = @($checks | Where-Object { $_.Status -eq 'WARN' })
$passedCount = @($checks | Where-Object { $_.Status -eq 'PASS' }).Count
Write-Host ''
if ($versions.Count -gt 0) {
    $verLine = ($versions.Keys | ForEach-Object { "$_=$($versions[$_])" }) -join ', '
    Write-Host "版本信息: $verLine"
}
if ($failed.Count -eq 0) {
    if ($warned.Count -gt 0) {
        Write-QaLog "预检通过：$passedCount/$($checks.Count) 项 PASS，$($warned.Count) 项 WARN（不阻塞）" 'WARN'
        foreach ($w in $warned) { Write-QaLog "  WARN $($w.Name): $($w.Detail)" 'WARN' }
    } else {
        Write-QaLog "预检通过：$passedCount/$($checks.Count) 项全部 PASS" 'OK'
    }
} else {
    Write-QaLog "预检失败：$passedCount/$($checks.Count) 项通过，$($failed.Count) 项 FAIL，$($warned.Count) 项 WARN" 'FAIL'
    foreach ($f in $failed) { Write-QaLog "  FAIL $($f.Name): $($f.Detail)" 'FAIL' }
}

if ($JsonOut) {
    $outPath = $JsonOut
    if (-not [System.IO.Path]::IsPathRooted($outPath)) { $outPath = Join-Path (Get-Location).Path $outPath }
    $obj = [ordered]@{
        script        = 'preflight.ps1'
        timestamp     = (Get-Date).ToString('o')
        runsRoot      = $resolvedRunsRoot
        repoRoot      = $script:QaRepoRoot
        upstreamRoot  = $script:QaUpstreamRoot
        versions      = $versions
        checks        = @($checks)
        passCount     = $passedCount
        failCount     = $failed.Count
        warnCount     = $warned.Count
        runIdRequested = $runIdRequested
        runId         = $(if ($runIdRequested) { $RunId } else { $null })
        runIdValid    = $runIdValid
        ok            = ($failed.Count -eq 0)
        harnessSkipped = [bool]$SkipHarness
    }
    try {
        Write-JsonFile -Path $outPath -Object $obj
        Write-QaLog "预检 JSON 已写入: $outPath"
    } catch {
        Write-QaLog "写入 JsonOut 失败: $($_.Exception.Message)" 'WARN'
    }
}

if ($failed.Count -eq 0) { exit 0 } else { exit 1 }
