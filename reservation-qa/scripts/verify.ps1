#requires -Version 7.0
<#
verify.ps1 — 针对已启动的运行实例执行判分夹具 / 上游回归套件，并产出证据。

用法：
  pwsh -NoProfile -File scripts\verify.ps1 -RunId <id> -Suite <smoke|full|selftest|upstream|probe> [-RunsRoot <path>]

套件定义（reservation-qa/docs/interface.md §2 verify）：
  smoke    : QA_SUITE=smoke（K03 + K07，期望退出码 0）
  full     : 上游 bus_line_test.mjs（readiness.env）→ 上游 test-suite.mjs --readiness（readiness2.env）
             → QA_SUITE=full（K01–K11）→ 四个负向自测（期望非零退出且含 K12_* 标记）
  selftest : QA_SUITE=selftest（K11 自检）+ 四个负向自测
  upstream : 仅上游 bus_line_test.mjs + test-suite.mjs --readiness
  probe    : QA_SUITE=probe，仅运行 qa.ResilienceProbeTest（-Dtest 过滤）：真实触发业务限流（601 次起 429/9002）
             与真实客户端超时（1500ms 黑洞 TCP）；期望退出码 0 + PROBE_RATE_LIMIT_CONFIRMED + PROBE_TIMEOUT_CONFIRMED。
             默认报告目录 reports/<runId>-probe；可与 full/selftest 顺序执行，不改变 K01–K12 用例计数。

约定：
  - 不停止/不重启/不重置实例，不修改 instance.json；运行前后校验后端存活与 instance.json 未被改写。
  - 不自动清理报告目录：ReportWriter 对非空目录会抛 REPORT_DIR_EXISTS，本脚本把该退出码与日志如实写入证据。
  - 报告目录（运行实例 <run>/reports/ 下；ReportWriter 拒绝非空目录）：
      full     → QA_REPORT_DIR = reports/<runId>            （attempts.jsonl / report.json / report.html / rounds/ 直接落在此）
      selftest → QA_REPORT_DIR = reports/<runId>            （harness 自动追加 selftest/ 子目录）
      negative → QA_REPORT_DIR = reports/<runId>            （harness 自动追加 negative-<kind>/ 子目录）
      smoke    → QA_REPORT_DIR = reports/<runId>-smoke      （独立目录，避免 smoke 产物污染 reports/<runId> 导致 full 失败）
      probe    → QA_REPORT_DIR = reports/<runId>-probe      （独立目录；probe.json/probe.md 落在此）
      surefire XML → full/selftest/negative 复制到 reports/<runId>/junit/<suite>/；
                     smoke/probe 复制到 reports/<runId>-{smoke,probe}/junit/<suite>/（每个套件独立子目录，互不覆盖）
    因此同一实例上可先 smoke 后 full；但 full 应先于 selftest/negative 运行（否则 reports/<runId> 下已有
    selftest/ 或 negative-*/ 子目录，full 会 REPORT_DIR_EXISTS）。同一 RunId 内重复运行同一套件时若报告目录非空，
    harness 会返回 REPORT_DIR_EXISTS，本脚本如实记录（不删除旧报告）。
  - 证据：<run>/evidence/verify-<suite>.json、verify-<suite>.md、verify-<suite>.run.log 与各步骤原始日志。
#>
param(
    [Parameter(Mandatory = $true)][string]$RunId,
    [Parameter(Mandatory = $true)][ValidateSet('smoke', 'full', 'selftest', 'upstream', 'probe')][string]$Suite,
    [string]$RunsRoot
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

$suiteName = $Suite.ToLowerInvariant()

# ---------------- 参数与实例存在性校验（失败时不触碰实例） ----------------
if (-not (Test-RunIdValid -RunId $RunId)) {
    Write-Host "[FAIL] RunId 非法（要求 ^[a-z0-9][a-z0-9_]{2,31}$，小写且不含连字符）: $RunId" -ForegroundColor Red
    exit 1
}
$runsRootFull = Resolve-RunsRootPath -RunsRoot $RunsRoot
$runDir = Join-Path $runsRootFull $RunId
$instancePath = Join-Path $runDir 'instance.json'
if (-not (Test-Path -LiteralPath $runDir -PathType Container)) {
    Write-Host "[FAIL] 运行实例目录不存在: $runDir（请先执行 start.ps1 -RunId $RunId）" -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $instancePath -PathType Leaf)) {
    Write-Host "[FAIL] 运行实例缺少 instance.json: $instancePath（实例未就绪或已损坏，请重新 start.ps1）" -ForegroundColor Red
    exit 1
}

$evidenceDir = Join-Path $runDir 'evidence'
if (-not (Test-Path -LiteralPath $evidenceDir -PathType Container)) { [void](New-Item -ItemType Directory -Path $evidenceDir -Force) }
$runLogPath = Join-Path $evidenceDir "verify-$suiteName.run.log"
if (Test-Path -LiteralPath $runLogPath) { Remove-Item -LiteralPath $runLogPath -Force }
Set-QaLogFile -Path $runLogPath

$script:Steps = [System.Collections.Generic.List[object]]::new()
$script:Failures = [System.Collections.Generic.List[string]]::new()
$script:Notes = [System.Collections.Generic.List[string]]::new()

$startedAt = Get-Date
$fatal = $null
$overallExit = 1
$expectedOverall = 0
$backendPort = 18088
$apiBase = ''
$relayBase = ''
$reportsRoot = ''
$smokeReportsRoot = ''
$probeReportsRoot = ''
$upstreamReports = ''
$junitRoot = ''
$probeJunitRoot = ''
$instance = $null
$instanceShaBefore = $null
$instanceShaAfter = $null
$instanceUnchanged = $null
$backendBefore = $null
$backendAfter = $null
$runEnv = $null
$readiness1 = $null
$readiness2 = $null
$tools = [ordered]@{}
$plan = @()
$script:NetwatchProc = $null
$script:NetwatchOut = ''
$script:NetwatchStop = ''

Write-QaBanner "verify 套件：$suiteName（RunId=$RunId）"

# ---------------- 局部辅助函数 ----------------
function Get-LocalBackendProbe {
    param([int]$Port)
    $out = [ordered]@{ ok = $false; statusCode = 0; error = '' }
    $probe = Get-HttpProbe -Url "http://127.0.0.1:$Port/api/bus-line/list" -TimeoutSec 8
    $out.statusCode = $probe.StatusCode
    $out.error = $probe.Error
    if ($probe.Ok) {
        try { $null = $probe.Body | ConvertFrom-Json; $out.ok = $true } catch { $out.error = 'HTTP 200 但响应体不是合法 JSON' }
    }
    return $out
}

function Get-EnvText {
    param([System.Collections.IDictionary]$Map, [string]$Key, [string]$Default = '')
    if ($null -eq $Map) { return $Default }
    if ($Map.Contains($Key)) {
        $v = [string]$Map[$Key]
        if ($v -ne '') { return $v }
    }
    return $Default
}

function New-HarnessEnv {
    param(
        [System.Collections.IDictionary]$RunEnvMap,
        [System.Collections.IDictionary]$ReadinessMap,
        [string]$SuiteValue,
        [string]$NegativeKind,
        [string]$ReportDir,
        [string]$RunDirPath,
        [string]$RunIdValue,
        [string]$ReadinessPath,
        [string]$Api,
        [string]$Relay,
        [string]$BackendLogPath
    )
    $e = @{}
    # run.env 全量透传（QA_* / MYSQL_* 等）；随后以显式值覆盖
    foreach ($k in @($RunEnvMap.Keys)) { $e[[string]$k] = [string]$RunEnvMap[$k] }
    # readiness.env 中的 JIANGNAN_*（A/B/管理员凭据等）
    foreach ($k in @($ReadinessMap.Keys)) {
        $ks = [string]$k
        if ($ks -match '^JIANGNAN_') { $e[$ks] = [string]$ReadinessMap[$k] }
    }
    $dbHost = Get-EnvText -Map $RunEnvMap -Key 'QA_DB_HOST' -Default '127.0.0.1'
    $dbPort = Get-EnvText -Map $RunEnvMap -Key 'QA_DB_PORT' -Default '13316'
    $dbIt = Get-EnvText -Map $RunEnvMap -Key 'QA_DB_IT'
    $e['QA_RUN_ID'] = $RunIdValue
    $e['QA_RUN_DIR'] = $RunDirPath
    $e['QA_REPORT_DIR'] = $ReportDir
    $e['QA_API_BASE'] = $Api
    $e['QA_RELAY_BASE'] = $Relay
    $e['QA_FIXTURE_ENV_FILE'] = $ReadinessPath
    $e['QA_BACKEND_LOG'] = $BackendLogPath
    $e['QA_FIXTURE_DB_HOST'] = $dbHost
    $e['QA_FIXTURE_DB_PORT'] = $dbPort
    $e['QA_FIXTURE_DB_NAME'] = $dbIt
    $e['QA_FIXTURE_DB_USER'] = Get-EnvText -Map $RunEnvMap -Key 'MYSQL_FIXTURE_USER'
    $e['QA_FIXTURE_DB_PASS'] = Get-EnvText -Map $RunEnvMap -Key 'MYSQL_FIXTURE_PASS'
    $e['QA_READONLY_DB_HOST'] = $dbHost
    $e['QA_READONLY_DB_PORT'] = $dbPort
    $e['QA_READONLY_DB_NAME'] = $dbIt
    $e['QA_READONLY_DB_USER'] = Get-EnvText -Map $RunEnvMap -Key 'MYSQL_READONLY_USER'
    $e['QA_READONLY_DB_PASS'] = Get-EnvText -Map $RunEnvMap -Key 'MYSQL_READONLY_PASS'
    $e['QA_REDIS_HOST'] = Get-EnvText -Map $RunEnvMap -Key 'QA_REDIS_HOST' -Default '127.0.0.1'
    $e['QA_REDIS_PORT'] = Get-EnvText -Map $RunEnvMap -Key 'QA_REDIS_PORT' -Default '16389'
    $e['QA_SUITE'] = $SuiteValue
    if ($NegativeKind) { $e['QA_NEGATIVE'] = $NegativeKind } else { if ($e.ContainsKey('QA_NEGATIVE')) { $e.Remove('QA_NEGATIVE') } }
    return $e
}

function New-UpstreamEnv {
    param(
        [System.Collections.IDictionary]$ReadinessMap,
        [string]$Api,
        [string]$ReportDir
    )
    $e = @{}
    foreach ($k in @($ReadinessMap.Keys)) {
        $ks = [string]$k
        if ($ks -match '^JIANGNAN_') { $e[$ks] = [string]$ReadinessMap[$k] }
    }
    $e['JIANGNAN_API_BASE'] = $Api
    $e['JIANGNAN_TEST_REPORT_DIR'] = $ReportDir
    return $e
}

function Get-SurefireXmlSnapshot {
    param([string]$SurefireDir)
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $SurefireDir -PathType Container) {
        foreach ($f in @(Get-ChildItem -LiteralPath $SurefireDir -Filter '*.xml' -File -ErrorAction SilentlyContinue)) { [void]$set.Add($f.Name) }
    }
    return ,$set
}

function Copy-SurefireXml {
    # 仅复制本次运行产生/更新的 surefire XML，避免把上次运行的陈旧文件混入；不删除 surefire 目录任何内容。
    param(
        [string]$SurefireDir,
        [System.Collections.Generic.HashSet[string]]$Before,
        [datetime]$RunStartUtc,
        [string]$TargetDir
    )
    $copied = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $SurefireDir -PathType Container)) { return $copied }
    $cut = $RunStartUtc.AddSeconds(-2)
    $files = @(Get-ChildItem -LiteralPath $SurefireDir -Filter '*.xml' -File -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        $isNew = (-not $Before.Contains($f.Name)) -or ($f.LastWriteTimeUtc -ge $cut)
        if (-not $isNew) { continue }
        if (-not (Test-Path -LiteralPath $TargetDir -PathType Container)) { [void](New-Item -ItemType Directory -Path $TargetDir -Force) }
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $TargetDir $f.Name) -Force
        [void]$copied.Add($f.Name)
    }
    return ,$copied
}

function Clear-JunitSubdir {
    # 仅清理本套件自己的 junit 派生副本目录（证据副本，非报告目录），保证副本与本次运行一致。
    param([string]$Dir)
    if (Test-Path -LiteralPath $Dir -PathType Container) {
        foreach ($f in @(Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $f.FullName -Force }
    }
}

# ---------------- 主流程 ----------------
try {
    $instance = Read-JsonFile -Path $instancePath
    $instanceShaBefore = Get-FileSha256 -Path $instancePath
    $instStatus = [string]$instance.status
    if ($instStatus -ne 'running') {
        throw "实例状态不是 running（当前 status='$instStatus'），拒绝 verify；请先 start.ps1 或检查 instance.json。"
    }
    $instRunId = [string]$instance.runId
    if ($instRunId -ne $RunId) { throw "instance.json 的 runId='$instRunId' 与 -RunId '$RunId' 不一致，拒绝 verify。" }
    $instRunDir = [string]$instance.runDir
    if ($instRunDir -and -not ((Resolve-RunsRootPath -RunsRoot (Split-Path -Parent $instRunDir)) -eq $runsRootFull -and (Split-Path -Leaf $instRunDir) -eq $RunId)) {
        throw "instance.json 的 runDir='$instRunDir' 与期望 '$runDir' 不一致，拒绝 verify。"
    }

    $backendPort = [int]$instance.ports.api
    $relayPort = [int]$instance.ports.relay
    $apiBase = "http://127.0.0.1:$backendPort"
    $relayBase = "http://127.0.0.1:$relayPort"
    $reportsRoot = [string]$instance.reports.harness
    if (-not $reportsRoot) { $reportsRoot = Join-Path $runDir "reports\$RunId" }
    # smoke 使用独立报告目录 reports/<runId>-smoke：ReportWriter 拒绝非空目录，若 smoke 写进 reports/<runId> 子目录，
    # 随后同实例的 full（QA_REPORT_DIR=reports/<runId>）必然 REPORT_DIR_EXISTS；独立目录保证 smoke→full 可顺序执行。
    $smokeReportsRoot = Join-Path $runDir "reports\$RunId-smoke"
    $probeReportsRoot = Join-Path $runDir "reports\$RunId-probe"
    $upstreamReports = [string]$instance.reports.upstream
    if (-not $upstreamReports) { $upstreamReports = Join-Path $runDir 'reports\upstream' }
    $junitRoot = Join-Path $reportsRoot 'junit'
    $smokeJunitRoot = Join-Path $smokeReportsRoot 'junit'
    $probeJunitRoot = Join-Path $probeReportsRoot 'junit'

    # 路径守卫：报告/证据必须位于运行目录内
    foreach ($p in @($reportsRoot, $smokeReportsRoot, $probeReportsRoot, $upstreamReports, $junitRoot, $smokeJunitRoot, $probeJunitRoot, $evidenceDir)) {
        if (-not (Test-PathInside -Child $p -Parent $runDir)) { throw "报告/证据路径越界（不在运行目录 $runDir 内）: $p" }
    }

    $runEnvPath = [string]$instance.secrets.runEnv
    if (-not $runEnvPath) { $runEnvPath = Join-Path $runDir 'secrets\run.env' }
    $readiness1Path = [string]$instance.secrets.readiness1
    if (-not $readiness1Path) { $readiness1Path = Join-Path $runDir 'secrets\readiness.env' }
    $readiness2Path = [string]$instance.secrets.readiness2
    if (-not $readiness2Path) { $readiness2Path = Join-Path $runDir 'secrets\readiness2.env' }
    $backendLogPath = [string]$instance.backend.stdoutLog
    if (-not $backendLogPath) { $backendLogPath = Join-Path $runDir 'logs\backend.log' }

    if (-not (Test-Path -LiteralPath $runEnvPath -PathType Leaf)) { throw "缺少 secrets/run.env: $runEnvPath" }
    if (-not (Test-Path -LiteralPath $readiness1Path -PathType Leaf)) { throw "缺少夹具产物 secrets/readiness.env: $readiness1Path（请重新执行 start.ps1）" }
    if ($Suite -in @('full', 'upstream') -and -not (Test-Path -LiteralPath $readiness2Path -PathType Leaf)) { throw "缺少第二组夹具产物 secrets/readiness2.env: $readiness2Path（请重新执行 start.ps1）" }

    $runEnv = Read-EnvFile -Path $runEnvPath
    # readiness1 始终加载：upstream（bus_line_test）用 #1，harness（smoke/full/selftest/negative）也用 #1
    $readiness1 = Read-EnvFile -Path $readiness1Path
    if ($Suite -in @('full', 'upstream')) { $readiness2 = Read-EnvFile -Path $readiness2Path }

    # 必需配置校验（fail fast，避免 harness 跑到一半才报 QA_CONFIG_INVALID）
    $needKeys = @('QA_DB_HOST', 'QA_DB_PORT', 'QA_DB_IT', 'MYSQL_FIXTURE_USER', 'MYSQL_FIXTURE_PASS', 'MYSQL_READONLY_USER', 'MYSQL_READONLY_PASS', 'QA_REDIS_HOST', 'QA_REDIS_PORT')
    $missing = @($needKeys | Where-Object { -not $runEnv.Contains($_) -or [string]$runEnv[$_] -eq '' })
    if ($missing.Count -gt 0) { throw "secrets/run.env 缺少必需键: $($missing -join ', ')" }
    if ($Suite -ne 'upstream') {
        $needReadiness = @('JIANGNAN_TEST_PASSENGER', 'JIANGNAN_TEST_OTHER_PASSENGER', 'JIANGNAN_TEST_PASSWORD', 'JIANGNAN_TEST_ADMIN', 'JIANGNAN_TEST_ADMIN_PASSWORD')
        $missingR = @($needReadiness | Where-Object { -not $readiness1.Contains($_) -or [string]$readiness1[$_] -eq '' })
        if ($missingR.Count -gt 0) { throw "secrets/readiness.env 缺少 harness 必需键: $($missingR -join ', ')" }
    }
    if ($Suite -in @('full', 'upstream')) {
        $needBus = @('JIANGNAN_TEST_BUS_LINE', 'JIANGNAN_TEST_BUS_SCHEDULE')
        $missingB = @($needBus | Where-Object { -not $readiness1.Contains($_) -or [string]$readiness1[$_] -eq '' })
        if ($missingB.Count -gt 0) { throw "secrets/readiness.env 缺少上游 bus_line 必需键: $($missingB -join ', ')" }
    }

    # 工具探测
    $mvn = Resolve-Maven
    $node = Resolve-Node
    if (-not $mvn) { throw '未找到 Maven（请检查 MAVEN_HOME / C:\Code\apache-maven-*）' }
    if ($Suite -in @('full', 'upstream') -and -not $node) { throw '未找到 Node（上游回归需要 Node 22+）' }
    $tools = Get-QaToolVersions

    # 后端存活（运行前）
    $backendBefore = Get-LocalBackendProbe -Port $backendPort
    if (-not $backendBefore.ok) {
        throw "后端 API 不可用（GET $apiBase/api/bus-line/list 失败: status=$($backendBefore.statusCode) error=$($backendBefore.error)），无法 verify；请检查实例后端或重新 start.ps1。"
    }
    Write-QaLog "运行前校验通过：实例 status=running，后端 $apiBase 存活（HTTP $($backendBefore.statusCode)），instance.json sha256=$($instanceShaBefore.Substring(0, 12))…" 'OK'
    Write-QaLog "后端存活与 instance.json 未改写将作为后置守卫复核。" 'INFO'

    # 目录准备：只预建上游报告目录（不在 reports/<runId> 下预建 junit/、smoke/ 等任何子目录，
    # 否则 full 首次运行时 ReportWriter 会因报告目录非空而 REPORT_DIR_EXISTS）。
    # reports/<runId>、junit/<suite> 由 harness 与 Copy-SurefireXml 在运行时按需创建。
    foreach ($d in @($upstreamReports)) {
        if (-not (Test-Path -LiteralPath $d -PathType Container)) { [void](New-Item -ItemType Directory -Path $d -Force) }
    }

    # ---------------- 出站连接抽样观察（netwatch，R-01 补强证据） ----------------
    function Start-Netwatch {
        $script:NetwatchOut = Join-Path $evidenceDir "netwatch-$suiteName.json"
        $script:NetwatchStop = $script:NetwatchOut + '.stop'
        foreach ($f in @($script:NetwatchOut, $script:NetwatchStop, ($script:NetwatchOut + '.jsonl'))) {
            if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
        }
        $netwatchScript = Join-Path $PSScriptRoot 'netwatch.ps1'
        $exe = Join-Path $PSHOME 'pwsh.exe'
        $argText = "-NoProfile -File `"$netwatchScript`" -RunDir `"$runDir`" -OutFile `"$($script:NetwatchOut)`" -StopFile `"$($script:NetwatchStop)`" -IntervalSec 2 -MaxSeconds 2400"
        try {
            $script:NetwatchProc = Start-Process -FilePath $exe -ArgumentList $argText -WindowStyle Hidden -PassThru
            [void]$script:Notes.Add("netwatch 已启动（PID=$($script:NetwatchProc.Id)；2s 周期 Get-NetTCPConnection 抽样，非抓包/非强制禁出站）")
            Write-QaLog "netwatch 已启动（PID=$($script:NetwatchProc.Id)）：$($script:NetwatchOut)" 'INFO'
        } catch {
            [void]$script:Notes.Add("netwatch 启动失败: $($_.Exception.Message)")
            Write-QaLog "netwatch 启动失败: $($_.Exception.Message)" 'WARN'
        }
    }
    function Stop-Netwatch {
        if ($null -eq $script:NetwatchProc) { return }
        $p = $script:NetwatchProc
        $script:NetwatchProc = $null
        try {
            if (-not (Test-Path -LiteralPath $script:NetwatchStop)) {
                [System.IO.File]::WriteAllText($script:NetwatchStop, 'stop', [System.Text.UTF8Encoding]::new($false))
            }
            if (-not $p.HasExited) { [void]$p.WaitForExit(15000) }
            if (-not $p.HasExited) { try { $p.Kill($true) } catch { } }
        } catch { }
        if ($script:NetwatchOut -and (Test-Path -LiteralPath $script:NetwatchOut)) {
            try {
                $nw = Get-Content -LiteralPath $script:NetwatchOut -Raw -Encoding UTF8 | ConvertFrom-Json
                $msg = "netwatch：样本=$($nw.samples) 间隔=$($nw.intervalSec)s 外部连接=$($nw.externalTotal) 最大已建立=$($nw.maxEstablished)（2s 抽样，非抓包/非强制禁出站）"
                [void]$script:Notes.Add($msg)
                Write-QaLog $msg $(if ([int]$nw.externalTotal -eq 0) { 'OK' } else { 'WARN' })
                if ([int]$nw.externalTotal -gt 0) {
                    $extTxt = (@($nw.external | Select-Object -First 3 | ForEach-Object { $_.remote }) -join ', ')
                    [void]$script:Failures.Add("netwatch 观察到被测进程（mysql/redis/backend）非环回出站连接 $($nw.externalTotal) 次: $extTxt")
                }
            } catch {
                [void]$script:Notes.Add("netwatch 摘要读取失败: $($_.Exception.Message)")
            }
        }
    }

    # ---------------- 套件计划 ----------------
    switch ($suiteName) {
        'smoke' {
            $plan = @(
                @{ Kind = 'harness'; Id = 'harness-smoke'; SuiteValue = 'smoke'; ReportDir = $smokeReportsRoot; JunitRoot = $smokeJunitRoot; Log = (Join-Path $evidenceDir 'smoke-harness.log'); Exit = (Join-Path $evidenceDir 'smoke-harness.exit'); JunitSub = 'smoke'; Timeout = 1800; Name = '判分夹具 smoke（K03+K07）'; Expect = '退出码 0' }
            )
        }
        'full' {
            $plan = @(
                @{ Kind = 'upstream-busline'; Id = 'upstream-bus-line'; Name = '上游 tests/bus_line_test.mjs（readiness.env #1）'; Expect = '退出码 0'; Timeout = 300; Log = (Join-Path $upstreamReports 'bus_line_test.log'); Exit = (Join-Path $upstreamReports 'bus_line_test.exit') },
                @{ Kind = 'upstream-suite'; Id = 'upstream-test-suite-readiness'; Name = '上游 tests/test-suite.mjs --readiness（readiness2.env #2）'; Expect = '退出码 0'; Timeout = 2400; Log = (Join-Path $upstreamReports 'test-suite-readiness.log'); Exit = (Join-Path $upstreamReports 'test-suite-readiness.exit') },
                @{ Kind = 'harness'; Id = 'harness-full'; SuiteValue = 'full'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'full-harness.log'); Exit = (Join-Path $evidenceDir 'full-harness.exit'); JunitSub = 'full'; Timeout = 3600; Name = '判分夹具 full（K01–K11）'; Expect = '退出码 0' },
                @{ Kind = 'negative'; Id = 'negative-ledger-disconnect'; NegKind = 'ledger-disconnect'; ReasonRegex = 'K12_LEDGER_READ_FAILED'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'negative-ledger-disconnect.log'); Exit = (Join-Path $evidenceDir 'negative-ledger-disconnect.exit'); JunitSub = 'negative-ledger-disconnect'; Timeout = 600; Name = '负向自测 ledger-disconnect'; Expect = '非零退出 + K12_NEGATIVE_CONFIRMED:ledger-disconnect + K12_LEDGER_READ_FAILED，且无 K12_NOT_REJECTED' },
                @{ Kind = 'negative'; Id = 'negative-empty-label'; NegKind = 'empty-label'; ReasonRegex = 'K12_EMPTY_LABEL'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'negative-empty-label.log'); Exit = (Join-Path $evidenceDir 'negative-empty-label.exit'); JunitSub = 'negative-empty-label'; Timeout = 600; Name = '负向自测 empty-label'; Expect = '非零退出 + K12_NEGATIVE_CONFIRMED:empty-label + K12_EMPTY_LABEL，且无 K12_NOT_REJECTED' },
                @{ Kind = 'negative'; Id = 'negative-upstream-500'; NegKind = 'upstream-500'; ReasonRegex = 'K12_UPSTREAM_(?:FAILURE|500)'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'negative-upstream-500.log'); Exit = (Join-Path $evidenceDir 'negative-upstream-500.exit'); JunitSub = 'negative-upstream-500'; Timeout = 600; Name = '负向自测 upstream-500'; Expect = '非零退出 + K12_NEGATIVE_CONFIRMED:upstream-500 + K12_UPSTREAM_FAILURE/K12_UPSTREAM_500，且无 K12_NOT_REJECTED' },
                @{ Kind = 'negative'; Id = 'negative-rate-limit'; NegKind = 'rate-limit'; ReasonRegex = 'K12_RATE_LIMIT(?:ED)?'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'negative-rate-limit.log'); Exit = (Join-Path $evidenceDir 'negative-rate-limit.exit'); JunitSub = 'negative-rate-limit'; Timeout = 600; Name = '负向自测 rate-limit'; Expect = '非零退出 + K12_NEGATIVE_CONFIRMED:rate-limit + K12_RATE_LIMITED/K12_RATE_LIMIT，且无 K12_NOT_REJECTED' }
            )
        }
        'selftest' {
            $plan = @(
                @{ Kind = 'harness'; Id = 'harness-selftest'; SuiteValue = 'selftest'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'selftest-harness.log'); Exit = (Join-Path $evidenceDir 'selftest-harness.exit'); JunitSub = 'selftest'; Timeout = 1200; Name = '判分夹具 selftest（K11 判定器自检）'; Expect = '退出码 0' },
                @{ Kind = 'negative'; Id = 'negative-ledger-disconnect'; NegKind = 'ledger-disconnect'; ReasonRegex = 'K12_LEDGER_READ_FAILED'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'negative-ledger-disconnect.log'); Exit = (Join-Path $evidenceDir 'negative-ledger-disconnect.exit'); JunitSub = 'negative-ledger-disconnect'; Timeout = 600; Name = '负向自测 ledger-disconnect'; Expect = '非零退出 + K12_NEGATIVE_CONFIRMED:ledger-disconnect + K12_LEDGER_READ_FAILED，且无 K12_NOT_REJECTED' },
                @{ Kind = 'negative'; Id = 'negative-empty-label'; NegKind = 'empty-label'; ReasonRegex = 'K12_EMPTY_LABEL'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'negative-empty-label.log'); Exit = (Join-Path $evidenceDir 'negative-empty-label.exit'); JunitSub = 'negative-empty-label'; Timeout = 600; Name = '负向自测 empty-label'; Expect = '非零退出 + K12_NEGATIVE_CONFIRMED:empty-label + K12_EMPTY_LABEL，且无 K12_NOT_REJECTED' },
                @{ Kind = 'negative'; Id = 'negative-upstream-500'; NegKind = 'upstream-500'; ReasonRegex = 'K12_UPSTREAM_(?:FAILURE|500)'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'negative-upstream-500.log'); Exit = (Join-Path $evidenceDir 'negative-upstream-500.exit'); JunitSub = 'negative-upstream-500'; Timeout = 600; Name = '负向自测 upstream-500'; Expect = '非零退出 + K12_NEGATIVE_CONFIRMED:upstream-500 + K12_UPSTREAM_FAILURE/K12_UPSTREAM_500，且无 K12_NOT_REJECTED' },
                @{ Kind = 'negative'; Id = 'negative-rate-limit'; NegKind = 'rate-limit'; ReasonRegex = 'K12_RATE_LIMIT(?:ED)?'; ReportDir = $reportsRoot; JunitRoot = $junitRoot; Log = (Join-Path $evidenceDir 'negative-rate-limit.log'); Exit = (Join-Path $evidenceDir 'negative-rate-limit.exit'); JunitSub = 'negative-rate-limit'; Timeout = 600; Name = '负向自测 rate-limit'; Expect = '非零退出 + K12_NEGATIVE_CONFIRMED:rate-limit + K12_RATE_LIMITED/K12_RATE_LIMIT，且无 K12_NOT_REJECTED' }
            )
        }
        'probe' {
            $plan = @(
                @{ Kind = 'harness'; Id = 'harness-probe'; SuiteValue = 'probe'; TestFilter = 'qa.ResilienceProbeTest'; ReportDir = $probeReportsRoot; JunitRoot = $probeJunitRoot; Log = (Join-Path $evidenceDir 'probe-harness.log'); Exit = (Join-Path $evidenceDir 'probe-harness.exit'); JunitSub = 'probe'; Timeout = 900; Name = '韧性探针（真实限流+真实超时）'; Expect = '退出码 0 + PROBE_RATE_LIMIT_CONFIRMED + PROBE_TIMEOUT_CONFIRMED'; RequiredMarkers = @('PROBE_RATE_LIMIT_CONFIRMED', 'PROBE_TIMEOUT_CONFIRMED') }
            )
        }
        'upstream' {
            $plan = @(
                @{ Kind = 'upstream-busline'; Id = 'upstream-bus-line'; Name = '上游 tests/bus_line_test.mjs（readiness.env #1）'; Expect = '退出码 0'; Timeout = 300; Log = (Join-Path $upstreamReports 'bus_line_test.log'); Exit = (Join-Path $upstreamReports 'bus_line_test.exit') },
                @{ Kind = 'upstream-suite'; Id = 'upstream-test-suite-readiness'; Name = '上游 tests/test-suite.mjs --readiness（readiness2.env #2）'; Expect = '退出码 0'; Timeout = 2400; Log = (Join-Path $upstreamReports 'test-suite-readiness.log'); Exit = (Join-Path $upstreamReports 'test-suite-readiness.exit') }
            )
        }
    }

    if ($suiteName -in @('full', 'probe')) { Start-Netwatch }

    # ---------------- 逐步执行 ----------------
    $stepIndex = 0
    $totalSteps = $plan.Count
    foreach ($p in $plan) {
        $stepIndex++
        $kind = [string]$p.Kind
        $stepStart = Get-Date
        $stepStartUtc = $stepStart.ToUniversalTime()
        $stepLog = [ordered]@{
            id             = [string]$p.Id
            name           = [string]$p.Name
            kind           = $kind
            expected       = [string]$p.Expect
            expectedResult = ''
            command        = ''
            workingDirectory = ''
            startedAt      = $stepStart.ToString('yyyy-MM-dd HH:mm:ss')
            finishedAt     = ''
            durationSec    = 0.0
            exitCode       = $null
            timedOut       = $false
            passed         = $false
            logPath        = [string]$p.Log
            exitPath       = ''
            reportDir      = ''
            junitDir       = ''
            surefireXml    = @()
            markers        = @()
            detail         = ''
            error          = ''
        }
        Write-QaStep "$stepIndex/$totalSteps $($p.Name)"
        try {
            switch ($kind) {
                { $_ -in @('harness', 'negative') } {
                    $isNeg = ($kind -eq 'negative')
                    $reportDir = [string]$p.ReportDir
                    $surefireDir = Join-Path $script:QaRepoRoot 'target\surefire-reports'
                    $before = Get-SurefireXmlSnapshot -SurefireDir $surefireDir
                    $suiteValue = if ($isNeg) { 'negative' } else { [string]$p.SuiteValue }
                    $negKind = if ($isNeg) { [string]$p.NegKind } else { '' }
                    $envMap = New-HarnessEnv -RunEnvMap $runEnv -ReadinessMap $readiness1 -SuiteValue $suiteValue -NegativeKind $negKind -ReportDir $reportDir -RunDirPath $runDir -RunIdValue $RunId -ReadinessPath $readiness1Path -Api $apiBase -Relay $relayBase -BackendLogPath $backendLogPath
                    # 本机系统 ANSI 代码页 MS932：让 Maven JVM 以 UTF-8 读写中文路径下的构建状态文件（不改系统环境）
                    $envMap['MAVEN_OPTS'] = '-Dfile.encoding=UTF-8'
                    # 相对 -f + 显式工作目录：避免 mvn.cmd 经 cmd 传递含非 ASCII 的绝对路径被系统代码页破坏
                    $argList = @('-B', '-ntp', '-f', 'pom.xml', 'test')
                    $cmdText = "$mvn -B -ntp -f pom.xml test（cwd=$($script:QaRepoRoot)）"
                    $testFilter = ''
                    if ($p.ContainsKey('TestFilter') -and $p.TestFilter) {
                        $testFilter = [string]$p.TestFilter
                        $argList += "-Dtest=$testFilter"
                        $cmdText = "$mvn -B -ntp -f pom.xml -Dtest=$testFilter test（cwd=$($script:QaRepoRoot)）"
                    }
                    Write-QaLog "执行: $cmdText" 'INFO'
                    Write-QaLog "  QA_SUITE=$suiteValue $(if ($negKind) { "QA_NEGATIVE=$negKind " })QA_REPORT_DIR=$reportDir" 'INFO'
                    $r = Invoke-QaProcess -FilePath $mvn -Arguments $argList -WorkingDirectory $script:QaRepoRoot -Environment $envMap -LogPath ([string]$p.Log) -TimeoutSeconds ([int]$p.Timeout)
                    $stepLog.command = $cmdText
                    $stepLog.workingDirectory = $script:QaRepoRoot
                    $stepLog.reportDir = $reportDir
                    $stepLog.exitCode = $r.ExitCode
                    $stepLog.timedOut = $r.TimedOut
                    $stepLog.durationSec = $r.DurationSec
                    # 退出码落盘
                    [System.IO.File]::WriteAllText([string]$p.Exit, [string]$r.ExitCode + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
                    $stepLog.exitPath = [string]$p.Exit
                    # surefire XML 复制到 reports/<runId>/junit/<suite>/
                    $junitDir = Join-Path ([string]$p.JunitRoot) ([string]$p.JunitSub)
                    Clear-JunitSubdir -Dir $junitDir
                    $copied = Copy-SurefireXml -SurefireDir $surefireDir -Before $before -RunStartUtc $stepStartUtc -TargetDir $junitDir
                    $stepLog.junitDir = $junitDir
                    $stepLog.surefireXml = @($copied)
                    $stepLog.expectedResult = if ($isNeg) { 'nonzero-exit' } else { 'exit-0' }

                    $logText = Read-LogText -Path ([string]$p.Log)
                    $reportDirExists = [bool]($logText -match 'REPORT_DIR_EXISTS')
                    $noTests = [bool]($logText -match 'No tests were executed|No tests matching pattern|failIfNoTests|不存在测试|未找到测试')
                    $markers = [System.Collections.Generic.List[string]]::new()
                    $detailParts = [System.Collections.Generic.List[string]]::new()
                    if ($isNeg) {
                        $kindEsc = [regex]::Escape($negKind)
                        $confirmed = [bool]($logText -match ("K12_NEGATIVE_CONFIRMED:\s*" + $kindEsc))
                        $reason = [regex]::Match($logText, [string]$p.ReasonRegex)
                        $notRejected = [bool]($logText -match 'K12_NOT_REJECTED')
                        if ($confirmed) { [void]$markers.Add("K12_NEGATIVE_CONFIRMED:$negKind") }
                        if ($reason.Success) { [void]$markers.Add($reason.Value) }
                        if ($notRejected) { [void]$markers.Add('K12_NOT_REJECTED') }
                        $passed = ($r.ExitCode -ne 0) -and (-not $r.TimedOut) -and $confirmed -and $reason.Success -and (-not $notRejected)
                        [void]$detailParts.Add("exit=$($r.ExitCode)（期望非零）")
                        [void]$detailParts.Add("K12_NEGATIVE_CONFIRMED:$negKind=$confirmed")
                        [void]$detailParts.Add("原因标记 /$($p.ReasonRegex)/ 匹配=$(if ($reason.Success) { $reason.Value } else { '未找到' })")
                        [void]$detailParts.Add("出现 K12_NOT_REJECTED=$notRejected")
                    } else {
                        $passed = ($r.ExitCode -eq 0) -and (-not $r.TimedOut)
                        [void]$detailParts.Add("exit=$($r.ExitCode)")
                    }
                    if ($p.ContainsKey('RequiredMarkers')) {
                        foreach ($rm in @($p.RequiredMarkers)) {
                            $rmText = [string]$rm
                            $hasRm = [bool]($logText -match [regex]::Escape($rmText))
                            if ($hasRm) { [void]$markers.Add($rmText) } else { $passed = $false; [void]$detailParts.Add("缺少标记 $rmText") }
                        }
                    }
                    if ($reportDirExists) { [void]$markers.Add('REPORT_DIR_EXISTS'); [void]$detailParts.Add('log 含 REPORT_DIR_EXISTS（报告目录非空，未自动清理，如实记录）') }
                    if ($noTests) { [void]$markers.Add('NO_TESTS_MATCHED'); [void]$detailParts.Add('log 提示未执行测试（可能缺少 ReservationsTest/测试类或 -Dtest 未匹配）') }
                    if ($r.TimedOut) { [void]$detailParts.Add("超时（>$($p.Timeout)s）被终止") }
                    if (-not $passed) {
                        [void]$script:Failures.Add("步骤 $($p.Id) 未满足期望：$([string]$p.Expect)（$($detailParts -join '；')）；日志 $($p.Log)")
                    }
                    $stepLog.markers = @($markers)
                    $stepLog.detail = ($detailParts -join '；')
                    $stepLog.passed = $passed
                }
                { $_ -in @('upstream-busline', 'upstream-suite') } {
                    $isSuite = ($kind -eq 'upstream-suite')
                    $readinessMap = if ($isSuite) { $readiness2 } else { $readiness1 }
                    $envMap = New-UpstreamEnv -ReadinessMap $readinessMap -Api $apiBase -ReportDir $upstreamReports
                    if ($isSuite) {
                        $argList = @('tests/test-suite.mjs', '--readiness')
                        $cmdText = "$node tests/test-suite.mjs --readiness"
                    } else {
                        $argList = @('tests/bus_line_test.mjs')
                        $cmdText = "$node tests/bus_line_test.mjs"
                    }
                    Write-QaLog "执行: $cmdText（cwd=$($script:QaUpstreamRoot)；数据文件 $(if ($isSuite) { 'readiness2.env' } else { 'readiness.env' })）" 'INFO'
                    $r = Invoke-QaProcess -FilePath $node -Arguments $argList -WorkingDirectory $script:QaUpstreamRoot -Environment $envMap -LogPath ([string]$p.Log) -TimeoutSeconds ([int]$p.Timeout)
                    $stepLog.command = $cmdText
                    $stepLog.workingDirectory = $script:QaUpstreamRoot
                    $stepLog.exitCode = $r.ExitCode
                    $stepLog.timedOut = $r.TimedOut
                    $stepLog.durationSec = $r.DurationSec
                    [System.IO.File]::WriteAllText([string]$p.Exit, [string]$r.ExitCode + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
                    $stepLog.exitPath = [string]$p.Exit
                    $stepLog.expectedResult = 'exit-0'
                    # P3-09：上游日志可能含合成手机号/bcrypt 等形态；解析与展示之前先脱敏（幂等），保持输出格式不变。
                    $logProtect = Protect-QaLogFile -Path ([string]$p.Log)
                    if ($logProtect.Changed) {
                        [void]$script:Notes.Add("步骤 $($p.Id) 日志已脱敏：phone=$($logProtect.Phone) bcrypt=$($logProtect.Bcrypt) token=$($logProtect.Token) jwt=$($logProtect.Jwt) privkey=$($logProtect.PrivateKey)（已写回 $($p.Log)）")
                    }
                    $logText = Read-LogText -Path ([string]$p.Log)
                    $detailParts = [System.Collections.Generic.List[string]]::new()
                    [void]$detailParts.Add("exit=$($r.ExitCode)")
                    $markers = [System.Collections.Generic.List[string]]::new()
                    if ($isSuite) {
                        $mTotal = [regex]::Match($logText, '总用例：\s*(\d+)')
                        $mPass = [regex]::Match($logText, '通过：\s*(\d+)')
                        $mFail = [regex]::Match($logText, '失败：\s*(\d+)')
                        $mSkip = [regex]::Match($logText, '跳过提示：\s*(\d+)')
                        $mRep = [regex]::Match($logText, '测试报告已保存：\s*(.+)')
                        if ($mTotal.Success) { [void]$detailParts.Add("总用例=$($mTotal.Groups[1].Value) 通过=$($mPass.Groups[1].Value) 失败=$($mFail.Groups[1].Value) 跳过提示=$($mSkip.Groups[1].Value)") }
                        if ($mRep.Success) {
                            $repFile = $mRep.Groups[1].Value.Trim()
                            [void]$detailParts.Add("报告文件=$repFile")
                            if (-not (Test-Path -LiteralPath $repFile -PathType Leaf)) { [void]$detailParts.Add('报告文件不存在（异常）'); [void]$markers.Add('REPORT_FILE_MISSING') }
                        } else { [void]$detailParts.Add('未在输出中找到测试报告路径') }
                    } else {
                        $okCount = ([regex]::Matches($logText, '✅')).Count
                        [void]$detailParts.Add("通过断言数（✅ 行）=$okCount")
                    }
                    $passed = ($r.ExitCode -eq 0) -and (-not $r.TimedOut)
                    if ($r.TimedOut) { [void]$detailParts.Add("超时（>$($p.Timeout)s）被终止") }
                    if (-not $passed) {
                        [void]$script:Failures.Add("步骤 $($p.Id) 未满足期望：$([string]$p.Expect)（$($detailParts -join '；')）；日志 $($p.Log)")
                    }
                    $stepLog.markers = @($markers)
                    $stepLog.detail = ($detailParts -join '；')
                    $stepLog.passed = $passed
                }
                default { throw "未知步骤类型: $kind" }
            }
        } catch {
            $stepLog.error = $_.Exception.Message
            $stepLog.passed = $false
            [void]$script:Failures.Add("步骤 $($p.Id) 执行异常：$($_.Exception.Message)")
            Write-QaLog "步骤 $($p.Id) 异常: $($_.Exception.Message)" 'FAIL'
            if (-not $stepLog.logPath) { $stepLog.logPath = [string]$p.Log }
        } finally {
            $stepEnd = Get-Date
            $stepLog.finishedAt = $stepEnd.ToString('yyyy-MM-dd HH:mm:ss')
            if ($stepLog.durationSec -eq 0.0) { $stepLog.durationSec = [Math]::Round(($stepEnd - $stepStart).TotalSeconds, 2) }
            [void]$script:Steps.Add($stepLog)
        }
        if ($stepLog.passed) {
            Write-QaLog "$($p.Id) 通过（$($stepLog.detail)）" 'OK'
        } else {
            Write-QaLog "$($p.Id) 未通过（$($stepLog.detail)）" 'FAIL'
            Show-LogTail -Path ([string]$p.Log) -Lines 25 -Title "失败步骤日志尾部：$($p.Id)"
        }
    }

    Stop-Netwatch

    # ---------------- 后置守卫 ----------------
    $backendAfter = Get-LocalBackendProbe -Port $backendPort
    if (-not $backendAfter.ok) {
        [void]$script:Failures.Add("后置校验失败：运行后后端 API 不可用（GET $apiBase/api/bus-line/list status=$($backendAfter.statusCode) error=$($backendAfter.error)）")
    }
    # 第二次探测与哈希放在 finally 中（即使中途异常也复核）
}
catch {
    $fatal = $_.Exception.Message
    Write-QaLog "verify 致命错误：$fatal" 'FAIL'
    [void]$script:Failures.Add("致命错误：$fatal")
}
finally {
    try { Stop-Netwatch } catch { }
    $finishedAt = Get-Date
    # 后置守卫（尽力而为；任何异常不影响证据落盘）
    if ($null -ne $instance) {
        try { $backendAfter = Get-LocalBackendProbe -Port $backendPort } catch { $backendAfter = [ordered]@{ ok = $false; statusCode = 0; error = $_.Exception.Message } }
        try { $instanceShaAfter = Get-FileSha256 -Path $instancePath } catch { $instanceShaAfter = $null }
        $instanceUnchanged = ($null -ne $instanceShaBefore) -and ($null -ne $instanceShaAfter) -and ($instanceShaBefore -eq $instanceShaAfter)
        if (-not $instanceUnchanged -and $null -eq $fatal) {
            [void]$script:Failures.Add("后置校验失败：instance.json 在 verify 期间被改写（before=$instanceShaBefore after=$instanceShaAfter）")
        }
    }
    $allStepsPassed = ($script:Steps.Count -gt 0) -and (@($script:Steps | Where-Object { -not $_.passed }).Count -eq 0)
    $guardOk = ($null -eq $fatal) -and ($script:Failures.Count -eq 0)
    $overallExit = if ($allStepsPassed -and $guardOk) { 0 } else { 1 }

    $durationSec = [Math]::Round(($finishedAt - $startedAt).TotalSeconds, 2)
    $evidence = [ordered]@{
        schemaVersion    = 1
        suite            = $suiteName
        runId            = $RunId
        runsRoot         = $runsRootFull
        runDir           = $runDir
        repoRoot         = $script:QaRepoRoot
        projectRoot      = $script:QaProjectRoot
        upstreamRoot     = $script:QaUpstreamRoot
        startedAt        = $startedAt.ToString('yyyy-MM-dd HH:mm:ss')
        finishedAt       = $finishedAt.ToString('yyyy-MM-dd HH:mm:ss')
        durationSec      = $durationSec
        expectedOverallExit = $expectedOverall
        overallExit      = $overallExit
        fatalError       = $fatal
        reportDirs       = [ordered]@{
            harness  = $reportsRoot
            upstream = $upstreamReports
            junit    = $junitRoot
            smoke    = $smokeReportsRoot
            probe    = $probeReportsRoot
        }
        backend          = [ordered]@{
            url    = "$apiBase/api/bus-line/list"
            before = $backendBefore
            after  = $backendAfter
            aliveBefore = if ($backendBefore) { [bool]$backendBefore.ok } else { $false }
            aliveAfter  = if ($backendAfter) { [bool]$backendAfter.ok } else { $false }
        }
        instanceGuard    = [ordered]@{
            path        = $instancePath
            sha256Before = $instanceShaBefore
            sha256After  = $instanceShaAfter
            unchanged    = $instanceUnchanged
        }
        tools            = $tools
        commandLog       = [ordered]@{
            runLog = $runLogPath
        }
        steps            = @($script:Steps)
        failures         = @($script:Failures)
        notes            = @($script:Notes)
    }
    $jsonPath = Join-Path $evidenceDir "verify-$suiteName.json"
    $mdPath = Join-Path $evidenceDir "verify-$suiteName.md"
    try {
        Write-JsonFile -Path $jsonPath -Object $evidence -Depth 14

        # Markdown 摘要
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.AppendLine("# verify 证据：$suiteName（RunId=$RunId）")
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine("- 时间：$($evidence.startedAt) → $($evidence.finishedAt)（耗时 ${durationSec}s）")
        [void]$sb.AppendLine("- 整体退出码：**$overallExit**（期望 $expectedOverall）")
        [void]$sb.AppendLine("- 运行目录：``$runDir``")
        [void]$sb.AppendLine("- 证据 JSON：``$jsonPath``；控制台日志：``$runLogPath``")
        $ba = if ($backendBefore -and $backendBefore.ok) { "存活（HTTP $($backendBefore.statusCode)）" } else { '不可用' }
        $aa = if ($backendAfter -and $backendAfter.ok) { "存活（HTTP $($backendAfter.statusCode)）" } else { '不可用' }
        [void]$sb.AppendLine("- 后端存活：运行前 $ba；运行后 $aa")
        $instTxt = if ($instanceUnchanged) { "未改写（sha256 ``$($instanceShaBefore.Substring(0, 16))…``）" } elseif ($null -eq $instanceShaBefore) { '未校验' } else { "**已改写**（before=$instanceShaBefore after=$instanceShaAfter）" }
        [void]$sb.AppendLine("- instance.json：$instTxt")
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('| # | 步骤 | 期望 | 实际 | 结果 | 日志 |')
        [void]$sb.AppendLine('|---|---|---|---|---|---|')
        $i = 0
        foreach ($s in $script:Steps) {
            $i++
            $res = if ($s.passed) { 'PASS' } else { 'FAIL' }
            $actual = $s.detail
            if ($s.error) { $actual = "$actual；异常：$($s.error)" }
            $actual = ([string]$actual) -replace '\|', '\|' -replace "`r?`n", ' '
            [void]$sb.AppendLine("| $i | $($s.name) | $($s.expected) | $actual | $res | $($s.logPath) |")
        }
        [void]$sb.AppendLine('')
        if ($script:Failures.Count -gt 0) {
            [void]$sb.AppendLine('## 失败项')
            [void]$sb.AppendLine('')
            foreach ($f in $script:Failures) { [void]$sb.AppendLine("- $f") }
            [void]$sb.AppendLine('')
        } else {
            [void]$sb.AppendLine('## 失败项')
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine('- 无')
            [void]$sb.AppendLine('')
        }
        [void]$sb.AppendLine('## 说明')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('- 报告目录不自动清理：重复运行同一套件若报告目录非空，harness 返回 REPORT_DIR_EXISTS，本证据如实记录。')
        [void]$sb.AppendLine('- full 套件先运行上游 bus_line_test.mjs（readiness.env）与 test-suite.mjs --readiness（readiness2.env），再运行 harness full 与四个负向自测。')
        [void]$sb.AppendLine('- 负向自测期望子进程非零退出，日志含 K12_NEGATIVE_CONFIRMED:\<kind\> 与对应原因标记，且不得出现 K12_NOT_REJECTED。')
        [void]$sb.AppendLine('- probe 套件单独运行 QA_SUITE=probe（-Dtest=qa.ResilienceProbeTest），真实触发业务限流与真实客户端超时，不并入 full/smoke/selftest 的 K 用例计数。')
        [void]$sb.AppendLine('- full/probe 期间后台 netwatch.ps1 每 2s 抽样 mysql/redis/backend 的 ESTABLISHED 远端地址；这是抽样观察，不是抓包或强制禁出站；摘要见 evidence/netwatch-<suite>.json。')
        [System.IO.File]::WriteAllText($mdPath, $sb.ToString(), [System.Text.UTF8Encoding]::new($false))
    } catch {
        Write-Host "[FAIL] 写入证据失败: $($_.Exception.Message)" -ForegroundColor Red
        if ($overallExit -eq 0) { $overallExit = 1 }
    }

    # 控制台摘要
    Write-Host ''
    Write-QaStep "verify 摘要：$suiteName"
    Write-QaLog "整体退出码: $overallExit（期望 $expectedOverall）；通过步骤 $((@($script:Steps | Where-Object { $_.passed })).Count)/$($script:Steps.Count)" $(if ($overallExit -eq 0) { 'OK' } else { 'FAIL' })
    foreach ($s in $script:Steps) {
        $tag = if ($s.passed) { 'PASS' } else { 'FAIL' }
        Write-QaLog "  [$tag] $($s.name) → exit=$($s.exitCode)；$($s.detail)" $(if ($s.passed) { 'INFO' } else { 'WARN' })
    }
    if ($script:Failures.Count -gt 0) {
        Write-QaLog "失败项（$($script:Failures.Count)）：" 'FAIL'
        foreach ($f in $script:Failures) { Write-QaLog "  - $f" 'FAIL' }
    }
    Write-QaLog "证据：$jsonPath ; $mdPath" 'INFO'
}

exit $overallExit
