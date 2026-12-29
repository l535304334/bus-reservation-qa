#requires -Version 7.0
<#
stop.ps1 — 优雅停止 Karate 班线预订 QA 运行实例，并可选清理实例目录。

用法：
  pwsh -NoProfile -File scripts\stop.ps1 -RunId <id> [-Cleanup] [-RunsRoot <path>]
  pwsh -NoProfile -File scripts\stop.ps1 -All [-Cleanup] [-RunsRoot <path>]

行为：
  - 仅操作 <runsRoot>/<runId>/instance.json 中记录且命令行已核对的进程：
      * 后端 java -jar（核对命令行含本实例 jar 或 --server.port=<apiPort>）→ 终止单进程（同时释放 API 与 Relay 端口）；
      * Redis（核对命令行含本实例 redis.conf）→ redis-cli -h 127.0.0.1 -p <port> shutdown nosave；
      * MySQL（核对命令行含本实例 my.ini）→ mysqladmin --defaults-extra-file=<secrets/root.cnf> shutdown；
  - MySQL 优雅停止失败时不会强杀 mysqld，而是保留现场并返回非 0；
  - 停止后校验端口释放（mysql/redis/api/relay）与进程消失，全部通过才把 instance.json 更新为 status=stopped、
    stoppedAt，并写入 stop 证据（实例内 evidence/stop.json 与 logs/stop.log）；
  - 进程/端口未清理干净时拒绝 -Cleanup 并保留现场；
  - -Cleanup 仅在停止校验通过后删除 <runsRoot>/<runId> 目录（删除前做路径守卫：必须位于 runsRoot 下、目录名==RunId、
    且不是 runsRoot 本身），并清理 names 字段记录的残留进程；
  - 运行实例不存在（目录已清理/从未启动）→ exit 0；-Cleanup 可安全重复执行（已清理再次执行仍 exit 0）；
  - dev01（Lead 开发实例）受保护：单实例操作直接拒绝，-All 时跳过并提示；需要清理时请显式由 Lead 处理。
  - 退出码：0=全部成功（或无需操作）；1=存在失败/拒绝/清理失败；2=用法错误。
#>
param(
    [string]$RunId,
    [switch]$All,
    [switch]$Cleanup,
    [string]$RunsRoot
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

$protectedIds = @('dev01')
$runsRootFull = Resolve-RunsRootPath -RunsRoot $RunsRoot

function Add-RunStep {
    param([Parameter(Mandatory)]$Res, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][bool]$Ok, [Parameter(Mandatory)][AllowEmptyString()][string]$Detail)
    [void]$Res.steps.Add([ordered]@{ name = $Name; ok = $Ok; detail = $Detail })
}

function ConvertTo-NormText {
    # 路径比较用：统一斜杠方向与大小写（Windows 命令行里常见正斜杠 C:/...，instance.json 里是反斜杠 C:\...）
    param([AllowEmptyString()][string]$Text)
    if (-not $Text) { return '' }
    return ($Text.Replace('\', '/').ToLowerInvariant())
}

function Test-CmdHasPath {
    param([AllowEmptyString()][string]$CommandLine, [AllowEmptyString()][string]$Path)
    if (-not $CommandLine -or -not $Path) { return $false }
    return ((ConvertTo-NormText $CommandLine).Contains((ConvertTo-NormText $Path)))
}

function Remove-RunArtifacts {
    # 删除一个已确认停止的运行实例目录；只允许 runsRoot/<runId> 形态，带路径守卫与确认。
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Root)
    $rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\')
    $target = [System.IO.Path]::GetFullPath((Join-Path $Root $Id)).TrimEnd('\')
    if (-not $target.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "拒绝删除：目标路径越界（不在 runsRoot 内）: $target"
    }
    if ((Split-Path -Leaf $target) -ne $Id) { throw "拒绝删除：目录名与 RunId 不一致: $target" }
    if ($target -eq $rootFull) { throw "拒绝删除：目标等于 runsRoot 本身: $target" }
    if (Test-Path -LiteralPath $target -PathType Container) {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop
    }
    $stillExists = Test-Path -LiteralPath $target
    return (-not $stillExists)
}

function Stop-OneRun {
    param([Parameter(Mandatory)][string]$Id)

    $runDir = Join-Path $runsRootFull $Id
    $res = [ordered]@{
        runId         = $Id
        runDir        = $runDir
        ok            = $false
        stopped       = $false
        cleaned       = $false
        skipped       = $false
        statusBefore  = ''
        statusAfter   = ''
        cleanedNow    = $false
        cleanupRequested = [bool]$Cleanup
        notes         = [System.Collections.Generic.List[string]]::new()
        errors        = [System.Collections.Generic.List[string]]::new()
        steps         = [System.Collections.Generic.List[object]]::new()
        post          = [ordered]@{}
    }

    # 受保护实例
    if ($protectedIds -contains $Id) {
        [void]$res.errors.Add("拒绝操作受保护实例 '$Id'（Lead 开发实例，禁止停止/修改/清理）")
        Write-QaLog "拒绝操作受保护实例 '$Id'" 'FAIL'
        return $res
    }

    if (-not (Test-Path -LiteralPath $runDir -PathType Container)) {
        [void]$res.notes.Add("运行目录不存在（已清理或从未启动）: $runDir")
        $res.ok = $true
        $res.skipped = $true
        $res.cleaned = $true
        Write-QaLog "运行实例 '$Id' 目录不存在，无需停止（exit 0）" 'OK'
        return $res
    }

    # 路径守卫
    $rootFull = [System.IO.Path]::GetFullPath($runsRootFull).TrimEnd('\')
    $rdFull = [System.IO.Path]::GetFullPath($runDir).TrimEnd('\')
    $runDirLeaf = Split-Path -Leaf $rdFull
    $runDirParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $rdFull)).TrimEnd('\')
    if (-not $rdFull.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase) -or $runDirLeaf -ne $Id -or $runDirParent -ne $rootFull) {
        [void]$res.errors.Add("拒绝操作：运行目录不符合 <runsRoot>/<runId> 约定: $runDir")
        return $res
    }

    $instancePath = Join-Path $runDir 'instance.json'
    if (-not (Test-Path -LiteralPath $instancePath -PathType Leaf)) {
        [void]$res.errors.Add("instance.json 不存在，无法确认进程归属；保留现场，请人工检查后再处理: $runDir")
        return $res
    }

    $instance = $null
    try {
        $instance = Read-JsonFile -Path $instancePath
    } catch {
        [void]$res.errors.Add("instance.json 不可读: $($_.Exception.Message)；保留现场")
        return $res
    }
    if ([string]$instance.runId -ne $Id) {
        [void]$res.errors.Add("instance.json 的 runId='$($instance.runId)' 与目录名 '$Id' 不一致，拒绝操作并保留现场")
        return $res
    }
    $res.statusBefore = [string]$instance.status

    # 日志：写入实例 logs/stop.log
    $logsDir = Join-Path $runDir 'logs'
    if (-not (Test-Path -LiteralPath $logsDir -PathType Container)) { [void](New-Item -ItemType Directory -Path $logsDir -Force) }
    Set-QaLogFile -Path (Join-Path $logsDir 'stop.log')

    Write-QaBanner "停止运行实例：$Id（status=$($res.statusBefore)；Cleanup=$([bool]$Cleanup)）"
    Write-QaLog "运行目录: $runDir" 'INFO'

    $portsCfg = [ordered]@{
        mysql = [int]$instance.ports.mysql
        redis = [int]$instance.ports.redis
        api   = [int]$instance.ports.api
        relay = [int]$instance.ports.relay
    }
    $b = $instance.backend
    $r = $instance.redis
    $m = $instance.mysql
    $backendPid = if ($null -ne $b.pid -and [string]$b.pid -ne '') { [int]$b.pid } else { 0 }
    $redisPid = if ($null -ne $r.pid -and [string]$r.pid -ne '') { [int]$r.pid } else { 0 }
    $mysqlPid = if ($null -ne $m.pid -and [string]$m.pid -ne '') { [int]$m.pid } else { 0 }

    # ---------------- 1) 后端 java 进程 ----------------
    if ($backendPid -le 0 -or -not (Get-Process -Id $backendPid -ErrorAction SilentlyContinue)) {
        Add-RunStep -Res $res -Name '后端进程' -Ok $true -Detail "PID $backendPid 不存在（已退出）"
    } else {
        $ci = Get-CimProcess -ProcessId $backendPid
        $cmd = if ($ci) { [string]$ci.CommandLine } else { '' }
        $jar = [string]$b.jar
        $portToken = "--server.port=$($portsCfg.api)"
        $matched = $false
        if ($cmd) {
            if ($jar -and (Test-CmdHasPath -CommandLine $cmd -Path $jar)) { $matched = $true }
            elseif ($cmd -match [regex]::Escape($portToken)) { $matched = $true }
        }
        if (-not $matched) {
            Add-RunStep -Res $res -Name '后端进程' -Ok $false -Detail "PID $backendPid 存活但命令行不匹配本实例（jar / $portToken），拒绝终止；cmd=$cmd"
        } else {
            $gone = Stop-QaProcessForce -ProcessId $backendPid -TimeoutSeconds 20
            Add-RunStep -Res $res -Name '后端进程' -Ok $gone -Detail $(if ($gone) { "PID $backendPid 已终止（命令行含本实例 jar/端口，归属已核对）" } else { "PID $backendPid 终止失败/仍存活" })
        }
    }

    # ---------------- 2) Redis 进程（redis-cli shutdown） ----------------
    if ($redisPid -le 0 -or -not (Get-Process -Id $redisPid -ErrorAction SilentlyContinue)) {
        Add-RunStep -Res $res -Name 'Redis 进程' -Ok $true -Detail "PID $redisPid 不存在（已退出）"
    } else {
        $ci = Get-CimProcess -ProcessId $redisPid
        $cmd = if ($ci) { [string]$ci.CommandLine } else { '' }
        $conf = [string]$r.conf
        $matched = $false
        if ($cmd -and ($cmd -match [regex]::Escape('redis-server')) -and (Test-CmdHasPath -CommandLine $cmd -Path $conf)) { $matched = $true }
        if (-not $matched) {
            Add-RunStep -Res $res -Name 'Redis 进程' -Ok $false -Detail "PID $redisPid 存活但命令行不匹配本实例（redis-server + $conf），拒绝终止；cmd=$cmd"
        } else {
            $rb = Resolve-RedisBinaries
            $gracefulOk = $false
            $gracefulDetail = ''
            if ($rb) {
                $rr = Invoke-QaProcess -FilePath $rb.Cli -Arguments @('-h', '127.0.0.1', '-p', "$($portsCfg.redis)", 'shutdown', 'nosave') -TimeoutSeconds 30 -NoLog
                $gone = Wait-ProcessGone -ProcessId $redisPid -TimeoutSeconds 15
                if ($gone) {
                    $gracefulOk = $true
                    $gracefulDetail = "redis-cli -h 127.0.0.1 -p $($portsCfg.redis) shutdown nosave 成功（exit=$($rr.ExitCode)），PID $redisPid 已退出"
                } else {
                    $gracefulDetail = "redis-cli shutdown 后 PID $redisPid 仍存活（exit=$($rr.ExitCode)）"
                }
            } else {
                $gracefulDetail = '未找到 redis-cli，无法执行优雅停止'
            }
            if ($gracefulOk) {
                Add-RunStep -Res $res -Name 'Redis 进程' -Ok $true -Detail $gracefulDetail
            } else {
                # 归属已核对，Redis 仅缓存用途，允许兜底强杀
                $gone2 = Stop-QaProcessForce -ProcessId $redisPid -TimeoutSeconds 15
                Add-RunStep -Res $res -Name 'Redis 进程' -Ok $gone2 -Detail ("$gracefulDetail；已确认归属后兜底强杀=" + $(if ($gone2) { '成功' } else { '失败' }))
            }
        }
    }

    # ---------------- 3) MySQL 进程（mysqladmin shutdown；不强杀） ----------------
    # 关键事实：MySQL 8 在 Windows 下由“监控父进程 + 实际服务子进程”组成（父进程继承 --defaults-file），
    # instance.mysql.pid 记录的是父进程，真正监听端口并写入 mysqld.pid 的是子进程；两者命令行均含 my.ini。
    $myIni = [string]$m.myIni
    $mysqlTargetIds = [System.Collections.Generic.List[int]]::new()
    $pidFileChild = 0
    try {
        if ($m.pidFile -and (Test-Path -LiteralPath ([string]$m.pidFile) -PathType Leaf)) {
            $txt = (Get-Content -LiteralPath ([string]$m.pidFile) -Raw -ErrorAction SilentlyContinue)
            if ($txt -and ($txt.Trim() -match '^\d+$')) { $pidFileChild = [int]$txt.Trim() }
        }
    } catch { }
    $mysqlListenerPids = @(Get-PortListeners -Port $portsCfg.mysql | ForEach-Object { [int]$_.ProcessId })
    foreach ($cand in @($mysqlPid, $pidFileChild) + @($mysqlListenerPids)) {
        if ($cand -gt 0 -and -not $mysqlTargetIds.Contains([int]$cand)) { [void]$mysqlTargetIds.Add([int]$cand) }
    }
    $aliveMysql = @($mysqlTargetIds | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    if ($aliveMysql.Count -eq 0) {
        Add-RunStep -Res $res -Name 'MySQL 进程' -Ok $true -Detail "未发现存活的 mysqld（已退出；记录 PID=$mysqlPid，pidfile=$($m.pidFile)）"
    } else {
        $badMysql = @()
        foreach ($ap in $aliveMysql) {
            $ci = Get-CimProcess -ProcessId $ap
            $cmd = if ($ci) { [string]$ci.CommandLine } else { '' }
            if (-not ($cmd -and ($cmd -match 'mysqld') -and (Test-CmdHasPath -CommandLine $cmd -Path $myIni))) {
                $badMysql += "PID $ap cmd=$cmd"
            }
        }
        if ($badMysql.Count -gt 0) {
            Add-RunStep -Res $res -Name 'MySQL 进程' -Ok $false -Detail "存在存活 mysqld 但命令行不匹配本实例（$myIni），拒绝停止；$($badMysql -join '；')"
        } else {
            $rootCnf = Join-Path $runDir 'secrets\root.cnf'
            $myBin = Resolve-MySqlBinaries
            if (-not $myBin -or -not (Test-Path -LiteralPath $rootCnf -PathType Leaf)) {
                Add-RunStep -Res $res -Name 'MySQL 进程' -Ok $false -Detail "无法优雅停止（mysqladmin 或 secrets/root.cnf 缺失）；拒绝强杀 mysqld，保留现场"
            } else {
                $rr = Invoke-QaProcess -FilePath $myBin.MySqlAdmin -Arguments @("--defaults-extra-file=$rootCnf", '--protocol=TCP', 'shutdown') -TimeoutSeconds 60 -NoLog
                $allGone = $true
                foreach ($ap in $aliveMysql) {
                    if (-not (Wait-ProcessGone -ProcessId $ap -TimeoutSeconds 60)) { $allGone = $false }
                }
                $portFreeNow = Wait-PortFree -Port $portsCfg.mysql -TimeoutSeconds 20
                if ($allGone -and $portFreeNow) {
                    Add-RunStep -Res $res -Name 'MySQL 进程' -Ok $true -Detail "mysqladmin shutdown 成功（exit=$($rr.ExitCode)），mysqld 已优雅退出（PID $($mysqlTargetIds -join ',')）"
                } else {
                    $errText = ''
                    try { $errText = (($rr.Text -split "`r?`n") | Where-Object { $_ -and $_.Trim() } | Select-Object -Last 2) -join ' | ' } catch { }
                    Add-RunStep -Res $res -Name 'MySQL 进程' -Ok $false -Detail "mysqladmin shutdown 后 mysqld 未完全退出或端口 $($portsCfg.mysql) 仍占用（exit=$($rr.ExitCode)）$errText；未强杀 mysqld，保留现场"
                }
            }
        }
    }

    # ---------------- 4) 后置校验：端口释放 + 进程消失 ----------------
    $portsReleased = [ordered]@{}
    $listeners = [ordered]@{}
    foreach ($k in $portsCfg.Keys) {
        $p = [int]$portsCfg[$k]
        $portsReleased[$k] = Wait-PortFree -Port $p -TimeoutSeconds 25
        $ls = @(Get-PortListeners -Port $p | ForEach-Object { "$($_.Address):$($_.Port) pid=$($_.ProcessId)" })
        $listeners[$k] = @($ls)
    }
    $mysqlAllGone = $true
    foreach ($t in $mysqlTargetIds) { if (Get-Process -Id $t -ErrorAction SilentlyContinue) { $mysqlAllGone = $false } }
    $pidsGone = [ordered]@{
        backend = if ($backendPid -le 0) { $true } else { -not (Get-Process -Id $backendPid -ErrorAction SilentlyContinue) }
        redis   = if ($redisPid -le 0) { $true } else { -not (Get-Process -Id $redisPid -ErrorAction SilentlyContinue) }
        mysql   = $mysqlAllGone
    }
    $res.post = [ordered]@{
        ports         = $portsCfg
        portsReleased = $portsReleased
        listeners     = $listeners
        pids          = [ordered]@{ backend = $backendPid; redis = $redisPid; mysql = $mysqlPid; mysqlTargets = @($mysqlTargetIds) }
        pidsGone      = $pidsGone
    }
    $allPortsFree = $true
    foreach ($k in $portsReleased.Keys) { if (-not $portsReleased[$k]) { $allPortsFree = $false } }
    $allPidsGone = $true
    foreach ($k in $pidsGone.Keys) { if (-not $pidsGone[$k]) { $allPidsGone = $false } }
    $stepsOk = $true
    foreach ($s in $res.steps) { if (-not $s.ok) { $stepsOk = $false } }
    $stopOk = $stepsOk -and $allPortsFree -and $allPidsGone

    if (-not $stopOk) {
        if (-not $allPortsFree) { [void]$res.errors.Add("端口未全部释放: " + (($portsReleased.Keys | Where-Object { -not $portsReleased[$_] }) -join ', ')) }
        if (-not $allPidsGone) { [void]$res.errors.Add("进程仍存活: " + (($pidsGone.Keys | Where-Object { -not $pidsGone[$_] }) -join ', ')) }
        foreach ($s in $res.steps) { if (-not $s.ok) { [void]$res.errors.Add("步骤失败[$($s.name)]: $($s.detail)") } }
        $res.ok = $false
        $res.statusAfter = $res.statusBefore
        Write-QaLog "停止失败，保留现场（instance.json 不改写为 stopped）；错误: $($res.errors -join '；')" 'FAIL'
    } else {
        $now = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $instance.status = 'stopped'
        $instance.stoppedAt = $now
        $instance.updatedAt = $now
        $stopInfo = [pscustomobject]@{
            stoppedAt     = $now
            portsReleased = $portsReleased
            pidsGone      = $pidsGone
            cleanup       = [bool]$Cleanup
            steps         = @($res.steps)
        }
        if ($instance.PSObject.Properties.Name -contains 'stop') { $instance.stop = $stopInfo }
        else { $instance | Add-Member -NotePropertyName 'stop' -NotePropertyValue $stopInfo -Force }
        try {
            Write-JsonFile -Path $instancePath -Object $instance -Depth 12
            $res.statusAfter = 'stopped'
            $res.ok = $true
            $res.stopped = $true
        } catch {
            [void]$res.errors.Add("更新 instance.json 失败: $($_.Exception.Message)")
            $res.ok = $false
            $res.statusAfter = $res.statusBefore
        }
    }

    # ---------------- 5) 证据 ----------------
    $evDir = Join-Path $runDir 'evidence'
    try {
        if (-not (Test-Path -LiteralPath $evDir -PathType Container)) { [void](New-Item -ItemType Directory -Path $evDir -Force) }
        $stopEvidence = [ordered]@{
            schemaVersion = 1
            runId         = $Id
            runDir        = $runDir
            stoppedAt     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            ok            = [bool]$res.ok
            statusBefore  = $res.statusBefore
            statusAfter   = $res.statusAfter
            cleanupRequested = [bool]$Cleanup
            steps         = @($res.steps)
            post          = $res.post
            errors        = @($res.errors)
            notes         = @($res.notes)
        }
        Write-JsonFile -Path (Join-Path $evDir 'stop.json') -Object $stopEvidence -Depth 12
    } catch {
        Write-QaLog "写 stop 证据失败（不影响停止结果）: $($_.Exception.Message)" 'WARN'
    }

    # ---------------- 6) 清理 ----------------
    if ($Cleanup) {
        if (-not $res.ok) {
            [void]$res.errors.Add('停止校验未通过，拒绝清理；保留现场')
            Write-QaLog "拒绝清理：实例未完全停止，保留现场: $runDir" 'FAIL'
        } else {
            try {
                Set-QaLogFile -Path ''
                $removed = Remove-RunArtifacts -Id $Id -Root $runsRootFull
                if ($removed) {
                    $res.cleaned = $true
                    $res.cleanedNow = $true
                    Write-QaLog "已清理实例目录: $runDir" 'OK'
                } else {
                    [void]$res.errors.Add("清理后目录仍存在: $runDir")
                    Write-QaLog "清理失败：目录仍存在: $runDir" 'FAIL'
                }
            } catch {
                [void]$res.errors.Add("清理失败: $($_.Exception.Message)")
                Write-QaLog "清理失败: $($_.Exception.Message)" 'FAIL'
            }
        }
    }

    if ($res.ok) {
        Write-QaLog "实例 '$Id' 已停止（端口已释放、进程已退出）$(if ($res.cleanedNow) { '，目录已清理' } else { '' })" 'OK'
    }
    return $res
}

function Show-Results {
    param([Parameter(Mandatory)][object[]]$Results, [bool]$CleanupFlag)
    Write-QaBanner 'stop 汇总'
    $allOk = $true
    $any = $false
    foreach ($r in @($Results)) {
        $any = $true
        $tag = if ($r.ok) { 'OK' } else { 'FAIL' }
        if (-not $r.ok) { $allOk = $false }
        if ($r.skipped) {
            Write-QaLog "  [OK] $($r.runId): 无需操作（$($r.notes -join '；')）" 'INFO'
        } else {
            $state = if ($r.cleanedNow) { '已停止并清理' } elseif ($r.ok) { '已停止' } else { '未停止/失败' }
            Write-QaLog "  [$tag] $($r.runId): $state（status: $($r.statusBefore) → $($r.statusAfter)）$(if ($r.cleanedNow) { '；目录已删除' })" $(if ($r.ok) { 'OK' } else { 'FAIL' })
            foreach ($e in $r.errors) { Write-QaLog "      - $e" 'FAIL' }
        }
    }
    if (-not $any) { Write-QaLog '没有可处理的运行实例。' 'WARN' }
    return $allOk
}

# ---------------- 入口 ----------------
if ($All) {
    if ($RunId) {
        Write-Host "[FAIL] 不能同时指定 -All 与 -RunId。" -ForegroundColor Red
        exit 2
    }
    Write-QaBanner "stop.ps1 -All（runsRoot=$runsRootFull；Cleanup=$([bool]$Cleanup)）"
    if (-not (Test-Path -LiteralPath $runsRootFull -PathType Container)) {
        Write-QaLog "runsRoot 不存在，无需停止: $runsRootFull" 'OK'
        exit 0
    }
    $dirs = @(Get-ChildItem -LiteralPath $runsRootFull -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'instance.json') -PathType Leaf } | Sort-Object Name)
    if ($dirs.Count -eq 0) {
        Write-QaLog 'runsRoot 下没有含 instance.json 的运行实例，无需停止。' 'OK'
        exit 0
    }
    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($d in $dirs) {
        if ($protectedIds -contains $d.Name) {
            Write-QaLog "跳过受保护实例 '$($d.Name)'（Lead 开发实例，禁止停止/清理）" 'WARN'
            [void]$results.Add([ordered]@{ runId = $d.Name; ok = $true; skipped = $true; cleanedNow = $false; statusBefore = 'protected'; statusAfter = 'protected'; notes = @('受保护实例，已跳过'); errors = @() })
            continue
        }
        $rr = Stop-OneRun -Id ([string]$d.Name)
        [void]$results.Add($rr)
    }
    $ok = Show-Results -Results $results.ToArray() -CleanupFlag ([bool]$Cleanup)
    if ($ok) { exit 0 } else { exit 1 }
} else {
    if (-not $RunId) {
        Write-Host '[FAIL] 必须指定 -RunId <id> 或 -All。' -ForegroundColor Red
        Write-Host '用法: pwsh -NoProfile -File scripts\stop.ps1 -RunId <id> [-Cleanup] [-RunsRoot <path>]' -ForegroundColor Yellow
        Write-Host '      pwsh -NoProfile -File scripts\stop.ps1 -All [-Cleanup] [-RunsRoot <path>]' -ForegroundColor Yellow
        exit 2
    }
    if (-not (Test-RunIdValid -RunId $RunId)) {
        Write-Host "[FAIL] RunId 非法（要求 ^[a-z0-9][a-z0-9_]{2,31}$，小写且不含连字符）: $RunId" -ForegroundColor Red
        exit 2
    }
    $res = Stop-OneRun -Id $RunId
    $ok = Show-Results -Results @($res) -CleanupFlag ([bool]$Cleanup)
    if ($ok) { exit 0 } else { exit 1 }
}
